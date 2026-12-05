import SwiftUI
import CoreGraphics

/// Resolve-style scopes computed on the CPU from the current preview,
/// downsampled to ~360 px wide so a full update takes a few milliseconds.
enum ScopeKind: String, CaseIterable, Identifiable {
    case waveform, parade, vectorscope, histogram
    var id: String { rawValue }
    var label: String {
        switch self {
        case .waveform: L("波形")
        case .parade: L("分量")
        case .vectorscope: L("矢量")
        case .histogram: L("直方图")
        }
    }
}

struct ScopeImages: @unchecked Sendable {
    let waveform: CGImage?
    let parade: CGImage?
    let vector: CGImage?
    let histogram: Histogram?
}

enum Scopes {
    static let levels = 256       // waveform height
    static let vsize = 256        // vectorscope side

    /// Rec.709 luma and chroma, the same axes Resolve uses.
    @inline(__always) static func ycc(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return (y, (b - y) / 1.8556, (r - y) / 1.5748)
    }

    /// Where a colour lands on the vectorscope, in 0…1 of the plot (y down).
    static func vectorPoint(_ r: Double, _ g: Double, _ b: Double) -> CGPoint {
        let (_, cb, cr) = ycc(r, g, b)
        return CGPoint(x: 0.5 + cb, y: 0.5 - cr)
    }

