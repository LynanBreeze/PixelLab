import AppKit
import SwiftUI

/// Pure angular helper & native-style curved rotate cursors for outer-corner crop rotation.
enum CropRotate {
    static func angle(center: CGPoint, start: CGPoint, current: CGPoint,
                      startAngle: Double, limit: Double = 15) -> Double {
        let a0 = atan2(Double(start.y - center.y), Double(start.x - center.x))
        let a1 = atan2(Double(current.y - center.y), Double(current.x - center.x))
        var d = a1 - a0
        while d > .pi { d -= 2 * .pi }
        while d < -.pi { d += 2 * .pi }
        let deltaDeg = -d * 180.0 / .pi
        return min(limit, max(-limit, startAngle + deltaDeg))
    }

    @MainActor private static var cursors: [CropOverlay.Part: NSCursor] = [:]

    /// Retina macOS-style curved double-headed arrow cursor oriented tangentially to each corner.
    @MainActor static func cursor(for part: CropOverlay.Part) -> NSCursor {
        if let hit = cursors[part] { return hit }
        let rotDeg: CGFloat = switch part {
        case .tr: 0
        case .tl: 90
        case .bl: 180
        case .br: 270
        default: 0
        }
        let size = NSSize(width: 24, height: 24)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return .arrow }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.translateBy(x: 12, y: 12)
            ctx.rotate(by: rotDeg * .pi / 180)

            let cx: CGFloat = -4.5, cy: CGFloat = -4.5, r: CGFloat = 10.0
            let a0: CGFloat = 14 * .pi / 180, a1: CGFloat = 76 * .pi / 180
            let shaftHalf: CGFloat = 1.15, headLen: CGFloat = 4.6, headHalfW: CGFloat = 3.6

            func pt(_ rad: CGFloat, _ ang: CGFloat) -> CGPoint {
                CGPoint(x: cx + rad * cos(ang), y: cy + rad * sin(ang))
            }
            func tipPt(_ ang: CGFloat, dir: CGFloat) -> CGPoint {
                let base = pt(r, ang)
                let tang = ang + dir * (.pi / 2)
                return CGPoint(x: base.x + headLen * cos(tang), y: base.y + headLen * sin(tang))
            }

            let path = CGMutablePath()
            path.move(to: pt(r + headHalfW, a0))
            path.addLine(to: tipPt(a0, dir: -1))
            path.addLine(to: pt(r - headHalfW, a0))
            path.addLine(to: pt(r - shaftHalf, a0))
            path.addArc(center: CGPoint(x: cx, y: cy), radius: r - shaftHalf, startAngle: a0, endAngle: a1, clockwise: false)
            path.addLine(to: pt(r - headHalfW, a1))
            path.addLine(to: tipPt(a1, dir: 1))
            path.addLine(to: pt(r + headHalfW, a1))
            path.addLine(to: pt(r + shaftHalf, a1))
            path.addArc(center: CGPoint(x: cx, y: cy), radius: r + shaftHalf, startAngle: a1, endAngle: a0, clockwise: true)
            path.closeSubpath()

            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1.0), blur: 1.5, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(2.4); ctx.setLineJoin(.round)
            ctx.addPath(path); ctx.strokePath()
            ctx.restoreGState()

            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(path); ctx.fillPath()
        }
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: size)
        img.addRepresentation(rep)
        let c = NSCursor(image: img, hotSpot: NSPoint(x: 12, y: 12))
        cursors[part] = c
        return c
    }
}

