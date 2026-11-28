import SwiftUI

/// Guide lines over the live-corrected preview. Guides are stored in the
/// uncorrected frame and drawn through the current correction, so they sit
/// on the same edges after the image warps. Drag on empty photo area to
/// draw a guide (up to 4), drag an endpoint to adjust, double-click to delete.
struct PerspectiveOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer
    @State private var draft: GuideLine?
    /// Correction frozen at drag start, so the mapping doesn't shift under the cursor.
    @State private var dragFrame: Perspective.Frame??

    var body: some View {
        if model.perspectiveEditing, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let photo = CGRect(x: viewer.frame.midX - f.width / 2, y: viewer.frame.midY - f.height / 2,
                               width: f.width, height: f.height)
            let guides = item.params.guides
            let fr = currentFrame(guides)
            ZStack {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: photo.width, height: photo.height)
                    .position(x: photo.midX, y: photo.midY)
                    .gesture(drawGesture(photo, count: guides.count, frame: fr))

                ForEach(Array(guides.enumerated()), id: \.offset) { i, g in
                    line(display(g, fr), photo, index: i)
                }
                if let d = draft { line(d, photo, index: nil) }
            }
        }
    }

    func currentFrame(_ guides: [GuideLine]) -> Perspective.Frame? {
        let s = viewer.imageSize
        return Perspective.frame(guides, w: max(1, s.width), h: max(1, s.height))
    }

    /// Stored (uncorrected) guide → what is on screen now.
    func display(_ g: GuideLine, _ f: Perspective.Frame?) -> GuideLine {
        guard let f else { return g }
        return GuideLine(a: Perspective.forward(g.a, f), b: Perspective.forward(g.b, f), vertical: g.vertical)
    }

    /// Screen (corrected) point → stored (uncorrected) point.
    func toSource(_ p: CGPoint, _ f: Perspective.Frame?) -> CGPoint {
        guard let f else { return p }
        let q = Perspective.inverse(p, f)
        return CGPoint(x: min(1, max(0, q.x)), y: min(1, max(0, q.y)))
    }

    func point(_ p: CGPoint, _ photo: CGRect) -> CGPoint {
        CGPoint(x: photo.minX + p.x * photo.width, y: photo.minY + p.y * photo.height)
    }

    func norm(_ p: CGPoint, _ photo: CGRect) -> CGPoint {
        CGPoint(x: min(1, max(0, (p.x - photo.minX) / photo.width)),
                y: min(1, max(0, (p.y - photo.minY) / photo.height)))
    }

    func guide(_ a: CGPoint, _ b: CGPoint, _ photo: CGRect) -> GuideLine {
        GuideLine(a: a, b: b, vertical: GuideLine.classify(a, b, aspect: photo.width / max(1, photo.height)))
    }

    @ViewBuilder
    func line(_ g: GuideLine, _ photo: CGRect, index: Int?) -> some View {
        let a = point(g.a, photo), b = point(g.b, photo)
        let color: Color = g.vertical ? Color(red: 1, green: 0.8, blue: 0.2) : Color(red: 0.3, green: 0.85, blue: 1)
        // Faint extension across the photo makes convergence easy to judge.
        Path { p in
            let dx = b.x - a.x, dy = b.y - a.y
            p.move(to: CGPoint(x: a.x - dx * 4, y: a.y - dy * 4))
            p.addLine(to: CGPoint(x: b.x + dx * 4, y: b.y + dy * 4))
        }
        .stroke(color.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        .clipShape(Rectangle().path(in: photo))
        .allowsHitTesting(false)

        Path { p in p.move(to: a); p.addLine(to: b) }
            .stroke(color, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            .shadow(color: .black.opacity(0.6), radius: 2)
            .contentShape(Path { p in p.move(to: a); p.addLine(to: b) }
                .strokedPath(StrokeStyle(lineWidth: 14)))
            .onTapGesture(count: 2) { if let index { delete(index) } }
            .allowsHitTesting(index != nil)

        if let index {
            ForEach(0..<2, id: \.self) { end in
                Circle().fill(color).frame(width: 12, height: 12)
                    .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
                    .frame(width: 26, height: 26).contentShape(Circle())
                    .position(end == 0 ? a : b)
                    .gesture(endpointGesture(index, end, photo))
                    .onTapGesture(count: 2) { delete(index) }
            }
        }
    }

    func drawGesture(_ photo: CGRect, count: Int, frame: Perspective.Frame?) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("root"))
            .onChanged { v in
                guard count < 4 else { return }
                draft = guide(norm(v.startLocation, photo), norm(v.location, photo), photo)
            }
            .onEnded { _ in
                defer { draft = nil }
                guard let d = draft, hypot(d.b.x - d.a.x, d.b.y - d.a.y) > 0.03 else { return }
                let g = GuideLine(a: toSource(d.a, frame), b: toSource(d.b, frame), vertical: d.vertical)
                model.mutate { $0.guides.append(g) }
            }
    }

    /// The other guides define the frame used while dragging, so the moved
    /// endpoint follows the cursor even though the correction changes.
    func endpointGesture(_ i: Int, _ end: Int, _ photo: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 1, coordinateSpace: .named("root"))
            .onChanged { v in
                guard let item = model.primarySelection, i < item.params.guides.count else { return }
                let guides = item.params.guides
                if dragFrame == nil { dragFrame = .some(currentFrame(guides)) }
                let f = dragFrame ?? nil
                var shown = display(guides[i], f)
                let p = norm(v.location, photo)
                if end == 0 { shown.a = p } else { shown.b = p }
                shown = guide(shown.a, shown.b, photo)
                let g = GuideLine(a: toSource(shown.a, f), b: toSource(shown.b, f), vertical: shown.vertical)
                model.mutate(coalesce: "guide\(i)") { $0.guides[i] = g }
            }
            .onEnded { _ in dragFrame = nil }
    }

    func delete(_ i: Int) {
        model.mutate { if i < $0.guides.count { $0.guides.remove(at: i) } }
    }
}