    static func compute(_ cg: CGImage, hdr: Bool = false, kinds: Set<ScopeKind> = Set(ScopeKind.allCases)) -> ScopeImages? {
        guard !kinds.isEmpty else { return ScopeImages(waveform: nil, parade: nil, vector: nil, histogram: nil) }
        let needWave = kinds.contains(.waveform)
        let needParade = kinds.contains(.parade)
        let needVector = kinds.contains(.vectorscope)
        let needHist = kinds.contains(.histogram)

        let w = min(360, cg.width), h = max(1, w * cg.height / max(1, cg.width))
        let L = levels, V = vsize
        var wave = needWave ? [Float](repeating: 0, count: w * L) : []
        var par = needParade ? [[Float]](repeating: [Float](repeating: 0, count: w * L), count: 3) : []
        var vc = needVector ? [Float](repeating: 0, count: V * V) : []
        var vr = vc, vg = vc, vb = vc
        let sdrBins = hdr ? 120 : 128, hdrBins = hdr ? 60 : 0, totalBins = sdrBins + hdrBins
        var hr = needHist ? [Float](repeating: 0, count: totalBins) : []
        var hg = hr, hb = hr, hl = hr
        var maxLin = 1.0
        var hdrPixels = 0

        if hdr {
            var px = [Float](repeating: 0, count: w * h * 4)
            let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let ok = px.withUnsafeMutableBytes { buf -> Bool in
                guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16,
                                        space: HDRPipeline.workingSpace, bitmapInfo: info) else { return false }
                c.interpolationQuality = .medium
                c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }

            let sdrSplit = 0.72
            @inline(__always) func mapHDR(_ lin: Double) -> Double {
                if lin <= 1.0 { return max(0.0, HDRPipeline.linearToPerceptual(lin)) * sdrSplit }
                return sdrSplit + (1.0 - sdrSplit) * min(1.0, log2(lin) / 4.0)
            }
            @inline(__always) func hbin(_ lin: Double) -> Int {
                let u = min(Grading.hdrMaxCurve, max(0.0, HDRPipeline.linearToCurve(lin)))
                return min(totalBins - 1, Int((u / Grading.hdrMaxCurve) * Double(totalBins - 1)))
            }

            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let r = Double(px[i]), g = Double(px[i + 1]), b = Double(px[i + 2])
                    if needWave || needHist {
                        let Y = max(0.0, 0.2289746 * r + 0.6917385 * g + 0.0792869 * b)
                        if needWave {
                            let ly = min(L - 1, max(0, Int(mapHDR(Y) * Double(L - 1))))
                            wave[(L - 1 - ly) * w + x] += 1
                        }
                        if needHist {
                            let mx = max(r, max(g, b))
                            if mx > 1.0 { hdrPixels += 1 }
                            if mx > maxLin { maxLin = mx }
                            hr[hbin(r)] += 1; hg[hbin(g)] += 1; hb[hbin(b)] += 1; hl[hbin(Y)] += 1
                        }
                    }
                    if needParade {
                        let ry = min(L - 1, max(0, Int(mapHDR(r) * Double(L - 1))))
                        let gy = min(L - 1, max(0, Int(mapHDR(g) * Double(L - 1))))
                        let by = min(L - 1, max(0, Int(mapHDR(b) * Double(L - 1))))
                        par[0][(L - 1 - ry) * w + x] += 1
                        par[1][(L - 1 - gy) * w + x] += 1
                        par[2][(L - 1 - by) * w + x] += 1
                    }
                    if needVector {
                        let rp = max(0.0, HDRPipeline.linearToPerceptual(r))
                        let gp = max(0.0, HDRPipeline.linearToPerceptual(g))
                        let bp = max(0.0, HDRPipeline.linearToPerceptual(b))
                        let mp = max(1.0, max(rp, max(gp, bp)))
                        let rn = rp / mp, gn = gp / mp, bn = bp / mp
                        let (_, cb, cr) = ycc(rn, gn, bn)
                        let vx = min(V - 1, max(0, Int((0.5 + cb) * Double(V))))
                        let vy = min(V - 1, max(0, Int((0.5 - cr) * Double(V))))
                        let vi = vy * V + vx
                        vc[vi] += 1; vr[vi] += Float(rn); vg[vi] += Float(gn); vb[vi] += Float(bn)
                    }
                }
            }
        } else {
            var px = [UInt8](repeating: 0, count: w * h * 4)
            let ok = px.withUnsafeMutableBytes { buf -> Bool in
                guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                c.interpolationQuality = .medium
                c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }

            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
                    let rf = Double(r) / 255, gf = Double(g) / 255, bf = Double(b) / 255
                    if needWave || needVector || needHist {
                        let (yl, cb, cr) = ycc(rf, gf, bf)
                        if needWave {
                            let ly = min(L - 1, Int(yl * Double(L - 1)))
                            wave[(L - 1 - ly) * w + x] += 1
                        }
                        if needVector {
                            let vx = min(V - 1, max(0, Int((0.5 + cb) * Double(V))))
                            let vy = min(V - 1, max(0, Int((0.5 - cr) * Double(V))))
                            let vi = vy * V + vx
                            vc[vi] += 1; vr[vi] += Float(rf); vg[vi] += Float(gf); vb[vi] += Float(bf)
                        }
                        if needHist {
                            hr[r >> 1] += 1; hg[g >> 1] += 1; hb[b >> 1] += 1
                            hl[min(127, Int(yl * 128.0))] += 1
                        }
                    }
                    if needParade {
                        par[0][(L - 1 - r * (L - 1) / 255) * w + x] += 1
                        par[1][(L - 1 - g * (L - 1) / 255) * w + x] += 1
                        par[2][(L - 1 - b * (L - 1) / 255) * w + x] += 1
                    }
                }
            }
        }

        // Log-ish intensity so sparse traces stay visible, like a real scope.
        let gain = Float(L) / Float(h) * 2.2
        func tone(_ n: Float, _ g: Float) -> Float { n == 0 ? 0 : min(1, 0.18 + log1p(n * g) / 3.2) }

        var wi: CGImage? = nil
        if needWave {
            var wpx = [UInt8](repeating: 0, count: w * L * 4)
            for i in 0..<(w * L) {
                let t = tone(wave[i], gain)
                let a = UInt8(t * 255)
                wpx[i * 4] = UInt8(t * 210); wpx[i * 4 + 1] = a; wpx[i * 4 + 2] = UInt8(t * 225); wpx[i * 4 + 3] = a
            }
            wi = image(wpx, w, L)
        }

        var pi: CGImage? = nil
        if needParade {
            let pw = w * 3
            var ppx = [UInt8](repeating: 0, count: pw * L * 4)
            let tints: [(Float, Float, Float)] = [(1, 0.25, 0.25), (0.3, 1, 0.35), (0.35, 0.5, 1)]
            for ch in 0..<3 {
                for yy in 0..<L {
                    for x in 0..<w {
                        let t = tone(par[ch][yy * w + x], gain)
                        guard t > 0 else { continue }
                        let o = (yy * pw + ch * w + x) * 4, k = tints[ch]
                        ppx[o] = UInt8(t * k.0 * 255); ppx[o + 1] = UInt8(t * k.1 * 255)
                        ppx[o + 2] = UInt8(t * k.2 * 255); ppx[o + 3] = UInt8(t * 255)
                    }
                }
            }
            pi = image(ppx, pw, L)
        }

        var vi: CGImage? = nil
        if needVector {
            var vpx = [UInt8](repeating: 0, count: V * V * 4)
            let vgain = Float(V * V) / Float(w * h) * 1.5
            for i in 0..<(V * V) where vc[i] > 0 {
                let n = vc[i], t = tone(n, vgain)
                // Each dot keeps the average colour of the pixels in it, saturated
                // up a little and lifted so dark colours still read.
                var r = vr[i] / n, g = vg[i] / n, b = vb[i] / n
                let m = max(r, g, b, 0.001)
                r = 0.35 + 0.65 * r / m; g = 0.35 + 0.65 * g / m; b = 0.35 + 0.65 * b / m
                vpx[i * 4] = UInt8(min(1, r * t) * 255); vpx[i * 4 + 1] = UInt8(min(1, g * t) * 255)
                vpx[i * 4 + 2] = UInt8(min(1, b * t) * 255); vpx[i * 4 + 3] = UInt8(t * 255)
            }
            vi = image(vpx, V, V)
        }

        var hist: Histogram? = nil
        if needHist {
            let mx = max(1, [hr, hg, hb, hl].flatMap { $0 }.max() ?? 1)
            let norm = { (a: [Float]) in a.map { $0 / mx } }
            hist = Histogram(
                r: norm(hr), g: norm(hg), b: norm(hb), l: norm(hl),
                sdrSplit: Double(sdrBins) / Double(totalBins),
                peakHeadroomEV: maxLin > 1.0 ? min(6.0, log2(maxLin)) : 0,
                hdrPixelRatio: Double(hdrPixels) / Double(max(1, w * h))
            )
        }
        return ScopeImages(waveform: wi, parade: pi, vector: vi, histogram: hist)
    }

    private static func image(_ px: [UInt8], _ w: Int, _ h: Int) -> CGImage? {
        guard let p = CGDataProvider(data: Data(px) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

// MARK: - overlay

/// Top-left of the photo: image info card and/or the scope panel.
struct PhotoOverlays: View {
    @Environment(AppModel.self) var model
    let item: ImageItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.showScopes { ScopePanel(item: item) }
            if model.showInfo { InfoCard(item: item) }
        }
        .animation(.smooth(duration: 0.25), value: model.showInfo)
        .animation(.smooth(duration: 0.25), value: model.showScopes)
    }
}

