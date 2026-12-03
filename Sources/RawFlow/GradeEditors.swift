import SwiftUI

// MARK: shared pieces

struct SectionHeader: View {
    @Environment(AppModel.self) var model
    let title: String
    let icon: String
    var dropper: DropperGroup? = nil
    var reset: (() -> Void)?
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Spacer()
            if let dropper {
                let on = model.dropperGroup == dropper
                Button { model.toggleDropper(dropper) } label: {
                    Image(systemName: on ? "eyedropper.full" : "eyedropper")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 22, height: 22)
                        .background(on ? Color.accentColor.opacity(0.5) : .clear, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain).foregroundStyle(on ? .primary : .secondary)
                .help(L("吸管：在照片上取色调整"))
            }
            if let reset {
                Button(action: reset) { ResetGlyph() }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help(L("恢复本组全部默认值"))
            }
        }
    }
}

/// Shared by group headers and slider rows so the two line up exactly.
struct ResetGlyph: View {
    var body: some View {
        Image(systemName: "arrow.counterclockwise").font(.system(size: 11, weight: .medium))
            .frame(width: 18, height: 22).contentShape(Rectangle())
    }
}

struct ChannelPicker: View {
    @Binding var channel: Channel
    var body: some View {
        Picker("", selection: $channel) {
            ForEach(Channel.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden()
    }
}

struct HistogramShape: Shape {
    let bins: [Float]
    func path(in r: CGRect) -> Path {
        var p = Path()
        guard bins.count > 1 else { return p }
        // Ignore the clipped end bins when scaling so they don't flatten the rest.
        let peak = max(1, bins.dropFirst().dropLast().max() ?? 1)
        p.move(to: CGPoint(x: r.minX, y: r.maxY))
        for (i, v) in bins.enumerated() {
            let x = r.minX + r.width * CGFloat(i) / CGFloat(bins.count - 1)
            p.addLine(to: CGPoint(x: x, y: r.maxY - r.height * CGFloat(min(1, v / peak))))
        }
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        p.closeSubpath()
        return p
    }
}

struct HistogramView: View {
    let histogram: Histogram?
    let channel: Channel
    var body: some View {
        ZStack {
            if let h = histogram {
                if channel == .rgb {
                    HistogramShape(bins: h.l).fill(.white.opacity(0.22))
                    HistogramShape(bins: h.r).fill(.red.opacity(0.28))
                    HistogramShape(bins: h.g).fill(.green.opacity(0.24))
                    HistogramShape(bins: h.b).fill(.blue.opacity(0.3))
                } else {
                    HistogramShape(bins: [h.r, h.g, h.b][channel.rawValue - 1])
                        .fill(channelColor(channel).opacity(0.35))
                }
            }
        }
        .blendMode(.plusLighter)
    }
}

func channelColor(_ c: Channel) -> Color { [Color.white, .red, .green, .blue][c.rawValue] }

// MARK: Curves

struct CurvesEditor: View {
    @Environment(AppModel.self) var model
    @State private var dragIndex: Int?
    var channel: Channel { model.curveChannel }
    var channelBinding: Binding<Channel> {
        Binding(get: { model.curveChannel }, set: { c in
            model.curveChannel = c
            if model.dropperGroup == .curves { model.dropper = .curve(c) }
        })
    }

    static let hdrSplit = 1.0 / Grading.hdrMaxCurve
    var isHDR: Bool { model.primarySelection?.params.hdr == true }
    var maxCurveVal: Double { isHDR ? Grading.hdrMaxCurve : 1.0 }
    var headroomEV: Double { model.primarySelection?.params.hdrHeadroom ?? 2.0 }

    var rawPoints: [CurvePoint] { model.primarySelection?.params.grade.curves[channel.rawValue] ?? CurvePoint.identity }
    var points: [CurvePoint] {
        if isHDR && rawPoints == CurvePoint.identity {
            return [CurvePoint(x: 0, y: 0), CurvePoint(x: Grading.hdrMaxCurve, y: Grading.hdrMaxCurve)]
        }
        return rawPoints
    }

    func toPlot(_ v: Double) -> Double {
        min(1, max(0, v / maxCurveVal))
    }

    func fromPlot(_ t: Double) -> Double {
        min(1, max(0, t)) * maxCurveVal
    }

    func write(_ pts: [CurvePoint]) {
        let normalized: [CurvePoint]
        if pts.count == 2,
           abs(pts[0].x) < 1e-4, abs(pts[0].y) < 1e-4,
           abs(pts[1].x - Grading.hdrMaxCurve) < 1e-4, abs(pts[1].y - Grading.hdrMaxCurve) < 1e-4 {
            normalized = CurvePoint.identity
        } else {
            normalized = pts
        }
        let ch = channel.rawValue
        model.mutate(coalesce: "curve\(ch)") { $0.grade.curves[ch] = normalized }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L("曲线"), icon: "point.bottomleft.forward.to.point.topright.scurvepath", dropper: .curves) {
                model.mutate { $0.grade.curves = Array(repeating: CurvePoint.identity, count: 4) }
            }
            ChannelPicker(channel: channelBinding)
            GeometryReader { geo in
                // The plot sits inside a margin so the end points (on the
                // corners and edges) are fully inside the hit area.
                let size = CGSize(width: geo.size.width - 2 * Self.inset,
                                  height: geo.size.height - 2 * Self.inset)
                let shownPoints = Array(points.enumerated()).filter { isHDR || $0.element.x <= 1.001 }
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.25))
                    Group {
                        grid(size)
                        if isHDR { hdrBackdrop(size) }
                        HistogramView(histogram: isHDR ? model.primarySelection?.histogram : model.primarySelection?.histogram?.sdrOnly,
                                      channel: channel)
                        curvePath(size).stroke(channelColor(channel).opacity(0.9), lineWidth: 1.5)
                        ForEach(shownPoints, id: \.offset) { i, p in
                            Circle().fill(p.x > 1.001 || p.y > 1.001 ? Color.cyan : .white).frame(width: 10, height: 10)
                                .overlay(Circle().stroke(.black.opacity(0.4), lineWidth: 0.5))
                                .scaleEffect(dragIndex == i ? 1.3 : 1)
                                .position(x: toPlot(p.x) * size.width, y: (1 - toPlot(p.y)) * size.height)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                }
                .contentShape(Rectangle())
                .gesture(drag(size))
                .simultaneousGesture(
                    SpatialTapGesture(count: 2).onEnded { removeNear(local($0.location), size) }
                        .exclusively(before: SpatialTapGesture(count: 1).onEnded { addPoint(local($0.location), size) }))
            }
            .aspectRatio(1, contentMode: .fit)
            Text(L("点击曲线添加控制点，拖动调整，双击控制点删除")).font(.caption).foregroundStyle(.tertiary)
        }
    }

    func grid(_ s: CGSize) -> some View {
        Path { p in
            let steps = isHDR ? 6 : 4
            for i in 1..<steps {
                let x = s.width * CGFloat(i) / CGFloat(steps), y = s.height * CGFloat(i) / CGFloat(steps)
                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: s.height))
                p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y))
            }
        }
        .stroke(.white.opacity(0.08), lineWidth: 0.5)
    }

    func hdrBackdrop(_ s: CGSize) -> some View {
        Canvas { c, size in
            let splitX = size.width * Self.hdrSplit
            let splitY = size.height * (1 - Self.hdrSplit)

            // L-shaped HDR region (input > 1.0 or output > 1.0)
            var hdrRegion = Path()
            hdrRegion.addRect(CGRect(origin: .zero, size: size))
            hdrRegion.addRect(CGRect(x: 0, y: splitY, width: splitX, height: size.height - splitY))
            c.fill(hdrRegion, with: .color(.cyan.opacity(0.07)), style: FillStyle(eoFill: true))

            var sdrBounds = Path()
            sdrBounds.move(to: CGPoint(x: splitX, y: 0)); sdrBounds.addLine(to: CGPoint(x: splitX, y: size.height))
            sdrBounds.move(to: CGPoint(x: 0, y: splitY)); sdrBounds.addLine(to: CGPoint(x: size.width, y: splitY))
            c.stroke(sdrBounds, with: .color(.cyan.opacity(0.5)), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))

            if model.sdrProof {
                var clampLine = Path()
                clampLine.move(to: CGPoint(x: 0, y: splitY)); clampLine.addLine(to: CGPoint(x: size.width, y: splitY))
                c.stroke(clampLine, with: .color(.orange.opacity(0.85)), style: StrokeStyle(lineWidth: 1.0, dash: [4, 2]))
                c.draw(Text(L("SDR 压缩上限")).font(.system(size: 8, weight: .medium)).foregroundStyle(.orange.opacity(0.9)),
                       at: CGPoint(x: 4, y: max(10, splitY - 3)), anchor: .bottomLeading)
            } else if headroomEV > 0.05 {
                let ceilU = HDRPipeline.linearToCurve(exp2(min(4, max(0, headroomEV))))
                let ceilY = (1 - toPlot(ceilU)) * size.height
                var ceilLine = Path()
                ceilLine.move(to: CGPoint(x: 0, y: ceilY)); ceilLine.addLine(to: CGPoint(x: size.width, y: ceilY))
                c.stroke(ceilLine, with: .color(.orange.opacity(0.65)), style: StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
                c.draw(Text(String(format: "+%.1f EV", headroomEV)).font(.system(size: 7.5)).foregroundStyle(.orange.opacity(0.85)),
                       at: CGPoint(x: size.width - 4, y: max(12, ceilY - 2)), anchor: .bottomTrailing)
            }

            c.draw(Text("HDR +4 EV").font(.system(size: 8, weight: .semibold)).foregroundStyle(.cyan.opacity(0.85)),
                   at: CGPoint(x: size.width - 4, y: 4), anchor: .topTrailing)
            c.draw(Text("SDR").font(.system(size: 8, weight: .medium)).foregroundStyle(.white.opacity(0.45)),
                   at: CGPoint(x: splitX - 4, y: size.height - 4), anchor: .bottomTrailing)
        }
        .allowsHitTesting(false)
    }

    func curvePath(_ s: CGSize) -> Path {
        let f = isHDR ? Grading.hdrCurve(points) : Grading.hdrCurve(rawPoints)
        return Path { p in
            let steps = isHDR ? 140 : 100
            for i in 0...steps {
                let px = Double(i) / Double(steps)
                let x = fromPlot(px)
                let py = toPlot(f(x))
                let pt = CGPoint(x: px * s.width, y: (1 - py) * s.height)
                i == 0 ? p.move(to: pt) : p.addLine(to: pt)
            }
        }
    }

    static let inset: CGFloat = 8

    /// Gesture location (whole box) → plot coordinates.
    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - Self.inset, y: p.y - Self.inset) }

    func nearest(_ loc: CGPoint, _ s: CGSize) -> Int? {
        let hits = points.enumerated().compactMap { i, p -> (Int, CGFloat)? in
            guard isHDR || p.x <= 1.001 else { return nil }
            let d = hypot(toPlot(p.x) * s.width - loc.x, (1 - toPlot(p.y)) * s.height - loc.y)
            return d < 14 ? (i, d) : nil
        }
        return hits.min { $0.1 < $1.1 }?.0
    }

    func drag(_ s: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                var pts = points
                let start = local(v.startLocation), loc = local(v.location)
                if dragIndex == nil {
                    if let i = nearest(start, s) {
                        dragIndex = i
                    } else {
                        let x = min(maxCurveVal, max(0, fromPlot(start.x / s.width)))
                        let f = isHDR ? Grading.hdrCurve(pts) : Grading.spline(pts)
                        let y = min(maxCurveVal, max(0, f(x)))
                        pts.append(CurvePoint(x: x, y: y))
                        pts.sort { $0.x < $1.x }
                        dragIndex = pts.firstIndex { $0.x == x }
                    }
                }
                guard let i = dragIndex, i < pts.count else { return }
                // Keep points ordered: a point can't pass its neighbours.
                let lo = i > 0 ? pts[i - 1].x + 0.01 : 0
                let hi = i < pts.count - 1 ? pts[i + 1].x - 0.01 : maxCurveVal
                pts[i].x = min(hi, max(lo, fromPlot(loc.x / s.width)))
                pts[i].y = min(maxCurveVal, max(0, fromPlot(1.0 - Double(loc.y / s.height))))
                write(pts)
            }
            .onEnded { _ in dragIndex = nil }
    }

    func addPoint(_ loc: CGPoint, _ s: CGSize) {
        guard nearest(loc, s) == nil else { return }
        let x = min(maxCurveVal, max(0, fromPlot(loc.x / s.width)))
        guard !points.contains(where: { abs($0.x - x) < 0.02 }) else { return }
        var pts = points
        let f = isHDR ? Grading.hdrCurve(pts) : Grading.spline(pts)
        pts.append(CurvePoint(x: x, y: min(maxCurveVal, max(0, f(x)))))
        pts.sort { $0.x < $1.x }
        write(pts)
    }

    func removeNear(_ loc: CGPoint, _ s: CGSize) {
        // End points stay unless it's an added HDR point past x = 1.0.
        guard let i = nearest(loc, s), i != 0 else { return }
        if i == points.count - 1 && !(points.count > 2 && points[i].x > 1.02) { return }
        var pts = points
        pts.remove(at: i)
        write(pts)
    }
}

