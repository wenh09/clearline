import Foundation
import Darwin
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
        // Execute the sealed helper in place. A disposable executable outside
        // the app may be rejected by macOS even if Process.run() succeeded.
        watcher.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ClearlineUpdateAgent")
        let ready = Pipe()
        watcher.arguments = [ticket.id.uuidString, file.path, digest]
        watcher.standardInput = FileHandle.nullDevice
        watcher.standardOutput = ready
        watcher.standardError = FileHandle.nullDevice
        try ticket.save()
        do { try watcher.run() } catch { ticket.revoke(); throw error }
        guard acknowledged(watcher, pipe: ready) else {
            ticket.revoke()
            throw CocoaError(.executableLoad)
        }
        return { ticket.revoke() }
    }

    static func acknowledged(_ watcher: Process, pipe ready: Pipe, timeout: Int32 = 5000) -> Bool {
        let input = ready.fileHandleForReading
        defer { try? input.close() }
        var fd = pollfd(fd: input.fileDescriptor, events: Int16(POLLIN), revents: 0)
        return poll(&fd, 1, timeout) > 0 && fd.revents & Int16(POLLIN) != 0 &&
            (try? input.read(upToCount: 1)) == Data([1]) && watcher.isRunning
    }
}