struct InfoCard: View {
    @Environment(AppModel.self) var model
    let item: ImageItem

    var body: some View {
        let i = item.info ?? PhotoInfo()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(item.name).font(.callout.weight(.semibold))
                Spacer(minLength: 12)
                stars
            }
            if !i.camera.isEmpty || !i.lens.isEmpty {
                Text([i.camera, i.lens].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                ForEach([i.focal, i.aperture, i.shutter, i.iso, i.bias].filter { !$0.isEmpty }, id: \.self) {
                    Text($0).font(.caption.monospacedDigit())
                }
                if !i.creativeLook.isEmpty {
                    Text(SonyCreativeLook.displayName(i.creativeLook))
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.white.opacity(0.12), in: Capsule())
                }
            }
            Text([i.date, i.size, i.file].filter { !$0.isEmpty }.joined(separator: "　"))
                .font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(width: 340, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
    }

    var stars: some View {
        HStack(spacing: 2) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= item.rating ? "star.fill" : "star")
                    .foregroundStyle(n <= item.rating ? .yellow : .secondary)
                    .onTapGesture { model.setRating(n, for: [item]) }
            }
            Button { model.setFlag(item.flag == .pick ? .none : .pick, for: [item]) } label: {
                Image(systemName: "flag.fill").foregroundStyle(item.flag == .pick ? .white : .secondary.opacity(0.6))
            }
            .padding(.leading, 6)
            Button { model.setFlag(item.flag == .reject ? .none : .reject, for: [item]) } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(item.flag == .reject ? .red : .secondary.opacity(0.6))
            }
            ForEach(ColorLabel.allCases.dropFirst()) { l in
                Button { model.setLabel(l, for: [item]) } label: {
                    Circle().fill(l.color.opacity(item.label == l ? 1 : 0.3))
                        .frame(width: 8, height: 8)
                        .overlay { if item.label == l { Circle().stroke(.white, lineWidth: 1.2) } }
                        .frame(width: 12, height: 14).contentShape(Rectangle())
                }
                .help(l.label)
            }
            .padding(.leading, 1)
        }
        .buttonStyle(.plain)
        .font(.system(size: 11))
    }
}

