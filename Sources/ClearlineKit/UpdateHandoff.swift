import Foundation
import CryptoKit

/// One short-lived, per-user ticket. No profile contents, server names or executable paths.
public struct UpdateHandoff: Codable, Equatable, Sendable {
    public let id: UUID
    public private(set) var target: Int
    public let previousPID: Int32
    public let created: TimeInterval
    public let reconnect: Bool
    public let profileHash: String?
    public static let lifetime: TimeInterval = 15 * 60
    public static var location: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Clearline/update-handoff.json")
    }
    public static let application = URL(fileURLWithPath: "/Applications/去美国.app")
    public static let launchFlag = "--after-clearline-update"

    public init(target: Int, reconnect: Bool, profileID: String?, previousPID: Int32 = getpid(),
                now: Date = Date()) {
        self.id = UUID()
        self.target = target
        self.previousPID = previousPID
        self.reconnect = reconnect
        self.profileHash = reconnect ? profileID.map(Self.hash) : nil
        self.created = now.timeIntervalSince1970
    }

    public func recovering(previousBuild: Int) -> Self {
        var fallback = self
        fallback.target = previousBuild
        return fallback
    }

    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func valid(at date: Date = Date()) -> Bool {
        let age = date.timeIntervalSince1970 - created
        return target > 0 && previousPID > 1 && age >= 0 && age < Self.lifetime
    }

    public func resumeID(in ids: [String], at date: Date = Date()) -> String? {
        guard reconnect, valid(at: date) else { return nil }
        // A one-time transition from a client without handoff support can only
        // resume if the owner has exactly one saved connection.
        guard let profileHash else { return ids.count == 1 ? ids.first : nil }
        return ids.first { Self.hash($0) == profileHash }
    }

    public func save(to file: URL = Self.location) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(self)
        let tmp = file.deletingLastPathComponent().appendingPathComponent(id.uuidString)
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        defer { try? fm.removeItem(at: tmp) }
        guard rename(tmp.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    public static func read(from file: URL = Self.location) -> Self? {
        guard let attr = try? FileManager.default.attributesOfItem(atPath: file.path),
              attr[.type] as? FileAttributeType == .typeRegular,
              (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attr[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              let size = attr[.size] as? NSNumber, size.intValue < 4096,
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    public func revoke(at file: URL = Self.location) {
        if Self.read(from: file)?.id == id { try? FileManager.default.removeItem(at: file) }
    }

    public static func consume(build: Int, arguments: [String], from file: URL = Self.location,
                               at date: Date = Date()) -> Self? {
        guard let i = arguments.firstIndex(of: launchFlag), arguments.indices.contains(i + 1),
              let ticket = read(from: file), arguments[i+1] == ticket.id.uuidString,
              ticket.target == build, ticket.valid(at: date) else { return nil }
        do { try FileManager.default.removeItem(at: file) } catch { return nil }
        return ticket
    }

    public enum Step { case wait, openInstaller, checkReceipts, cancel }

    public func step(previousRunning: Bool, clientRunning: Bool, installerOpened: Bool,
                     now: Date = Date()) -> Step {
        guard valid(at: now) else { return .cancel }
        if previousRunning { return .wait }
        if clientRunning { return .cancel }
        return installerOpened ? .checkReceipts : .openInstaller
    }

    public static func verifiedInstaller(_ url: URL, digest: String) -> Bool {
        guard url.isFileURL, url.pathExtension == "pkg", url.path.hasPrefix("/"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, (1...268_435_456).contains(size.intValue),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count == size.intValue else { return false }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == digest
    }

    public func receiptsMatch(version: String, receipts: [[String: Any]], fresh: Bool = true) -> Bool {
        let ids = ["org.clearline.client.pkg", "org.clearline.tunnel.pkg"]
        guard receipts.count == ids.count else { return false }
        return zip(ids, receipts).allSatisfy { id, info in
            info["pkgid"] as? String == id && info["pkg-version"] as? String == version + "." + String(target) &&
            info["volume"] as? String == "/" && (!fresh || ((info["install-time"] as? NSNumber)?.doubleValue ?? 0) >= floor(created))
        }
    }
}
