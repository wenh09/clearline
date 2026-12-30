import Foundation
import CryptoKit

/// A manually chosen build has no GitHub attestation. Check compatibility here,
/// keep the file unchanged until handoff and leave trust decisions to Installer.
enum LocalUpdate {
    static func version(in directory: URL, current: Int) throws -> Int {
        func document(_ relative: String) throws -> XMLElement {
            let file = directory.appendingPathComponent(relative)
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, size < 1_048_576 else { throw UpdateError.localInvalid }
            let data = try Data(contentsOf: file)
            guard let xml = String(data: data, encoding: .utf8), !xml.contains("<!DOCTYPE"),
                  let root = try XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever).rootElement()
            else { throw UpdateError.localInvalid }
            return root
        }
        let components = ["org.clearline.client.pkg": "ClearlineApplication.pkg",
                          "org.clearline.tunnel.pkg": "ClearlineSystemTunnel.pkg"]
        let distribution = try document("Distribution")
        let refs = distribution.elements(forName: "pkg-ref")
        let bundles = refs.flatMap { $0.elements(forName: "bundle-version") }.flatMap { $0.elements(forName: "bundle") }
        guard distribution.name == "installer-gui-script", current > 0,
              bundles.count == 1, let bundle = bundles.first,
              bundle.attribute(forName: "id")?.stringValue == "org.clearline.client",
              bundle.attribute(forName: "path")?.stringValue == "Applications/去美国.app",
              let build = Int(bundle.attribute(forName: "CFBundleVersion")?.stringValue ?? ""),
              let release = bundle.attribute(forName: "CFBundleShortVersionString")?.stringValue,
              refs.allSatisfy({ components[$0.attribute(forName: "id")?.stringValue ?? ""] != nil })
        else { throw UpdateError.localInvalid }
        guard build > current else { throw UpdateError.notNewer }
        for (id, name) in components {
            let info = try document(name + "/PackageInfo")
            let selected = refs.filter { $0.attribute(forName: "id")?.stringValue == id && $0.attribute(forName: "version") != nil }
            let version = release + "." + String(build)
            guard info.name == "pkg-info", info.attribute(forName: "identifier")?.stringValue == id,
                  info.attribute(forName: "version")?.stringValue == version,
                  selected.count == 1, selected.first?.stringValue == "#" + name,
                  selected.first?.attribute(forName: "version")?.stringValue == version
            else { throw UpdateError.localInvalid }
        }
        return build
    }

    static func prepare(_ source: URL, current: Int) async throws -> (ReleaseUpdate, URL) {
        let fm = FileManager.default
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard source.isFileURL, source.pathExtension.lowercased() == "pkg",
              values.isSymbolicLink != true, values.isRegularFile == true, let size = values.fileSize,
              (1...268_435_456).contains(size) else { throw UpdateError.localInvalid }
        let folder = fm.temporaryDirectory.appendingPathComponent("Clearline-local-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let copy = folder.appendingPathComponent("去美国.pkg")
        let expanded = folder.appendingPathComponent("expanded")
        var ready = false
        defer { try? fm.removeItem(at: ready ? expanded : folder) }
        try fm.copyItem(at: source, to: copy)
        let bytes = try Data(contentsOf: copy, options: .mappedIfSafe)
        guard bytes.count == size else { throw UpdateError.mismatch }
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        try Task.checkCancellation()
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/sbin/pkgutil")
        tool.arguments = ["--expand", copy.path, expanded.path]
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw UpdateError.localInvalid }
        let build = try version(in: expanded, current: current)
        let update = ReleaseUpdate(build: build, tag: "", size: Int64(size), sha256: digest)
        try update.verify(copy)
        ready = true
        return (update, copy)
    }
}
