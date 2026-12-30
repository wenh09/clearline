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

func installed(_ ticket: UpdateHandoff, fresh: Bool = true) -> Bool {
    let app = UpdateHandoff.application
    guard app.resolvingSymlinksInPath().path == app.path,
          let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == "org.clearline.client",
          info["CFBundleVersion"] as? String == String(ticket.target),
          let version = info["CFBundleShortVersionString"] as? String,
          let client = receipt("org.clearline.client.pkg"), let tunnel = receipt("org.clearline.tunnel.pkg"),
          ticket.receiptsMatch(version: version, receipts: [client, tunnel], fresh: fresh) else { return false }
    let check = Process()
    check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    check.arguments = ["--verify", "--deep", "--strict", app.path]
    check.standardError = FileHandle.nullDevice
    do { try check.run() } catch { return false }
    check.waitUntilExit()
    return check.terminationStatus == 0
}

// Run on a worker while the main thread waits for macOS authorization.
// The app must explicitly release the gate after restoring the network.
// An EOF (crash or cancellation), another client or a stale ticket fails closed.
func awaitExit(_ ticket: UpdateHandoff, plan: UpdateInstall) {
    let fm = FileManager.default
    while !plan.authorized {
        guard ticket.valid(), UpdateHandoff.read()?.id == ticket.id,
              kill(ticket.previousPID, 0) == 0 else { return }
        Thread.sleep(forTimeInterval: 0.1)
    }
    defer {
        if !fm.fileExists(atPath: plan.source.appendingPathComponent("commit").path) {
            try? fm.removeItem(at: plan.source)
        }
    }
    do {
        try FileHandle.standardOutput.write(contentsOf: Data([1]))
        guard try FileHandle.standardInput.read(upToCount: 1) == Data([1]) else { return }
    } catch { return }
    while plan.authorized, UpdateHandoff.read()?.id == ticket.id {
        let clients = NSRunningApplication.runningApplications(withBundleIdentifier: "org.clearline.client")
        let other = clients.contains { $0.processIdentifier != ticket.previousPID && !$0.isTerminated }
        switch ticket.step(previousRunning: kill(ticket.previousPID, 0) == 0,
                           clientRunning: other, installerOpened: false) {
        case .wait: Thread.sleep(forTimeInterval: 0.1)
        case .openInstaller:
            try? Data().write(to: plan.source.appendingPathComponent("commit"), options: .withoutOverwriting)
            return
        default: return
        }
    }
}

func perform(_ ticket: UpdateHandoff, package: URL, digest: String) throws -> Bool {
    guard let plan = UpdateInstall(sha256: digest, previousPID: ticket.previousPID),
          let script = NSAppleScript(source: plan.authorizationSource),
          UpdateHandoff.verifiedInstaller(package, digest: digest),
          kill(ticket.previousPID, 0) == 0 else { return false }
    let fm = FileManager.default
    try fm.createDirectory(at: plan.source, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: plan.source) }
    let copy = plan.source.appendingPathComponent("update.pkg")
    try fm.copyItem(at: package, to: copy)
    guard UpdateHandoff.verifiedInstaller(copy, digest: digest), UpdateHandoff.read()?.id == ticket.id else { return false }
    DispatchQueue.global(qos: .userInitiated).async { awaitExit(ticket, plan: plan) }
    var error: NSDictionary?
    script.executeAndReturnError(&error)
    return error == nil
}

func launch(_ ticket: UpdateHandoff, failed: Bool) -> Never {
    let config = NSWorkspace.OpenConfiguration()
    config.arguments = [UpdateHandoff.launchFlag, ticket.id.uuidString]
    if failed { config.arguments.append("--update-failed") }
    NSWorkspace.shared.openApplication(at: UpdateHandoff.application, configuration: config) { app, error in
        if app == nil || error != nil { ticket.revoke(); exit(1) }
    }
    _ = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
        if UpdateHandoff.read()?.id != ticket.id { exit(0) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 30) { ticket.revoke(); exit(1) }
    RunLoop.main.run()
    exit(1)
}

let args = CommandLine.arguments
guard getuid() != 0, let ticket = UpdateHandoff.read(), ticket.valid(),
      args.count == 4, args[1] == ticket.id.uuidString,
      let build = Bundle(url: UpdateHandoff.application)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
      let previous = Int(build), previous > 0, previous < ticket.target else { exit(1) }
let package = URL(fileURLWithPath: args[2])
let success = (try? perform(ticket, package: package, digest: args[3])) == true
guard ticket.valid(), UpdateHandoff.read()?.id == ticket.id,
      kill(ticket.previousPID, 0) != 0,
      NSRunningApplication.runningApplications(withBundleIdentifier: "org.clearline.client").allSatisfy(\.isTerminated)
else { ticket.revoke(); exit(1) }
if success && installed(ticket) {
    let cached = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("org.clearline.client/Updates/去美国-第\(ticket.target)版.pkg")
    if package.path == cached.path, cached.path == cached.resolvingSymlinksInPath().path,
       UpdateHandoff.verifiedInstaller(cached, digest: args[3]) {
        try? FileManager.default.removeItem(at: cached)
    }
    launch(ticket, failed: false)
}
// Only restore the previous installation if both components still match.
let old = ticket.recovering(previousBuild: previous)
if installed(old, fresh: false), (try? old.save()) != nil { launch(old, failed: true) }
ticket.revoke()
exit(1)
