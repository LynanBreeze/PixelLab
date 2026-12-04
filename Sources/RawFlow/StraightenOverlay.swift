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
    @State private var anchorA: CGPoint?
    @State private var dragEnd: CGPoint?
    @State private var hoverPoint: CGPoint?
    @State private var isDragging = false

    var body: some View {
        if model.straightenLineEditing, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let photo = CGRect(x: viewer.frame.midX - f.width / 2, y: viewer.frame.midY - f.height / 2,
                               width: f.width, height: f.height)
            let activeEnd = isDragging ? dragEnd : hoverPoint
            let previewCalc: (result: StraightenLine.Result, newAngle: Double)? = {
                guard let a = anchorA, let b = activeEnd else { return nil }
                return StraightenLine.compute(from: a, to: b, currentAngle: item.params.straighten)
            }()

            ZStack {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: photo.width, height: photo.height)
                    .position(x: photo.midX, y: photo.midY)
                    .onContinuousHover(coordinateSpace: .named("root")) { phase in
                        switch phase {
                        case .active(let pt):
                            hoverPoint = clamp(pt, to: photo)
                            NSCursor.crosshair.set()
                        case .ended:
                            hoverPoint = nil
                            NSCursor.arrow.set()
                        }
                    }
                    .gesture(lineGesture(photo, item: item))

                if let a = anchorA {
                    lineView(from: a, to: activeEnd, calc: previewCalc?.result, photo: photo)
                }
                if let pt = activeEnd, let cg = item.preview {
                    loupeView(cg: cg, item: item, at: pt, photo: photo, calc: previewCalc?.result)
                }
                hudBadge(photo: photo, calc: previewCalc?.result, hasAnchor: anchorA != nil)
            }
            .onDisappear {
                anchorA = nil; dragEnd = nil; hoverPoint = nil; isDragging = false
                NSCursor.arrow.set()
            }
        }
    }

    private func clamp(_ p: CGPoint, to r: CGRect) -> CGPoint {
        CGPoint(x: min(r.maxX, max(r.minX, p.x)), y: min(r.maxY, max(r.minY, p.y)))
    }

    private func lineGesture(_ photo: CGRect, item: ImageItem) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("root"))
            .onChanged { v in
                let start = clamp(v.startLocation, to: photo)
                let cur = clamp(v.location, to: photo)
                let dist = hypot(cur.x - start.x, cur.y - start.y)
                if dist >= 6 {
                    if !isDragging {
                        anchorA = start
                        isDragging = true
                    }
                    dragEnd = cur
                }
            }
            .onEnded { v in
                let cur = clamp(v.location, to: photo)
                if isDragging, let a = anchorA {
                    isDragging = false
                    dragEnd = nil
                    applyLine(from: a, to: cur, item: item)
                } else if let a = anchorA {
                    // Second click completes the 2-point line
                    applyLine(from: a, to: cur, item: item)
                } else {
                    // First click places anchor A
                    anchorA = cur
                    hoverPoint = cur
                }
            }
    }

    private func applyLine(from a: CGPoint, to b: CGPoint, item: ImageItem) {
        guard let computed = StraightenLine.compute(from: a, to: b, currentAngle: item.params.straighten) else {
            return
        }
        anchorA = nil
        dragEnd = nil
        isDragging = false
        model.mutateItem(item) { $0.straighten = computed.newAngle }
        withAnimation(.smooth) { model.transformTool = .crop }
    }

    @ViewBuilder
    private func lineView(from a: CGPoint, to b: CGPoint?, calc: StraightenLine.Result?, photo: CGRect) -> some View {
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
            .clipShape(Rectangle().path(in: photo))
            .allowsHitTesting(false)

            Path { p in p.move(to: a); p.addLine(to: b) }
                .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .shadow(color: .black.opacity(0.65), radius: 2)
                .allowsHitTesting(false)

            endpointDot(at: b, color: color)
        }
        endpointDot(at: a, color: color)
    }

    private func endpointDot(at pt: CGPoint, color: Color) -> some View {
        Circle().fill(color).frame(width: 11, height: 11)
            .overlay(Circle().stroke(.black.opacity(0.55), lineWidth: 1))
            .shadow(color: .black.opacity(0.45), radius: 2)
            .position(pt)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func loupeView(cg: CGImage, item: ImageItem, at pt: CGPoint,
                           photo: CGRect, calc: StraightenLine.Result?) -> some View {
        let diameter: CGFloat = 128
        let zoom: CGFloat = 4.0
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
            Image(decorative: cg, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: photo.width, height: photo.height)
                .scaleEffect(liveScale)
                .rotationEffect(.degrees(-liveAngle))
                .offset(x: -dx, y: -dy)
                .scaleEffect(zoom)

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
        .background(Color(white: 0.1))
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
}