struct ScopePanel: View {
    @Environment(AppModel.self) var model
    let item: ImageItem
    @State private var data: ScopeImages?
    @AppStorage("scope.kinds") private var kindsRaw = "waveform,vectorscope"
    @AppStorage("scope.skin") private var skin = true
    @AppStorage("scope.size") private var size = 200.0

    private struct ScopeKey: Equatable {
        let img: ObjectIdentifier?
        let hdr: Bool
        let sdrProof: Bool
        let kindsRaw: String
    }

    var kinds: [ScopeKind] { ScopeKind.allCases.filter { kindsRaw.split(separator: ",").contains(Substring($0.rawValue)) } }
    var isHDR: Bool { item.params.hdr }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            controls
            if kinds.isEmpty {
                Text(L("选择要显示的示波器")).font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
            } else {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(kinds) { scope($0) }
                }
            }
        }
        .padding(10)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        // Drag the bottom edge for height, the same as the side panels.
        .overlay(alignment: .bottom) {
            Resizer(axis: .vertical, value: $size, range: 120...520, reset: 200).offset(y: 5)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topLeading)))
        .task(id: ScopeKey(img: item.preview.map(ObjectIdentifier.init), hdr: isHDR, sdrProof: model.sdrProof, kindsRaw: kindsRaw)) {
            guard let cg = item.preview else { return }
            let activeKinds = Set(kinds)
            guard !activeKinds.isEmpty else { data = nil; return }
            let hdr = isHDR
            let r = await Task.detached(priority: .userInitiated) { Scopes.compute(cg, hdr: hdr, kinds: activeKinds) }.value
            if !Task.isCancelled { data = r }
        }
    }

    var controls: some View {
        HStack(spacing: 4) {
            ForEach(ScopeKind.allCases) { k in chip(k.label, on: kinds.contains(k)) { toggle(k) } }
            if kinds.contains(.vectorscope) {
                Divider().frame(height: 14).padding(.horizontal, 2)
                chip(L("肤色线"), on: skin) { skin.toggle() }
            }
            if item.params.hdr {
                Divider().frame(height: 14).padding(.horizontal, 2)
                chip(L("SDR 预览"), on: model.sdrProof) { model.toggleSDRProof() }
            }
        }
    }

    func chip(_ t: String, on: Bool, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Chip(text: t, on: on) }.buttonStyle(.plain)
    }

    func toggle(_ k: ScopeKind) {
        var s = Set(kinds)
        if s.contains(k) { s.remove(k) } else {
            s.insert(k)
            // Waveform and parade share the same axes; show one at a time.
            if k == .waveform { s.remove(.parade) }
            if k == .parade { s.remove(.waveform) }
        }
        kindsRaw = ScopeKind.allCases.filter { s.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    @ViewBuilder func scope(_ k: ScopeKind) -> some View {
        let h = size
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.black.opacity(0.55))
            switch k {
            case .waveform:
                LevelGrid(hdr: isHDR, headroomEV: item.params.hdrHeadroom, sdrProof: model.sdrProof)
                if let w = data?.waveform { trace(w) }
            case .parade:
                LevelGrid(columns: 3, hdr: isHDR, headroomEV: item.params.hdrHeadroom, sdrProof: model.sdrProof)
                if let p = data?.parade { trace(p) }
            case .vectorscope:
                VectorGraticule(skin: skin)
                if let v = data?.vector {
                    trace(v).clipShape(Circle().inset(by: 2))
                }
            case .histogram:
                if let hist = data?.histogram {
                    GeometryReader { geo in
                        ZStack(alignment: .topTrailing) {
                            if hist.sdrSplit < 0.999 {
                                let sx = geo.size.width * hist.sdrSplit
                                Rectangle()
                                    .fill(.cyan.opacity(0.08))
                                    .frame(width: max(0, geo.size.width - sx))
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            HistogramView(histogram: hist, channel: .rgb)
                            if hist.sdrSplit < 0.999 {
                                let sx = geo.size.width * hist.sdrSplit
                                Path { p in
                                    p.move(to: CGPoint(x: sx, y: 0))
                                    p.addLine(to: CGPoint(x: sx, y: geo.size.height))
                                }
                                .stroke(.cyan.opacity(0.6), style: StrokeStyle(lineWidth: 0.9, dash: [3, 3]))
                                Text("SDR")
                                    .font(.system(size: 7))
                                    .foregroundStyle(.white.opacity(0.45))
                                    .position(x: max(12, sx - 13), y: 8)
                                Text("HDR")
                                    .font(.system(size: 7, weight: .semibold))
                                    .foregroundStyle(.cyan.opacity(0.85))
                                    .padding(3)
                            }
                        }
                    }
                    .padding(6)
                }
            }
        }
        .frame(width: k == .vectorscope ? h : k == .parade ? h * 1.9 : h * 1.45, height: h)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(alignment: .bottomTrailing) {
            Text(k.label).font(.system(size: 9)).foregroundStyle(.tertiary).padding(5)
        }
    }

    func trace(_ cg: CGImage) -> some View {
        Image(decorative: cg, scale: 1).resizable().interpolation(.medium).blendMode(.plusLighter)
    }
}

