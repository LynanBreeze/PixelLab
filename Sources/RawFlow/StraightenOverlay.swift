import AppKit
import SwiftUI

/// Pure geometry helper for the 2-point straighten line tool.
/// Coordinates are in screen space (top-left origin, y down) with 1:1 aspect ratio.
enum StraightenLine {
    enum Axis: Sendable, Equatable {
        case horizontal
        case vertical
    }

    struct Result: Sendable, Equatable {
        let axis: Axis
        let deltaDegrees: Double
    }

    /// Computes the Core Image rotation delta (CCW positive, matching `Params.straighten`)
    /// required to make the segment `a -> b` perfectly horizontal or vertical,
    /// and returns the clamped cumulative straighten angle.
    static func compute(from a: CGPoint, to b: CGPoint, currentAngle: Double = 0, limit: Double = 15) -> (result: Result, newAngle: Double)? {
        var dx = Double(b.x - a.x)
        var dy = Double(b.y - a.y)
        guard hypot(dx, dy) >= 6 else { return nil }

        let axis: Axis
        let deltaRad: Double
        if abs(dx) >= abs(dy) {
            axis = .horizontal
            if dx < 0 { dx = -dx; dy = -dy }
            deltaRad = atan2(dy, dx)
        } else {
            axis = .vertical
            if dy < 0 { dx = -dx; dy = -dy }
            deltaRad = -atan2(dx, dy)
        }
        let deltaDeg = deltaRad * 180.0 / .pi
        let clamped = min(limit, max(-limit, currentAngle + deltaDeg))
        return (Result(axis: axis, deltaDegrees: deltaDeg), clamped)
    }
}

