import SwiftUI

/// Crop box drawn over the full (uncropped) preview while the transform
/// panel is open. Drag corners/edges to resize, drag inside to move.
/// A fixed aspect ratio is kept while resizing from corners.
struct CropOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer
    @State private var start: CGRect?

    enum Part { case move, tl, tr, bl, br, l, r, t, b }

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
                Canvas { ctx, _ in
                    var dim = Path(); dim.addRect(photo); dim.addRect(box)
                    ctx.fill(dim, with: .color(.black.opacity(0.55)), style: FillStyle(eoFill: true))
                    var thirds = Path()
                    for i in 1...2 {
                        let x = box.minX + box.width * CGFloat(i) / 3, y = box.minY + box.height * CGFloat(i) / 3
                        thirds.move(to: CGPoint(x: x, y: box.minY)); thirds.addLine(to: CGPoint(x: x, y: box.maxY))
                        thirds.move(to: CGPoint(x: box.minX, y: y)); thirds.addLine(to: CGPoint(x: box.maxX, y: y))
                    }
                    ctx.stroke(thirds, with: .color(.white.opacity(0.35)), lineWidth: 0.5)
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

                edge(.l, CGPoint(x: box.minX, y: box.midY), CGSize(width: 20, height: max(0, box.height - 44)), photo)
                edge(.r, CGPoint(x: box.maxX, y: box.midY), CGSize(width: 20, height: max(0, box.height - 44)), photo)
                edge(.t, CGPoint(x: box.midX, y: box.minY), CGSize(width: max(0, box.width - 44), height: 20), photo)
                edge(.b, CGPoint(x: box.midX, y: box.maxY), CGSize(width: max(0, box.width - 44), height: 20), photo)
                corner(.tl, CGPoint(x: box.minX, y: box.minY), photo)
                corner(.tr, CGPoint(x: box.maxX, y: box.minY), photo)
                corner(.bl, CGPoint(x: box.minX, y: box.maxY), photo)
                corner(.br, CGPoint(x: box.maxX, y: box.maxY), photo)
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
            .frame(width: 32, height: 32)
            .position(at)
            .gesture(drag(part, photo))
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
