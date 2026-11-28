import SwiftUI
import AppKit

@MainActor
@Observable
final class ViewerState {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
    /// Photo viewport in window coordinates. Zoomed pixels may spill under
    /// the UI, but panning stops once an image edge reaches this frame.
    var frame: CGRect = .zero
    /// Pixel size of the photo shown, for aspect-fit math.
    var imageSize: CGSize = CGSize(width: 3, height: 2)

    func reset() { scale = 1; offset = .zero }

    /// Image size at scale 1, aspect-fit inside the viewport.
    var fitted: CGSize {
        guard frame.width > 0, frame.height > 0, imageSize.width > 0, imageSize.height > 0 else { return .zero }
        let k = min(frame.width / imageSize.width, frame.height / imageSize.height)
        return CGSize(width: imageSize.width * k, height: imageSize.height * k)
    }

    func clamp() {
        let f = fitted
        let mx = max(0, (f.width * scale - frame.width) / 2)
        let my = max(0, (f.height * scale - frame.height) / 2)
        offset = CGSize(width: min(mx, max(-mx, offset.width)), height: min(my, max(-my, offset.height)))
    }

    func pan(_ dx: CGFloat, _ dy: CGFloat) {
        offset.width += dx
        offset.height += dy
        clamp()
    }

    /// Zoom by a factor around a point given in viewport coordinates (origin = viewport center).
    func zoom(by f: CGFloat, at p: CGPoint) {
        let new = min(16, max(1, scale * f))
        let k = new / scale
        offset = CGSize(width: p.x - (p.x - offset.width) * k, height: p.y - (p.y - offset.height) * k)
        scale = new
        clamp()
    }
}

/// AppKit view that sits in the hit chain and receives trackpad/mouse events:
/// two-finger scroll pans, pinch or ⌘-scroll zooms, mouse drag pans, double-click fits.
struct GestureCatcher: NSViewRepresentable {
    let viewer: ViewerState
    func makeNSView(context: Context) -> CatcherView { let v = CatcherView(); v.viewer = viewer; return v }
    func updateNSView(_ v: CatcherView, context: Context) { v.viewer = viewer }
}

final class CatcherView: NSView {
    var viewer: ViewerState?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func centered(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        // NSView is flipped=false: y up. SwiftUI offset is y down.
        return CGPoint(x: p.x - bounds.midX, y: bounds.midY - p.y)
    }

    override func scrollWheel(with e: NSEvent) {
        guard let v = viewer else { return }
        MainActor.assumeIsolated {
            if e.modifierFlags.contains(.command) || !e.hasPreciseScrollingDeltas {
                // mouse wheel (or ⌘+scroll) zooms
                let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1
                v.zoom(by: exp(dy), at: centered(e))
            } else if v.scale > 1 {
                v.pan(e.scrollingDeltaX, e.scrollingDeltaY)
            }
        }
    }

    override func magnify(with e: NSEvent) {
        guard let v = viewer else { return }
        MainActor.assumeIsolated { v.zoom(by: 1 + e.magnification, at: centered(e)) }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let v = viewer else { return }
        MainActor.assumeIsolated { v.pan(e.deltaX, e.deltaY) }
    }

    override func mouseUp(with e: NSEvent) {
        guard let v = viewer, e.clickCount == 2 else { return }
        MainActor.assumeIsolated {
            withAnimation(.smooth) { if v.scale > 1 { v.reset() } else { v.zoom(by: 2.5, at: centered(e)) } }
        }
    }
}

