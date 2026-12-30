import XCTest
import CryptoKit
@testable import Clearline

final class ReleaseUpdateTests: XCTestCase {
    private func manifest() -> [String: Any] {
        let asset: [String: Any] = [
            "name": "Clearline-macOS-build100.pkg", "size": 3,
            "browser_download_url": "https://github.com/wenh09/clearline/releases/download/v0.4.0-build100/Clearline-macOS-build100.pkg",
            "digest": "sha256:" + SHA256.hash(data: Data("abc".utf8)).map { String(format: "%02x", $0) }.joined()
        ]
        return ["tag_name": "v0.4.0-build100", "draft": false, "prerelease": false, "assets": [asset]]
    }

    private func decode(_ json: [String: Any], current: Int = 99) throws -> ReleaseUpdate? {
        try ReleaseUpdate.parse(JSONSerialization.data(withJSONObject: json), current: current)
    }

    func testNumericOrderingAndNoDowngrade() throws {
        let release = try XCTUnwrap(decode(manifest()))
        XCTAssertEqual(release.build, 100)
        XCTAssertEqual(release.page.absoluteString, "https://github.com/wenh09/clearline/releases/tag/v0.4.0-build100")
        XCTAssertNil(try decode(manifest(), current: 100))
        XCTAssertNil(try decode(manifest(), current: 101))
        XCTAssertThrowsError(try decode(manifest(), current: 0))
    }

    func testInvalidReleasesNeverOfferInstallation() {
        for (key, value) in [("draft", true as Any), ("prerelease", true), ("tag_name", "v0.4.0-build100/../"),
                             ("tag_name", "latest"), ("assets", [])] {
            var json = manifest()
            json[key] = value
            XCTAssertThrowsError(try decode(json))
        }
    }

    func testRejectsUntrustedURLMissingChecksumOversizeOrDuplicate() throws {
        let assets = try XCTUnwrap(manifest()["assets"] as? [[String: Any]])
        var json = manifest()
        json["assets"] = assets + assets
        XCTAssertThrowsError(try decode(json))
        for (key, value) in [("browser_download_url", "https://example.org/fake.pkg" as Any),
                             ("digest", "sha256:abc"), ("digest", NSNull()),
                             ("size", 0), ("size", 300_000_000), ("name", "other.pkg")] {
            var bad = assets
            bad[0][key] = value
            json["assets"] = bad
            XCTAssertThrowsError(try decode(json))
        }
    }

    func testVerifiedCacheAndFileReplacement() async throws {
        let update = try XCTUnwrap(decode(manifest()))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(update.filename, "去美国-第100版.pkg")
        let file = dir.appendingPathComponent(update.filename)
        try Data("abc".utf8).write(to: file)
        let cached = try await ReleaseClient.download(update, cache: dir)
        XCTAssertEqual(cached, file)
        try Data("abd".utf8).write(to: file)
        XCTAssertThrowsError(try update.verify(file))
        try Data("a".utf8).write(to: file)
        XCTAssertThrowsError(try update.verify(file))
        try Data("abc".utf8).write(to: file)
        let link = dir.appendingPathComponent("other.pkg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try update.verify(link))
    }
}
