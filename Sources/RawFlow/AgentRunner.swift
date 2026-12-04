import SwiftUI

/// Runs the chat agent: builds the context, sends it with the skill
/// (Resources/agent-skill.md) as system prompt, and applies the returned
/// operations. Every reply is one undo step.
@MainActor
enum AgentRunner {
    nonisolated(unsafe) static let keys: [(String, WritableKeyPath<Params, Double>, ClosedRange<Double>)] = [
        ("hdrHeadroom", \.hdrHeadroom, 0...4),
        ("exposure", \.exposure, -5...5), ("contrast", \.contrast, -1...1), ("boost", \.boost, 0...1),
        ("highlights", \.highlights, -1...1), ("shadows", \.shadows, -1...1),
        ("whites", \.whites, -1...1), ("blacks", \.blacks, -1...1),
        ("temperature", \.temperature, 2000...12000), ("tint", \.tint, -150...150),
        ("saturation", \.saturation, -1...1), ("vibrance", \.vibrance, -1...1),
        ("sharpness", \.sharpness, 0...1), ("detail", \.detail, 0...1),
        ("luminanceNR", \.luminanceNR, 0...1), ("colorNR", \.colorNR, 0...1), ("moire", \.moire, 0...1),
        ("defringePurple", \.defringePurple, 0...1),
        ("defringePurpleHueLo", \.defringePurpleHueLo, 200...360), ("defringePurpleHueHi", \.defringePurpleHueHi, 200...360),
        ("defringeGreen", \.defringeGreen, 0...1),
        ("defringeGreenHueLo", \.defringeGreenHueLo, 40...200), ("defringeGreenHueHi", \.defringeGreenHueHi, 40...200),
        ("defringeRadius", \.defringeRadius, 0...1),
        ("caRed", \.caRed, -1...1), ("caBlue", \.caBlue, -1...1),
        ("grainAmount", \.grainAmount, 0...1), ("grainSize", \.grainSize, 0...1),
        ("grainRoughness", \.grainRoughness, 0...1),
        ("texture", \.texture, -1...1), ("clarity", \.clarity, -1...1), ("dehaze", \.dehaze, -1...1),
        ("straighten", \.straighten, -15...15), ("distortion", \.distortion, -1...1), ("vignette", \.vignette, -1...1),
    ]
    static let channels = ["rgb", "red", "green", "blue"]
    static let hues = ["red", "yellow", "green", "cyan", "blue", "magenta"]

    static func submit(_ text: String, model: AppModel) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !model.agentBusy else { return }
        model.chat.append(ChatMessage(role: "user", text: trimmed))
        model.agentBusy = true
        defer { model.agentBusy = false }

