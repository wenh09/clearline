import AppKit
import SwiftUI
import Foundation
import XCTest
@testable import Clearline

final class LocalUpdateTests: XCTestCase {
    func testAgentMustSignalReadinessAndRemainAlive() throws {
        for (script, expected) in [("exit 1", false), ("sleep 0.4", false),
                                   ("printf '\\002'; sleep 0.4", false), ("printf '\\001'; sleep 0.4", true)] {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.standardOutput = pipe
            try process.run()
            XCTAssertEqual(UpdateRelaunch.acknowledged(process, pipe: pipe, timeout: 200), expected)
            process.waitUntilExit()
        }
    }

    func testCompatibilityRejectsMissingOrMismatchedComponentsAndDowngrades() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = dir.appendingPathComponent("ClearlineApplication.pkg")
        let tunnel = dir.appendingPathComponent("ClearlineSystemTunnel.pkg")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tunnel, withIntermediateDirectories: true)
        let xml = """
        <installer-gui-script>
         <pkg-ref id="org.clearline.client.pkg">
          <bundle-version><bundle CFBundleVersion="100" CFBundleShortVersionString="0.3.0" id="org.clearline.client" path="Applications/去美国.app"/></bundle-version>
         </pkg-ref>
         <pkg-ref id="org.clearline.client.pkg" version="0.3.0.100">#ClearlineApplication.pkg</pkg-ref>
         <pkg-ref id="org.clearline.tunnel.pkg" version="0.3.0.100">#ClearlineSystemTunnel.pkg</pkg-ref>
        </installer-gui-script>
        """
        let distribution = dir.appendingPathComponent("Distribution")
        try Data(xml.utf8).write(to: distribution)
        try Data(#"<pkg-info identifier="org.clearline.client.pkg" version="0.3.0.100"/>"#.utf8).write(to: app.appendingPathComponent("PackageInfo"))
        XCTAssertThrowsError(try LocalUpdate.version(in: dir, current: 99))
        let info = tunnel.appendingPathComponent("PackageInfo")
        try Data(#"<pkg-info identifier="org.clearline.tunnel.pkg" version="0.3.0.99"/>"#.utf8).write(to: info)
        XCTAssertThrowsError(try LocalUpdate.version(in: dir, current: 99))
        try Data(#"<pkg-info identifier="org.clearline.tunnel.pkg" version="0.3.0.100"/>"#.utf8).write(to: info)
        XCTAssertEqual(try LocalUpdate.version(in: dir, current: 99), 100)
        XCTAssertThrowsError(try LocalUpdate.version(in: dir, current: 100))
        XCTAssertThrowsError(try LocalUpdate.version(in: dir, current: 101))
        try Data(xml.replacingOccurrences(of: "org.clearline.client", with: "org.example.other").utf8).write(to: distribution)
        XCTAssertThrowsError(try LocalUpdate.version(in: dir, current: 99))
    }

    @MainActor func testDashboardKeepsNativeWindowControls() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 240),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let original = try types.map { try XCTUnwrap(window.standardWindowButton($0)) }
        let model = AppModel(configurationLoader: { _ in [] }, monitorSystemEvents: false,
                             assistantStatus: AssistantStatusStore(), tunnelRecoveryPending: { false })
        let host = NSHostingView(rootView: Dashboard().environmentObject(model))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        for (type, button) in zip(types, original) {
            XCTAssertTrue(window.standardWindowButton(type) === button)
            XCTAssertFalse(button.isHidden)
            XCTAssertFalse(button.isDescendant(of: host))
        }
        XCTAssertFalse(ClearlineAppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApp))
    }
}