/// Horizontal lines at 0/25/50/75/100 % (SDR) or SDR + +2/+4 EV headroom marks (HDR).
private struct LevelGrid: View {
    var columns = 1
    var hdr = false
    var headroomEV = 2.0
    var sdrProof = false

    var body: some View {
        Canvas { c, s in
            if hdr {
                let sdrY = s.height * (1 - 0.72)
                c.fill(Path(CGRect(x: 0, y: 0, width: s.width, height: sdrY)), with: .color(.cyan.opacity(0.08)))

                let marks: [(Double, String, Color, Double, CGFloat)] = [
                    (0.0, "", .white, 0.22, 0.5),
                    (0.18, "", .white, 0.08, 0.5),
                    (0.36, "50%", .white, 0.14, 0.5),
                    (0.54, "", .white, 0.08, 0.5),
                    (0.72, "", .cyan, 0.7, 1.0),
                    (0.79, "", .cyan, 0.12, 0.5),
                    (0.86, "+2 EV", .cyan, 0.25, 0.5),
                    (0.93, "", .cyan, 0.12, 0.5),
                    (1.0, "", .cyan, 0.22, 0.5),
                ]
                for (v, label, color, op, lw) in marks {
                    let y = s.height * (1 - v)
                    var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y))
                    c.stroke(p, with: .color(color.opacity(op)), lineWidth: lw)
                    if !label.isEmpty {
                        c.draw(Text(label).font(.system(size: 7)).foregroundStyle(color.opacity(v > 0.72 ? 0.65 : 0.35)),
                               at: CGPoint(x: 3, y: min(s.height - 4, max(6, y - 5))), anchor: .leading)
                    }
                }
                c.draw(Text("HDR (+4 EV)").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(.cyan.opacity(0.85)),
                       at: CGPoint(x: s.width - 4, y: 7), anchor: .trailing)
                c.draw(Text("HDR").font(.system(size: 7, weight: .semibold)).foregroundStyle(.cyan.opacity(0.85)),
                       at: CGPoint(x: 3, y: sdrY - 6), anchor: .leading)
                c.draw(Text("SDR").font(.system(size: 7)).foregroundStyle(.white.opacity(0.55)),
                       at: CGPoint(x: 3, y: sdrY + 6), anchor: .leading)

                if sdrProof {
                    var cp = Path(); cp.move(to: CGPoint(x: 0, y: sdrY)); cp.addLine(to: CGPoint(x: s.width, y: sdrY))
                    c.stroke(cp, with: .color(.orange.opacity(0.85)), style: StrokeStyle(lineWidth: 1.0, dash: [4, 2]))
                    c.draw(Text(L("SDR 压缩")).font(.system(size: 7, weight: .semibold)).foregroundStyle(.orange.opacity(0.9)),
                           at: CGPoint(x: s.width - 4, y: sdrY - 6), anchor: .trailing)
                } else {
                    let ceilingY = s.height * (1 - (0.72 + 0.28 * min(1, max(0, headroomEV / 4.0))))
                    var cp = Path(); cp.move(to: CGPoint(x: 0, y: ceilingY)); cp.addLine(to: CGPoint(x: s.width, y: ceilingY))
                    c.stroke(cp, with: .color(.orange.opacity(0.65)), style: StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
                    if headroomEV > 0.05 {
                        c.draw(Text(String(format: "+%.1f EV", headroomEV)).font(.system(size: 7)).foregroundStyle(.orange.opacity(0.85)),
                               at: CGPoint(x: s.width - 4, y: max(15, ceilingY - 5)), anchor: .trailing)
                    }
                }
            } else {
                for (i, v) in [0.0, 0.25, 0.5, 0.75, 1.0].enumerated() {
                    let y = s.height * (1 - v)
                    var p = Path(); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: s.width, y: y))
                    c.stroke(p, with: .color(.white.opacity(i == 0 || i == 4 ? 0.22 : 0.12)), lineWidth: 0.5)
                    if i > 0 && i < 4 {
                        c.draw(Text("\(Int(v * 1023))").font(.system(size: 7)).foregroundStyle(.white.opacity(0.35)),
                               at: CGPoint(x: 3, y: y - 5), anchor: .leading)
                    }
                }
            }
            for i in 1..<max(1, columns) {
                let x = s.width * CGFloat(i) / CGFloat(columns)
                var p = Path(); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: s.height))
                c.stroke(p, with: .color(.white.opacity(0.2)), lineWidth: 0.5)
            }
        }
    }
}

