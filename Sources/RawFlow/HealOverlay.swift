import SwiftUI
import AppKit

/// Interactive on-photo overlay for the Heal / Dust Removal tool.
/// - Click on the photo to place a new spot (auto-picks a clean nearby source offset).
/// - Drag a spot's target circle or source circle (dashed) to reposition live.
/// - Supports zoom (pinch / scroll wheel / ⌘-scroll) and pan (two-finger scroll / ⌥-drag / middle-drag).
/// - `[` / `]` adjust brush size; `⌫` / `Delete` removes the selected spot.
struct HealOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer

    enum DragMode {
        case target(UUID)
        case source(UUID)
        case pan(CGSize)
    }

    @State private var dragMode: DragMode?
    @State private var hoverPoint: CGPoint?
    @State private var hovering = false
    @State private var optionDown = false
    @State private var eventMonitor: Any?

    var body: some View {
        if model.healEditing, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let w = f.width * viewer.scale, h = f.height * viewer.scale
            let photo = CGRect(x: viewer.frame.midX + viewer.offset.width - w / 2,
                               y: viewer.frame.midY + viewer.offset.height - h / 2, width: w, height: h)
            let area = photo.intersection(viewer.frame)
            let longEdge = max(photo.width, photo.height)

            ZStack {
                // Hit surface for clicks, drags, and hover cursor
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: area.width, height: area.height)
                    .position(x: area.midX, y: area.midY)
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("root"))
                            .onChanged { v in handleDrag(v, item: item, photo: photo) }
                            .onEnded { _ in
                                dragMode = nil
                                updateCursor()
                            }
                    )
                    .onContinuousHover(coordinateSpace: .named("root")) { phase in
                        switch phase {
                        case .active(let pt):
                            hovering = true
                            hoverPoint = pt
                            optionDown = NSEvent.modifierFlags.contains(.option)
                            updateCursor()
                        case .ended:
                            hovering = false
                            hoverPoint = nil
                            NSCursor.arrow.set()
                        }
                    }

                // Existing heal spots (clipped to viewport area)
                if model.showHealPins {
                    ZStack {
                        ForEach(item.params.healSpots) { spot in
                            let selected = spot.id == model.selectedHealSpotID
                            let tPt = screenPoint(spot.target, in: photo)
                            let sPt = screenPoint(spot.source, in: photo)
                            let rPx = max(6, spot.radius * longEdge)
                            let outerPx = rPx * (1.0 + 0.65 * spot.feather)

                            if selected {
                                // Only Clone Stamp shows the source circle and connecting arrow;
                                // Seamless Heal keeps a clean single-circle UI like Spot Healing Brush.
                                if spot.mode == .clone {
                                    arrowPath(from: sPt, to: tPt, sourceR: rPx, targetR: rPx)
                                        .stroke(.black.opacity(0.6), lineWidth: 3)
                                    arrowPath(from: sPt, to: tPt, sourceR: rPx, targetR: rPx)
                                        .stroke(Color.yellow.opacity(0.9), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))

                                    Circle()
                                        .stroke(.black.opacity(0.65), lineWidth: 3.4)
                                        .overlay(
                                            Circle().stroke(Color.yellow, style: StrokeStyle(lineWidth: 1.8, dash: [5, 3]))
                                        )
                                        .frame(width: rPx * 2, height: rPx * 2)
                                        .position(sPt)
                                    Circle()
                                        .fill(Color.yellow)
                                        .frame(width: 5, height: 5)
                                        .overlay(Circle().stroke(.black.opacity(0.8), lineWidth: 1))
                                        .position(sPt)
                                }

                                // Outer feather boundary (subtle cyan dashed)
                                if spot.feather > 0.05 {
                                    Circle()
                                        .stroke(Color.cyan.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                                        .frame(width: outerPx * 2, height: outerPx * 2)
                                        .position(tPt)
                                }

                                // Selected Target circle (bright cyan + subtle tint + center dot)
                                Circle()
                                    .fill(Color.cyan.opacity(0.1))
                                    .overlay(Circle().stroke(.black.opacity(0.7), lineWidth: 4))
                                    .overlay(Circle().stroke(Color.cyan, lineWidth: 2.2))
                                    .frame(width: rPx * 2, height: rPx * 2)
                                    .position(tPt)
                                Circle()
                                    .fill(Color.cyan)
                                    .frame(width: 5, height: 5)
                                    .overlay(Circle().stroke(.black.opacity(0.8), lineWidth: 1))
                                    .position(tPt)
                            } else {
                                // Unselected spot: recessed thin white ring + tiny pin
                                Circle()
                                    .stroke(.black.opacity(0.45), lineWidth: 2)
                                    .overlay(Circle().stroke(.white.opacity(0.5), lineWidth: 1))
                                    .frame(width: rPx * 2, height: rPx * 2)
                                    .position(tPt)
                                Circle()
                                    .fill(.white.opacity(0.65))
                                    .frame(width: 3, height: 3)
                                    .position(tPt)
                            }
                        }
                    }
                    .mask {
                        Rectangle()
                            .frame(width: area.width, height: area.height)
                            .position(x: area.midX, y: area.midY)
                    }
                    .allowsHitTesting(false)
                }

                // Live brush preview ring on hover (hidden when hovering an existing spot handle)
                if hovering, !optionDown, dragMode == nil, let hp = hoverPoint, area.contains(hp),
                   !isOverSpotHandle(hp, item: item, photo: photo) {
                    let rPx = max(6, model.healRadius * longEdge)
                    let outerPx = rPx * (1.0 + 0.65 * model.healFeather)
                    if model.healFeather > 0.05 {
                        Circle()
                            .stroke(.white.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .frame(width: outerPx * 2, height: outerPx * 2)
                            .position(hp)
                            .allowsHitTesting(false)
                    }
                    Circle()
                        .stroke(.black.opacity(0.5), lineWidth: 2.2)
                        .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.2))
                        .frame(width: rPx * 2, height: rPx * 2)
                        .position(hp)
                        .allowsHitTesting(false)
                }
            }
            .onAppear { installMonitor() }
            .onDisappear { removeMonitor(); NSCursor.arrow.set() }
        }
    }

    private func screenPoint(_ norm: CGPoint, in photo: CGRect) -> CGPoint {
        CGPoint(x: photo.minX + norm.x * photo.width, y: photo.minY + norm.y * photo.height)
    }

    private func normPoint(_ pt: CGPoint, in photo: CGRect) -> CGPoint {
        CGPoint(
            x: min(1, max(0, (pt.x - photo.minX) / max(1, photo.width))),
            y: min(1, max(0, (pt.y - photo.minY) / max(1, photo.height)))
        )
    }

    private func updateCursor() {
        guard hovering else { NSCursor.arrow.set(); return }
        if case .pan = dragMode { NSCursor.closedHand.set(); return }
        if optionDown { NSCursor.openHand.set(); return }
        if let hp = hoverPoint, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let w = f.width * viewer.scale, h = f.height * viewer.scale
            let photo = CGRect(x: viewer.frame.midX + viewer.offset.width - w / 2,
                               y: viewer.frame.midY + viewer.offset.height - h / 2, width: w, height: h)
            if isOverSpotHandle(hp, item: item, photo: photo) {
                NSCursor.pointingHand.set()
                return
            }
        }
        NSCursor.crosshair.set()
    }

    private func isOverSpotHandle(_ pt: CGPoint, item: ImageItem, photo: CGRect) -> Bool {
        guard model.showHealPins else { return false }
        let longEdge = max(photo.width, photo.height)
        if let selID = model.selectedHealSpotID,
           let sel = item.params.healSpots.first(where: { $0.id == selID }),
           sel.mode == .clone {
            let sPt = screenPoint(sel.source, in: photo)
            if hypot(pt.x - sPt.x, pt.y - sPt.y) <= max(14, sel.radius * longEdge) { return true }
        }
        for spot in item.params.healSpots {
            let tPt = screenPoint(spot.target, in: photo)
            if hypot(pt.x - tPt.x, pt.y - tPt.y) <= max(14, spot.radius * longEdge) { return true }
        }
        return false
    }

    private func arrowPath(from s: CGPoint, to t: CGPoint, sourceR: CGFloat, targetR: CGFloat) -> Path {
        var p = Path()
        let dx = t.x - s.x, dy = t.y - s.y
        let d = hypot(dx, dy)
        guard d > sourceR + targetR + 6 else { return p }
        let ux = dx / d, uy = dy / d
        let p0 = CGPoint(x: s.x + ux * sourceR, y: s.y + uy * sourceR)
        let p1 = CGPoint(x: t.x - ux * targetR, y: t.y - uy * targetR)
        p.move(to: p0)
        p.addLine(to: p1)
        // Arrowhead at target edge
        let head: CGFloat = 7
        let left = CGPoint(x: p1.x - ux * head - uy * (head * 0.55), y: p1.y - uy * head + ux * (head * 0.55))
        let right = CGPoint(x: p1.x - ux * head + uy * (head * 0.55), y: p1.y - uy * head - ux * (head * 0.55))
        p.move(to: left); p.addLine(to: p1); p.addLine(to: right)
        return p
    }

    private func autoSource(for target: CGPoint, radius: Double, photo: CGRect) -> CGPoint {
        // Offset ~2.4 * radius away from the target along a direction that stays well inside bounds.
        let longEdge = max(photo.width, photo.height, 1)
        let dxNorm = (radius * 2.4 * longEdge) / max(1, photo.width)
        let dyNorm = (radius * 2.4 * longEdge) / max(1, photo.height)
        let candidates: [(Double, Double)] = [
            (dxNorm, 0), (-dxNorm, 0), (0, -dyNorm), (0, dyNorm),
            (dxNorm * 0.75, -dyNorm * 0.75), (-dxNorm * 0.75, dyNorm * 0.75),
        ]
        let margin = min(0.15, max(0.02, radius * 1.1))
        for (ox, oy) in candidates {
            let cx = target.x + ox, cy = target.y + oy
            if cx >= margin && cx <= 1 - margin && cy >= margin && cy <= 1 - margin {
                return CGPoint(x: cx, y: cy)
            }
        }
        return CGPoint(
            x: min(1 - margin, max(margin, target.x + (target.x < 0.5 ? dxNorm : -dxNorm))),
            y: min(1 - margin, max(margin, target.y))
        )
    }

    private func handleDrag(_ v: DragGesture.Value, item: ImageItem, photo: CGRect) {
        if dragMode == nil {
            if NSEvent.modifierFlags.contains(.option) {
                dragMode = .pan(viewer.offset)
                NSCursor.closedHand.set()
            } else {
                let start = v.startLocation
                let longEdge = max(photo.width, photo.height)
                // 1. Check if grabbing the selected clone spot's source handle
                if model.showHealPins, let selID = model.selectedHealSpotID,
                   let sel = item.params.healSpots.first(where: { $0.id == selID }),
                   sel.mode == .clone {
                    let sPt = screenPoint(sel.source, in: photo)
                    let hitR = max(14, sel.radius * longEdge)
                    if hypot(start.x - sPt.x, start.y - sPt.y) <= hitR {
                        dragMode = .source(selID)
                    }
                }
                // 2. Check if grabbing any existing spot's target handle
                if dragMode == nil && model.showHealPins {
                    for spot in item.params.healSpots.reversed() {
                        let tPt = screenPoint(spot.target, in: photo)
                        let hitR = max(14, spot.radius * longEdge)
                        if hypot(start.x - tPt.x, start.y - tPt.y) <= hitR {
                            model.selectedHealSpotID = spot.id
                            syncControls(to: spot)
                            dragMode = .target(spot.id)
                            break
                        }
                    }
                }
                // 3. Otherwise place a new spot at the clicked location
                if dragMode == nil {
                    let tNorm = normPoint(start, in: photo)
                    let sNorm = autoSource(for: tNorm, radius: model.healRadius, photo: photo)
                    let newSpot = HealSpot(
                        mode: model.healMode,
                        target: tNorm,
                        source: sNorm,
                        radius: model.healRadius,
                        feather: model.healFeather,
                        opacity: model.healOpacity
                    )
                    model.mutate { $0.healSpots.append(newSpot) }
                    model.selectedHealSpotID = newSpot.id
                    dragMode = .target(newSpot.id)
                }
            }
        }

        switch dragMode {
        case .pan(let startOffset):
            viewer.offset = CGSize(width: startOffset.width + v.translation.width,
                                   height: startOffset.height + v.translation.height)
            viewer.clamp()
        case .target(let id):
            guard hypot(v.translation.width, v.translation.height) > 2 else { return }
            let n = normPoint(v.location, in: photo)
            model.mutate(coalesce: "heal.target.\(id)") { p in
                if let idx = p.healSpots.firstIndex(where: { $0.id == id }) {
                    p.healSpots[idx].target = n
                    if p.healSpots[idx].mode == .heal {
                        p.healSpots[idx].source = autoSource(for: n, radius: p.healSpots[idx].radius, photo: photo)
                    }
                }
            }
        case .source(let id):
            let n = normPoint(v.location, in: photo)
            model.mutate(coalesce: "heal.source.\(id)") { p in
                if let idx = p.healSpots.firstIndex(where: { $0.id == id }) {
                    p.healSpots[idx].source = n
                }
            }
        case nil:
            break
        }
    }

    private func syncControls(to spot: HealSpot) {
        model.healMode = spot.mode
        model.healRadius = spot.radius
        model.healFeather = spot.feather
        model.healOpacity = spot.opacity
    }

    private func installMonitor() {
        removeMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .otherMouseDragged, .flagsChanged, .keyDown]) { e in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                if e.type == .flagsChanged {
                    optionDown = e.modifierFlags.contains(.option)
                    updateCursor()
                    return false
                }
                if e.type == .keyDown {
                    guard !(NSApp?.keyWindow?.firstResponder is NSText) else { return false }
                    let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
                    if mods.isEmpty {
                        switch e.keyCode {
                        case 51, 117: // Backspace / Forward Delete
                            if model.selectedHealSpotID != nil {
                                model.deleteSelectedHealSpot()
                                return true
                            }
                        case 33: // [
                            let r = max(0.003, model.healRadius * 0.85)
                            model.healRadius = r
                            if let id = model.selectedHealSpotID {
                                model.mutate(coalesce: "heal.radius.\(id)") { p in
                                    if let i = p.healSpots.firstIndex(where: { $0.id == id }) { p.healSpots[i].radius = r }
                                }
                            }
                            return true
                        case 30: // ]
                            let r = min(0.15, model.healRadius * 1.18)
                            model.healRadius = r
                            if let id = model.selectedHealSpotID {
                                model.mutate(coalesce: "heal.radius.\(id)") { p in
                                    if let i = p.healSpots.firstIndex(where: { $0.id == id }) { p.healSpots[i].radius = r }
                                }
                            }
                            return true
                        default: break
                        }
                    }
                    return false
                }
                guard hovering else { return false }
                let winH = e.window?.contentView?.bounds.height ?? 0
                let pt = CGPoint(x: e.locationInWindow.x - viewer.frame.midX,
                                 y: (winH - e.locationInWindow.y) - viewer.frame.midY)
                switch e.type {
                case .scrollWheel:
                    if e.modifierFlags.contains(.command) || !e.hasPreciseScrollingDeltas {
                        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1
                        viewer.zoom(by: exp(dy), at: pt)
                    } else if viewer.scale > 1 {
                        viewer.pan(e.scrollingDeltaX, e.scrollingDeltaY)
                    }
                    return true
                case .magnify:
                    viewer.zoom(by: 1 + e.magnification, at: pt)
                    return true
                case .otherMouseDragged:
                    viewer.pan(e.deltaX, e.deltaY)
                    return true
                default:
                    return false
                }
            }
            return consumed ? nil : e
        }
    }

    private func removeMonitor() {
        if let m = eventMonitor { NSEvent.removeMonitor(m); eventMonitor = nil }
    }
}
