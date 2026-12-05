import Foundation

/// A look template is a set of ordinary parameter changes: tone and colour
/// sliders, curves and selective colour. Applying one writes those values
/// into the image's Params, so every change shows up on its slider or curve
/// and can be edited further.
///
/// Slider changes are deltas, so strength can be changed after other edits:
/// moving strength from a0 to a1 adds (a1 - a0) × delta. Curves are replaced
/// by the template's curve blended toward straight by strength, but only
/// while the user hasn't reshaped that curve.
struct Look: Sendable {
    let id: String
    let name: String
    var exposure = 0.0
    var contrast = 0.0
    var highlights = 0.0
    var shadows = 0.0
    var whites = 0.0
    var blacks = 0.0
    var temperature = 0.0   // K, added to white balance
    var tint = 0.0
    var saturation = 0.0
    var vibrance = 0.0
    /// RGB, R, G, B (Channel order). Empty = leave that curve alone.
    var curves: [[CurvePoint]] = [[], [], [], []]
    /// R Y G C B M deltas.
    var selective: [HSLAdjust] = Array(repeating: HSLAdjust(), count: 6)

    nonisolated(unsafe) static let sliders: [(WritableKeyPath<Look, Double>, WritableKeyPath<Params, Double>, ClosedRange<Double>)] = [
        (\.exposure, \.exposure, -5...5), (\.contrast, \.contrast, -1...1),
        (\.highlights, \.highlights, -1...1), (\.shadows, \.shadows, -1...1),
        (\.whites, \.whites, -1...1), (\.blacks, \.blacks, -1...1),
        (\.temperature, \.temperature, 2000...12000), (\.tint, \.tint, -150...150),
        (\.saturation, \.saturation, -1...1), (\.vibrance, \.vibrance, -1...1),
    ]

    /// The template curve for one channel at a strength, blended toward straight.
    func curve(_ ch: Int, _ amount: Double) -> [CurvePoint] {
        let c = curves[ch]
        guard !c.isEmpty, amount > 0 else { return CurvePoint.identity }
        return c.map { CurvePoint(x: $0.x, y: $0.x + amount * ($0.y - $0.x)) }
    }

    func apply(_ p: inout Params, from a0: Double, to a1: Double) {
        let d = a1 - a0
        guard d != 0 else { return }
        for (lk, pk, r) in Self.sliders where self[keyPath: lk] != 0 {
            p[keyPath: pk] = min(r.upperBound, max(r.lowerBound, p[keyPath: pk] + d * self[keyPath: lk]))
        }
        for ch in 0..<4 where !curves[ch].isEmpty {
            // Untouched since the last template change → keep following strength.
            if p.grade.curves[ch] == curve(ch, a0) { p.grade.curves[ch] = curve(ch, a1) }
        }
        for i in 0..<6 where !selective[i].isIdentity {
            p.grade.selective[i].hue = min(1, max(-1, p.grade.selective[i].hue + d * selective[i].hue))
            p.grade.selective[i].saturation = min(1, max(-1, p.grade.selective[i].saturation + d * selective[i].saturation))
            p.grade.selective[i].luminance = min(1, max(-1, p.grade.selective[i].luminance + d * selective[i].luminance))
        }
    }

    /// Takes the current template off (if any) and puts `id` on at full strength.
    /// Built-in styles are mutually exclusive with in-camera looks (`cameraLook`) and custom `.cube` LUTs.
    static func switchTo(_ id: String, _ p: inout Params) {
        if let old = find(p.style) { old.apply(&p, from: p.styleAmount, to: 0) }
        if id != "none" {
            p.customLUT = ""
            p.cameraLook = false
        }
        p.style = id
        p.styleAmount = 1
        if let new = find(id) { new.apply(&p, from: 0, to: 1) }
    }

    static func setAmount(_ v: Double, _ p: inout Params) {
        let v = min(1, max(0, v))
        find(p.style)?.apply(&p, from: p.styleAmount, to: v)
        p.styleAmount = v
    }

    static func find(_ id: String) -> Look? { all.first { $0.id == id } }