/// Vectorscope graticule: outer ring, 75 % colour targets joined into the
/// hexagon (蜂窝), polar rings/spokes, and the optional skin-tone line.
private struct VectorGraticule: View {
    let skin: Bool
    private let zoom: CGFloat = 1

    static let targets: [(String, Double, Double, Double, Color)] = [
        ("R", 0.75, 0, 0, .red), ("Yl", 0.75, 0.75, 0, .yellow), ("G", 0, 0.75, 0, .green),
        ("Cy", 0, 0.75, 0.75, .cyan), ("B", 0, 0, 0.75, .blue), ("Mg", 0.75, 0, 0.75, .pink),
    ]

    var body: some View {
        Canvas { c, s in
            let ctr = CGPoint(x: s.width / 2, y: s.height / 2)
            func map(_ p: CGPoint) -> CGPoint {
                CGPoint(x: ctr.x + (p.x - 0.5) * s.width * zoom, y: ctr.y + (p.y - 0.5) * s.height * zoom)
            }
            let R = s.width / 2 - 2
            c.stroke(Path(ellipseIn: CGRect(x: ctr.x - R, y: ctr.y - R, width: 2 * R, height: 2 * R)),
                     with: .color(.white.opacity(0.25)), lineWidth: 0.7)
            // Crosshair
            var x = Path()
            x.move(to: CGPoint(x: ctr.x - R, y: ctr.y)); x.addLine(to: CGPoint(x: ctr.x + R, y: ctr.y))
            x.move(to: CGPoint(x: ctr.x, y: ctr.y - R)); x.addLine(to: CGPoint(x: ctr.x, y: ctr.y + R))
            c.stroke(x, with: .color(.white.opacity(0.14)), lineWidth: 0.5)

            do {
                for k in 1...4 {
                    let r = R * CGFloat(k) / 5
                    c.stroke(Path(ellipseIn: CGRect(x: ctr.x - r, y: ctr.y - r, width: 2 * r, height: 2 * r)),
                             with: .color(.white.opacity(0.1)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                }
                var sp = Path()
                for d in stride(from: 0.0, to: 360, by: 30) where Int(d) % 90 != 0 {
                    let a = d * .pi / 180
                    sp.move(to: ctr); sp.addLine(to: CGPoint(x: ctr.x + cos(a) * R, y: ctr.y - sin(a) * R))
                }
                c.stroke(sp, with: .color(.white.opacity(0.1)), lineWidth: 0.5)
            }

            let pts = Self.targets.map { map(Scopes.vectorPoint($0.1, $0.2, $0.3)) }
            do {
                var h = Path(); h.addLines(pts); h.closeSubpath()
                c.stroke(h, with: .color(.white.opacity(0.2)), lineWidth: 0.6)
            }
            for (i, t) in Self.targets.enumerated() {
                let p = pts[i]
                c.stroke(Path(CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)),
                         with: .color(t.4.opacity(0.7)), lineWidth: 0.8)
                let dir = CGPoint(x: p.x - ctr.x, y: p.y - ctr.y)
                let l = max(1, hypot(dir.x, dir.y))
                c.draw(Text(t.0).font(.system(size: 8, weight: .medium)).foregroundStyle(t.4.opacity(0.85)),
                       at: CGPoint(x: p.x + dir.x / l * 13, y: p.y + dir.y / l * 13))
            }

            if skin {
                // Skin tones of every ethnicity fall near the I-line, 123° from +Cb.
                let a = 123.0 * .pi / 180
                var sl = Path(); sl.move(to: ctr); sl.addLine(to: CGPoint(x: ctr.x + cos(a) * R, y: ctr.y - sin(a) * R))
                c.stroke(sl, with: .color(Color(red: 1, green: 0.75, blue: 0.55).opacity(0.75)), lineWidth: 0.9)
            }
        }
    }
}

/// Small capsule label used by the scope toggles and the chat's Tab hint.
struct Chip: View {
    let text: String
    var on = true

    var body: some View {
        Text(text).font(.caption2.weight(on ? .semibold : .regular))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(on ? .white.opacity(0.16) : .clear))
            .contentShape(Capsule())
            .foregroundStyle(on ? .primary : .secondary)
    }
}
