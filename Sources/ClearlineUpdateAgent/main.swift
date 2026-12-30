import AppKit
import ClearlineKit

// Run as the signed-in user only. Never accept an executable or command from
// the ticket, and never launch an app solely because the old process exited.
func receipt(_ id: String) -> [String: Any]? {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
    process.arguments = ["--pkg-info-plist", id]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
}

func installed(_ ticket: UpdateHandoff) -> Bool {
    let app = UpdateHandoff.application
    guard app.resolvingSymlinksInPath().path == app.path,
          let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == "org.clearline.client",
          info["CFBundleVersion"] as? String == String(ticket.target),
          let version = info["CFBundleShortVersionString"] as? String,
          let client = receipt("org.clearline.client.pkg"), let tunnel = receipt("org.clearline.tunnel.pkg"),
          ticket.receiptsMatch(version: version, receipts: [client, tunnel]) else { return false }
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    check.arguments = ["--verify", "--deep", "--strict", app.path]
    check.standardError = FileHandle.nullDevice
    do { try check.run() } catch { return false }
    check.waitUntilExit()
    return check.terminationStatus == 0
}

let args = CommandLine.arguments
guard getuid() != 0, let ticket = UpdateHandoff.read(), ticket.valid(),
      args.count == 4, args[1] == ticket.id.uuidString else { exit(1) }
let package = URL(fileURLWithPath: args[2])
var installerOpened = false
let workspace = NSWorkspace.shared
var sawInstaller = false
var closedAt: Date?
var opening = false
let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    guard UpdateHandoff.read()?.id == ticket.id else { exit(0) }
    guard ticket.valid() else { ticket.revoke(); exit(0) }
    if opening { return }
    let oldAlive = kill(ticket.previousPID, 0) == 0
    let clients = NSRunningApplication.runningApplications(withBundleIdentifier: "org.clearline.client")
    let anotherClient = clients.contains { $0.processIdentifier != ticket.previousPID && !$0.isTerminated }
    switch ticket.step(previousRunning: oldAlive, clientRunning: anotherClient, installerOpened: installerOpened) {
    case .wait: return
    case .cancel: ticket.revoke(); exit(0)
    case .openInstaller:
        guard UpdateHandoff.verifiedInstaller(package, digest: args[3]),
              UpdateHandoff.read()?.id == ticket.id else { ticket.revoke(); exit(1) }
        installerOpened = true
        guard workspace.open(package) else { ticket.revoke(); exit(1) }
        return
    case .checkReceipts: break
    }
    if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.installer").isEmpty {
        sawInstaller = true
        closedAt = nil
    } else if sawInstaller {
        if closedAt == nil { closedAt = Date() }
        if let closedAt, Date().timeIntervalSince(closedAt) > 10 { ticket.revoke(); exit(0) }
    }
    guard installed(ticket), UpdateHandoff.read()?.id == ticket.id else { return }
    opening = true
    let config = NSWorkspace.OpenConfiguration()
    config.arguments = [UpdateHandoff.launchFlag, ticket.id.uuidString]
    workspace.openApplication(at: UpdateHandoff.application, configuration: config) { app, error in
        if app == nil || error != nil { ticket.revoke(); exit(1) }
        // The new process consumes its ticket. Bound the lifetime if launch fails.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { ticket.revoke(); exit(0) }
    }
}
guard UpdateHandoff.verifiedInstaller(package, digest: args[3]),
      kill(ticket.previousPID, 0) == 0 else { exit(1) }
try FileHandle.standardOutput.write(contentsOf: Data([1]))
RunLoop.main.run()