    static func pts(_ ys: [Double]) -> [CurvePoint] {
        ys.enumerated().map { CurvePoint(x: Double($0.offset) / Double(ys.count - 1), y: $0.element) }
    }

    /// Ids shown in the list; "none" is the untouched photo.
    static let menu: [(id: String, name: String)] = [("none", L("原始"))] + all.map { ($0.id, $0.name) }
    /// Sony in-camera Creative Look presets.
    static let cameraMenu: [(id: String, name: String)] =
        [("none", L("原始"))] + all.filter { $0.id.hasPrefix("sony_") }.map { ($0.id, $0.name) }
    /// Built-in custom style presets.
    static let customMenu: [(id: String, name: String)] =
        [("none", L("原始"))] + all.filter { !$0.id.hasPrefix("sony_") }.map { ($0.id, $0.name) }

    static let all: [Look] = [
        {
            var l = Look(id: "autumn_film", name: L("秋日胶片"))
            l.temperature = 350; l.tint = 4
            l.saturation = -0.05; l.vibrance = 0.1
            l.highlights = -0.15; l.shadows = 0.1
            l.curves[0] = pts([0.035, 0.26, 0.5, 0.76, 0.97])
            l.curves[1] = pts([0.01, 0.255, 0.502, 0.77, 1])
            l.curves[3] = pts([0.02, 0.24, 0.498, 0.72, 0.94])
            l.selective[1].saturation = 0.15; l.selective[1].hue = -0.1   // 黄 → 偏橙
            l.selective[2].saturation = -0.2; l.selective[2].hue = -0.15  // 绿 → 偏黄、收敛
            return l
        }(),
        {
            var l = Look(id: "cool_matte", name: L("冷调哑光"))
            l.temperature = -450; l.tint = -3
            l.saturation = -0.12; l.contrast = -0.05
            l.curves[0] = pts([0.07, 0.28, 0.5, 0.74, 0.95])
            l.curves[3] = pts([0.04, 0.27, 0.51, 0.75, 0.98])
            l.selective[4].saturation = 0.1   // 蓝
            return l
        }(),
        {
            var l = Look(id: "japanese", name: L("清新日系"))
            l.exposure = 0.3; l.contrast = -0.2
            l.highlights = -0.25; l.shadows = 0.3
            l.temperature = -200; l.tint = 3
            l.saturation = -0.12; l.vibrance = 0.15
            l.curves[0] = pts([0.05, 0.28, 0.52, 0.76, 0.98])
            l.selective[2].hue = 0.15; l.selective[2].luminance = 0.15     // 绿 → 偏青、提亮
            l.selective[3].luminance = 0.1
            return l
        }(),
        {
            var l = Look(id: "teal_orange", name: L("青橙电影"))
            l.contrast = 0.15; l.highlights = -0.2; l.shadows = 0.1
            l.vibrance = 0.1
            l.curves[0] = pts([0.02, 0.23, 0.5, 0.78, 0.98])
            l.curves[1] = pts([0, 0.235, 0.5, 0.77, 1])
            l.curves[3] = pts([0.06, 0.27, 0.49, 0.72, 0.93])
            l.selective[0].saturation = 0.1; l.selective[0].hue = 0.15      // 红 → 偏橙（肤色）
            l.selective[1].hue = -0.15; l.selective[1].saturation = 0.15    // 黄 → 偏橙
            l.selective[2].hue = 0.4; l.selective[2].saturation = -0.35     // 绿 → 青、压低
            l.selective[3].saturation = 0.15
            l.selective[4].hue = -0.2; l.selective[4].saturation = 0.1      // 蓝 → 偏青
            return l
        }(),
        {
            var l = Look(id: "bw_classic", name: L("经典黑白"))
            l.saturation = -1; l.contrast = 0.15
            l.curves[0] = pts([0.01, 0.22, 0.5, 0.79, 1])
            return l
        }(),
        {
            var l = Look(id: "fade", name: L("褪色"))
            l.saturation = -0.18; l.contrast = -0.1
            l.curves[0] = pts([0.09, 0.3, 0.52, 0.75, 0.94])
            return l
        }(),
        {
            var l = Look(id: "sony_st", name: L("Sony ST（标准）"))
            l.contrast = 0.04; l.vibrance = 0.05
            l.curves[0] = pts([0.005, 0.245, 0.50, 0.76, 0.995])
            return l
        }(),
        {
            var l = Look(id: "sony_pt", name: L("Sony PT（肖像）"))
            l.contrast = -0.05; l.highlights = -0.10; l.shadows = 0.08
            l.temperature = 140; l.tint = 4; l.saturation = -0.05; l.vibrance = 0.06
            l.selective[0].hue = 0.06; l.selective[0].saturation = -0.06; l.selective[0].luminance = 0.08
            l.selective[1].luminance = 0.06
            return l
        }(),
        {
            var l = Look(id: "sony_nt", name: L("Sony NT（中性）"))
            l.contrast = -0.12; l.highlights = -0.12; l.shadows = 0.10
            l.saturation = -0.15
            l.curves[0] = pts([0.02, 0.26, 0.50, 0.74, 0.98])
            return l
        }(),
        {
            var l = Look(id: "sony_vv", name: L("Sony VV（鲜明）"))
            l.contrast = 0.14; l.saturation = 0.22; l.vibrance = 0.20; l.blacks = -0.05
            l.curves[0] = pts([0.0, 0.225, 0.50, 0.785, 1.0])
            l.selective[2].saturation = 0.12
            l.selective[4].saturation = 0.16; l.selective[4].luminance = -0.06
            return l
        }(),
        {
            var l = Look(id: "sony_vv2", name: L("Sony VV2（鲜明 2）"))
            l.exposure = 0.10; l.contrast = 0.10; l.highlights = -0.08; l.shadows = 0.12
            l.saturation = 0.18; l.vibrance = 0.24
            l.curves[0] = pts([0.01, 0.245, 0.515, 0.785, 0.995])
            l.selective[3].saturation = 0.14; l.selective[4].saturation = 0.14
            return l
        }(),
        {
            var l = Look(id: "sony_fl", name: L("Sony FL（胶片）"))
            l.contrast = 0.14; l.highlights = -0.15; l.shadows = -0.06; l.blacks = -0.08
            l.saturation = -0.08; l.vibrance = 0.12
            l.curves[0] = pts([0.03, 0.22, 0.49, 0.77, 0.98])
            l.curves[1] = pts([0.015, 0.23, 0.50, 0.77, 0.99])
            l.curves[3] = pts([0.04, 0.25, 0.49, 0.74, 0.96])
            l.selective[0].hue = 0.08; l.selective[0].saturation = -0.08
            l.selective[2].hue = 0.22; l.selective[2].saturation = -0.22; l.selective[2].luminance = -0.12
            l.selective[3].saturation = 0.12; l.selective[3].luminance = -0.10
            l.selective[4].hue = -0.12; l.selective[4].saturation = 0.10; l.selective[4].luminance = -0.15
            return l
        }(),
        {
            var l = Look(id: "sony_fl2", name: L("Sony FL2（胶片 2）"))
            l.contrast = -0.06; l.highlights = -0.22; l.shadows = 0.12; l.blacks = 0.06
            l.temperature = 280; l.tint = 4
            l.saturation = -0.16; l.vibrance = 0.08
            l.curves[0] = pts([0.06, 0.28, 0.51, 0.75, 0.95])
            l.curves[1] = pts([0.04, 0.275, 0.515, 0.765, 0.97])
            l.curves[3] = pts([0.045, 0.26, 0.49, 0.715, 0.92])
            l.selective[1].hue = -0.12; l.selective[1].saturation = 0.10; l.selective[1].luminance = 0.05
            l.selective[2].hue = -0.18; l.selective[2].saturation = -0.28; l.selective[2].luminance = -0.06
            l.selective[4].hue = -0.10; l.selective[4].saturation = -0.14; l.selective[4].luminance = 0.06
            return l
        }(),
        {
            var l = Look(id: "sony_fl3", name: L("Sony FL3（胶片 3）"))
            l.contrast = 0.10; l.highlights = -0.10; l.shadows = 0.04; l.whites = 0.08
            l.temperature = -120; l.tint = -2
            l.saturation = 0.06; l.vibrance = 0.18
            l.curves[0] = pts([0.02, 0.24, 0.50, 0.78, 0.99])
            l.curves[2] = pts([0.015, 0.245, 0.505, 0.775, 1.0])
            l.curves[3] = pts([0.035, 0.255, 0.51, 0.77, 0.99])
            l.selective[0].hue = 0.05; l.selective[0].saturation = 0.08
            l.selective[2].hue = 0.25; l.selective[2].saturation = -0.12; l.selective[2].luminance = 0.05
            l.selective[3].saturation = 0.18
            l.selective[4].hue = -0.15; l.selective[4].saturation = 0.20; l.selective[4].luminance = -0.08
            return l
        }(),
        {
            var l = Look(id: "sony_in", name: L("Sony IN（即时）"))
            l.contrast = -0.14; l.highlights = -0.18; l.shadows = 0.14; l.blacks = 0.08
            l.temperature = -140; l.tint = -4; l.saturation = -0.22
            l.curves[0] = pts([0.08, 0.29, 0.51, 0.74, 0.94])
            l.curves[2] = pts([0.06, 0.285, 0.515, 0.745, 0.95])
            l.curves[3] = pts([0.07, 0.285, 0.50, 0.72, 0.92])
            return l
        }(),
        {
            var l = Look(id: "sony_sh", name: L("Sony SH（柔和明亮）"))
            l.exposure = 0.35; l.contrast = -0.22; l.highlights = -0.20; l.shadows = 0.28; l.blacks = 0.08
            l.saturation = -0.14; l.vibrance = 0.08
            l.curves[0] = pts([0.05, 0.30, 0.55, 0.79, 0.98])
            return l
        }(),
        {
            var l = Look(id: "sony_bw", name: L("Sony BW（黑白）"))
            l.saturation = -1.0; l.contrast = 0.12; l.blacks = -0.05
            l.curves[0] = pts([0.01, 0.23, 0.50, 0.78, 0.99])
            return l
        }(),
        {
            var l = Look(id: "sony_se", name: L("Sony SE（棕褐色）"))
            l.saturation = -0.82; l.temperature = 1400; l.tint = 10; l.contrast = -0.04
            l.curves[0] = pts([0.04, 0.27, 0.51, 0.75, 0.96])
            return l
        }(),
    ]

