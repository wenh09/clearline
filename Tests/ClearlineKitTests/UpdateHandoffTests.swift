import XCTest
@testable import ClearlineKit

final class UpdateHandoffTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 500.5)
    func testBoundToOneLaunchAndOneTarget() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("handoff")
        let ticket = UpdateHandoff(target: 30, reconnect: true, profileID: "fixture-profile", now: date)
        try ticket.save(to: file)
        XCTAssertFalse(try String(contentsOf: file).contains("fixture-profile"))
        let args = ["client", UpdateHandoff.launchFlag, ticket.id.uuidString]
        XCTAssertNil(UpdateHandoff.consume(build: 30, arguments: [], from: file, at: date))
        XCTAssertNil(UpdateHandoff.consume(build: 30, arguments: [UpdateHandoff.launchFlag, "different"], from: file, at: date))
        XCTAssertNil(UpdateHandoff.consume(build: 29, arguments: args, from: file, at: date))
        XCTAssertNil(UpdateHandoff.consume(build: 30, arguments: args, from: file, at: date.addingTimeInterval(901)))
        XCTAssertEqual(UpdateHandoff.consume(build: 30, arguments: args, from: file, at: date), ticket)
        XCTAssertNil(UpdateHandoff.consume(build: 30, arguments: args, from: file, at: date))
        try ticket.save(to: file)
        let other = UpdateHandoff(target: 31, reconnect: false, profileID: nil)
        try other.save(to: file)
        ticket.revoke(at: file)
        XCTAssertEqual(UpdateHandoff.read(from: file), other)
        other.revoke(at: file)
        XCTAssertNil(UpdateHandoff.read(from: file))
    }

    func testOnlyMatchingProfileCanReconnect() {
        let inactive = UpdateHandoff(target: 30, reconnect: false, profileID: "abc")
        XCTAssertNil(inactive.resumeID(in: ["abc"]))
        let active = UpdateHandoff(target: 30, reconnect: true, profileID: "abc")
        XCTAssertNil(active.resumeID(in: ["unrelated"]))
        XCTAssertEqual(active.resumeID(in: ["other", "abc"]), "abc")
        let legacy = UpdateHandoff(target: 30, reconnect: true, profileID: nil)
        XCTAssertNil(legacy.resumeID(in: ["other", "abc"]))
        XCTAssertEqual(legacy.resumeID(in: ["abc"]), "abc")
    }

    func testAgentNeverOpensInstallerWhileClientIsRunningOrTwice() {
        let ticket = UpdateHandoff(target: 31, reconnect: true, profileID: "fixture")
        XCTAssertEqual(ticket.step(previousRunning: true, clientRunning: true, installerOpened: false), .wait)
        XCTAssertEqual(ticket.step(previousRunning: false, clientRunning: false, installerOpened: false), .openInstaller)
        XCTAssertEqual(ticket.step(previousRunning: false, clientRunning: false, installerOpened: true), .checkReceipts)
        XCTAssertEqual(ticket.step(previousRunning: false, clientRunning: true, installerOpened: true), .cancel)
        XCTAssertEqual(ticket.step(previousRunning: false, clientRunning: false, installerOpened: false, now: Date().addingTimeInterval(901)), .cancel)
    }

    func testAgentRejectsChangesAtFinalHandoff() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pkg")
        defer { try? FileManager.default.removeItem(at: file) }
        let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        try Data("abc".utf8).write(to: file)
        XCTAssertTrue(UpdateHandoff.verifiedInstaller(file, digest: digest))
        try Data("abd".utf8).write(to: file)
        XCTAssertFalse(UpdateHandoff.verifiedInstaller(file, digest: digest))
    }

    func testOnlyFreshMatchingReceiptsAllowRelaunch() {
        let ticket = UpdateHandoff(target: 30, reconnect: false, profileID: nil, now: date)
        let receipts: [[String: Any]] = ["client", "tunnel"].map {
            ["pkgid": "org.clearline." + $0 + ".pkg", "volume": "/", "pkg-version": "0.3.0.30", "install-time": 501]
        }
        XCTAssertTrue(ticket.receiptsMatch(version: "0.3.0", receipts: receipts))
        XCTAssertFalse(ticket.receiptsMatch(version: "0.3.0", receipts: [receipts[0]]))
        for (field, value) in [("volume", "/Volumes/other" as Any), ("pkg-version", "0.3.0.28"), ("install-time", 480), ("pkgid", "other")] {
            var bad = receipts
            bad[1][field] = value
            XCTAssertFalse(ticket.receiptsMatch(version: "0.3.0", receipts: bad))
        }
    }
}