// MARK: Levels

/// Photos-style levels: five input handles under the histogram (black,
/// shadows, mid, highlights, white) each tied by a line to its output
/// handle on top. Drag either row; handles can't cross their neighbours.
struct LevelsEditor: View {
    @Environment(AppModel.self) var model
    @State private var channel: Channel = .rgb
    static let names = [L("黑场"), L("阴影"), L("中间调"), L("高光"), L("白场")]

    var levels: Levels { model.primarySelection?.params.grade.levels[channel.rawValue] ?? Levels() }

    func write(_ l: Levels) {
        let ch = channel.rawValue
        model.mutate(coalesce: "levels\(ch)") { $0.grade.levels[ch] = l }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: L("色阶"), icon: "chart.bar.xaxis") {
                model.mutate { $0.grade.levels = Array(repeating: Levels(), count: 4) }
            }
            ChannelPicker(channel: $channel)
            GeometryReader { geo in
                let w = geo.size.width, top: CGFloat = 12, h = geo.size.height - 24
                let l = levels
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.25))
                        .frame(width: w, height: h).offset(y: top)
                    HistogramView(histogram: model.primarySelection?.histogram?.sdrOnly, channel: channel)
                        .frame(width: w, height: h).offset(y: top)
                    // input → output mapping lines
                    Path { p in
                        for i in 0..<5 {
                            p.move(to: CGPoint(x: l.input[i] * w, y: top + h))
                            p.addLine(to: CGPoint(x: l.output[i] * w, y: top))
                        }
                    }
                    .stroke(.white.opacity(0.35), lineWidth: 1)
                    ForEach(0..<5, id: \.self) { i in
                        handle(i, x: l.output[i] * w, y: top - 2, w: w, up: false) { x in
                            var n = l; n.output[i] = Self.bound(x, n.output, i); write(n)
                        }
                        handle(i, x: l.input[i] * w, y: top + h + 2, w: w, up: true) { x in
                            var n = l; n.input[i] = Self.bound(x, n.input, i); write(n)
                        }
                    }
                }
            }
            .coordinateSpace(name: "levels")
            .frame(height: 150)
            HStack(spacing: 0) {
                ForEach(0..<5, id: \.self) { i in
                    VStack(spacing: 1) {
                        Text(Self.names[i]).foregroundStyle(.tertiary)
                        Text("\(Int(levels.input[i] * 255))→\(Int(levels.output[i] * 255))")
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    static func bound(_ x: Double, _ arr: [Double], _ i: Int) -> Double {
        let lo = i > 0 ? arr[i - 1] + 0.01 : 0
        let hi = i < arr.count - 1 ? arr[i + 1] - 0.01 : 1
        return min(hi, max(lo, x))
    }

    /// Teardrop handle; `up` points into the histogram from below.
    func handle(_ i: Int, x: Double, y: CGFloat, w: CGFloat, up: Bool, set: @escaping (Double) -> Void) -> some View {
        let fill: Color = i == 0 ? .black : i == 4 ? .white : Color(white: Double(i) / 4)
        return Image(systemName: "drop.fill")
            .font(.system(size: 12))
            .foregroundStyle(fill)
            .shadow(color: .black.opacity(0.6), radius: 1)
            .overlay(Image(systemName: "drop").font(.system(size: 12)).foregroundStyle(.white.opacity(0.7)))
            .rotationEffect(.degrees(up ? 0 : 180))
            .frame(width: 22, height: 22).contentShape(Rectangle())
            .position(x: x, y: y)
            .gesture(DragGesture(coordinateSpace: .named("levels")).onChanged { v in
                set(min(1, max(0, v.location.x / w)))
            })
            .help(Self.names[i])
    }
}

// MARK: Selective color

struct SelectiveColorEditor: View {
    @Environment(AppModel.self) var model
    var slot: Int {
        get { model.selectiveSlot }
        nonmutating set { model.selectiveSlot = newValue }
    }
    static let hues: [Color] = [.red, .yellow, .green, .cyan, .blue, Color(red: 1, green: 0, blue: 1)]

    var adj: HSLAdjust { model.primarySelection?.params.grade.selective[slot] ?? HSLAdjust() }

    func binding(_ k: WritableKeyPath<HSLAdjust, Double>) -> Binding<Double> {
        Binding(get: { adj[keyPath: k] }, set: { v in
            let s = slot
            model.mutate(coalesce: "sel\(s)\(k.hashValue)") { $0.grade.selective[s][keyPath: k] = v }
        })
    }

    var body: some View {
        let c = Self.hues[slot]
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: L("可选颜色"), icon: "circle.hexagongrid", dropper: .selective) {
                model.mutate { $0.grade.selective = Array(repeating: HSLAdjust(), count: 6) }
            }
            HStack(spacing: 0) {
                ForEach(0..<6, id: \.self) { i in
                    Button { slot = i } label: {
                        Circle().fill(Self.hues[i]).frame(width: 14, height: 14)
                            .overlay(Circle().stroke(.white, lineWidth: slot == i ? 2 : 0).padding(-3))
                            .overlay(alignment: .topTrailing) {
                                if !(model.primarySelection?.params.grade.selective[i].isIdentity ?? true) {
                                    Circle().fill(.white).frame(width: 4, height: 4).offset(x: 4, y: -4)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            BarSlider(label: L("色相"), value: binding(\.hue), range: -1...1,
                      gradient: [hueShift(c, -0.08), c, hueShift(c, 0.08)])
            BarSlider(label: L("饱和度"), value: binding(\.saturation), range: -1...1,
                      gradient: [.gray.opacity(0.5), c])
            BarSlider(label: L("明度"), value: binding(\.luminance), range: -1...1,
                      gradient: [.black, c, .white.opacity(0.8)])
            BarSlider(label: L("范围"), value: binding(\.range), range: 0...2, centered: false, fmt: "%.2f", resetValue: 1)
        }
    }

    func hueShift(_ c: Color, _ d: Double) -> Color {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        NSColor(c).usingColorSpace(.sRGB)?.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return Color(hue: (Double(h) + d + 1).truncatingRemainder(dividingBy: 1), saturation: s, brightness: b)
    }
}

/// Apple Photos style bar: label on the left, value on the right, drag anywhere.
struct BarSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var gradient: [Color]? = nil
    var centered = true
    var fmt = "%+.2f"
    var unit = ""
    var resetValue: Double? = nil
    var onReset: (() -> Void)? = nil

    @State private var startValue: Double?
    @State private var hovering = false

    func doReset() {
        if let onReset { onReset() } else { value = resetValue ?? (centered ? 0 : range.lowerBound) }
    }

    var body: some View {
        HStack(spacing: 4) {
            bar
            Button(action: doReset) { ResetGlyph().frame(height: 30) }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hovering ? 1 : 0)
            .help(L("恢复默认"))
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }

    var bar: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let t = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            let origin = centered ? 0.5 : 0
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(gradient.map { AnyShapeStyle(LinearGradient(colors: $0.map { $0.opacity(0.35) }, startPoint: .leading, endPoint: .trailing)) }
                          ?? AnyShapeStyle(.white.opacity(0.08)))
                if gradient == nil {
                    Rectangle().fill(.white.opacity(0.14))
                        .frame(width: abs(t - origin) * w)
                        .offset(x: min(t, origin) * w)
                }
                Rectangle().fill(.white.opacity(0.85)).frame(width: 2)
                    .offset(x: min(w - 2, max(0, t * w - 1)))
                HStack {
                    Text(label)
                    Spacer()
                    Text(String(format: fmt, value) + unit).monospacedDigit().foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { v in
                let s = startValue ?? value
                startValue = s
                let span = range.upperBound - range.lowerBound
                value = min(range.upperBound, max(range.lowerBound, s + Double(v.translation.width / w) * span))
            }.onEnded { _ in startValue = nil })
            .onTapGesture(count: 2, perform: doReset)
        }
        .frame(height: 30)
    }
}
