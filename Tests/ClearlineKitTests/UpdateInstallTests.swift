import AppKit
import XCTest
@testable import ClearlineKit

final class UpdateInstallTests: XCTestCase {
    func testOnlyTypedArgumentsCanEnterCommand() throws {
        let hash = String(repeating: "a", count: 64)
        for invalid in [hash + "\n", String(hash.dropFirst()) + "'", "bad", hash.uppercased()] {
            XCTAssertNil(UpdateInstall(sha256: invalid, previousPID: 123, agentPID: 456))
        }
        XCTAssertNil(UpdateInstall(sha256: hash, previousPID: -1))
        XCTAssertNil(UpdateInstall(sha256: hash, previousPID: 42, agentPID: 42))
        let plan = try XCTUnwrap(UpdateInstall(sha256: hash, previousPID: 123, agentPID: 456))
        XCTAssertFalse(plan.authorized)
        XCTAssertFalse(plan.command.contains("-allowUntrusted"))
        XCTAssertNotEqual(plan.source, UpdateInstall(sha256: hash, previousPID: 123, agentPID: 456)?.source)
    }

    @MainActor func testCompileAuthorizationWithoutExecutingIt() throws {
        let plan = try XCTUnwrap(UpdateInstall(sha256: String(repeating: "f", count: 64), previousPID: 123, agentPID: 456))
        let script = try XCTUnwrap(NSAppleScript(source: plan.authorizationSource))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), "\(String(describing: error))")
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-n", "-c", plan.command]
        try shell.run()
        shell.waitUntilExit()
        XCTAssertEqual(shell.terminationStatus, 0)
    }

    func testStagedCopyRequiresDigestCommitAndProcessExit() throws {
        let fm = FileManager.default
        for scenario in ["tampered", "cancelled", "stillRunning", "approved"] {
            let previous = Process()
            previous.executableURL = URL(fileURLWithPath: "/bin/sleep")
            previous.arguments = ["10"]
            try previous.run()
            defer { if previous.isRunning { previous.terminate() } }
            let plan = try XCTUnwrap(UpdateInstall(
                sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
                previousPID: previous.processIdentifier))
            try fm.createDirectory(at: plan.source, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: plan.source) }
            let original = plan.source.appendingPathComponent("update.pkg")
            try Data((scenario == "tampered" ? "abd" : "abc").utf8).write(to: original)
            // Never authorize or invoke the actual installer in tests.
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            let fixture = plan.command.replacingOccurrences(
                of: #"/usr/sbin/installer -pkg "$private/update.pkg" -target / >/dev/null"#,
                with: #"[ "$(/bin/cat "$private/update.pkg")" = abc ]"#)
                .replacingOccurrences(of: "-lt 450", with: "-lt 15")
            try XCTSkipIf(getuid() == 0)
            guard !fixture.contains("installer") else { return XCTFail("unexpected installer invocation") }
            shell.arguments = ["-c", fixture]
            try shell.run()
            while shell.isRunning && !fm.fileExists(atPath: plan.ready.path) { Thread.sleep(forTimeInterval: 0.02) }
            if scenario != "tampered" {
                XCTAssertTrue(fm.fileExists(atPath: plan.ready.path))
                XCTAssertFalse(plan.authorized, "a user-owned directory cannot acknowledge admin authorization")
                if scenario == "cancelled" {
                    try fm.removeItem(at: plan.source)
                } else {
                    try Data("changed".utf8).write(to: original)
                    if scenario == "approved" { previous.terminate(); previous.waitUntilExit() }
                    try Data().write(to: plan.source.appendingPathComponent("commit"))
                }
            }
            shell.waitUntilExit()
            XCTAssertEqual(shell.terminationStatus == 0, scenario == "approved", scenario)
            XCTAssertFalse(fm.fileExists(atPath: plan.ready.path))
        }
    }
}
