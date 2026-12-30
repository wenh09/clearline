import AppKit
import SwiftUI

/// Keep the standard window actions in the dashboard header even when macOS
/// replaces the title-bar controls with its screen sharing indicator.
struct WindowControls: NSViewRepresentable {
    func makeNSView(context: Context) -> Controls { Controls(frame: .zero) }
    func updateNSView(_ view: Controls, context: Context) {}

    final class Controls: NSView {
        private var originals: [(NSButton, Bool)] = []

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            for (button, hidden) in originals { button.isHidden = hidden }
            originals.removeAll()
            subviews.forEach { $0.removeFromSuperview() }
            super.viewWillMove(toWindow: newWindow)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            let buttons = types.compactMap { NSWindow.standardWindowButton($0, for: window.styleMask) }
            guard buttons.count == types.count else { return }
            let actions = [#selector(NSWindow.performClose(_:)), #selector(NSWindow.performMiniaturize(_:)),
                           #selector(NSWindow.performZoom(_:))]
            for (i, button) in buttons.enumerated() {
                if let original = window.standardWindowButton(types[i]) {
                    originals.append((original, original.isHidden))
                    original.isHidden = true
                }
                button.target = window
                button.action = actions[i]
                button.frame = NSRect(x: i * 22, y: 3, width: 14, height: 14)
                button.isEnabled = i != 2 || window.styleMask.contains(.resizable)
                addSubview(button)
            }
        }
    }
}
