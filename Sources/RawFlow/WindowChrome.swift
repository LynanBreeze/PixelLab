import SwiftUI
import AppKit

/// The window has no title bar, so the strip along the top takes over its
/// behaviour: drag to move the window, double-click to zoom it.
struct WindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ChromeView() }
    func updateNSView(_ v: NSView, context: Context) {}

    final class ChromeView: NSView {
        override func mouseDown(with event: NSEvent) {
            guard let w = window else { return }
            if event.clickCount == 2 { w.performZoom(nil) } else { w.performDrag(with: event) }
        }
    }
}
