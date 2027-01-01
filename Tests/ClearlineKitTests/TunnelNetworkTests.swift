import XCTest
@testable import ClearlineKit

final class TunnelNetworkTests: XCTestCase {
    private final class FakeNetwork {
        var dns = ["Wi-Fi": ["192.0.2.53", "2001:db8::53"], "Ethernet": []]
        var routes: [String: (String, String)] = [:]
        var mutations: [[String]] = []
        var failPrefix: String?
        var gateway = "192.0.2.1"
        var ipv6Router: (String, String)?
        var physicalInterface = "en1"
        var uplinkMissing = false
        var clonedEntry = false
        var taggedScoped = Set<String>()
        func command(_ args: [String]) throws -> String {
            if args.contains("-listnetworkserviceorder") { return "(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en1)\n(2) Ethernet\n(Hardware Port: Ethernet, Device: en0)\n(3) Other VPN\n(Hardware Port: VPN, Device: )\n" }
            if args.contains("-getdnsservers") { let name = args.last!; return dns[name, default: []].isEmpty ? "There aren't any DNS Servers set on \(name).\n" : dns[name]!.joined(separator: "\n") }
            if args.contains("-setdnsservers") { mutations.append(args); dns[args[2]] = args[3] == "Empty" ? [] : Array(args.dropFirst(3)); return "" }
            if args[0] == "/sbin/route" {
                let action = args[2]
                let base = args[3] == "-host" || args[3] == "-inet" || args[3] == "-inet6" ? args[4] : args[3]
                let scope = args.firstIndex(of: "-ifscope").map { args[$0 + 1] }
                let key = base + (scope.map { "%" + $0 } ?? "")
                if action == "get" {
                    if key == "default" && args.contains("-inet6") {
                        guard let (device, router) = ipv6Router else { throw TunnelNetworkFailure("no IPv6") }
                        return "destination: ::\nmask: default\ninterface: \(device)\ngateway: \(router)\n"
                    }
                    if key == "default" && uplinkMissing { throw TunnelNetworkFailure("no default route") }
                    if let route = routes[key] ?? (scope == nil ? nil : routes[base]) {
                        let scoped = scope != nil && routes[key] != nil
                        let flags = clonedEntry && key == "198.51.100.1" ? "<UP,GATEWAY,HOST,WASCLONED,IFSCOPE>" : "<UP,GATEWAY,STATIC" + (scoped ? ",IFSCOPE" : "") + (taggedScoped.contains(key) ? ",PROTO1" : "") + ">"
                        let destination = base.contains("/") ? String(base.split(separator: "/")[0]) : base
                        return "destination: \(destination)\nmask: \(base.hasSuffix("/1") ? (base.contains(":") ? "8000::" : "128.0.0.0") : "default")\ninterface: \(route.0)\ngateway: \(route.1)\nflags: \(flags)\n"
                    }
                    return "destination: default\nmask: default\ninterface: \(physicalInterface)\ngateway: \(gateway)\n"
                }
                if key == failPrefix { failPrefix = nil; throw TunnelNetworkFailure("fixture failure") }
                mutations.append(args)
                if action == "add", scope == nil, key == "0.0.0.0/1", clonedEntry { routes["198.51.100.1"] = nil; clonedEntry = false }
                if (action == "add" || action == "change"), key == "198.51.100.1" { clonedEntry = false }
                if action == "delete" { routes[key] = nil; taggedScoped.remove(key) }
                else { routes[key] = args.contains("-interface") ? (args.last!, "") : (scope ?? "en1", args[5]); if args.contains("-proto1") { taggedScoped.insert(key) } }
                return ""
            }
            mutations.append(args); return ""
        }
    }
    private func journal() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("Clearline-network-test-" + UUID().uuidString) }
    func testSameWiFiNewAddressRequiresFreshTunnelAfterShortDrop() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        var addresses: Set<UInt32> = [0xc0000202]
        manager.interfaceIPv4 = { name in
            XCTAssertEqual(name, "en1")
            return addresses
        }
        manager.configureSplitDNS = { _ in ({ true }, {}) }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        let before = fake.mutations
        fake.uplinkMissing = true
        try manager.refresh(); try manager.refresh()
        fake.uplinkMissing = false
        addresses = [0xc0000203]
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .rebuild)
        }
        XCTAssertEqual(fake.mutations, before)
        try manager.restore()
        XCTAssertTrue(fake.routes.isEmpty)
        try manager.install(interface: "utun43", endpoint: "198.51.100.1", uid: 501, coexist: true)
        try manager.refresh()
        try manager.restore()
    }
    func testUplinkChangeBetweenPollsAndTemporaryAddressGap() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        var addresses: Set<UInt32>? = [0xc0000202]
        manager.interfaceIPv4 = { _ in addresses }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        addresses = []
        try manager.refresh()
        addresses = nil
        try manager.refresh()
        addresses = [0xc0000202]
        try manager.refresh()
        addresses = [0xc0000203]
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .rebuild)
        }
        fake.routes["198.51.100.1"] = ("utun77", "")
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .stop)
        }
        try manager.restore()
        XCTAssertEqual(fake.routes["198.51.100.1"]?.0, "utun77")
    }
    func testMissingUplinkWaitsForConsecutiveSamplesWithoutMutatingRoutes() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        manager.configureSplitDNS = { _ in ({ true }, {}) }
        fake.uplinkMissing = true
        XCTAssertThrowsError(try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .waitForUplink)
        }
        XCTAssertTrue(fake.mutations.isEmpty)
        fake.uplinkMissing = false
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        let before = fake.mutations
        for _ in 0..<5 {
            fake.uplinkMissing = true
            try manager.refresh(); try manager.refresh()
            fake.uplinkMissing = false
            try manager.refresh()
        }
        fake.uplinkMissing = true
        try manager.refresh(); try manager.refresh()
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .waitForUplink)
        }
        XCTAssertEqual(fake.mutations, before)
        try manager.restore()
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testMissingBypassCanRebuildButForeignVPNStopsImmediately() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        fake.physicalInterface = "utun77"
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .stop)
        }
        fake.physicalInterface = "en1"
        fake.routes["198.51.100.1"] = ("utun77", "")
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .stop)
        }
        fake.routes["198.51.100.1"] = ("utun42", "")
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .rebuild)
        }
        fake.routes["198.51.100.1"] = ("en1", fake.gateway)
        fake.routes["0.0.0.0/1%en1"] = nil
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .rebuild)
        }
        try manager.restore()
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testManyGatewayMovesKeepOnlyTheCurrentGatewayAfterSuccess() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        for i in 2...25 {
            fake.gateway = "192.0.2.\(i)"
            try manager.refresh()
        }
        let snapshot = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as? [String: Any])
        XCTAssertEqual(snapshot["gateways"] as? [String], [fake.gateway])
        try manager.restore()
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testFullTunnelKeepsOriginalDNSAndRemovesOnlyItsTemporaryResolver() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let original = fake.dns
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        var registered: [String] = []
        var current = true
        manager.configureSplitDNS = { domains in
            registered = domains
            return ({ current }, { registered = [] })
        }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        XCTAssertEqual(registered, [""])
        XCTAssertEqual(fake.dns, original)
        XCTAssertEqual(fake.routes["0.0.0.0/1"]?.0, "utun42")
        XCTAssertEqual(fake.routes["8000::/1"]?.0, "utun42")
        try manager.refresh()
        current = false
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .stop)
        }
        try manager.restore()
        XCTAssertTrue(registered.isEmpty)
        XCTAssertTrue(fake.routes.isEmpty)
        XCTAssertFalse(fake.mutations.contains { $0.contains("-setdnsservers") })
    }
    func testAISplitOnlyInstallsSyntheticRoutesAndSupplementalDNS() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let original = fake.dns
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        var registered: [String] = []
        var resolverCurrent = true
        manager.configureSplitDNS = { domains in
            registered = domains
            return ({ resolverCurrent }, { registered = [] })
        }
        try manager.installSplit(interface: "utun42", endpoint: "198.51.100.1", uid: 501, clientPID: 42, domains: ["claude.ai", "openai.com"])
        XCTAssertEqual(registered, ["claude.ai", "openai.com"])
        XCTAssertEqual(Set(fake.routes.keys), ["198.19.0.0/16", "fd7a:115c:a1e0:1::/112"])
        XCTAssertEqual(fake.dns, original)
        XCTAssertFalse(fake.mutations.contains { $0.contains("-setdnsservers") })
        try manager.refresh()
        resolverCurrent = false
        XCTAssertThrowsError(try manager.refresh())
        try manager.restore(owner: 501)
        XCTAssertTrue(registered.isEmpty)
        XCTAssertTrue(fake.routes.isEmpty)
        XCTAssertEqual(fake.dns, original)
    }
    func testAISplitRollsBackSyntheticRoutesWhenResolverFails() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        manager.configureSplitDNS = { _ in throw TunnelNetworkFailure("fixture failure") }
        XCTAssertThrowsError(try manager.installSplit(interface: "utun42", endpoint: "198.51.100.1", uid: 501, clientPID: 42, domains: ["claude.ai"]))
        XCTAssertTrue(fake.routes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertFalse(fake.mutations.contains { $0.contains("-setdnsservers") })
    }
    func testScopedPhysicalBypassAllowsBoundTCPWithoutChangingUnboundTunnel() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        for prefix in ["0.0.0.0/1", "128.0.0.0/1"] {
            XCTAssertEqual(fake.routes[prefix]?.0, "utun42", "unbound traffic must retain tunnel routing")
            XCTAssertEqual(fake.routes[prefix + "%en1"]?.0, "en1", "bound physical sockets otherwise fail ENETUNREACH")
            XCTAssertEqual(fake.routes[prefix + "%en1"]?.1, fake.gateway)
        }
        try manager.restore(owner: 501)
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testScopedIPv6DirectAndCrashRecovery() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        fake.ipv6Router = ("en1", "fe80::1%en1")
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        manager.configureSplitDNS = { _ in ({ true }, {}) }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        for prefix in ["::/1", "8000::/1"] {
            XCTAssertEqual(fake.routes[prefix]?.0, "utun42")
            XCTAssertEqual(fake.routes[prefix + "%en1"]?.0, "en1")
            XCTAssertEqual(fake.routes[prefix + "%en1"]?.1, "fe80::1%en1")
            XCTAssertTrue(fake.taggedScoped.contains(prefix + "%en1"))
        }
        let before = fake.mutations
        try manager.refresh()
        XCTAssertEqual(before, fake.mutations)
        try TunnelNetwork(journalURL: path, command: fake.command).restore()
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testIPv6ArrivesLateChangesAndDisappears() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        manager.configureSplitDNS = { _ in ({ true }, {}) }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        for bad in [("en1", "fe80::1%en2"), ("utun7", "fe80::1%utun7"), ("en1", "-bogus"), ("en1","::1")] {
            fake.ipv6Router = bad
            try manager.refresh()
            XCTAssertNil(fake.routes["::/1%en1"])
        }
        for router in ["fe80::1", "fe80::2"] {
            fake.ipv6Router = ("en1", router)
            try manager.refresh()
            XCTAssertEqual(fake.routes["::/1%en1"]?.1, router + "%en1")
        }
        fake.ipv6Router = nil
        try manager.refresh()
        XCTAssertNil(fake.routes["::/1%en1"])
        XCTAssertNil(fake.routes["8000::/1%en1"])
        XCTAssertEqual(fake.routes["::/1"]?.0, "utun42")
        try manager.restore()
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testIPv6DoesNotClaimExistingOrReplacedRoutes() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        fake.ipv6Router = ("en1", "fe80::1%en1")
        fake.routes["::/1%en1"] = ("en1", "fe80::5%en1")
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        manager.configureSplitDNS = { _ in ({ true }, {}) }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        XCTAssertFalse(fake.taggedScoped.contains("::/1%en1"))
        fake.taggedScoped.remove("8000::/1%en1")
        try manager.restore()
        XCTAssertEqual(fake.routes["::/1%en1"]?.1, "fe80::5%en1")
        XCTAssertEqual(fake.routes["8000::/1%en1"]?.1, "fe80::1%en1")
        XCTAssertEqual(fake.routes.count, 2)
    }
    func testIPv6ScopedAddFailureLeavesTunnelIntact() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork()
        fake.ipv6Router = ("en1", "fe80::1%en1")
        fake.failPrefix = "8000::/1%en1"
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        manager.configureSplitDNS = { _ in ({ true }, {}) }
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501, coexist: true)
        XCTAssertEqual(fake.routes["::/1"]?.0, "utun42")
        XCTAssertEqual(fake.routes["8000::/1"]?.0, "utun42")
        XCTAssertEqual(fake.routes["0.0.0.0/1%en1"]?.0, "en1")
        try manager.restore()
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testScopedRoutePartialFailureRestoresEarlierIntent() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let original = fake.dns
        fake.failPrefix = "128.0.0.0/1%en1"
        XCTAssertThrowsError(try TunnelNetwork(journalURL: path, command: fake.command).install(interface: "utun42", endpoint: "198.51.100.1", uid: 501))
        XCTAssertTrue(fake.routes.isEmpty); XCTAssertEqual(fake.dns, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
    func testExistingScopedRouteIsReusedWithoutClaimingOwnership() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); fake.routes["0.0.0.0/1%en1"] = ("en1", fake.gateway)
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        XCTAssertFalse(fake.taggedScoped.contains("0.0.0.0/1%en1"))
        try manager.restore()
        XCTAssertEqual(fake.routes.count, 1)
        XCTAssertEqual(fake.routes["0.0.0.0/1%en1"]?.1, fake.gateway)
    }
    func testReplacedScopedRouteIsPreservedAndRefreshFails() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        fake.taggedScoped.remove("0.0.0.0/1%en1") // Another owner replaces it.
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .stop)
        }
        try manager.restore()
        XCTAssertEqual(fake.routes.count, 1)
        XCTAssertEqual(fake.routes["0.0.0.0/1%en1"]?.0, "en1")
    }
    func testPhysicalInterfaceChangeRequiresReconnect() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        fake.physicalInterface = "en0"
        XCTAssertThrowsError(try manager.refresh()) {
            XCTAssertEqual(($0 as? TunnelNetworkFailure)?.recovery, .rebuild)
        }
        try manager.restore(); XCTAssertTrue(fake.routes.isEmpty)
    }
    func testLegacyJournalWithoutScopedRouteFieldsStillRecovers() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let original = fake.dns
        try TunnelNetwork(journalURL: path, command: fake.command).install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: path), format: nil) as? [String: Any])
        plist.removeValue(forKey: "directInterface"); plist.removeValue(forKey: "directRoutes")
        for key in Array(fake.routes.keys) where key.contains("%") { fake.routes.removeValue(forKey: key) }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: path)
        try TunnelNetwork(journalURL: path, command: fake.command).restore()
        XCTAssertTrue(fake.routes.isEmpty); XCTAssertEqual(fake.dns, original)
    }
    func testClonedScopedHostCacheDoesNotReplacePersistentEntryBypass() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); fake.clonedEntry = true; fake.routes["198.51.100.1"] = ("en1", "192.0.2.1")
        let network = TunnelNetwork(journalURL: path, command: fake.command)
        try network.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        XCTAssertEqual(fake.routes["198.51.100.1"]?.0, "en1")
        XCTAssertTrue(fake.mutations.contains { $0.prefix(4) == ["/sbin/route", "-n", "add", "-host"] })
        try network.restore(owner: 501)
        XCTAssertTrue(fake.routes.isEmpty)
    }
    func testFailedBypassAddDoesNotDeleteExistingScopedCache() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); fake.clonedEntry = true; fake.routes["198.51.100.1"] = ("en1", "192.0.2.1"); fake.failPrefix = "198.51.100.1"
        XCTAssertThrowsError(try TunnelNetwork(journalURL: path, command: fake.command).install(interface: "utun42", endpoint: "198.51.100.1", uid: 501))
        XCTAssertEqual(fake.routes["198.51.100.1"]?.0, "en1"); XCTAssertTrue(fake.clonedEntry)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
    func testProbeOnlyConfiguresTemporaryDeviceWithoutChangingDNSOrDefaultRoutes() throws {
        let path = journal(); let fake = FakeNetwork(); let original = fake.dns
        try TunnelNetwork(journalURL: path, command: fake.command).configureProbe(interface: "utun42")
        XCTAssertEqual(fake.dns, original); XCTAssertTrue(fake.routes.isEmpty)
        XCTAssertEqual(fake.mutations.count, 2)
        XCTAssertTrue(fake.mutations.allSatisfy { $0[0] == "/sbin/ifconfig" && $0[1] == "utun42" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
    func testBothIPFamiliesAndDNSRestoreAfterCrash() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let original = fake.dns
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        XCTAssertEqual(fake.dns["Wi-Fi"], [TunnelNetwork.dnsAddress]); XCTAssertEqual(fake.dns["Ethernet"], [TunnelNetwork.dnsAddress])
        for prefix in ["0.0.0.0/1", "128.0.0.0/1", "::/1", "8000::/1"] { XCTAssertEqual(fake.routes[prefix]?.0, "utun42") }
        XCTAssertEqual(fake.routes["198.51.100.1"]?.1, "192.0.2.1")
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // A new instance models an interrupted/restarted helper.
        try TunnelNetwork(journalURL: path, command: fake.command).restore(owner: 501)
        XCTAssertEqual(fake.dns, original); XCTAssertTrue(fake.routes.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
    func testPartialFailureRollsBackOnlyOwnedChanges() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let original = fake.dns
        fake.routes["198.51.100.1"] = ("en1", "192.0.2.1") // Existing route belongs to another app.
        fake.failPrefix = "::/1"
        let manager = TunnelNetwork(journalURL: path, command: fake.command)
        XCTAssertThrowsError(try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501))
        XCTAssertEqual(fake.dns, original); XCTAssertEqual(fake.routes.count, 1)
        XCTAssertEqual(fake.routes["198.51.100.1"]?.0, "en1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
    func testRebootRestoresDNSWhenKernelRoutesAreAlreadyGone() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let original = fake.dns
        try TunnelNetwork(journalURL: path, command: fake.command).install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        fake.routes.removeAll() // Kernel state vanished, DNS preferences survived.
        try TunnelNetwork(journalURL: path, command: fake.command).restore()
        XCTAssertEqual(fake.dns, original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
        XCTAssertFalse(TunnelNetwork.journalPath.hasPrefix("/var/run/"))
    }
    func testUserDNSAndOtherVPNRouteArePreservedOnRestore() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        fake.dns["Wi-Fi"] = ["203.0.113.53"]
        fake.routes["0.0.0.0/1"] = ("utun99", "")
        XCTAssertThrowsError(try manager.refresh())
        try manager.restore(owner: 501)
        XCTAssertEqual(fake.dns["Wi-Fi"], ["203.0.113.53"])
        XCTAssertEqual(fake.routes["0.0.0.0/1"]?.0, "utun99")
    }
    func testEntryBypassTracksGatewayChangeAndRejectsDifferentOwner() throws {
        let path = journal(); defer { try? FileManager.default.removeItem(at: path) }
        let fake = FakeNetwork(); let manager = TunnelNetwork(journalURL: path, command: fake.command)
        try manager.install(interface: "utun42", endpoint: "198.51.100.1", uid: 501)
        fake.gateway = "192.0.2.254"; try manager.refresh()
        XCTAssertEqual(fake.routes["198.51.100.1"]?.1, "192.0.2.254")
        for prefix in ["0.0.0.0/1", "128.0.0.0/1"] { XCTAssertEqual(fake.routes[prefix + "%en1"]?.1, "192.0.2.254") }
        XCTAssertThrowsError(try manager.restore(owner: 502))
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.path))
        try manager.restore(owner: 501); XCTAssertTrue(fake.routes.isEmpty)
    }
    func testUntrustedParametersCannotRunNetworkCommands() throws {
        let fake = FakeNetwork(); let manager = TunnelNetwork(journalURL: journal(), command: fake.command)
        for input in ["192.0.2.1;echo invalid", "0.0.0.0", "127.0.0.1", "ff02::1", "-gateway"] { XCTAssertThrowsError(try manager.install(interface: "utun42", endpoint: input, uid: 501)) }
        XCTAssertThrowsError(try manager.install(interface: "utun42 extra", endpoint: "192.0.2.1", uid: 501))
        XCTAssertTrue(fake.mutations.isEmpty)
    }
}
