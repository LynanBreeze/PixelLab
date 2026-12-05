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
    /// Live interactive rotation preview delta (CCW degrees) while dragging an outer crop corner.
    var liveRotateDelta: Double = 0

    struct PhotoViewState: Equatable {
        var scale: CGFloat
        var offset: CGSize
    }

    private var savedStates: [UUID: PhotoViewState] = [:]
    private var currentPhotoID: UUID?

    func reset() {
        scale = 1
        offset = .zero
        liveRotateDelta = 0
        if let id = currentPhotoID { savedStates.removeValue(forKey: id) }
    }

    /// Saves the current photo's zoom/pan state and restores the target photo's
    /// previously viewed zoom/pan state (or default fit 100% if unvisited).
    func switchPhoto(to id: UUID?, imageSize newSize: CGSize? = nil) {
        if let prev = currentPhotoID, prev != id {
            if scale > 1.001 || offset != .zero {
                savedStates[prev] = PhotoViewState(scale: scale, offset: offset)
            } else {
                savedStates.removeValue(forKey: prev)
            }
        }
        let changed = currentPhotoID != id
        currentPhotoID = id
        if changed { liveRotateDelta = 0 }
        if let s = newSize, s.width > 0, s.height > 0 { imageSize = s }
        guard changed else { clamp(); return }
        if let id, let state = savedStates[id] {
            scale = state.scale
            offset = state.offset
            clamp()
        } else {
            scale = 1
            offset = .zero
        }
    }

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

    /// Maps a viewport-normalized compare split (`0...1` across `frame.width`)
    /// into photo-normalized coordinates (`0...1` across `fitted.width * scale`),
    /// keeping the before/after mask locked to the handle across portrait letterboxing,
    /// zoom, and pan offsets.
    func compareSplitInPhoto(viewportSplit: Double) -> Double {
        let photoWidth = fitted.width * scale
        guard frame.width > 0, photoWidth > 0 else { return min(1, max(0, viewportSplit)) }
        let handleX = frame.minX + frame.width * viewportSplit
        let photoMinX = frame.midX + offset.width - photoWidth / 2
        return min(1, max(0, (handleX - photoMinX) / photoWidth))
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

    override func mouseDown(with e: NSEvent) {
        if window?.firstResponder is NSText { window?.makeFirstResponder(self) }
        super.mouseDown(with: e)
    }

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
            // Remember each photo's own zoom scale and pan offset across switches.
            let target = model.selection.count == 1 ? model.primarySelection : nil
            let targetSize = target?.preview.map { CGSize(width: $0.width, height: $0.height) }
                ?? target?.thumbnail?.size
            viewer.switchPhoto(to: target?.id, imageSize: targetSize)
            if target == nil { RenderService.shared.setZoomed(nil, zoomed: false, compareOn: false) }
            RenderService.shared.render(model.selectedItems.filter { $0.preview == nil })
        }
    }

    func single(_ item: ImageItem) -> some View {
        GeometryReader { geo in
            ZStack {
                // The photo itself is drawn by ZoomedPhoto at window level.
                // Zoom/pan is off while cropping so the crop box maps 1:1.
                if !model.transformEditing && !model.dropperActive && !model.healEditing { GestureCatcher(viewer: viewer) }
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
                            PhotoLayer(item: item, split: model.compareOn ? model.compareSplit : nil, hdr: item.params.hdr && !model.sdrProof && !model.showGainMapMask)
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
        .simultaneousGesture(TapGesture().onEnded { model.clearTextFocus() })
    }

    func overlayInfo(_ item: ImageItem) -> some View {
        VStack {
            HStack {
                if model.compareOn { tag(L("调整后")); Spacer(); tag(L("调整前")) } else { Spacer() }
            }
            Spacer()
            HStack {
                if viewer.scale > 1, model.selection.count == 1 {
                    HStack(spacing: 5) {
                        Text("\(Int(viewer.scale * 100))%")
                        if item.fullResLoading {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                    .glassEffect(.regular, in: .capsule)
                }
                Spacer()
                if model.visualizeSpots {
                    tag(L("显尘视图"))
                } else if item.params.hdr {
                    if model.showGainMapMask {
                        tag(L("Gain Map 灰度视图"))
                    } else if model.sdrProof {
                        tag(L("SDR 兼容预览 · 已压缩至 SDR"))
                    } else {
                        let clipped = (item.histogram?.peakHeadroomEV ?? 0) > model.displayPotentialEV + 0.15
                        let label = String(format: "HDR · +%.1f EV", item.params.hdrHeadroom)
                            + (clipped ? " · " + L("超出屏幕余量") : "")
                        tag(label)
                    }
                }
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
    @Environment(AppModel.self) private var model
    let item: ImageItem
    let split: Double?   // nil = no compare
    var hdr = false
    var preferFullRes = false

    var body: some View {
        let beforeImg = preferFullRes ? (item.fullResBefore ?? item.before) : item.before
        let afterImg = preferFullRes ? (item.fullResPreview ?? item.preview) : item.preview
        GeometryReader { geo in
            ZStack {
                if let split, let before = beforeImg {
                    fit(before, hdr: false)
                        .frame(width: geo.size.width, height: geo.size.height)
                    if let after = afterImg {
                        display(after)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .mask(alignment: .leading) {
                                Rectangle().frame(width: geo.size.width * min(1, max(0, split)))
                            }
                    }
                } else if let after = afterImg {
                    display(after)
                        .frame(width: geo.size.width, height: geo.size.height)
                } else if let t = item.thumbnail {
                    Image(nsImage: t).resizable().scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// In the background the HDR preview is swapped for its tone-mapped SDR stand-in.
    func display(_ cg: CGImage) -> some View {
        if hdr, !model.appActive, let sdr = item.sdrFallback.first(where: { $0.source === cg })?.sdr {
            return fit(sdr, hdr: false)
        }
        return fit(cg, hdr: hdr)
    }

    func fit(_ cg: CGImage, hdr: Bool) -> some View {
        Image(decorative: cg, scale: 1)
            .resizable()
            .interpolation(.high)
            .allowedDynamicRange(hdr ? .high : .standard)
            .scaledToFit()
    }
}

struct CompareHandle: View {
    @Environment(AppModel.self) var model
    let width: CGFloat

    var body: some View {
        GeometryReader { geo in
            let x = geo.size.width * model.compareSplit
            ZStack {
                Rectangle()
                    .fill(LinearGradient(
                        stops: [
                            .init(color: .white.opacity(0), location: 0),
                            .init(color: .white.opacity(0.42), location: 0.16),
                            .init(color: .white.opacity(0.42), location: 0.84),
                            .init(color: .white.opacity(0), location: 1),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ))
                    .frame(width: 1)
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
            let split = model.compareOn ? viewer.compareSplitInPhoto(viewportSplit: model.compareSplit) : nil
            let zoomed = viewer.scale > 1.01
            let previewSkipsStraighten = item.previewSkip.contains(.straighten) && !model.perspectiveEditing
            let liveStraighten = previewSkipsStraighten
                ? (item.params.straighten + viewer.liveRotateDelta)
                : 0
            let liveScale: CGFloat = {
                guard abs(liveStraighten) > 0.001, size.width > 0, size.height > 0 else { return 1 }
                let a = abs(liveStraighten) * .pi / 180
                let c = cos(a), s = sin(a)
                return max((size.width * c + size.height * s) / size.width,
                           (size.width * s + size.height * c) / size.height)
            }()
            let showRotatedOverflow = previewSkipsStraighten && (model.cropEditing || model.straightenLineEditing)
            let maskRect: CGRect? = {
                if showRotatedOverflow {
                    return viewer.frame
                }
                if item.previewSkip.contains(.crop) || abs(liveStraighten) > 0.001 {
                    let c = item.previewSkip.contains(.crop) ? item.params.crop : CGRect(x: 0, y: 0, width: 1, height: 1)
                    let px = viewer.frame.midX + viewer.offset.width - size.width / 2
                    let py = viewer.frame.midY + viewer.offset.height - size.height / 2
                    return CGRect(x: px + c.minX * size.width, y: py + c.minY * size.height,
                                  width: c.width * size.width, height: c.height * size.height)
                }
                return nil
            }()
            PhotoLayer(item: item, split: split, hdr: item.effectiveParams.hdr && !model.sdrProof && !model.showGainMapMask && !model.visualizeSpots, preferFullRes: zoomed)
                .id(model.edrRefreshTick)
                .frame(width: size.width, height: size.height)
                .scaleEffect(liveScale)
                .rotationEffect(.degrees(-liveStraighten))
                .position(x: viewer.frame.midX + viewer.offset.width, y: viewer.frame.midY + viewer.offset.height)
                .mask {
                    Rectangle()
                        .frame(width: maskRect?.width ?? 100_000, height: maskRect?.height ?? 100_000)
                        .position(x: maskRect?.midX ?? viewer.frame.midX, y: maskRect?.midY ?? viewer.frame.midY)
                        .transaction { $0.animation = nil }
                }
                .allowsHitTesting(false)
                .onChange(of: item.preview.map { CGSize(width: $0.width, height: $0.height) }
                          ?? item.thumbnail?.size, initial: true) { _, s in
                    if let s, s.width > 0 { viewer.imageSize = s; viewer.clamp() }
                }
                .onChange(of: zoomed, initial: true) { _, isZoomed in
                    RenderService.shared.setZoomed(item, zoomed: isZoomed, compareOn: model.compareOn)
                }
                .onChange(of: item.id) {
                    RenderService.shared.setZoomed(item, zoomed: zoomed, compareOn: model.compareOn)
                }
                .onChange(of: model.compareOn) { _, cmp in
                    if zoomed { RenderService.shared.setZoomed(item, zoomed: true, compareOn: cmp) }
                }
        }
    }
}
