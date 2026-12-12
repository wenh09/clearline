import XCTest
@testable import Clearline

final class SessionCoreTests: XCTestCase {
    func testPacketSessionsAlwaysUseThePinnedCore() {
        let core = CoreRPC.coreURL
        XCTAssertEqual(AppModel.sessionCore(core, packetTunnel: true), core)
        let fixture = URL(fileURLWithPath: "/tmp/fixture-core")
        XCTAssertEqual(AppModel.sessionCore(fixture, packetTunnel: false), fixture)
        #if CLEARLINE_PROXY_TRIAL
        XCTAssertEqual(AppModel.sessionCore(core, packetTunnel: false),
                       core.deletingLastPathComponent().appendingPathComponent("clearline-proxy-core"))
        #else
        XCTAssertEqual(AppModel.sessionCore(core, packetTunnel: false), core)
        #endif
    }
}