/// Crop box drawn over the full (uncropped) preview while the transform
/// panel is open. Drag corners/edges to resize, drag inside to move,
/// or drag just outside any corner to rotate/straighten.
/// A fixed aspect ratio is kept while resizing from corners.
struct CropOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer
    @State private var start: CGRect?
    @State private var rotateStartAngle: Double?

    enum Part: Hashable { case move, tl, tr, bl, br, l, r, t, b }

    var body: some View {
        if model.cropEditing, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let photo = CGRect(x: viewer.frame.midX - f.width / 2, y: viewer.frame.midY - f.height / 2,
                               width: f.width, height: f.height)
            let c = item.params.crop
            let box = CGRect(x: photo.minX + c.minX * photo.width, y: photo.minY + c.minY * photo.height,
                             width: c.width * photo.width, height: c.height * photo.height)
            let full = c.width > 0.995 && c.height > 0.995
            ZStack {
                // Dragging on the photo outside the box, or anywhere while the
                // crop is still the full frame, draws a new crop.
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: photo.width, height: photo.height)
                    .position(x: photo.midX, y: photo.midY)
                    .gesture(newCrop(photo))
                if !full {
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .frame(width: max(0, box.width - 36), height: max(0, box.height - 36))
                        .position(x: box.midX, y: box.midY)
                        .gesture(drag(.move, photo))
                }

                // All drawing in one layer, in window coordinates.
                let liveAngle = item.previewSkip.contains(.straighten) ? (item.params.straighten + viewer.liveRotateDelta) : 0
                let liveScale: CGFloat = {
                    guard abs(liveAngle) > 0.001, photo.width > 0, photo.height > 0 else { return 1 }
                    let a = abs(liveAngle) * .pi / 180
                    let c = cos(a), s = sin(a)
                    return max((photo.width * c + photo.height * s) / photo.width,
                               (photo.width * s + photo.height * c) / photo.height)
                }()
                Canvas { ctx, _ in
                    let xform = CGAffineTransform(translationX: photo.midX, y: photo.midY)
                        .rotated(by: -liveAngle * .pi / 180)
                        .scaledBy(x: liveScale, y: liveScale)
                        .translatedBy(x: -photo.midX, y: -photo.midY)
                    var dim = Path()
                    dim.addPath(Path(photo).applying(xform))
                    dim.addRect(box)
                    var dimCtx = ctx
                    dimCtx.clip(to: Path(viewer.frame))
                    dimCtx.fill(dim, with: .color(.black.opacity(0.58)), style: FillStyle(eoFill: true))
                    var thirds = Path()
                    let divs = rotateStartAngle != nil ? 9 : 3
                    for i in 1..<divs {
                        let x = box.minX + box.width * CGFloat(i) / CGFloat(divs)
                        let y = box.minY + box.height * CGFloat(i) / CGFloat(divs)
                        thirds.move(to: CGPoint(x: x, y: box.minY)); thirds.addLine(to: CGPoint(x: x, y: box.maxY))
                        thirds.move(to: CGPoint(x: box.minX, y: y)); thirds.addLine(to: CGPoint(x: box.maxX, y: y))
                    }
                    ctx.stroke(thirds, with: .color(.white.opacity(rotateStartAngle != nil ? 0.28 : 0.35)), lineWidth: 0.5)
                    ctx.stroke(Path(box), with: .color(.white), lineWidth: 1.2)

                    var handles = Path()
                    let L = min(24, box.width / 3, box.height / 3)
                    // Inset by half the stroke so the bars sit on the frame line.
                    let r = box.insetBy(dx: 2, dy: 2)
                    for (pt, sx, sy) in [(CGPoint(x: r.minX, y: r.minY), 1.0, 1.0), (CGPoint(x: r.maxX, y: r.minY), -1.0, 1.0),
                                         (CGPoint(x: r.minX, y: r.maxY), 1.0, -1.0), (CGPoint(x: r.maxX, y: r.maxY), -1.0, -1.0)] {
                        handles.move(to: CGPoint(x: pt.x, y: pt.y + L * sy))
                        handles.addLine(to: pt)
                        handles.addLine(to: CGPoint(x: pt.x + L * sx, y: pt.y))
                    }
                    let bw = min(32, box.width / 4), bh = min(32, box.height / 4)
                    handles.move(to: CGPoint(x: r.midX - bw / 2, y: r.minY)); handles.addLine(to: CGPoint(x: r.midX + bw / 2, y: r.minY))
                    handles.move(to: CGPoint(x: r.midX - bw / 2, y: r.maxY)); handles.addLine(to: CGPoint(x: r.midX + bw / 2, y: r.maxY))
                    handles.move(to: CGPoint(x: r.minX, y: r.midY - bh / 2)); handles.addLine(to: CGPoint(x: r.minX, y: r.midY + bh / 2))
                    handles.move(to: CGPoint(x: r.maxX, y: r.midY - bh / 2)); handles.addLine(to: CGPoint(x: r.maxX, y: r.midY + bh / 2))
                    var shadow = ctx
                    shadow.addFilter(.shadow(color: .black.opacity(0.6), radius: 2))
                    shadow.stroke(handles, with: .color(.white),
                                  style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                }
                .allowsHitTesting(false)

                let center = CGPoint(x: box.midX, y: box.midY)
                rotateZone(.tl, at: CGPoint(x: box.minX - 30, y: box.minY - 30), center: center)
                rotateZone(.tr, at: CGPoint(x: box.maxX + 30, y: box.minY - 30), center: center)
                rotateZone(.bl, at: CGPoint(x: box.minX - 30, y: box.maxY + 30), center: center)
                rotateZone(.br, at: CGPoint(x: box.maxX + 30, y: box.maxY + 30), center: center)

                edge(.l, CGPoint(x: box.minX + 2, y: box.midY), CGSize(width: 12, height: max(0, box.height - 32)), photo)
                edge(.r, CGPoint(x: box.maxX - 2, y: box.midY), CGSize(width: 12, height: max(0, box.height - 32)), photo)
                edge(.t, CGPoint(x: box.midX, y: box.minY + 2), CGSize(width: max(0, box.width - 32), height: 12), photo)
                edge(.b, CGPoint(x: box.midX, y: box.maxY - 2), CGSize(width: max(0, box.width - 32), height: 12), photo)
                corner(.tl, CGPoint(x: box.minX + 4, y: box.minY + 4), photo)
                corner(.tr, CGPoint(x: box.maxX - 4, y: box.minY + 4), photo)
                corner(.bl, CGPoint(x: box.minX + 4, y: box.maxY - 4), photo)
                corner(.br, CGPoint(x: box.maxX - 4, y: box.maxY - 4), photo)

                if let s0 = rotateStartAngle {
                    Text(String(format: "%+.1f°", s0 + viewer.liveRotateDelta))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.72), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.75))
                        .position(x: box.midX, y: box.minY + 24)
                        .allowsHitTesting(false)
                }
            }
            .onDisappear {
                start = nil; rotateStartAngle = nil
                viewer.liveRotateDelta = 0
            }
        }
    }

    func edge(_ part: Part, _ at: CGPoint, _ size: CGSize, _ photo: CGRect) -> some View {
        Rectangle().fill(.clear).contentShape(Rectangle())
            .frame(width: size.width, height: size.height)
            .position(at)
            .gesture(drag(part, photo))
    }

    /// Invisible hit area; the L-shaped handle itself is drawn by the Canvas.
    func corner(_ part: Part, _ at: CGPoint, _ photo: CGRect) -> some View {
        Rectangle().fill(.clear).contentShape(Rectangle())
            .frame(width: 20, height: 20)
            .position(at)
            .gesture(drag(part, photo))
    }

    /// Outer-corner rotation hit zone (strictly outside `box`, 4pt..56pt outward):
    /// native AppKit `RotateHandleZone` handles both hover cursor (`addCursorRect` + `cursorUpdate`)
    /// and 120fps drag rotation so the curved rotate cursor shows immediately on hover before dragging.
    func rotateZone(_ part: Part, at pt: CGPoint, center: CGPoint) -> some View {
        RotateHandleZone(
            cursor: CropRotate.cursor(for: part),
            onDrag: { startLoc, curLoc in
                guard let item = model.primarySelection else { return }
                let s0 = rotateStartAngle ?? item.params.straighten
                if rotateStartAngle == nil { rotateStartAngle = s0 }
                let next = CropRotate.angle(center: center, start: startLoc, current: curLoc, startAngle: s0)
                viewer.liveRotateDelta = next - s0
            },
            onEnd: { startLoc, curLoc in
                defer { rotateStartAngle = nil; viewer.liveRotateDelta = 0 }
                guard model.primarySelection != nil, let s0 = rotateStartAngle else { return }
                let finalAngle = CropRotate.angle(center: center, start: startLoc, current: curLoc, startAngle: s0)
                if abs(finalAngle - s0) >= 1e-4 {
                    model.mutate { $0.straighten = finalAngle }
                }
            }
        )
        .frame(width: 52, height: 52)
        .position(pt)
    }

    func drag(_ part: Part, _ photo: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("root"))
            .onChanged { v in
                guard let item = model.primarySelection else { return }
                let s = start ?? item.params.crop
                start = s
                let dx = v.translation.width / photo.width, dy = v.translation.height / photo.height
                let r = resize(s, part, dx, dy, ratio: CropAspect.ratio(item.params.aspect, imageSize: viewer.imageSize))
                model.mutate(coalesce: "crop") { $0.crop = r }
            }
            .onEnded { _ in start = nil }
    }

    func newCrop(_ photo: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("root"))
            .onChanged { v in
                guard let item = model.primarySelection else { return }
                func n(_ p: CGPoint) -> CGPoint {
                    CGPoint(x: min(1, max(0, (p.x - photo.minX) / photo.width)),
                            y: min(1, max(0, (p.y - photo.minY) / photo.height)))
                }
                let a = n(v.startLocation), b = n(v.location)
                var r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                r.size.width = max(0.05, r.width); r.size.height = max(0.05, r.height)
                if let ratio = CropAspect.ratio(item.params.aspect, imageSize: viewer.imageSize) {
                    let k = ratio * viewer.imageSize.height / max(1, viewer.imageSize.width)
                    // Grow from the start point toward the cursor, keeping the ratio.
                    var w = r.width, h = r.height
                    if w / h > k { h = w / k } else { w = h * k }
                    let maxW = b.x >= a.x ? 1 - a.x : a.x, maxH = b.y >= a.y ? 1 - a.y : a.y
                    if w > maxW { w = maxW; h = w / k }
                    if h > maxH { h = maxH; w = h * k }
                    r = CGRect(x: b.x >= a.x ? a.x : a.x - w, y: b.y >= a.y ? a.y : a.y - h, width: w, height: h)
                }
                model.mutate(coalesce: "crop") { $0.crop = r }
            }
    }

    /// All values normalized 0...1, y down. `ratio` is pixel width / height.
    func resize(_ s: CGRect, _ part: Part, _ dx: CGFloat, _ dy: CGFloat, ratio: Double?) -> CGRect {
        let minSize: CGFloat = 0.05
        var x0 = s.minX, y0 = s.minY, x1 = s.maxX, y1 = s.maxY
        switch part {
        case .move:
            let ox = min(1 - x1, max(-x0, dx)), oy = min(1 - y1, max(-y0, dy))
            return s.offsetBy(dx: ox, dy: oy)
        case .l: x0 = min(x1 - minSize, max(0, x0 + dx))
        case .r: x1 = max(x0 + minSize, min(1, x1 + dx))
        case .t: y0 = min(y1 - minSize, max(0, y0 + dy))
        case .b: y1 = max(y0 + minSize, min(1, y1 + dy))
        case .tl: x0 = min(x1 - minSize, max(0, x0 + dx)); y0 = min(y1 - minSize, max(0, y0 + dy))
        case .tr: x1 = max(x0 + minSize, min(1, x1 + dx)); y0 = min(y1 - minSize, max(0, y0 + dy))
        case .bl: x0 = min(x1 - minSize, max(0, x0 + dx)); y1 = max(y0 + minSize, min(1, y1 + dy))
        case .br: x1 = max(x0 + minSize, min(1, x1 + dx)); y1 = max(y0 + minSize, min(1, y1 + dy))
        }
        var r = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        guard let ratio else { return r }
        // Normalized aspect k = w/h in 0...1 units that gives the pixel ratio.
        let k = ratio * viewer.imageSize.height / max(1, viewer.imageSize.width)
        let horizontalOnly = part == .l || part == .r
        let verticalOnly = part == .t || part == .b
        var w = r.width, h = r.height
        if horizontalOnly { h = w / k } else if verticalOnly { w = h * k } else if w / h > k { w = h * k } else { h = w / k }
        // Shrink to fit inside the frame if needed.
        let maxW = 1.0, maxH = 1.0
        if w > maxW { w = maxW; h = w / k }
        if h > maxH { h = maxH; w = h * k }
        // Anchor the side opposite to the dragged handle.
        let ax: CGFloat = (part == .l || part == .tl || part == .bl) ? r.maxX : (part == .r || part == .tr || part == .br) ? r.minX : r.midX
        let ay: CGFloat = (part == .t || part == .tl || part == .tr) ? r.maxY : (part == .b || part == .bl || part == .br) ? r.minY : r.midY
        let nx: CGFloat = (part == .l || part == .tl || part == .bl) ? ax - w : (part == .r || part == .tr || part == .br) ? ax : ax - w / 2
        let ny: CGFloat = (part == .t || part == .tl || part == .tr) ? ay - h : (part == .b || part == .bl || part == .br) ? ay : ay - h / 2
        r = CGRect(x: min(1 - w, max(0, nx)), y: min(1 - h, max(0, ny)), width: w, height: h)
        return r
    }
}

