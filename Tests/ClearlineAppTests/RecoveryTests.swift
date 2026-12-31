import ClearlineKit
import CryptoKit
import XCTest
import Network
import AppKit
import SwiftUI
import Darwin
@testable import Clearline

@MainActor final class RecoveryTests: XCTestCase {
    private func fixture(failures: Int, relaunch: UpdateHandoff? = nil, permanent: Bool = false, retained: Bool = false, monitorSystemEvents: Bool = false, pause: @escaping (Int) -> TimeInterval = { Double($0) * 0.005 }, preflight: @escaping (Profile, Int?, Bool) async -> NetworkPreflight = { _, _, _ in .init() }, prepare: @escaping () throws -> Bool = { true }) throws -> (AppModel, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Clearline-recovery-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let quoted = "'" + folder.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let core = folder.appendingPathComponent("core")
        let agent = folder.appendingPathComponent("agent")
        try """
        #!/bin/sh
        folder=\(quoted)
        IFS= read -r request
        if [ "${1:-}" = diagnoseTunnel ]; then
          printf '%s\\n' '{"event":"diagnosticProgress","stage":"utun_dns_udp"}'
          printf '%s\\n' '{"event":"tunnelDiagnostic","ok":true,"systemChanged":false,"message":"fixture probe passed"}'
          exit 0
        fi
        attempt=0
        if [ -f "$folder/count" ]; then attempt=$(cat "$folder/count"); fi
        attempt=$((attempt+1))
        printf '%s\\n' "$attempt" > "$folder/count"
        if [ "$attempt" -le \(failures) ]; then
          printf '%s\\n' '{"event":"error","message":"fixture failure","retryable":\(permanent ? "false" : "true")}'
          exit 1
        fi
        printf '%s\\n' '{"event":"ready","profileID":"fixture","httpPort":18777,"socksPort":18778,"latencyMs":10,"packetTunnel":true}'
        while IFS= read -r request; do :; done
        """.write(to: core, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        folder=\(quoted)
        printf '%s' "$$" > "$folder/agent-pid"
        IFS= read -r request
        printf '%s' "$request" > "$folder/agent-request"
        printf '%s\\n' '{"event":"applied"}'
        while IFS= read -r request; do
          case "$request" in *disable*|*recover*) sleep 0.04; printf '%s\\n' '{"event":"restored"}'; exit 0;; esac
        done
        printf '%s\\n' '{"event":"restored"}'
        """.write(to: agent, atomically: true, encoding: .utf8)
        if retained {
            try """
            #!/usr/bin/python3
            import sys,json,pathlib,os
            folder=pathlib.Path(\(String(reflecting: folder.path)))
            initial=json.loads(sys.stdin.readline())
            (folder/'initial-routing').write_text(json.dumps({'mode':initial['routingMode'],'domains':initial.get('proxyDomains',[]),'bypassCount':len(initial.get('bypass',[])),'packetTunnel':initial.get('packetTunnel',False)}))
            counter=folder/'count'
            counter.write_text(str((int(counter.read_text()) if counter.exists() else 0)+1))
            def emit(event): print(json.dumps(event),flush=True)
            emit({'event':'transportState','state':'connecting','stage':'server','proxyRetained':False})
            emit({'event':'progress','stage':'checking'})
            emit({'event':'ready','retainsProxy':True,'profileID':'fixture','httpPort':18777,'socksPort':18778,'latencyMs':10,'packetTunnel':initial.get('packetTunnel',False)})
            if (folder/'drop-after-ready').exists():
                emit({'event':'transportState','state':'offline','stage':'waiting','proxyRetained':True})
            for line in sys.stdin:
                command=json.loads(line)
                with (folder/'commands').open('a') as f: f.write(json.dumps(command)+'\\n')
                if command['action']=='network':
                    if not command['available']:
                        emit({'event':'transportState','state':'offline','stage':'waiting','proxyRetained':True})
                        if (folder/'system-tunnel-lost').exists():
                            emit({'event':'error','message':'fixture lost uplink','retryable':True})
                            sys.exit(1)
                    else:
                        emit({'event':'transportState','state':'connecting','stage':'server','proxyRetained':True})
                        emit({'event':'recovered','retainsProxy':True,'profileID':'fixture','httpPort':18777,'socksPort':18778,'latencyMs':12})
                if command['action']=='check':
                    if (folder/'lease-changed').exists():
                        emit({'event':'error','message':'fixture address changed','retryable':True})
                        sys.exit(1)
                    emit({'event':'health','ok':True,'latencyMs':12,'checkID':command['id']})
                if command['action']=='speedTest': emit({'event':'speedResult','id':command['id'],'ok':True,'report':{'claude':{'skipped':True,'route':'tunnel','responseMs':0,'connectMs':0,'tlsMs':0,'status':0,'ok':False,'limited':False,'message':'未检测'},'ordinary':{'samples':3,'minMs':481,'maxMs':537,'warmMs':244,'warmSamples':2,'skipped':False,'route':'tunnel' if initial['routingMode']=='full' else 'direct','responseMs':503,'connectMs':1,'tlsMs':250,'status':200,'ok':True,'limited':False,'message':'已收到响应'},'download':{'route':'tunnel' if initial['routingMode']=='full' else 'direct','bodyMbps':126.0,'bodyDurationMs':317,'mbps':45.6,'bytes':5000000,'durationMs':877,'ok':True,'message':''},'checkedAt':'2026-11-03T10:00:00Z'}})
            """.write(to: core, atomically: true, encoding: .utf8)
        }
        for path in [core, agent] { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path) }
        // These fixtures neither read Keychain nor touch system network settings.
        let model = AppModel(relaunch: relaunch, configurationLoader: { _ in [Profile(id: "fixture", name: "示例服务器", kind: "hysteria2", config: "hy2://fixture@127.0.0.1")] }, coreExecutable: core, agentExecutable: agent, recoveryFile: folder.appendingPathComponent("network.plist"), monitorSystemEvents: monitorSystemEvents, reconnectPause: pause, connectionCheckPause: 10_000_000, assistantStatus: AssistantStatusStore(), preflight: preflight, preparePacketTunnel: prepare, readExceptions: { ["*.example.org", "192.0.2.0/24"] }, tunnelRecoveryPending: { false })
        return (model, folder)
    }
    private func count(_ folder: URL) -> Int {
        Int((try? String(contentsOf: folder.appendingPathComponent("count"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
    }
    private func until(_ predicate: () -> Bool, timeout: TimeInterval = 6, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if predicate() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Recovery state did not arrive before deadline", file: file, line: line)
    }
    private func loaded(_ model: AppModel) async { await until { !model.loadingProfiles && !model.profiles.isEmpty } }
    private func stop(_ model: AppModel, _ folder: URL) async {
        model.disconnect(); await until { model.state == .idle }
        try? FileManager.default.removeItem(at: folder)
    }
    func testUpdateChecksFileBeforeDisconnectAndHandsOffAfterCleanup() async throws {
        let (model, folder) = try fixture(failures: 0)
        await loaded(model); model.connect()
        await until { model.connected }
        let bytes = Data("verified fixture".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let update = ReleaseUpdate(build: 100, tag: "v0.4.0-build100", size: Int64(bytes.count), sha256: digest)
        let file = folder.appendingPathComponent(update.filename)
        try Data("bad".utf8).write(to: file)
        do {
            try await model.installUpdate(update, file: file, arm: { _, _, _ in XCTFail(); throw UpdateError.relaunch })
            XCTFail("corrupt download accepted")
        } catch UpdateError.mismatch {}
        XCTAssertTrue(model.connected)
        try bytes.write(to: file)
        var armed = false
        model.showUpdates = true
        try await model.installUpdate(update, file: file, arm: { ticket, url, sha in
            XCTAssertTrue(model.connected)
            XCTAssertEqual(ticket.resumeID(in: ["fixture"]), "fixture")
            XCTAssertEqual(url, file)
            XCTAssertEqual(digest, sha)
            armed = true
            return PreparedUpdate(commit: { XCTAssertFalse(model.packetTunnelActive) }, cancel: { XCTFail("successful handoff cancelled") })
        })
        XCTAssertTrue(armed)
        XCTAssertFalse(model.showUpdates)
        XCTAssertFalse(model.packetTunnelActive)
        await stop(model, folder)
    }
    func testUpdateResumeOnceRespectsDisconnectAndPreflight() async throws {
        let connected = UpdateHandoff(target: 30, reconnect: true, profileID: "fixture")
        let (app, folder) = try fixture(failures: 0, relaunch: connected)
        await until { app.connected }
        XCTAssertTrue(app.packetTunnelActive)
        app.disconnect()
        await until { app.state == .idle }
        app.reloadProfiles()
        await loaded(app)
        XCTAssertFalse(app.busy)
        XCTAssertEqual(count(folder), 1)
        await stop(app, folder)

        let (blocked, dir) = try fixture(failures: 0, relaunch: connected, preflight: { _, _, _ in .init(otherSystemProxy: true) })
        await until { blocked.showNetworkCheck }
        XCTAssertEqual(count(dir), 0)
        await stop(blocked, dir)
    }

    func testNoUnrequestedConnectionAfterUpdate() async throws {
        for ticket in [UpdateHandoff(target: 30, reconnect: false, profileID: nil),
                       UpdateHandoff(target: 30, reconnect: true, profileID: "missing"),
                       UpdateHandoff(target: 30, reconnect: true, profileID: "fixture", now: Date(timeIntervalSince1970: 1))] {
            let (app, folder) = try fixture(failures: 0, relaunch: ticket)
            await loaded(app)
            XCTAssertFalse(app.busy)
            XCTAssertFalse(app.connected)
            XCTAssertEqual(count(folder), 0)
            await stop(app, folder)
        }
    }

    func testFailedUpdateLeavesOrRestoresConnection() async throws {
        let (app, folder) = try fixture(failures: 0)
        await loaded(app); app.connect()
        await until { app.connected }
        let bytes = Data("local fixture".utf8)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let update = ReleaseUpdate(build: 100, tag: "", size: Int64(bytes.count), sha256: digest)
        let file = folder.appendingPathComponent(update.filename)
        try bytes.write(to: file)
        do {
            try await app.installUpdate(update, file: file, arm: { _, _, _ in throw UpdateError.relaunch })
            XCTFail()
        } catch UpdateError.relaunch {}
        XCTAssertTrue(app.connected)
        do {
            try await app.installUpdate(update, file: file, arm: { _, _, _ in
                XCTAssertTrue(app.connected)
                throw UpdateError.authorization
            })
            XCTFail()
        } catch UpdateError.authorization {}
        XCTAssertTrue(app.connected)
        XCTAssertFalse(app.updating)
        var cancelled = false
        do {
            try await app.installUpdate(update, file: file, arm: { _, url, _ in
                try Data("changed".utf8).write(to: url)
                return PreparedUpdate(commit: { XCTFail() }, cancel: { cancelled = true })
            })
            XCTFail()
        } catch UpdateError.mismatch {}
        XCTAssertTrue(cancelled)
        await until { app.connected }
        XCTAssertEqual(count(folder), 2)
        await stop(app, folder)
    }

    func testRecoversAfterSevenFailuresAndClearsOldError() async throws {
        let (model, folder) = try fixture(failures: 7)
        await loaded(model); model.connect()
        await until({ model.connected }, timeout: 10)
        XCTAssertEqual(count(folder), 8)
        XCTAssertNil(model.statusNote)
        XCTAssertNil(model.retryUntil)
        await stop(model, folder)
    }
    func testProxyConflictIsShownBeforeTransportAndCanBeRechecked() async throws {
        var checks = 0
        let (model, folder) = try fixture(failures: 0, preflight: { _, _, _ in
            checks += 1
            return checks == 1 ? NetworkPreflight(serverUsesVPNRoute: true, shadowrocketDetected: true, bypassAddress: "192.0.2.10/32") : NetworkPreflight()
        })
        await loaded(model); model.connect()
        await until { model.showNetworkCheck }
        XCTAssertEqual(count(folder), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("agent-pid").path))
        model.connect(); await until { model.connected }
        XCTAssertEqual(checks, 2); XCTAssertEqual(count(folder), 1)
        await stop(model, folder)
    }
    func testCancelDuringPreflightNeverStartsLateConnection() async throws {
        let (model, folder) = try fixture(failures: 0, preflight: { _, _, _ in
            try? await Task.sleep(nanoseconds: 100_000_000)
            return NetworkPreflight()
        })
        await loaded(model); model.connect(); model.disconnect()
        await until { model.state == .idle }
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(count(folder), 0); XCTAssertFalse(model.checkingPreflight)
        await stop(model, folder)
    }
    func testManualDisconnectCancelsPendingRetry() async throws {
        let (model, folder) = try fixture(failures: 100, pause: { _ in 0.25 })
        await loaded(model); model.connect()
        await until { model.state == .reconnecting && model.retryUntil != nil }
        model.disconnect(); await until { model.state == .idle }
        let attempts = count(folder)
        try? await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(count(folder), attempts)
        XCTAssertEqual(model.state, .idle)
        await stop(model, folder)
    }
    func testApprovalOnlyConnectsAfterSuccessfulComponentCheck() async throws {
        var allowed = false
        let (model, folder) = try fixture(failures: 0, prepare: { allowed })
        await loaded(model); model.connect()
        await until { model.needsTunnelApproval }
        XCTAssertEqual(count(folder), 0)
        allowed = true
        model.finishTunnelInstallation()
        await until { model.connected }
        XCTAssertTrue(model.packetTunnelActive)
        XCTAssertEqual(count(folder), 1)
        await stop(model, folder)
    }
    func testMissingPacketProtectionFailsWithoutChangingProxyMode() async throws {
        let (model, folder) = try fixture(failures: 0)
        let file = folder.appendingPathComponent("core")
        let source = try String(contentsOf: file).replacingOccurrences(of: "\"packetTunnel\":true", with: "\"packetTunnel\":false")
        try source.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        await loaded(model); model.connect()
        await until { model.state == .failed }
        XCTAssertFalse(model.packetTunnelActive)
        XCTAssertEqual(AppModel.routingMode, "full"); XCTAssertEqual(count(folder), 1)
        await stop(model, folder)
    }
    func testDiagnosticApprovalDoesNotConnect() async throws {
        var allowed = false
        let (model, folder) = try fixture(failures: 0, prepare: { allowed })
        await loaded(model); model.startTunnelDiagnostic()
        XCTAssertTrue(model.needsTunnelApproval)
        allowed = true; model.finishTunnelInstallation()
        await until { model.diagnosticPassed == true }
        XCTAssertFalse(model.connected)
        XCTAssertEqual(count(folder), 0)
        await stop(model, folder)
    }
    func testOfflineWaitCreatesNoChildAndNetworkReturnReconnects() async throws {
        let (model, folder) = try fixture(failures: 0)
        await loaded(model); model.networkChanged(.unsatisfied); model.connect()
        await until { model.state == .reconnecting && model.statusNote == "网络暂不可用" }
        XCTAssertEqual(count(folder), 0)
        XCTAssertNil(model.retryUntil)
        model.networkChanged(.satisfied)
        await until { model.connected }
        XCTAssertEqual(count(folder), 1)
        await stop(model, folder)
    }
    func testStopDuringNetworkCleanupPreventsResurrection() async throws {
        let (model, folder) = try fixture(failures: 0)
        await loaded(model); model.connect(); await until { model.connected }
        model.networkChanged(.unsatisfied); model.disconnect()
        await until { model.state == .idle }
        model.networkChanged(.satisfied)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(count(folder), 1)
        await stop(model, folder)
    }
    func testGuardianExitRestoresConnectionAutomatically() async throws {
        let (model, folder) = try fixture(failures: 0)
        await loaded(model); model.connect(); await until { model.connected }
        let pid = Int32(try String(contentsOf: folder.appendingPathComponent("agent-pid"), encoding: .utf8))!
        XCTAssertEqual(kill(pid, SIGKILL), 0)
        await until { model.connected && self.count(folder) >= 2 }
        XCTAssertNil(model.statusNote)
        await stop(model, folder)
    }
    func testPermanentFailureStopsAfterSingleAttempt() async throws {
        let (model, folder) = try fixture(failures: 100, permanent: true)
        await loaded(model); model.connect(); await until { model.state == .failed }
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(count(folder), 1)
        XCTAssertEqual(model.statusNote, "fixture failure")
        await stop(model, folder)
    }
    private func recordedCommands(_ folder: URL) -> [[String: Any]] {
        ((try? String(contentsOf: folder.appendingPathComponent("commands"), encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    func testOnlyFullTunnelWithCurrentBypassAndNoSystemProxy() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        await loaded(model); model.connect(); await until { model.connected }
        XCTAssertTrue(model.packetTunnelActive)
        let data = try Data(contentsOf: folder.appendingPathComponent("initial-routing"))
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(record["domains"] as? [String], [])
        XCTAssertEqual(record["bypassCount"] as? Int, 2)
        XCTAssertEqual(record["mode"] as? String, "full")
        XCTAssertEqual(record["packetTunnel"] as? Bool, true)
        let monitor = try Data(contentsOf: folder.appendingPathComponent("agent-request"))
        let request = try XCTUnwrap(try JSONSerialization.jsonObject(with: monitor) as? [String: Any])
        XCTAssertEqual(request["action"] as? String, "monitor")
        await stop(model, folder)
    }
    func testTunnelFailureRestoresNetworkAndShowsReason() async throws {
        let (model, folder) = try fixture(failures: 1, permanent: true)
        await loaded(model); model.connect()
        await until { model.state == .failed }
        XCTAssertEqual(count(folder), 1); XCTAssertFalse(model.packetTunnelActive)
        XCTAssertEqual(model.statusNote, "fixture failure")
        XCTAssertEqual(AppModel.routingMode, "full")
        await stop(model, folder)
    }
    func testSpeedReportSeparatesWarmResponseAndWholeTransfer() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        await loaded(model); model.connect(); await until { model.connected }
        model.startSpeedTest(); await until { !model.isSpeedTesting && model.speedReport != nil }
        XCTAssertTrue(recordedCommands(folder).contains { $0["skipClaude"] as? Bool == true })
        XCTAssertEqual(model.speedReport?.ordinary?.samples, 3)
        XCTAssertEqual(model.speedReport?.ordinary?.warmMs, 244)
        XCTAssertEqual(model.speedReport?.download?.mbps, 45.6)
        XCTAssertEqual(model.speedReport?.download?.bodyMbps, 126.0)
        if let path = ProcessInfo.processInfo.environment["CLEARLINE_UI_SNAPSHOT"] {
            let view = NSHostingView(rootView: MainView().environmentObject(model).environmentObject(ClearlineAppDelegate()))
            view.frame = NSRect(x: 0, y: 0, width: 360, height: 570)
            view.layoutSubtreeIfNeeded()
            if let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) { try data.write(to: URL(fileURLWithPath: path)) }
            }
        }
        await stop(model, folder)
    }
    func testLostSystemTunnelWaitsOfflineAndRestartsOnlyOnceOnReturn() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        try Data().write(to: folder.appendingPathComponent("system-tunnel-lost"))
        await loaded(model); model.networkChanged(.satisfied); model.connect()
        await until { model.connected }
        for cycle in 1...3 {
            model.networkChanged(.unsatisfied)
            await until { model.state == .reconnecting && !model.packetTunnelActive && model.statusNote == "网络暂不可用" }
            for _ in 0..<30 { model.networkChanged(.unsatisfied); model.connectionDidWake() }
            try? await Task.sleep(nanoseconds: 75_000_000)
            XCTAssertEqual(count(folder), cycle)
            XCTAssertNil(model.retryUntil)
            for _ in 0..<30 { model.networkChanged(.satisfied, signature: "wifi") }
            await until { model.connected }
            XCTAssertTrue(model.packetTunnelActive)
            XCTAssertEqual(count(folder), cycle + 1)
        }
        model.networkChanged(.unsatisfied)
        await until { model.state == .reconnecting && !model.packetTunnelActive }
        model.disconnect(); await until { model.state == .idle }
        model.networkChanged(.satisfied)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(count(folder), 4)
        XCTAssertEqual(model.state, .idle)
        await stop(model, folder)
    }
    func testReturnDuringCleanupWakesNextSessionImmediately() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true, pause: { _ in 60 })
        try Data().write(to: folder.appendingPathComponent("system-tunnel-lost"))
        await loaded(model); model.networkChanged(.satisfied); model.connect()
        await until { model.connected }
        model.networkChanged(.unsatisfied)
        await until { model.state == .reconnecting && model.statusNote == "fixture lost uplink" }
        model.networkChanged(.satisfied)
        await until { model.connected }
        XCTAssertEqual(count(folder), 2)
        await stop(model, folder)
    }
    func testAddressChangeRebuildsWhenPathNeverReportsOffline() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        try Data().write(to: folder.appendingPathComponent("lease-changed"))
        await loaded(model); model.networkChanged(.satisfied, signature: "wifi-a"); model.connect()
        await until { model.connected }
        let agent = folder.appendingPathComponent("agent-pid")
        let old = try XCTUnwrap(Int32(String(contentsOf: agent, encoding: .utf8)))
        for _ in 0..<20 { model.networkChanged(.satisfied, signature: "wifi-b") }
        await until { self.count(folder) == 2 && model.connected }
        XCTAssertEqual(kill(old, 0), -1)
        XCTAssertTrue(model.packetTunnelActive)
        XCTAssertNil(model.statusNote)
        XCTAssertEqual(count(folder), 2)
        await stop(model, folder)
    }
    func testRetainedRecoveryKeepsAgentAndPorts() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        await loaded(model); model.connect(); await until { model.connected }
        let pid = try String(contentsOf: folder.appendingPathComponent("agent-pid"), encoding: .utf8)
        let port = model.httpPort
        model.networkChanged(.unsatisfied, signature: "offline")
        await until { model.state == .reconnecting && model.proxyRetainedDuringRecovery }
        XCTAssertEqual(model.httpPort, port)
        model.networkChanged(.satisfied, signature: "wifi-b")
        await until { model.connected }
        XCTAssertEqual(count(folder), 1)
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("agent-pid"), encoding: .utf8), pid)
        XCTAssertEqual(model.httpPort, port)
        XCTAssertNil(model.statusNote)
        await stop(model, folder)
    }
    func testWakeAndSameStatusNetworkChangeCoalesceChecks() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        await loaded(model); model.networkChanged(.satisfied, signature: "wifi-a"); model.connect(); await until { model.connected }
        for _ in 0..<10 { model.connectionDidWake() }
        model.networkChanged(.satisfied, signature: "wifi-b")
        await until { self.recordedCommands(folder).filter { $0["action"] as? String == "check" }.count == 1 }
        XCTAssertEqual(count(folder), 1)
        XCTAssertTrue(model.connected)
        await stop(model, folder)
    }
    func testManualStopCancelsQueuedWakeCheck() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        await loaded(model); model.connect(); await until { model.connected }
        model.connectionDidWake(); model.disconnect(); await until { model.state == .idle }
        model.connectionDidWake()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(recordedCommands(folder).filter { $0["action"] as? String == "check" }.isEmpty)
        await stop(model, folder)
    }
    func testProxyApplyDoesNotClaimConnectedWhileTransportIsOffline() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true)
        try Data().write(to: folder.appendingPathComponent("drop-after-ready"))
        await loaded(model); model.connect()
        await until { model.state == .reconnecting && model.proxyRetainedDuringRecovery }
        XCTAssertFalse(model.connected)
        let pid = try String(contentsOf: folder.appendingPathComponent("agent-pid"), encoding: .utf8)
        model.networkChanged(.satisfied, signature: "wifi")
        await until { model.connected }
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("agent-pid"), encoding: .utf8), pid)
        await stop(model, folder)
    }

    func testSimulatedWorkspaceWakeNotificationChecksCurrentConnection() async throws {
        let (model, folder) = try fixture(failures: 0, retained: true, monitorSystemEvents: true)
        await loaded(model); model.connect(); await until { model.connected }
        try? await Task.sleep(nanoseconds: 50_000_000)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await until { self.recordedCommands(folder).contains { $0["reason"] as? String == "wake" } }
        XCTAssertEqual(count(folder), 1)
        await stop(model, folder)
    }

}
