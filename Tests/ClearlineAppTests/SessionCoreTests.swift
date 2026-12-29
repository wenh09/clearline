import XCTest
@testable import Clearline

@MainActor final class SessionCoreTests: XCTestCase {
    func testSessionReadsFreshExceptionsOnEveryConnection() async throws {
        var rules = ["*.example.org"]
        let model = AppModel(configurationLoader: { _ in [] }, monitorSystemEvents: false,
                             assistantStatus: AssistantStatusStore(), readExceptions: { rules },
                             tunnelRecoveryPending: { false })
        let profile = Profile(name: "test", kind: "hysteria2", config: "fixture")
        for current in [["*.example.org"], ["192.0.2.1", "example.org"], []] {
            rules = current
            let request = try model.sessionRequest(for: profile)
            XCTAssertEqual(request["bypass"] as? [String], current)
            XCTAssertEqual(request["routingMode"] as? String, "full")
            XCTAssertEqual(request["packetTunnel"] as? Bool, true)
            XCTAssertNil(request["proxyDomains"])
        }
    }
}
