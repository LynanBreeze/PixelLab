import SwiftUI
import AppKit

/// Interactive Lightroom-style on-photo overlay for the Masking tool.
/// - Linear gradient: drag start/end/center handles to position, stretch, and rotate.
/// - Radial gradient: drag center, 4 semi-axis handles, or rotate handle.
/// - Brush: click & drag to paint (or erase); `[` / `]` adjust brush size.
/// - Color range: click on the photo to sample the target color.
/// - Shortcuts: `O` toggles red mask overlay, `I` inverts mask, `⌫` deletes mask, `⌥`-drag pans.
struct MaskOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer

    enum DragMode {
        case linearStart
        case linearEnd
        case linearMove(startOrig: CGPoint, endOrig: CGPoint, anchor: CGPoint)
        case radialCenter
        case radialRadiusX
        case radialRadiusY
        case radialRotate
        case brushStroke
        case pan(CGSize)
    }

    @State private var dragMode: DragMode?
    @State private var liveStroke: MaskStroke?
    @State private var hoverPoint: CGPoint?
    @State private var hovering = false
    @State private var optionDown = false
    @State private var eventMonitor: Any?

    var body: some View {
        if model.maskEditing, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let w = f.width * viewer.scale, h = f.height * viewer.scale
            let photo = CGRect(x: viewer.frame.midX + viewer.offset.width - w / 2,
                               y: viewer.frame.midY + viewer.offset.height - h / 2, width: w, height: h)
            let area = photo.intersection(viewer.frame)
            let longEdge = max(photo.width, photo.height)
            let activeMask = item.params.masks.first { $0.id == model.selectedMaskID }

            ZStack {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: area.width, height: area.height)
                    .position(x: area.midX, y: area.midY)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("root"))
                            .onChanged { v in handleDrag(v, item: item, mask: activeMask, photo: photo) }
                            .onEnded { _ in
                                if let stroke = liveStroke {
                                    liveStroke = nil
                                    model.mutateSelectedMask(record: true) { $0.strokes.append(stroke) }
                                }
                                dragMode = nil
                                updateCursor(mask: activeMask)
                            }
                    )
                    .onContinuousHover(coordinateSpace: .named("root")) { phase in
                        switch phase {
                        case .active(let pt):
                            hovering = true
                            hoverPoint = pt
                            optionDown = NSEvent.modifierFlags.contains(.option)
                            updateCursor(mask: activeMask)
                        case .ended:
                            hovering = false
                            hoverPoint = nil
                            NSCursor.arrow.set()
                        }
                    }

                // Visual guides for active mask (clipped to viewport area)
                if let mask = activeMask {
                    ZStack {
                        switch mask.kind {
                        case .linear:
                            linearOverlay(mask: mask, photo: photo)
                        case .radial:
                            radialOverlay(mask: mask, photo: photo)
                        case .color:
                            if let pt = mask.colorSamplePoint {
                                let sp = screenPoint(pt, in: photo)
                                Circle()
                                    .stroke(.black.opacity(0.75), lineWidth: 3)
                                    .overlay(Circle().stroke(Color.cyan, lineWidth: 1.8))
                                    .frame(width: 14, height: 14)
                                    .position(sp)
                            }
                        case .brush:
                            if let stroke = liveStroke, !stroke.points.isEmpty {
                                liveBrushPreview(stroke: stroke, photo: photo, longEdge: longEdge)
                            }
                        default:
                            EmptyView()
                        }
                    }
                    .mask {
                        Rectangle()
                            .frame(width: area.width, height: area.height)
                            .position(x: area.midX, y: area.midY)
                    }
                    .allowsHitTesting(false)

                    // Live brush cursor preview
                    if mask.kind == .brush, hovering, !optionDown, let hp = hoverPoint, area.contains(hp) {
                        let rPx = max(6, model.maskBrushRadius * longEdge)
                        let innerPx = max(2, rPx * (1.0 - model.maskBrushFeather))
                        Circle()
                            .stroke(.black.opacity(0.55), lineWidth: 2.2)
                            .overlay(Circle().stroke(model.maskBrushErase ? Color.orange : Color.white.opacity(0.9), lineWidth: 1.2))
                            .frame(width: rPx * 2, height: rPx * 2)
                            .position(hp)
                            .allowsHitTesting(false)
                        if model.maskBrushFeather > 0.05 {
                            Circle()
                                .stroke((model.maskBrushErase ? Color.orange : Color.white).opacity(0.45),
                                        style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                                .frame(width: innerPx * 2, height: innerPx * 2)
                                .position(hp)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .onAppear { installMonitor() }
            .onDisappear { removeMonitor(); NSCursor.arrow.set() }
        }
    }

    // MARK: - Linear Gradient Overlay

    @ViewBuilder
    private func linearOverlay(mask: MaskLayer, photo: CGRect) -> some View {
        let a = screenPoint(mask.start, in: photo)
        let b = screenPoint(mask.end, in: photo)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let dx = b.x - a.x, dy = b.y - a.y
        let len = max(1, hypot(dx, dy))
        let nx = -dy / len, ny = dx / len
        let span = max(photo.width, photo.height) * 1.5

        // Three parallel guide lines (start, center, end)
        Path { p in
            p.move(to: CGPoint(x: a.x - nx * span, y: a.y - ny * span))
            p.addLine(to: CGPoint(x: a.x + nx * span, y: a.y + ny * span))
            p.move(to: CGPoint(x: b.x - nx * span, y: b.y - ny * span))
            p.addLine(to: CGPoint(x: b.x + nx * span, y: b.y + ny * span))
        }
        .stroke(.white.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))

        Path { p in
            p.move(to: CGPoint(x: mid.x - nx * span, y: mid.y - ny * span))
            p.addLine(to: CGPoint(x: mid.x + nx * span, y: mid.y + ny * span))
        }
        .stroke(.white.opacity(0.28), lineWidth: 1)

        // Axis connecting start -> end
        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(.black.opacity(0.55), lineWidth: 2.5)
        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(.white.opacity(0.85), lineWidth: 1.2)

        handleDot(at: a, color: .cyan, size: 10)
        handleDot(at: b, color: .white, size: 10)
        handleDot(at: mid, color: .yellow, size: 11)
    }

    // MARK: - Radial Gradient Overlay

    @ViewBuilder
    private func radialOverlay(mask: MaskLayer, photo: CGRect) -> some View {
        let c = screenPoint(mask.center, in: photo)
        let rxPx = max(8, mask.radiusX * photo.width)
        let ryPx = max(8, mask.radiusY * photo.height)
        let innerFactor = max(0.02, 1.0 - mask.feather)
        let angle = Angle(radians: mask.angle)

        // Outer ellipse
        Ellipse()
            .stroke(.black.opacity(0.55), lineWidth: 2.4)
            .overlay(Ellipse().stroke(.white.opacity(0.9), lineWidth: 1.2))
            .frame(width: rxPx * 2, height: ryPx * 2)
            .rotationEffect(angle)
            .position(c)

        // Inner feather ellipse
        if mask.feather > 0.04 {
            Ellipse()
                .stroke(.cyan.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .frame(width: rxPx * 2 * innerFactor, height: ryPx * 2 * innerFactor)
                .rotationEffect(angle)
                .position(c)
        }

        let ca = cos(mask.angle), sa = sin(mask.angle)
        let hx = CGPoint(x: c.x + rxPx * ca, y: c.y + rxPx * sa)
        let hy = CGPoint(x: c.x - ryPx * sa, y: c.y + ryPx * ca)
        let hRot = CGPoint(x: c.x + (rxPx + 24) * ca, y: c.y + (rxPx + 24) * sa)

        Path { p in p.move(to: hx); p.addLine(to: hRot) }
            .stroke(.white.opacity(0.7), lineWidth: 1.2)

        handleDot(at: c, color: .yellow, size: 11)
        handleDot(at: hx, color: .white, size: 9)
        handleDot(at: hy, color: .white, size: 9)
        handleDot(at: hRot, color: .cyan, size: 9)
    }

    @ViewBuilder
    private func handleDot(at pt: CGPoint, color: Color, size: CGFloat) -> some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(Circle().stroke(.black.opacity(0.8), lineWidth: 1.5))
            .position(pt)
    }

    /// 120fps live visual feedback while dragging a brush stroke (committed to GPU on mouse up).
    @ViewBuilder
    private func liveBrushPreview(stroke: MaskStroke, photo: CGRect, longEdge: CGFloat) -> some View {
        let rPx = max(4, stroke.radius * longEdge)
        let color = stroke.erase ? Color.black.opacity(0.35) : Color.red.opacity(0.42 * stroke.flow)
        Path { p in
            let pts = stroke.points.map { screenPoint($0, in: photo) }
            guard let first = pts.first else { return }
            p.move(to: first)
            if pts.count == 1 {
                p.addLine(to: CGPoint(x: first.x + 0.5, y: first.y))
            } else {
                for pt in pts.dropFirst() { p.addLine(to: pt) }
            }
        }
        .stroke(color, style: StrokeStyle(lineWidth: rPx * 2, lineCap: .round, lineJoin: .round))
        .blur(radius: rPx * stroke.feather * 0.45)
    }

    // MARK: - Coordinate helpers

    private func screenPoint(_ norm: CGPoint, in photo: CGRect) -> CGPoint {
        CGPoint(x: photo.minX + norm.x * photo.width, y: photo.minY + norm.y * photo.height)
    }

    private func normPoint(_ screen: CGPoint, in photo: CGRect, clamp: Bool = true) -> CGPoint {
        let nx = (screen.x - photo.minX) / max(1, photo.width)
        let ny = (screen.y - photo.minY) / max(1, photo.height)
        if clamp {
            return CGPoint(x: min(1, max(0, nx)), y: min(1, max(0, ny)))
        }
        return CGPoint(x: nx, y: ny)
    }

    // MARK: - Drag Handling

    private func handleDrag(_ v: DragGesture.Value, item: ImageItem, mask: MaskLayer?, photo: CGRect) {
        if dragMode == nil {
            if NSEvent.modifierFlags.contains(.option) {
                dragMode = .pan(viewer.offset)
                NSCursor.closedHand.set()
            } else if let mask {
                switch mask.kind {
                case .linear:
                    let a = screenPoint(mask.start, in: photo)
                    let b = screenPoint(mask.end, in: photo)
                    let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                    if hypot(v.startLocation.x - a.x, v.startLocation.y - a.y) < 16 {
                        dragMode = .linearStart
                    } else if hypot(v.startLocation.x - b.x, v.startLocation.y - b.y) < 16 {
                        dragMode = .linearEnd
                    } else if hypot(v.startLocation.x - mid.x, v.startLocation.y - mid.y) < 18 {
                        dragMode = .linearMove(startOrig: mask.start, endOrig: mask.end, anchor: normPoint(v.startLocation, in: photo, clamp: false))
                    } else {
                        // Drag anywhere else to redraw linear gradient from scratch
                        let n = normPoint(v.startLocation, in: photo)
                        model.mutateSelectedMask(record: true) { m in
                            m.start = n
                            m.end = CGPoint(x: n.x, y: min(1, n.y + 0.01))
                        }
                        dragMode = .linearEnd
                    }

                case .radial:
                    let c = screenPoint(mask.center, in: photo)
                    let rxPx = max(8, mask.radiusX * photo.width)
                    let ryPx = max(8, mask.radiusY * photo.height)
                    let ca = cos(mask.angle), sa = sin(mask.angle)
                    let hx = CGPoint(x: c.x + rxPx * ca, y: c.y + rxPx * sa)
                    let hy = CGPoint(x: c.x - ryPx * sa, y: c.y + ryPx * ca)
                    let hRot = CGPoint(x: c.x + (rxPx + 24) * ca, y: c.y + (rxPx + 24) * sa)
                    if hypot(v.startLocation.x - hRot.x, v.startLocation.y - hRot.y) < 16 {
                        dragMode = .radialRotate
                    } else if hypot(v.startLocation.x - hx.x, v.startLocation.y - hx.y) < 16 {
                        dragMode = .radialRadiusX
                    } else if hypot(v.startLocation.x - hy.x, v.startLocation.y - hy.y) < 16 {
                        dragMode = .radialRadiusY
                    } else if hypot(v.startLocation.x - c.x, v.startLocation.y - c.y) < 22 {
                        dragMode = .radialCenter
                    } else {
                        let n = normPoint(v.startLocation, in: photo)
                        model.mutateSelectedMask(record: true) { m in
                            m.center = n
                            m.radiusX = 0.04
                            m.radiusY = 0.04
                        }
                        dragMode = .radialRadiusX
                    }

                case .brush:
                    let n = normPoint(v.startLocation, in: photo)
                    liveStroke = MaskStroke(
                        points: [n],
                        radius: model.maskBrushRadius,
                        feather: model.maskBrushFeather,
                        flow: model.maskBrushFlow,
                        erase: model.maskBrushErase
                    )
                    dragMode = .brushStroke

                case .color:
                    let n = normPoint(v.startLocation, in: photo)
                    sampleColor(at: n, item: item)
                    dragMode = .pan(viewer.offset) // no-op drag after click sample
                    return

                default:
                    dragMode = .pan(viewer.offset)
                }
            } else {
                dragMode = .pan(viewer.offset)
            }
        }

        switch dragMode {
        case .pan(let startOffset):
            viewer.offset = CGSize(width: startOffset.width + v.translation.width,
                                   height: startOffset.height + v.translation.height)
            viewer.clamp()

        case .linearStart:
            let n = normPoint(v.location, in: photo)
            model.mutateSelectedMask(record: false) { $0.start = n }

        case .linearEnd:
            let n = normPoint(v.location, in: photo)
            model.mutateSelectedMask(record: false) { $0.end = n }

        case .linearMove(let s0, let e0, let anchor):
            let cur = normPoint(v.location, in: photo, clamp: false)
            let dx = cur.x - anchor.x, dy = cur.y - anchor.y
            model.mutateSelectedMask(record: false) { m in
                m.start = CGPoint(x: s0.x + dx, y: s0.y + dy)
                m.end = CGPoint(x: e0.x + dx, y: e0.y + dy)
            }

        case .radialCenter:
            let n = normPoint(v.location, in: photo)
            model.mutateSelectedMask(record: false) { $0.center = n }

        case .radialRadiusX:
            guard let mask else { return }
            let c = screenPoint(mask.center, in: photo)
            let d = hypot(v.location.x - c.x, v.location.y - c.y)
            let rx = min(1.5, max(0.02, d / max(1, photo.width)))
            model.mutateSelectedMask(record: false) { $0.radiusX = rx }

        case .radialRadiusY:
            guard let mask else { return }
            let c = screenPoint(mask.center, in: photo)
            let d = hypot(v.location.x - c.x, v.location.y - c.y)
            let ry = min(1.5, max(0.02, d / max(1, photo.height)))
            model.mutateSelectedMask(record: false) { $0.radiusY = ry }

        case .radialRotate:
            guard let mask else { return }
            let c = screenPoint(mask.center, in: photo)
            let ang = atan2(v.location.y - c.y, v.location.x - c.x)
            model.mutateSelectedMask(record: false) { $0.angle = ang }

        case .brushStroke:
            let n = normPoint(v.location, in: photo)
            if var s = liveStroke {
                if let last = s.points.last, hypot(last.x - n.x, last.y - n.y) < 0.004 { return }
                s.points.append(n)
                liveStroke = s
            }

        case nil:
            break
        }
    }

    private func sampleColor(at normPt: CGPoint, item: ImageItem) {
        let url = item.url
        let params = item.params
        Task {
            guard let rgb = await Renderer.shared.probe(url: url, params: params, at: normPt, mode: .hue) else { return }
            let r = min(1, max(0, rgb.x)), g = min(1, max(0, rgb.y)), b = min(1, max(0, rgb.z))
            let mx = max(r, max(g, b)), mn = min(r, min(g, b))
            let l = 0.5 * (mx + mn)
            let d = mx - mn
            let s = d < 1e-6 ? 0.0 : (l > 0.5 ? d / max(1e-6, 2 - mx - mn) : d / max(1e-6, mx + mn))
            var h = 0.0
            if d > 1e-6 {
                if mx == r { h = ((g - b) / d) + (g < b ? 6 : 0) }
                else if mx == g { h = ((b - r) / d) + 2 }
                else { h = ((r - g) / d) + 4 }
                h *= 60.0
            }
            model.mutateSelectedMask(record: true) { m in
                m.targetHue = h
                m.targetSat = s
                m.targetLuma = l
                m.colorSamplePoint = normPt
            }
        }
    }

    private func updateCursor(mask: MaskLayer?) {
        guard hovering else { return }
        if optionDown {
            NSCursor.openHand.set()
        } else if mask?.kind == .color || mask?.kind == .brush {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func installMonitor() {
        removeMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { e in
            guard model.maskEditing else { return e }
            if e.type == .flagsChanged {
                optionDown = e.modifierFlags.contains(.option)
                updateCursor(mask: model.selectedMask)
                return e
            }
            if NSApp?.keyWindow?.firstResponder is NSText { return e }
            let mods = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.isEmpty {
                switch e.keyCode {
                case 51, 117: // Delete / Forward Delete
                    if model.selectedMaskID != nil {
                        model.deleteSelectedMask()
                        return nil
                    }
                case 31: // O: toggle red mask overlay
                    model.toggleMaskOverlay()
                    return nil
                case 34: // I: invert selected mask
                    if model.selectedMaskID != nil {
                        model.mutateSelectedMask(record: true) { $0.inverted.toggle() }
                        return nil
                    }
                case 33: // [
                    model.maskBrushRadius = max(0.008, model.maskBrushRadius * 0.85)
                    return nil
                case 30: // ]
                    model.maskBrushRadius = min(0.25, model.maskBrushRadius * 1.18)
                    return nil
                default:
                    break
                }
            }
            return e
        }
    }

    private func removeMonitor() {
        if let m = eventMonitor { NSEvent.removeMonitor(m); eventMonitor = nil }
    }
}