        guard let settings = Agent.loadSettings() else {
            model.chat.append(ChatMessage(role: "assistant", text: L("⚠️ 还没有配置 API，点右下角的钥匙按钮，输入口令或填写自己的 API")))
            return
        }
        guard !model.images.isEmpty else {
            model.chat.append(ChatMessage(role: "assistant", text: L("先点左上角的 + 导入照片")))
            return
        }
        for i in model.selectedItems { await RenderService.shared.ensureDefaults(i) }
        let initialTargets = model.selectedItems.map { ChatTarget(id: $0.id, name: $0.name) }
        do {
            let raw = try await Agent.send(userText: context(model) + (Loc.isChinese ? "" : "\n\n(The app UI is in English: write `reply` in English.)") + "\n\n用户: " + trimmed, settings: settings)
            guard let obj = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
                throw NSError(domain: "Agent", code: 3, userInfo: [NSLocalizedDescriptionKey: L("回复不是 JSON")])
            }
            let actions = obj["actions"] as? [[String: Any]] ?? []
            let (notes, actionTargets) = await applyWithTargets(actions, model: model)
            let reply = (obj["reply"] as? String ?? "") + (notes.isEmpty ? "" : "\n" + notes.joined(separator: "\n"))
            let replyTargets = actionTargets.isEmpty ? initialTargets : actionTargets
            model.chat.append(ChatMessage(role: "assistant", text: reply.isEmpty ? L("好了") : reply, targets: replyTargets))
        } catch {
            model.chat.append(ChatMessage(role: "assistant", text: "⚠️ \(error.localizedDescription)", targets: initialTargets))
        }
    }

    // MARK: context

    static func f(_ v: Double, _ d: Int = 2) -> String { String(format: "%.\(d)f", v) }

    static func context(_ model: AppModel) -> String {
        var s = "当前标签页: \(model.tab.label) (\(["exposure", "color", "detail", "transform", "gainMap", "heal"][model.tab.rawValue]))\n"
        s += "图库 \(model.images.count) 张: " + model.images.map { i in
            var t = i.name
            if i.rating > 0 { t += " ★\(i.rating)" }
            if i.flag != .none { t += i.flag == .pick ? " pick" : " reject" }
            if i.label != .none { t += " label=\(i.label.key)" }
            return t
        }.joined(separator: ", ") + "\n"
        let sel = model.selectedItems
        guard !sel.isEmpty else { return s + "选中照片: 无（需要先 select）" }
        s += "选中照片 \(sel.count) 张:\n"
        for i in sel { s += describe(i) + "\n" }
        return s
    }

    static func describe(_ i: ImageItem) -> String {
        let p = i.params
        var s = "## \(i.name)"
        if let info = i.info {
            s += " — " + [info.camera, info.lens, info.focal, info.aperture, info.shutter, info.iso, info.bias]
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        s += "\nstars=\(i.rating) flag=\(["none", "pick", "reject"][i.flag.rawValue]) label=\(i.label == .none ? "none" : i.label.key)"
        if let h = i.histogram {
            let n = max(1e-6, h.l.reduce(0, +))
            let mean = zip(h.l.indices, h.l).reduce(0.0) { $0 + Double($1.0) / Double(h.l.count - 1) * Double($1.1) } / Double(n)
            let lo = Double(h.l.prefix(2).reduce(0, +)) / Double(n), hi = Double(h.l.suffix(2).reduce(0, +)) / Double(n)
            s += " luma_mean=\(f(mean)) clipped_black=\(f(lo * 100, 1))% clipped_white=\(f(hi * 100, 1))%"
            if h.peakHeadroomEV > 0 { s += " hdr_peak_ev=+\(f(h.peakHeadroomEV, 1))" }
            if p.hdr && h.hdrPixelRatio > 0 { s += " hdr_pixels=\(f(h.hdrPixelRatio * 100, 1))%" }
        }
        s += "\nhdr=\(p.hdr) " + keys.map { "\($0.0)=\(f(p[keyPath: $0.1]))" }.joined(separator: " ")
        s += " quarterTurns=\(p.quarterTurns) flipH=\(p.flipH) lensCorrection=\(p.lensCorrection)"
        s += "\nstyle=\(p.style) amount=\(f(p.styleAmount)) aspect=\(p.aspect) crop=[\(f(p.crop.minX)),\(f(p.crop.minY)),\(f(p.crop.width)),\(f(p.crop.height))]"
        if !p.guides.isEmpty { s += " perspectiveGuides=\(p.guides.count)" }
        for (c, pts) in p.grade.curves.enumerated() where pts != CurvePoint.identity {
            s += "\ncurve \(channels[c]): " + pts.map { "[\(f($0.x)),\(f($0.y))]" }.joined(separator: ",")
        }
        for (c, l) in p.grade.levels.enumerated() where !l.isIdentity {
            s += "\nlevels \(channels[c]): input=\(l.input.map { f($0) }) output=\(l.output.map { f($0) })"
        }
        for (c, a) in p.grade.selective.enumerated() where !a.isIdentity || a.range != 1 {
            s += "\nselective \(hues[c]): hue=\(f(a.hue)) saturation=\(f(a.saturation)) luminance=\(f(a.luminance)) range=\(f(a.range))"
        }
        return s
    }

    // MARK: actions

    static func names(_ v: Any?) -> [String]? {
        if let s = v as? String { return s == "*" ? nil : [s] }
        if let a = v as? [String] { return a.contains("*") ? nil : a }
        return nil
    }

    static func targets(_ a: [String: Any], _ model: AppModel) -> [ImageItem] {
        guard let n = names(a["image"] ?? a["images"]) else { return model.selectedItems }
        return model.images.filter { n.contains($0.name) }
    }

    static func num(_ v: Any?) -> Double? {
        if let d = v as? Double { return d }
        if let i = v as? Int { return Double(i) }
        if let b = v as? Bool { return b ? 1 : 0 }
        if let s = v as? String { return Double(s) }
        return nil
    }

    static func points(_ v: Any?, maxVal: Double = 1.0) -> [CurvePoint]? {
        guard let arr = v as? [Any] else { return nil }
        var pts: [CurvePoint] = arr.compactMap { e in
            if let p = e as? [Any], p.count == 2, let x = num(p[0]), let y = num(p[1]) {
                return CurvePoint(x: min(maxVal, max(0, x)), y: min(maxVal, max(0, y)))
            }
            if let d = e as? [String: Any], let x = num(d["x"]), let y = num(d["y"]) {
                return CurvePoint(x: min(maxVal, max(0, x)), y: min(maxVal, max(0, y)))
            }
            return nil
        }.sorted { $0.x < $1.x }
        guard pts.count >= 2 else { return nil }
        if pts.first!.x > 0 { pts.insert(CurvePoint(x: 0, y: 0), at: 0) }
        if pts.last!.x < 1 { pts.append(CurvePoint(x: 1, y: 1)) }
        if pts.count == 2,
           abs(pts[0].x) < 1e-4, abs(pts[0].y) < 1e-4,
           abs(pts[1].x - Grading.hdrMaxCurve) < 1e-4, abs(pts[1].y - Grading.hdrMaxCurve) < 1e-4 {
            return CurvePoint.identity
        }
        return pts
    }

    static func five(_ v: Any?) -> [Double]? {
        guard let a = v as? [Any] else { return nil }
        let d = a.compactMap(num).map { min(1, max(0, $0)) }
        return d.count == 5 ? d.sorted() : nil
    }

    static func imageSize(_ i: ImageItem) -> CGSize {
        if let p = i.preview { return CGSize(width: p.width, height: p.height) }
        if let t = i.thumbnail { return t.size }
        return CGSize(width: 3, height: 2)
    }

    /// Returns notes for things that didn't work, appended to the reply.
    static func apply(_ actions: [[String: Any]], model: AppModel) async -> [String] {
        await applyWithTargets(actions, model: model).notes
    }

    /// Applies `actions`, returning any warning notes and the ordered list of target photos acted on.
    static func applyWithTargets(_ actions: [[String: Any]], model: AppModel) async -> (notes: [String], targets: [ChatTarget]) {
        guard !actions.isEmpty else { return ([], []) }
        let before = model.snapshot(model.images)
        var notes: [String] = []
        var touched = Set<UUID>()
        var affectedOrder: [UUID] = []
        var affectedSet = Set<UUID>()
        func record(_ items: [ImageItem]) {
            for i in items where affectedSet.insert(i.id).inserted {
                affectedOrder.append(i.id)
            }
        }
        func edit(_ items: [ImageItem], _ f: (ImageItem, inout Params) -> Void) {
            record(items)
            for i in items {
                var p = i.params
                f(i, &p)
                if p != i.params { i.params = p; touched.insert(i.id) }
            }
        }

        for a in actions {
            let op = a["op"] as? String ?? ""
            switch op {
            case "set":
                edit(targets(a, model)) { _, p in
                    // Older replies put the template inside "set".
                    if let s = a["style"] as? String, Look.find(s) != nil || s == "none", s != p.style { Look.switchTo(s, &p) }
                    if let v = num(a["styleAmount"]) { Look.setAmount(v, &p) }
                    for (name, key, range) in keys {
                        if let v = num(a[name]) { p[keyPath: key] = min(range.upperBound, max(range.lowerBound, v)) }
                    }
                    if let v = num(a["quarterTurns"]) {
                        let t = Int(v.rounded())
                        if t != p.quarterTurns { p.quarterTurns = t; p.crop = CGRect(x: 0, y: 0, width: 1, height: 1) }
                    }
                    if let v = a["hdr"] as? Bool { p.hdr = v }
                    if let v = a["flipH"] as? Bool { p.flipH = v }
                    if let v = a["lensCorrection"] as? Bool { p.lensCorrection = v }
                }
            case "style":
                edit(targets(a, model)) { _, p in
                    if let s = a["style"] as? String, s == "none" || Look.find(s) != nil, s != p.style { Look.switchTo(s, &p) }
                    if let v = num(a["amount"]) { Look.setAmount(v, &p) }
                }
            case "curve":
                guard let c = channels.firstIndex(of: a["channel"] as? String ?? "rgb"),
                      points(a["points"], maxVal: Grading.hdrMaxCurve) != nil else {
                    notes.append(L("（曲线参数无效，已跳过）")); continue
                }
                edit(targets(a, model)) { _, p in
                    let maxVal = p.hdr ? Grading.hdrMaxCurve : 1.0
                    if let pts = points(a["points"], maxVal: maxVal) {
                        p.grade.curves[c] = pts
                    }
                }
            case "levels":
                guard let c = channels.firstIndex(of: a["channel"] as? String ?? "rgb") else { continue }
                edit(targets(a, model)) { _, p in
                    if let v = five(a["input"]) { p.grade.levels[c].input = v }
                    if let v = five(a["output"]) { p.grade.levels[c].output = v }
                }
            case "selective":
                guard let c = hues.firstIndex(of: a["color"] as? String ?? "") else {
                    notes.append(L("（可选颜色的颜色名无效，已跳过）")); continue
                }
                edit(targets(a, model)) { _, p in
                    if let v = num(a["hue"]) { p.grade.selective[c].hue = min(1, max(-1, v)) }
                    if let v = num(a["saturation"]) { p.grade.selective[c].saturation = min(1, max(-1, v)) }
                    if let v = num(a["luminance"]) { p.grade.selective[c].luminance = min(1, max(-1, v)) }
                    if let v = num(a["range"]) { p.grade.selective[c].range = min(2, max(0, v)) }
                }
            case "crop":
                edit(targets(a, model)) { i, p in
                    if let r = a["rect"] as? [Any], r.count == 4 {
                        let v = r.compactMap(num)
                        guard v.count == 4 else { return }
                        let x = min(1, max(0, v[0])), y = min(1, max(0, v[1]))
                        p.crop = CGRect(x: x, y: y, width: min(1 - x, max(0.02, v[2])), height: min(1 - y, max(0.02, v[3])))
                        p.aspect = "free"
                    } else if let id = a["aspect"] as? String {
                        p.aspect = id
                        if let r = CropAspect.ratio(id, imageSize: imageSize(i)) {
                            p.crop = AppModel.fit(ratio: r, around: p.crop, imageSize: imageSize(i))
                        }
                    }
                }
            case "autoLevel":
                var found = 0
                let items = targets(a, model)
                record(items)
                for i in items {
                    if let ang = await Renderer.shared.detectHorizon(url: i.url, params: i.params) {
                        i.params.straighten = ang; touched.insert(i.id); found += 1
                    }
                }
                if found < items.count { notes.append(L("（自动拉直：%d/%d 张识别到水平线）", found, items.count)) }
            case "reset":
                let what = a["what"] as? String ?? "all"
                edit(targets(a, model)) { i, p in reset(&p, what, i.defaults ?? Params()) }
            case "copy":
                guard let from = a["from"] as? String, let src = model.images.first(where: { $0.name == from }) else {
                    notes.append(L("（找不到要复制的照片）")); continue
                }
                let to = (names(a["to"]).map { n in model.images.filter { n.contains($0.name) } } ?? model.selectedItems)
                    .filter { $0.id != src.id }
                let tr = a["transform"] as? Bool ?? false
                edit(to) { _, p in
                    let keep = p
                    p = src.params
                    if !tr {
                        p.quarterTurns = keep.quarterTurns; p.flipH = keep.flipH; p.straighten = keep.straighten
                        p.guides = keep.guides; p.crop = keep.crop; p.aspect = keep.aspect
                    }
                }
            case "rating":
                if let v = num(a["stars"]) {
                    let items = targets(a, model)
                    record(items)
                    for i in items {
                        i.rating = min(5, max(0, Int(v.rounded())))
                        RatingStore.write(i.url, rating: i.rating, flag: i.flag, label: i.label)
                    }
                }
            case "flag":
                let fl: Flag = ["pick": .pick, "reject": .reject][a["flag"] as? String ?? ""] ?? .none
                let items = targets(a, model)
                record(items)
                model.setFlag(fl, for: items)
            case "label":
                let l = ColorLabel.allCases.first { $0.key == (a["label"] as? String ?? "").lowercased() } ?? .none
                let items = targets(a, model)
                record(items)
                for i in items {
                    i.label = l
                    RatingStore.write(i.url, rating: i.rating, flag: i.flag, label: i.label)
                }
            case "select":
                let pick: [ImageItem]
                if let filter = a["filter"] as? String {
                    pick = model.images.filter { matches($0, filter) }
                } else if let n = names(a["images"] ?? a["image"]) {
                    pick = model.images.filter { n.contains($0.name) }
                } else {
                    pick = model.images
                }
                record(pick)
                model.selection = Set(pick.map(\.id))
                for i in pick { await RenderService.shared.ensureDefaults(i) }
                if pick.isEmpty { notes.append(L("（没有符合条件的照片）")) }
            case "tab":
                let tabs = ["exposure": ToolTab.exposure, "color": .color, "detail": .detail, "transform": .transform]
                if let t = tabs[a["tab"] as? String ?? ""] {
                    if model.panelCollapsed { model.panelCollapsed = false }
                    model.switchTab(t)
                }
            case "view":
                if let v = a["scopes"] as? Bool { model.showScopes = v }
                if let v = a["info"] as? Bool { model.showInfo = v }
                if let v = a["compare"] as? Bool { model.compareOn = v }
                if let v = a["sdrProof"] as? Bool { model.setSDRProof(v) }
            case "export":
                model.exportRequested = true
            default:
                if !op.isEmpty { notes.append(L("（不支持的操作 %@）", op)) }
            }
        }
        let changed = model.images.filter { touched.contains($0.id) }
        if !changed.isEmpty {
            model.recordExternalEdit(items: changed, before: before, title: L("AI 调整"), icon: "sparkles")
        }
        changed.forEach { $0.suggestion = nil }
        RenderService.shared.render(changed)
        let byID = Dictionary(uniqueKeysWithValues: model.images.map { ($0.id, $0) })
        let resolved = affectedOrder.compactMap { id in byID[id].map { ChatTarget(id: $0.id, name: $0.name) } }
        return (notes, resolved)
    }

    static func matches(_ i: ImageItem, _ filter: String) -> Bool {
        let f = filter.replacingOccurrences(of: " ", with: "").lowercased()
        if f == "all" { return true }
        if f.hasPrefix("label=") {
            let k = String(f.dropFirst(6))
            return (k == "none" ? ColorLabel.none : ColorLabel.allCases.first { $0.key == k }) == i.label
        }
        if f.hasPrefix("flag=") { return ["pick": Flag.pick, "reject": .reject, "none": .none][String(f.dropFirst(5))] == i.flag }
        for (opr, test) in [(">=", { (a: Int, b: Int) in a >= b }), ("<=", { $0 <= $1 }), ("=", { $0 == $1 }),
                            (">", { $0 > $1 }), ("<", { $0 < $1 })] as [(String, (Int, Int) -> Bool)] {
            if f.hasPrefix("stars" + opr), let n = Int(f.dropFirst(5 + opr.count)) { return test(i.rating, n) }
        }
        return false
    }

    static func reset(_ p: inout Params, _ what: String, _ d: Params) {
        func copy(_ ks: [WritableKeyPath<Params, Double>]) { for k in ks { p[keyPath: k] = d[keyPath: k] } }
        switch what {
        case "tone":
            p.hdr = d.hdr; p.hdrHeadroom = d.hdrHeadroom
            copy([\.exposure, \.contrast, \.boost, \.highlights, \.shadows, \.whites, \.blacks])
        case "color":
            copy([\.temperature, \.tint, \.saturation, \.vibrance])
            p.grade.selective = ColorGrade().selective
        case "curves": p.grade.curves = ColorGrade().curves
        case "levels": p.grade.levels = ColorGrade().levels
        case "selective": p.grade.selective = ColorGrade().selective
        case "detail": copy([\.sharpness, \.detail, \.luminanceNR, \.colorNR, \.moire, \.defringePurple, \.defringePurpleHueLo, \.defringePurpleHueHi, \.defringeGreen, \.defringeGreenHueLo, \.defringeGreenHueHi, \.defringeRadius, \.grainAmount, \.grainSize, \.grainRoughness, \.texture, \.clarity, \.dehaze])
        case "transform":
            p.quarterTurns = d.quarterTurns; p.flipH = d.flipH; p.straighten = d.straighten
            p.guides = d.guides; p.crop = d.crop; p.aspect = d.aspect
        case "style": Look.switchTo("none", &p)
        default: p = d
        }
    }
}
