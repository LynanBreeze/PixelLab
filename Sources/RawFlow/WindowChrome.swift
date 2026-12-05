import SwiftUI
import AppKit

/// Dedicated top titlebar interaction surface: drag to move the window,
/// double-click to fill the screen (`visibleFrame`) and double-click again to restore.
struct WindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ChromeView() }
    func updateNSView(_ v: NSView, context: Context) {}

    final class ChromeView: NSView {
        private var savedFrame: NSRect?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let w = window else { return }
            if event.clickCount == 2 {
                toggleFillScreen(w)
            } else {
                w.performDrag(with: event)
            }
        }

        private func toggleFillScreen(_ w: NSWindow) {
            if w.styleMask.contains(.fullScreen) {
                w.toggleFullScreen(nil)
                return
            }
            guard let visible = w.screen?.visibleFrame else {
                w.performZoom(nil)
                return
            }
            let cur = w.frame
            let isFilled = abs(cur.minX - visible.minX) <= 4
                && abs(cur.minY - visible.minY) <= 4
                && abs(cur.width - visible.width) <= 4
                && abs(cur.height - visible.height) <= 4
            if isFilled {
                if let prev = savedFrame,
                   abs(prev.width - visible.width) > 8 || abs(prev.height - visible.height) > 8 {
                    w.setFrame(prev, display: true, animate: true)
                    savedFrame = nil
                } else {
                    w.performZoom(nil)
                }
            } else {
                savedFrame = cur
                w.setFrame(visible, display: true, animate: true)
            }
        }
    }
}
