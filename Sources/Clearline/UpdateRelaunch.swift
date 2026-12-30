import Foundation
import ClearlineKit

enum UpdateRelaunch {
    static func consume() -> UpdateHandoff? {
        guard Bundle.main.bundleURL.path == UpdateHandoff.application.path,
              let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let build = Int(raw) else { return nil }
        return UpdateHandoff.consume(build: build, arguments: ProcessInfo.processInfo.arguments)
    }

    static func arm(_ ticket: UpdateHandoff, file: URL, digest: String) throws -> () -> Void {
        let watcher = Process()
        // The app bundle is about to be replaced. Run an independent copy
        // and unlink it after spawn, while the running process keeps its image.
        let fm = FileManager.default
        let source = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ClearlineUpdateAgent")
        let temp = fm.temporaryDirectory.appendingPathComponent("Clearline-watch-" + ticket.id.uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let executable = temp.appendingPathComponent("ClearlineUpdateAgent")
        try fm.copyItem(at: source, to: executable)
        watcher.executableURL = executable
        watcher.arguments = [ticket.id.uuidString, file.path, digest]
        watcher.standardInput = FileHandle.nullDevice
        watcher.standardOutput = FileHandle.nullDevice
        watcher.standardError = FileHandle.nullDevice
        try ticket.save()
        do { try watcher.run() } catch { ticket.revoke(); throw error }
        return { ticket.revoke() }
    }
}