/// Native AppKit view for outer-corner rotation: owns its own cursor rect + tracking area so
/// macOS displays the curved rotate cursor immediately on hover (before dragging) and restores
/// the arrow cursor the moment the pointer leaves or enters the crop box.
private struct RotateHandleZone: NSViewRepresentable {
    let cursor: NSCursor
    let onDrag: (CGPoint, CGPoint) -> Void
    let onEnd: (CGPoint, CGPoint) -> Void

    func makeNSView(context: Context) -> RotateNSView {
        let v = RotateNSView()
        v.cursor = cursor; v.onDrag = onDrag; v.onEnd = onEnd
        return v
    }

    func updateNSView(_ v: RotateNSView, context: Context) {
        v.onDrag = onDrag; v.onEnd = onEnd
        if v.cursor !== cursor {
            v.cursor = cursor
            v.window?.invalidateCursorRects(for: v)
        }
    }

    final class RotateNSView: NSView {
        var cursor: NSCursor = .arrow
        var onDrag: ((CGPoint, CGPoint) -> Void)?
        var onEnd: ((CGPoint, CGPoint) -> Void)?
        private var trackingArea: NSTrackingArea?
        private var dragStart: CGPoint?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let old = trackingArea { removeTrackingArea(old) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.cursorUpdate, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: cursor)
        }

