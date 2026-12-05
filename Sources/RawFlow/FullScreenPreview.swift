import AppKit
import SwiftUI

final class FullScreenPreviewWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class FullScreenPreviewController {
    static let shared = FullScreenPreviewController()

    private var window: FullScreenPreviewWindow?
    private weak var previousWindow: NSWindow?
    private var observers: [NSObjectProtocol] = []

    func open(model: AppModel) {
        guard let app = NSApp else { return }
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let screen = app.keyWindow?.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        previousWindow = app.keyWindow

        let win = FullScreenPreviewWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.identifier = NSUserInterfaceItemIdentifier("fullscreen-preview")
        win.backgroundColor = .black
        win.isOpaque = true
        win.hasShadow = false
        win.isReleasedWhenClosed = false
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        win.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        win.alphaValue = 0
        win.contentView = NSHostingView(
            rootView: FullScreenPreviewView()
                .environment(model)
                .preferredColorScheme(.dark)
        )
        window = win
        win.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            win.animator().alphaValue = 1
        }

        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak model] _ in
                MainActor.assumeIsolated { model?.setFullScreenPreview(false) }
            },
            nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self, weak win] _ in
                MainActor.assumeIsolated {
                    guard let self, let win, win == self.window else { return }
                    let s = win.screen ?? NSScreen.main ?? NSScreen.screens.first
                    if let s { win.setFrame(s.frame, display: true) }
                }
            },
        ]
    }

    func close() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
        if let win = window {
            window = nil
            win.orderOut(nil)
            win.close()
        }
        previousWindow?.makeKeyAndOrderFront(nil)
        previousWindow = nil
    }
}

struct FullScreenPreviewView: View {
    @Environment(AppModel.self) var model
    @State private var viewer = ViewerState()

    var body: some View {
        let visible = model.visibleImages
        let item = model.primarySelection ?? visible.first
        let index = item.flatMap { cur in visible.firstIndex(where: { $0.id == cur.id }) }

        ZStack {
            Color.black.ignoresSafeArea()
            if let item {
                GeometryReader { geo in
                    let f = viewer.fitted
                    let size = CGSize(width: f.width * viewer.scale, height: f.height * viewer.scale)
                    let split = model.compareOn ? viewer.compareSplitInPhoto(viewportSplit: model.compareSplit) : nil
                    let zoomed = viewer.scale > 1.01
                    ZStack {
                        PhotoLayer(item: item, split: split, hdr: item.params.hdr && !model.sdrProof, preferFullRes: zoomed)
                            .frame(width: size.width, height: size.height)
                            .position(x: viewer.frame.midX + viewer.offset.width,
                                      y: viewer.frame.midY + viewer.offset.height)
                            .allowsHitTesting(false)
                        GestureCatcher(viewer: viewer)
                        if model.compareOn { CompareHandle(width: geo.size.width) }
                    }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .local) } action: { r in
                        viewer.frame = r
                        viewer.clamp()
                        let backingScale = NSApp?.keyWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
                        RenderService.shared.updateViewportSize(r.size, backingScale: backingScale, items: [item])
                    }
                }
                .onChange(of: item.id, initial: true) {
                    let targetSize = item.preview.map { CGSize(width: $0.width, height: $0.height) }
                        ?? item.thumbnail?.size
                    viewer.switchPhoto(to: item.id, imageSize: targetSize)
                    if item.preview == nil { RenderService.shared.render([item]) }
                    RenderService.shared.setZoomed(item, zoomed: viewer.scale > 1.01, compareOn: model.compareOn)
                }
                .onChange(of: viewer.scale > 1.01, initial: true) { _, isZoomed in
                    RenderService.shared.setZoomed(item, zoomed: isZoomed, compareOn: model.compareOn)
                }
                .onChange(of: model.compareOn) { _, cmp in
                    if viewer.scale > 1.01 { RenderService.shared.setZoomed(item, zoomed: true, compareOn: cmp) }
                }
                .onDisappear {
                    RenderService.shared.setZoomed(nil, zoomed: false, compareOn: false)
                }
                .onChange(of: item.preview.map { CGSize(width: $0.width, height: $0.height) }
                          ?? item.thumbnail?.size, initial: true) { _, s in
                    if let s, s.width > 0 { viewer.imageSize = s; viewer.clamp() }
                }
                chrome(item: item, index: index, total: visible.count)
            }
        }
    }

    private func chrome(item: ImageItem, index: Int?, total: Int) -> some View {
        VStack {
            HStack {
                if model.compareOn { tag(L("调整后")) }
                Spacer()
                if model.compareOn {
                    tag(L("调整前"))
                }
                Button { model.setFullScreenPreview(false) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .help(L("退出全屏预览"))
            }
            Spacer()
            HStack(spacing: 10) {
                Button { model.stepSelection(-1) } label: {
                    Image(systemName: "chevron.left").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled((index ?? 0) <= 0)

                if let index, total > 0 {
                    Text("\(index + 1) / \(total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(item.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)

                if item.rating > 0 {
                    Text(String(repeating: "★", count: item.rating))
                        .font(.caption)
                        .foregroundStyle(.yellow)
                }
                if item.flag == .pick {
                    Image(systemName: "flag.fill").font(.caption2).foregroundStyle(.green)
                } else if item.flag == .reject {
                    Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(.red)
                }
                if item.label != .none {
                    Circle().fill(item.label.color).frame(width: 8, height: 8)
                }
                if viewer.scale > 1.01 {
                    HStack(spacing: 4) {
                        Text("\(Int(viewer.scale * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if item.fullResLoading {
                            ProgressView().controlSize(.mini)
                        }
                    }
                }
                if item.params.hdr {
                    Text(model.sdrProof
                         ? L("SDR 兼容预览 · 已压缩至 SDR")
                         : String(format: "HDR +%.1f EV", item.params.hdrHeadroom))
                        .font(.caption)
                        .foregroundStyle(model.sdrProof ? .orange : .cyan)
                }

                Button { model.stepSelection(1) } label: {
                    Image(systemName: "chevron.right").frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(index == nil || (index ?? 0) >= total - 1)

                Divider().frame(height: 12)
                Text(L("↑↓ 切换 · 空格 / Esc 退出"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .glassEffect(.regular, in: .capsule)
        }
        .padding(18)
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
            .glassEffect(.regular, in: .capsule)
    }
}