/// Interactive 2-point straighten overlay: supports both click-drag (A -> B)
/// and click-then-click (click A, move, click B) to define a horizontal or vertical reference line.
struct StraightenOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer
    /// Normalized anchor A in `[0, 1]²` photo coordinates so it stays locked while zooming/panning.
    @State private var anchorANorm: CGPoint?
    @State private var dragEnd: CGPoint?
    @State private var hoverPoint: CGPoint?
    @State private var isDragging = false
    @State private var panStartOffset: CGSize?
    @State private var hovering = false
    @State private var optionDown = false
    @State private var savedZoom: (scale: CGFloat, offset: CGSize)?
    @State private var eventMonitor: Any?

    var body: some View {
        if model.straightenLineEditing, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let w = f.width * viewer.scale, h = f.height * viewer.scale
            let photo = CGRect(x: viewer.frame.midX + viewer.offset.width - w / 2,
                               y: viewer.frame.midY + viewer.offset.height - h / 2,
                               width: w, height: h)
            let hitRect = photo.intersection(viewer.frame)
            let anchorA = anchorANorm.map { screenPoint($0, in: photo) }
            let activeEnd = panStartOffset == nil ? (isDragging ? dragEnd : hoverPoint) : nil
            let previewCalc: (result: StraightenLine.Result, newAngle: Double)? = {
                guard let a = anchorA, let b = activeEnd else { return nil }
                return StraightenLine.compute(from: a, to: b, currentAngle: item.params.straighten)
            }()

            ZStack {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: max(1, hitRect.width), height: max(1, hitRect.height))
                    .position(x: hitRect.midX, y: hitRect.midY)
                    .onContinuousHover(coordinateSpace: .named("root")) { phase in
                        switch phase {
                        case .active(let pt):
                            hovering = true
                            hoverPoint = clamp(pt, to: photo)
                            updateCursor()
                        case .ended:
                            hovering = false
                            hoverPoint = nil
                            NSCursor.arrow.set()
                        }
                    }
                    .gesture(lineGesture(photo, item: item))

                if let a = anchorA {
                    lineView(from: a, to: activeEnd, calc: previewCalc?.result, photo: photo, clip: hitRect)
                }
                if let pt = activeEnd, let cg = item.fullResPreview ?? item.preview {
                    loupeView(cg: cg, item: item, at: pt, anchorA: anchorA, photo: photo, calc: previewCalc?.result)
                }
                hudBadge(photo: viewer.frame, calc: previewCalc?.result, hasAnchor: anchorA != nil)
            }
            .onAppear {
                savedZoom = (viewer.scale, viewer.offset)
                installMonitor()
            }
            .onDisappear {
                removeMonitor()
                anchorANorm = nil; dragEnd = nil; hoverPoint = nil
                isDragging = false; panStartOffset = nil; hovering = false; optionDown = false
                NSCursor.arrow.set()
                if let saved = savedZoom {
                    savedZoom = nil
                    withAnimation(.smooth) {
                        if model.cropEditing || model.perspectiveEditing {
                            viewer.reset()
                        } else {
                            viewer.scale = saved.scale
                            viewer.offset = saved.offset
                            viewer.clamp()
                        }
                    }
                }
            }
        }
    }

    private func clamp(_ p: CGPoint, to r: CGRect) -> CGPoint {
        CGPoint(x: min(r.maxX, max(r.minX, p.x)), y: min(r.maxY, max(r.minY, p.y)))
    }

    private func screenPoint(_ n: CGPoint, in photo: CGRect) -> CGPoint {
        CGPoint(x: photo.minX + n.x * photo.width, y: photo.minY + n.y * photo.height)
    }

    private func normPoint(_ p: CGPoint, in photo: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (p.x - photo.minX) / max(1, photo.width))),
                y: min(1, max(0, (p.y - photo.minY) / max(1, photo.height))))
    }

    private func updateCursor() {
        if panStartOffset != nil { NSCursor.closedHand.set() }
        else if optionDown { NSCursor.openHand.set() }
        else if hovering { NSCursor.crosshair.set() }
        else { NSCursor.arrow.set() }
    }

    private func lineGesture(_ photo: CGRect, item: ImageItem) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("root"))
            .onChanged { v in
                if panStartOffset == nil && !isDragging && NSEvent.modifierFlags.contains(.option) {
                    panStartOffset = viewer.offset
                    updateCursor()
                }
                if let startOffset = panStartOffset {
                    viewer.offset = CGSize(width: startOffset.width + v.translation.width,
                                           height: startOffset.height + v.translation.height)
                    viewer.clamp()
                    return
                }
                let start = clamp(v.startLocation, to: photo)
                let cur = clamp(v.location, to: photo)
                let dist = hypot(cur.x - start.x, cur.y - start.y)
                if dist >= 6 {
                    if !isDragging {
                        anchorANorm = normPoint(start, in: photo)
                        isDragging = true
                    }
                    dragEnd = cur
                }
            }
            .onEnded { v in
                if panStartOffset != nil {
                    panStartOffset = nil
                    updateCursor()
                    return
                }
                let cur = clamp(v.location, to: photo)
                if isDragging, let aNorm = anchorANorm {
                    isDragging = false
                    dragEnd = nil
                    applyLine(from: screenPoint(aNorm, in: photo), to: cur, item: item)
                } else if let aNorm = anchorANorm {
                    applyLine(from: screenPoint(aNorm, in: photo), to: cur, item: item)
                } else {
                    anchorANorm = normPoint(cur, in: photo)
                    hoverPoint = cur
                }
            }
    }

    private func applyLine(from a: CGPoint, to b: CGPoint, item: ImageItem) {
        guard let computed = StraightenLine.compute(from: a, to: b, currentAngle: item.params.straighten) else {
            return
        }
        anchorANorm = nil
        dragEnd = nil
        isDragging = false
        model.mutateItem(item) { $0.straighten = computed.newAngle }
        withAnimation(.smooth) { model.transformTool = .crop }
    }

    @ViewBuilder
    private func lineView(from a: CGPoint, to b: CGPoint?, calc: StraightenLine.Result?,
                          photo: CGRect, clip: CGRect) -> some View {
        let color: Color = calc?.axis == .vertical
            ? Color(red: 1, green: 0.8, blue: 0.2)
            : Color(red: 0.3, green: 0.85, blue: 1)

        if let b, let calc {
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            let span = max(photo.width, photo.height)
            // Faint true horizontal/vertical reference dashed line through midpoint
            Path { p in
                if calc.axis == .horizontal {
                    p.move(to: CGPoint(x: mid.x - span, y: mid.y))
                    p.addLine(to: CGPoint(x: mid.x + span, y: mid.y))
                } else {
                    p.move(to: CGPoint(x: mid.x, y: mid.y - span))
                    p.addLine(to: CGPoint(x: mid.x, y: mid.y + span))
                }
            }
            .stroke(Color.white.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            .clipShape(Rectangle().path(in: clip))
            .allowsHitTesting(false)

            Path { p in p.move(to: a); p.addLine(to: b) }
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .shadow(color: .black.opacity(0.65), radius: 2)
                .clipShape(Rectangle().path(in: clip))
                .allowsHitTesting(false)

            endpointDot(at: b, color: color)
        }
        if clip.contains(a) {
            endpointDot(at: a, color: color)
        }
    }

    private func endpointDot(at pt: CGPoint, color: Color) -> some View {
        Circle().fill(color).frame(width: 11, height: 11)
            .overlay(Circle().stroke(.black.opacity(0.55), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 2)
            .position(pt)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func loupeView(cg: CGImage, item: ImageItem, at pt: CGPoint, anchorA: CGPoint?,
                           photo: CGRect, calc: StraightenLine.Result?) -> some View {
        let diameter: CGFloat = 128
        let zoom: CGFloat = max(2.0, min(4.0, 8.0 / max(1, viewer.scale)))
        let liveAngle = item.previewSkip.contains(.straighten) ? item.params.straighten : 0
        let liveScale: CGFloat = {
            guard abs(liveAngle) > 0.001, photo.width > 0, photo.height > 0 else { return 1 }
            let a = abs(liveAngle) * .pi / 180
            let c = cos(a), s = sin(a)
            return max((photo.width * c + photo.height * s) / photo.width,
                       (photo.width * s + photo.height * c) / photo.height)
        }()
        let dx = pt.x - photo.midX
        let dy = pt.y - photo.midY

        // Offset loupe diagonally away from the cursor; flip inside viewer.frame near edges.
        let gap: CGFloat = 86
        let preferRight = pt.x + gap + diameter / 2 <= viewer.frame.maxX
        let preferUp = pt.y - gap - diameter / 2 >= viewer.frame.minY
        let lx = preferRight ? pt.x + gap : pt.x - gap
        let ly = preferUp ? pt.y - gap : pt.y + gap

        let accent: Color = {
            guard let calc else { return .white }
            return calc.axis == .vertical ? Color(red: 1, green: 0.8, blue: 0.2) : Color(red: 0.3, green: 0.85, blue: 1)
        }()

        ZStack {
            Color(white: 0.1)
                .overlay {
                    Image(decorative: cg, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: photo.width, height: photo.height)
                        .scaleEffect(liveScale)
                        .rotationEffect(.degrees(-liveAngle))
                        .offset(x: -dx, y: -dy)
                        .scaleEffect(zoom)
                }

            // Magnified placed anchor point & connecting line inside the loupe
            if let a = anchorA {
                let m = diameter / 2
                let ax = m + (a.x - pt.x) * zoom
                let ay = m + (a.y - pt.y) * zoom
                let lineColor: Color = calc?.axis == .vertical
                    ? Color(red: 1, green: 0.8, blue: 0.2)
                    : Color(red: 0.3, green: 0.85, blue: 1)
                if hypot(ax - m, ay - m) >= 1 {
                    Path { p in
                        p.move(to: CGPoint(x: ax, y: ay))
                        p.addLine(to: CGPoint(x: m, y: m))
                    }
                    .stroke(lineColor.opacity(0.9), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .shadow(color: .black.opacity(0.75), radius: 1.5)
                }
                Circle().fill(lineColor).frame(width: 9, height: 9)
                    .overlay(Circle().stroke(.black.opacity(0.65), lineWidth: 1))
                    .shadow(color: .black.opacity(0.6), radius: 1.5)
                    .position(x: ax, y: ay)
            }

            // Fine precision crosshair with open center dot
            Path { p in
                let m = diameter / 2, g: CGFloat = 5
                p.move(to: CGPoint(x: 0, y: m)); p.addLine(to: CGPoint(x: m - g, y: m))
                p.move(to: CGPoint(x: m + g, y: m)); p.addLine(to: CGPoint(x: diameter, y: m))
                p.move(to: CGPoint(x: m, y: 0)); p.addLine(to: CGPoint(x: m, y: m - g))
                p.move(to: CGPoint(x: m, y: m + g)); p.addLine(to: CGPoint(x: m, y: diameter))
            }
            .stroke(accent.opacity(0.85), lineWidth: 1)
            .shadow(color: .black.opacity(0.8), radius: 1)

            Circle().fill(accent).frame(width: 3, height: 3)
                .shadow(color: .black.opacity(0.85), radius: 1)
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 2))
        .overlay(Circle().stroke(.black.opacity(0.55), lineWidth: 0.75).padding(-1))
        .shadow(color: .black.opacity(0.55), radius: 8, y: 3)
        .position(x: lx, y: ly)
        .allowsHitTesting(false)
    }

    private func hudBadge(photo: CGRect, calc: StraightenLine.Result?, hasAnchor: Bool) -> some View {
        let text: String = {
            if let calc {
                let axisLabel = calc.axis == .horizontal ? L("水平") : L("竖直")
                return String(format: "%@ %+.1f°", axisLabel, calc.deltaDegrees)
            }
            return hasAnchor ? L("点击第二个点完成拉直") : L("点击或拖动两个点以定义水平 / 竖直线")
        }()
        return Text(text)
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.black.opacity(0.72), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.75))
            .position(x: photo.midX, y: max(photo.minY + 24, photo.minY + 18))
            .allowsHitTesting(false)
    }

    private func installMonitor() {
        removeMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .otherMouseDragged, .flagsChanged]) { e in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                if e.type == .flagsChanged {
                    optionDown = e.modifierFlags.contains(.option)
                    updateCursor()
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
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
    }
}