        override func cursorUpdate(with event: NSEvent) { cursor.set() }
        override func mouseEntered(with event: NSEvent) { cursor.set() }
        override func mouseExited(with event: NSEvent) { if dragStart == nil { NSCursor.arrow.set() } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.invalidateCursorRects(for: self)
        }

        override func setFrameOrigin(_ newOrigin: NSPoint) {
            super.setFrameOrigin(newOrigin)
            window?.invalidateCursorRects(for: self)
        }

        private func rootPoint(_ e: NSEvent) -> CGPoint {
            let h = window?.contentView?.bounds.height ?? 0
            return CGPoint(x: e.locationInWindow.x, y: h - e.locationInWindow.y)
        }

        override func mouseDown(with event: NSEvent) {
            dragStart = rootPoint(event)
            cursor.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let s = dragStart else { return }
            cursor.set()
            let cur = rootPoint(event)
            MainActor.assumeIsolated { onDrag?(s, cur) }
        }

        override func mouseUp(with event: NSEvent) {
            guard let s = dragStart else { return }
            dragStart = nil
            let cur = rootPoint(event)
            MainActor.assumeIsolated { onEnd?(s, cur) }
            if !bounds.contains(convert(event.locationInWindow, from: nil)) {
                NSCursor.arrow.set()
            }
        }
    }
}