    /// Which controls this look moves, in panel terms.
    var summary: String {
        var parts: [String] = []
        let names: [(WritableKeyPath<Look, Double>, String, String)] = [
            (\.exposure, L("曝光"), "%+.2f EV"), (\.contrast, L("对比度"), "%+.2f"),
            (\.highlights, L("高光"), "%+.2f"), (\.shadows, L("阴影"), "%+.2f"),
            (\.whites, L("白色"), "%+.2f"), (\.blacks, L("黑色"), "%+.2f"),
            (\.temperature, L("色温"), "%+.0f K"), (\.tint, L("色调"), "%+.0f"),
            (\.saturation, L("饱和度"), "%+.2f"), (\.vibrance, L("自然饱和度"), "%+.2f"),
        ]
        for (k, n, f) in names where self[keyPath: k] != 0 {
            parts.append(n + " " + String(format: f, self[keyPath: k]))
        }
        let ch = Channel.allCases.filter { !curves[$0.rawValue].isEmpty }.map(\.label)
        if !ch.isEmpty { parts.append(L("曲线 ") + ch.joined(separator: "/")) }
        let hues = [L("红"), L("黄"), L("绿"), L("青"), L("蓝"), L("洋红")]
        let sel = (0..<6).filter { !selective[$0].isIdentity }.map { hues[$0] }
        if !sel.isEmpty { parts.append(L("可选颜色 ") + sel.joined(separator: "/")) }
        return L("已写入参数：") + parts.joined(separator: L("、")) + L("。可在各面板继续修改。")
    }
}