/// Photo area. Its frame does not depend on the tab, so the photo stays put.
struct Viewer: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer

    var body: some View {
        let items = model.selectedItems
        ZStack {
            if items.isEmpty {
                ContentUnavailableView(model.images.isEmpty ? L("导入照片开始调色") : L("选择一张照片"), systemImage: "photo")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.count == 1 {
                single(items[0])
            } else {
                multi(items)
            }
        }
        .onChange(of: model.selection, initial: true) {
            // Zoom and position carry over to the next photo.
            viewer.clamp()
            RenderService.shared.render(model.selectedItems.filter { $0.preview == nil })
        }
    }

    func single(_ item: ImageItem) -> some View {
        GeometryReader { geo in
            ZStack {
                // The photo itself is drawn by ZoomedPhoto at window level.
                // Zoom/pan is off while cropping so the crop box maps 1:1.
                if !model.transformEditing && !model.dropperActive { GestureCatcher(viewer: viewer) }
                if model.compareOn { CompareHandle(width: geo.size.width) }
                overlayInfo(item)
            }
        }
    }

    func multi(_ items: [ImageItem]) -> some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 12)], spacing: 12) {
                ForEach(items) { item in
                    GeometryReader { g in
                        ZStack {
                            PhotoLayer(item: item, split: model.compareOn ? model.compareSplit : nil)
                            if model.compareOn { CompareHandle(width: g.size.width) }
                            overlayInfo(item)
                        }
                    }
                    .aspectRatio(1.5, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .padding(16)
        }
    }

    func overlayInfo(_ item: ImageItem) -> some View {
        VStack {
            HStack {
                if model.compareOn { tag(L("调整后")); Spacer(); tag(L("调整前")) } else { Spacer() }
            }
            Spacer()
            HStack {
                if viewer.scale > 1, model.selection.count == 1 {
                    tag("\(Int(viewer.scale * 100))%")
                }
                Spacer()
            }
        }
        .padding(12)
        .allowsHitTesting(false)
    }

    func tag(_ s: String) -> some View {
        Text(s).font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
            .glassEffect(.regular, in: .capsule)
    }
}

struct PhotoLayer: View {
    let item: ImageItem
    let split: Double?   // nil = no compare

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if let split, let before = item.before {
                    fit(before)
                    if let after = item.preview {
                        fit(after).mask(alignment: .leading) {
                            Rectangle().frame(width: geo.size.width * split)
                        }
                    }
                } else if let after = item.preview {
                    fit(after)
                } else if let t = item.thumbnail {
                    Image(nsImage: t).resizable().scaledToFit()
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    func fit(_ cg: CGImage) -> some View {
        Image(decorative: cg, scale: 1).resizable().interpolation(.high).scaledToFit()
    }
}

struct CompareHandle: View {
    @Environment(AppModel.self) var model
    let width: CGFloat

    var body: some View {
        GeometryReader { geo in
            let x = geo.size.width * model.compareSplit
            ZStack {
                Rectangle().fill(.white.opacity(0.85)).frame(width: 1.5)
                Image(systemName: "arrow.left.and.right")
                    .font(.callout.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .frame(width: 40)
            .contentShape(Rectangle())
            .position(x: x, y: geo.size.height / 2)
            .gesture(DragGesture(coordinateSpace: .named("cmp")).onChanged { v in
                model.compareSplit = min(1, max(0, v.location.x / geo.size.width))
            })
        }
        .coordinateSpace(name: "cmp")
    }
}

/// Window-level layer under all UI. At 100% it exactly fills the viewport;
/// zoomed in, it extends beneath the panels.
struct ZoomedPhoto: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer

    var body: some View {
        if model.selection.count == 1, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let size = CGSize(width: f.width * viewer.scale, height: f.height * viewer.scale)
            PhotoLayer(item: item, split: model.compareOn ? model.compareSplit : nil)
                .frame(width: size.width, height: size.height)
                .position(x: viewer.frame.midX + viewer.offset.width, y: viewer.frame.midY + viewer.offset.height)
                .allowsHitTesting(false)
                .onChange(of: item.preview.map { CGSize(width: $0.width, height: $0.height) }
                          ?? item.thumbnail?.size, initial: true) { _, s in
                    if let s, s.width > 0 { viewer.imageSize = s; viewer.clamp() }
                }
        }
    }
}
