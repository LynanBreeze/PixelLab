import SwiftUI

/// Panel width is shared by every tab and set by dragging the panel's left edge.
let panelWidthRange: ClosedRange<CGFloat> = 300...640

struct ToolPanel: View {
    @Environment(AppModel.self) var model
    @AppStorage("panelWidth") private var panelWidth: Double = 380

    var body: some View {
        ZStack {
            if model.selection.isEmpty {
                ContentUnavailableView(L("未选择照片"), systemImage: "slider.horizontal.3",
                                       description: Text(L("在左侧选中照片后可以调整参数")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
            ScrollView {
                content(model.tab)
                    .padding(16)
                    .frame(width: panelWidth)
            }
            .scrollIndicators(.never)
            .id(model.tab)
            .transition(.asymmetric(
                insertion: .move(edge: model.tabForward ? .bottom : .top).combined(with: .opacity),
                removal: .move(edge: model.tabForward ? .top : .bottom).combined(with: .opacity)))
            }
        }
        .frame(width: panelWidth)
        .frame(maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .disabled(model.selection.isEmpty)
        .overlay(alignment: .leading) { resizeHandle }
        .padding(.vertical, 12)
    }

    /// Strip on the left edge; dragging left widens the panel.
    var resizeHandle: some View {
        Resizer(axis: .horizontal, value: $panelWidth,
                range: Double(panelWidthRange.lowerBound)...Double(panelWidthRange.upperBound),
                sign: -1, reset: 380)
            .offset(x: -5)
    }

    @ViewBuilder
    func content(_ t: ToolTab) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch t {
            case .exposure:
                SectionHeader(title: L("曝光"), icon: "sun.max", dropper: .exposure) {
                    model.resetGroup { p, d in
                        p.hdr = d.hdr
                        p.hdrHeadroom = d.hdrHeadroom
                        p.exposure = d.exposure; p.contrast = d.contrast; p.boost = d.boost
                        p.highlights = d.highlights; p.shadows = d.shadows
                        p.whites = d.whites; p.blacks = d.blacks
                    }
                }
                Toggle(L("HDR"), isOn: Binding(
                    get: { model.primarySelection?.params.hdr ?? false },
                    set: { value in
                        model.mutate {
                            $0.hdr = value
                            if value && $0.hdrHeadroom <= 0 { $0.hdrHeadroom = 2.0 }
                        }
                        if !value {
                            model.setSDRProof(false)
                            model.setShowGainMapMask(false)
                        }
                    }
                ))
                .toggleStyle(.switch)
                if model.primarySelection?.params.hdr == true {
                    SliderRow(L("高光余量"), \.hdrHeadroom, 0...4, unit: " EV", fmt: "+%.1f", centered: false)
                    Toggle(L("SDR 兼容预览"), isOn: Binding(
                        get: { model.sdrProof },
                        set: { model.setSDRProof($0) }
                    ))
                    .toggleStyle(.switch)
                    Text(model.sdrProof
                         ? L("正在显示被系统色调映射压缩为 SDR 后的效果（如 iOS 低电量模式或不支持 HDR 的应用）。")
                         : (model.displayPotentialEV > 0.05
                            ? L("显示器支持 +%.1f EV · 开启「SDR 兼容预览」可检查非 HDR 环境显示效果", model.displayPotentialEV)
                            : L("当前为 SDR 显示器 · 可结合示波器调色，或开启「SDR 兼容预览」检查压缩效果")))
                        .font(.caption)
                        .foregroundStyle(model.sdrProof ? Color.cyan : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let item = model.primarySelection, let hist = item.histogram {
                    let advice = hist.exposureAssessment(hdr: item.params.hdr, headroomEV: item.params.hdrHeadroom)
                    ExposureAdviceBanner(advice: advice) {
                        model.mutate {
                            $0.exposure = min(5.0, max(-5.0, $0.exposure + advice.suggestedDeltaEV))
                        }
                    }
                }
                SliderRow(L("曝光"), \.exposure, -5...5, unit: " EV", fmt: "%+.2f")
                SliderRow(L("对比度"), \.contrast, -1...1)
                SliderRow(L("基础曲线"), \.boost, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("高光"), \.highlights, -1...1)
                SliderRow(L("阴影"), \.shadows, -1...1)
                SliderRow(L("白色"), \.whites, -1...1)
                SliderRow(L("黑色"), \.blacks, -1...1)
                Divider().padding(.vertical, 8)
                CurvesEditor()
                Divider().padding(.vertical, 8)
                LevelsEditor()
            case .color:
                SectionHeader(title: L("白平衡"), icon: "thermometer.medium", dropper: .whiteBalance) { model.resetGroup([\.temperature, \.tint]) }
                WhiteBalancePresetRow()
                SliderRow(L("色温"), \.temperature, 2000...12000, unit: " K", fmt: "%.0f",
                          gradient: [Color(red: 0.3, green: 0.5, blue: 1), .white, Color(red: 1, green: 0.7, blue: 0.2)])
                SliderRow(L("色调"), \.tint, -150...150, fmt: "%+.0f",
                          gradient: [.green, .white, Color(red: 1, green: 0, blue: 1)])
                SectionHeader(title: L("色彩"), icon: "paintpalette") { model.resetGroup([\.saturation, \.vibrance]) }.padding(.top, 10)
                SliderRow(L("饱和度"), \.saturation, -1...1)
                SliderRow(L("自然饱和度"), \.vibrance, -1...1)
                Divider().padding(.vertical, 8)
                SelectiveColorEditor()
            case .detail:
                SectionHeader(title: L("锐化"), icon: "triangle") { model.resetGroup([\.sharpness, \.detail]) }
                SliderRow(L("锐度"), \.sharpness, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("细节"), \.detail, 0...1, fmt: "%.2f", centered: false)
                SectionHeader(title: L("降噪"), icon: "circle.grid.3x3") {
                    model.resetGroup { p, d in
                        p.aiDenoise = d.aiDenoise
                        p.luminanceNR = d.luminanceNR
                        p.colorNR = d.colorNR
                        p.moire = d.moire
                    }
                }.padding(.top, 10)
                if model.primarySelection?.supportsAIDenoise == true {
                    Toggle(L("AI 降噪 (RAW 9)"), isOn: Binding(
                        get: { model.primarySelection?.params.aiDenoise ?? false },
                        set: { v in model.mutate { $0.aiDenoise = v } }
                    ))
                    .toggleStyle(.switch)
                    if model.primarySelection?.params.aiDenoise == true {
                        Text(L("使用 Apple RAW 9 神经网络联合去马赛克与降噪，彩噪由模型自动消除。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                SliderRow(L("亮度降噪"), \.luminanceNR, 0...1, fmt: "%.2f", centered: false)
                let aiDenoiseOn = (model.primarySelection?.supportsAIDenoise == true) && (model.primarySelection?.params.aiDenoise == true)
                SliderRow(L("色彩降噪"), \.colorNR, 0...1, fmt: "%.2f", centered: false)
                    .disabled(aiDenoiseOn)
                    .opacity(aiDenoiseOn ? 0.45 : 1)
                SliderRow(L("摩尔纹"), \.moire, 0...1, fmt: "%.2f", centered: false)
                SectionHeader(title: L("去边"), icon: "camera.filters", dropper: .defringe) {
                    model.resetGroup([
                        \.caRed, \.caBlue,
                        \.defringePurple, \.defringePurpleHueLo, \.defringePurpleHueHi,
                        \.defringeGreen, \.defringeGreenHueLo, \.defringeGreenHueHi,
                        \.defringeRadius,
                    ])
                }
                .padding(.top, 10)
                SliderRow(L("红/青色差"), \.caRed, -1...1)
                SliderRow(L("蓝/黄色差"), \.caBlue, -1...1)
                SliderRow(L("去紫边"), \.defringePurple, 0...1, fmt: "%.2f", centered: false)
                HueRangeSlider(label: L("紫边色度"), loKey: \.defringePurpleHueLo, hiKey: \.defringePurpleHueHi, domain: 200...360)
                SliderRow(L("去绿边"), \.defringeGreen, 0...1, fmt: "%.2f", centered: false)
                HueRangeSlider(label: L("绿边色度"), loKey: \.defringeGreenHueLo, hiKey: \.defringeGreenHueHi, domain: 40...200)
                SliderRow(L("边缘范围"), \.defringeRadius, 0...1, fmt: "%.2f", centered: false)
                SectionHeader(title: L("颗粒"), icon: "aqi.medium") { model.resetGroup([\.grainAmount, \.grainSize, \.grainRoughness]) }.padding(.top, 10)
                SliderRow(L("数量"), \.grainAmount, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("大小"), \.grainSize, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("粗糙度"), \.grainRoughness, 0...1, fmt: "%.2f", centered: false)
                SectionHeader(title: L("效果"), icon: "cloud.fog") { model.resetGroup([\.texture, \.clarity, \.dehaze]) }.padding(.top, 10)
                SliderRow(L("纹理"), \.texture, -1...1)
                SliderRow(L("清晰度"), \.clarity, -1...1)
                SliderRow(L("去雾"), \.dehaze, -1...1)
            case .transform:
                TransformControls()
            case .gainMap:
                GainMapControls()
            case .mask:
                MaskControls()
            case .heal:
                HealControls()
            }
        }
    }
}

/// Value shown = first selected image. Dragging writes only this key to every
/// selected image. The hover icon or a double-click resets each image to its own as-shot value.
struct SliderRow: View {
    @Environment(AppModel.self) var model
    let label: String
    let key: WritableKeyPath<Params, Double>
    let range: ClosedRange<Double>
    var unit: String
    var fmt: String
    var centered: Bool
    var gradient: [Color]?

    init(_ label: String, _ key: WritableKeyPath<Params, Double>, _ range: ClosedRange<Double>,
         unit: String = "", fmt: String = "%+.2f", centered: Bool = true, gradient: [Color]? = nil) {
        self.label = label; self.key = key; self.range = range
        self.unit = unit; self.fmt = fmt; self.centered = centered; self.gradient = gradient
    }

    var body: some View {
        BarSlider(label: label,
                  value: Binding(get: { model.primarySelection?.params[keyPath: key] ?? range.lowerBound },
                                 set: { model.set(key, $0) }),
                  range: range, gradient: gradient, centered: centered, fmt: fmt, unit: unit,
                  onReset: { model.reset(key) })
    }
}

/// Dual-thumb spectrum range slider for selecting a hue band (e.g. purple/green defringe).
struct HueRangeSlider: View {
    @Environment(AppModel.self) var model
    let label: String
    let loKey: WritableKeyPath<Params, Double>?
    let hiKey: WritableKeyPath<Params, Double>?
    let customLo: Double?
    let customHi: Double?
    let onSet: ((Double, Double) -> Void)?
    let onReset: (() -> Void)?
    let domain: ClosedRange<Double>
    var minSpan: Double = 10

    init(label: String, loKey: WritableKeyPath<Params, Double>, hiKey: WritableKeyPath<Params, Double>,
         domain: ClosedRange<Double>, minSpan: Double = 10) {
        self.label = label; self.loKey = loKey; self.hiKey = hiKey
        self.customLo = nil; self.customHi = nil; self.onSet = nil; self.onReset = nil
        self.domain = domain; self.minSpan = minSpan
    }

    init(label: String, lo: Double, hi: Double, domain: ClosedRange<Double>, minSpan: Double = 10,
         onSet: @escaping (Double, Double) -> Void, onReset: @escaping () -> Void) {
        self.label = label; self.loKey = nil; self.hiKey = nil
        self.customLo = lo; self.customHi = hi; self.onSet = onSet; self.onReset = onReset
        self.domain = domain; self.minSpan = minSpan
    }

    private enum DragTarget { case lo, hi, band(startLo: Double, startHi: Double) }
    @State private var dragTarget: DragTarget?
    @State private var hovering = false

    private var lo: Double {
        let v = customLo ?? (loKey.flatMap { model.primarySelection?.params[keyPath: $0] }) ?? domain.lowerBound
        return min(domain.upperBound - minSpan, max(domain.lowerBound, v))
    }

    private var hi: Double {
        let v = customHi ?? (hiKey.flatMap { model.primarySelection?.params[keyPath: $0] }) ?? domain.upperBound
        return max(lo + minSpan, min(domain.upperBound, v))
    }

    private func writeRange(_ newLo: Double, _ newHi: Double) {
        if let onSet {
            onSet(newLo, newHi)
        } else if let loKey, let hiKey {
            model.mutate(coalesce: "hueRange") {
                $0[keyPath: loKey] = newLo
                $0[keyPath: hiKey] = newHi
            }
        }
    }

    private func resetRange() {
        if let onReset { onReset() }
        else if let loKey, let hiKey { model.resetGroup([loKey, hiKey]) }
    }

    private var spectrumColors: [Color] {
        let steps = 8
        let span = domain.upperBound - domain.lowerBound
        return (0...steps).map { i in
            let deg = domain.lowerBound + span * Double(i) / Double(steps)
            let h = deg.truncatingRemainder(dividingBy: 360) / 360
            return Color(hue: h < 0 ? h + 1 : h, saturation: 0.85, brightness: 0.92)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            bar
            Button { resetRange() } label: { ResetGlyph().frame(height: 30) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .opacity(hovering ? 1 : 0)
                .help(L("恢复默认"))
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hovering = h } }
    }

    private var bar: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let span = domain.upperBound - domain.lowerBound
            let tLo = (lo - domain.lowerBound) / span
            let tHi = (hi - domain.lowerBound) / span
            let xLo = tLo * w
            let xHi = tHi * w

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(LinearGradient(colors: spectrumColors.map { $0.opacity(0.42) },
                                         startPoint: .leading, endPoint: .trailing))
                // Dim outside selected band
                Rectangle().fill(.black.opacity(0.58))
                    .frame(width: max(0, xLo))
                Rectangle().fill(.black.opacity(0.58))
                    .frame(width: max(0, w - xHi))
                    .offset(x: xHi)
                // Active band top/bottom highlight
                Rectangle().fill(.white.opacity(0.10))
                    .frame(width: max(0, xHi - xLo))
                    .offset(x: xLo)
                // Left & right handles
                Capsule().fill(.white.opacity(0.92))
                    .frame(width: 3, height: 22)
                    .offset(x: min(w - 3, max(0, xLo - 1.5)))
                Capsule().fill(.white.opacity(0.92))
                    .frame(width: 3, height: 22)
                    .offset(x: min(w - 3, max(0, xHi - 1.5)))
                HStack {
                    Text(label)
                    Spacer()
                    Text(String(format: "%.0f° – %.0f°", lo, hi))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in
                    let curLo = lo, curHi = hi
                    if dragTarget == nil {
                        let sx = v.startLocation.x
                        let dLo = abs(sx - xLo), dHi = abs(sx - xHi)
                        let grabThreshold: CGFloat = 14
                        if dLo <= grabThreshold && dLo <= dHi {
                            dragTarget = .lo
                        } else if dHi <= grabThreshold {
                            dragTarget = .hi
                        } else if sx > xLo && sx < xHi {
                            dragTarget = .band(startLo: curLo, startHi: curHi)
                        } else {
                            dragTarget = dLo < dHi ? .lo : .hi
                        }
                    }
                    let degAtX = domain.lowerBound + Double(min(w, max(0, v.location.x)) / w) * span
                    switch dragTarget {
                    case .lo:
                        let newLo = min(curHi - minSpan, max(domain.lowerBound, degAtX))
                        writeRange(newLo, curHi)
                    case .hi:
                        let newHi = max(curLo + minSpan, min(domain.upperBound, degAtX))
                        writeRange(curLo, newHi)
                    case .band(let startLo, let startHi):
                        let delta = Double(v.translation.width / w) * span
                        let width = startHi - startLo
                        let newLo = min(domain.upperBound - width, max(domain.lowerBound, startLo + delta))
                        writeRange(newLo, newLo + width)
                    case nil:
                        break
                    }
                }
                .onEnded { _ in dragTarget = nil })
            .onTapGesture(count: 2) { resetRange() }
        }
        .frame(height: 30)
    }
}

struct TransformControls: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer
    @State private var detecting = false
    @State private var note = ""

    var aspect: String { model.primarySelection?.params.aspect ?? "free" }

    var body: some View {
        let lens = Binding<Bool>(
            get: { model.primarySelection?.params.lensCorrection ?? true },
            set: { v in model.mutate { $0.lensCorrection = v } })
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: L("裁切"), icon: "crop") {
                model.mutate { $0.crop = CGRect(x: 0, y: 0, width: 1, height: 1); $0.aspect = "free" }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(CropAspect.all, id: \.id) { a in
                    Button { model.applyAspect(a.id, imageSize: viewer.imageSize) } label: {
                        Text(a.label).font(.callout).frame(maxWidth: .infinity, minHeight: 26)
                            .background(aspect == a.id ? Color.accentColor.opacity(0.45) : .white.opacity(0.07),
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack {
                Button { model.flipAspect(imageSize: viewer.imageSize) } label: {
                    Label(L("横竖互换"), systemImage: "rectangle.portrait.rotate")
                }
                .disabled(aspect == "free" || aspect == "1:1")
                Spacer()
                Text(L("拖动边框调整，在框外拖动重新框选")).font(.caption).foregroundStyle(.tertiary)
            }
            .buttonStyle(.glass)

            SectionHeader(title: L("旋转与拉直"), icon: "rotate.right") {
                model.mutate { $0.quarterTurns = 0; $0.flipH = false; $0.straighten = 0 }
            }
            .padding(.top, 10)
            HStack(spacing: 8) {
                Button { model.mutate { $0.quarterTurns -= 1; $0.crop = CGRect(x: 0, y: 0, width: 1, height: 1) } } label: {
                    Image(systemName: "rotate.left")
                }
                .help(L("向左旋转 90°"))
                Button { model.mutate { $0.quarterTurns += 1; $0.crop = CGRect(x: 0, y: 0, width: 1, height: 1) } } label: {
                    Image(systemName: "rotate.right")
                }
                .help(L("向右旋转 90°"))
                Button { model.mutate { $0.flipH.toggle() } } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .help(L("水平翻转"))
                Spacer()
                if model.transformTool == .straightenLine {
                    Button { withAnimation(.smooth) { model.transformTool = .crop } } label: {
                        Label(L("取消"), systemImage: "xmark")
                    }
                    .buttonStyle(.glassProminent)
                    .help(L("退出画线拉直"))
                } else {
                    Button { withAnimation(.smooth) { model.transformTool = .straightenLine } } label: {
                        Label(L("画线拉直"), systemImage: "ruler")
                    }
                    .disabled(model.selection.count != 1)
                    .help(L("在照片上点击或拖动两个点，按连线定义水平线或竖直线并自动拉直"))
                }
                Button { Task { await autoLevel() } } label: {
                    if detecting { ProgressView().controlSize(.small) } else { Label(L("自动水平"), systemImage: "level") }
                }
                .disabled(detecting)
                .help(L("优先按陀螺仪数据自动水平，无陀螺仪数据时自动识别地平线"))
            }
            .buttonStyle(.glass)
            if model.transformTool == .straightenLine {
                Text(L("在照片上点击或拖动两个点，自动按水平线或竖直线拉直（按 Esc 退出）。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
            SliderRow(L("拉直"), \.straighten, -15...15, unit: "°", fmt: "%+.1f")

            SectionHeader(title: L("透视"), icon: "perspective") {
                model.mutate { $0.guides = [] }
            }
            .padding(.top, 10)
            PerspectiveControls()
            Toggle(L("镜头校正"), isOn: lens).toggleStyle(.switch)
            if let name = model.primarySelection?.lensProfileName, model.primarySelection?.params.lensCorrection == true {
                Text("Lensfun · \(name)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            SliderRow(L("畸变"), \.distortion, -1...1)

            SectionHeader(title: L("暗角"), icon: "circle.dashed") { model.resetGroup([\.vignette]) }
                .padding(.top, 10)
            SliderRow(L("暗角"), \.vignette, -1...1)
        }
    }

    func autoLevel() async {
        detecting = true
        defer { detecting = false }
        var found = 0
        var usedGyro = 0
        for item in model.selectedItems {
            let hasGyro = item.params.guides.isEmpty
                && Renderer.metadataHorizonAngle(for: item.url, flipH: item.params.flipH) != nil
            if let a = await Renderer.shared.detectHorizon(url: item.url, params: item.params) {
                model.mutateItem(item) { $0.straighten = a }
                found += 1
                if hasGyro { usedGyro += 1 }
            }
        }
        if found == 0 {
            note = L("没有识别到明确的水平线")
        } else if model.selection.count > 1 {
            note = L("已拉直 %d/%d 张", found, model.selection.count)
        } else {
            note = usedGyro > 0 ? L("已按陀螺仪水平矫正") : ""
        }
    }
}

struct CropAspect {
    let id: String, label: String, ratio: Double?
    static let all: [CropAspect] = [
        .init(id: "free", label: L("自由"), ratio: nil), .init(id: "original", label: L("原始"), ratio: nil),
        .init(id: "1:1", label: "1:1", ratio: 1), .init(id: "4:5", label: "4:5", ratio: 4.0 / 5),
        .init(id: "3:2", label: "3:2", ratio: 3.0 / 2), .init(id: "4:3", label: "4:3", ratio: 4.0 / 3),
        .init(id: "16:9", label: "16:9", ratio: 16.0 / 9), .init(id: "2.39:1", label: "2.39:1", ratio: 2.39),
    ]
    static func ratio(_ id: String, imageSize: CGSize) -> Double? {
        if id == "original" { return imageSize.width / max(1, imageSize.height) }
        if id.hasSuffix("|v"), let r = ratio(String(id.dropLast(2)), imageSize: imageSize) { return 1 / r }
        return all.first { $0.id == id }?.ratio
    }
}

struct PerspectiveControls: View {
    @Environment(AppModel.self) var model
    var guides: [GuideLine] { model.primarySelection?.params.guides ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.transformTool == .perspective {
                Text(L("在照片上沿应当竖直或水平的边缘（楼体、门框、地平线）拖出 2–4 条参考线，松开后照片立即矫正。拖动端点微调，双击删除。"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.transformTool == .perspective {
                    Button { withAnimation(.smooth) { model.transformTool = .crop } } label: {
                        Label(L("完成"), systemImage: "checkmark")
                    }
                    .buttonStyle(.glassProminent)
                    .help(L("结束画参考线，回到裁切"))
                } else {
                    Button { withAnimation(.smooth) { model.transformTool = .perspective } } label: {
                        Label(guides.isEmpty ? L("开始矫正") : L("编辑参考线"), systemImage: "perspective")
                    }
                    .buttonStyle(.glass)
                    .disabled(model.selection.count != 1)
                }
                Spacer()
            }
            HStack {
                let v = guides.filter(\.vertical).count
                Label(L("竖线 %d", v), systemImage: "line.diagonal").rotationEffect(.zero)
                Label(L("横线 %d", guides.count - v), systemImage: "minus")
                Spacer()
                Text("\(guides.count)/4").foregroundStyle(.tertiary)
            }
            .font(.callout).foregroundStyle(.secondary)
            if !guides.isEmpty {
                HStack {
                    Button(L("撤掉最后一条")) { model.mutate { if !$0.guides.isEmpty { $0.guides.removeLast() } } }
                    Spacer()
                    Button(L("清除")) { model.mutate { $0.guides = [] } }
                }
                .buttonStyle(.glass)
            }
        }
    }
}

/// Independent Gain Map layer adjustments (strength, contrast, threshold, softness, curve)
/// and grayscale Gain Map mask toggle. Automatically resets when main-layer edits regenerate the base gain map.
struct GainMapControls: View {
    @Environment(AppModel.self) var model

    private var isHDR: Bool { model.primarySelection?.params.hdr == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: L("增益图"), icon: "square.stack.3d.up") {
                model.resetGainMap()
            }

            if !isHDR {
                Text(L("开启 HDR 后可单独调整 Gain Map 增益图层。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 4)
                Button(L("开启 HDR")) {
                    model.mutate {
                        $0.hdr = true
                        if $0.hdrHeadroom <= 0 { $0.hdrHeadroom = 2.0 }
                    }
                }
                .buttonStyle(.glassProminent)
            } else {
                Toggle(L("查看 Gain Map 灰度图"), isOn: Binding(
                    get: { model.showGainMapMask },
                    set: { model.setShowGainMapMask($0) }
                ))
                .toggleStyle(.switch)

                Text(L("白色区域激发高光亮度，黑色区域保持 SDR。修改影调、色彩、风格或蒙版等影响亮度的参数后，增益图将重新生成并重置此面板。"))
                    .font(.caption)
                    .foregroundStyle(model.showGainMapMask ? Color.cyan : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Text(L("增益图倍率"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("", selection: Binding(
                        get: { model.primarySelection?.params.gainMap.scale ?? .half },
                        set: { s in model.mutateGainMap(coalesce: "gainMap.scale") { $0.scale = s } }
                    )) {
                        ForEach(ExportGainMapScale.allCases) { s in
                            Text(s.shortLabel).tag(s)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 156)
                }
                .padding(.vertical, 2)

                if let res = gainMapResolutionText {
                    HStack {
                        Text(L("增益图分辨率"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(res)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                gainSlider(L("增益强度"), \.strength, 0...2, fmt: "%.2f", centered: false, resetValue: 1.0)
                gainSlider(L("对比度"), \.contrast, -1...1, fmt: "%+.2f", centered: true, resetValue: 0.0)
                gainSlider(L("暗部阈值"), \.threshold, 0...1, fmt: "%.2f", centered: false, resetValue: 0.0)
                gainSlider(L("边缘柔化"), \.softness, 0...1, fmt: "%.2f", centered: false, resetValue: 0.0)

                Divider().padding(.vertical, 8)

                SectionHeader(title: L("增益曲线"), icon: "point.topleft.down.to.point.bottomright.curvepath") {
                    model.mutateGainMap { $0.curve = CurvePoint.identity }
                }
                GainMapCurveEditor()
                Text(L("点击添加锚点 · 拖动调整 · 双击锚点删除"))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var gainMapResolutionText: String? {
        guard let item = model.primarySelection else { return nil }
        let p = item.params
        var w: Double
        var h: Double
        if let info = item.info, info.pixelWidth > 0, info.pixelHeight > 0 {
            w = Double(info.pixelWidth)
            h = Double(info.pixelHeight)
            if abs(p.quarterTurns) % 2 == 1 { swap(&w, &h) }
            w *= Double(p.crop.width)
            h *= Double(p.crop.height)
        } else if let cg = item.preview {
            w = Double(cg.width)
            h = Double(cg.height)
        } else {
            return nil
        }
        let s = Double(p.gainMap.scale.scale)
        let gmW = max(1, Int((w * s).rounded()))
        let gmH = max(1, Int((h * s).rounded()))
        return "\(gmW) × \(gmH)"
    }

    private func gainSlider(_ label: String, _ key: WritableKeyPath<GainMapParams, Double>,
                            _ range: ClosedRange<Double>, fmt: String, centered: Bool, resetValue: Double) -> some View {
        let gm = model.primarySelection?.params.gainMap ?? GainMapParams()
        return BarSlider(
            label: label,
            value: Binding(
                get: { gm[keyPath: key] },
                set: { v in model.mutateGainMap(coalesce: key) { $0[keyPath: key] = v } }
            ),
            range: range,
            centered: centered,
            fmt: fmt,
            resetValue: resetValue,
            onReset: { model.mutateGainMap { $0[keyPath: key] = resetValue } }
        )
    }
}

/// Interactive [0, 1] 1D curve editor for shaping the normalized Gain Map layer.
struct GainMapCurveEditor: View {
    @Environment(AppModel.self) var model
    @State private var dragging: Int?

    private var points: [CurvePoint] {
        let pts = model.primarySelection?.params.gainMap.curve ?? CurvePoint.identity
        return pts.count >= 2 ? pts : CurvePoint.identity
    }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let pts = points
            let fn = Grading.spline(pts)

            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.black.opacity(0.35))

                Canvas { ctx, size in
                    // 4x4 grid
                    for i in 1..<4 {
                        let f = CGFloat(i) / 4
                        var v = Path()
                        v.move(to: CGPoint(x: size.width * f, y: 0))
                        v.addLine(to: CGPoint(x: size.width * f, y: size.height))
                        ctx.stroke(v, with: .color(.white.opacity(0.08)), lineWidth: 1)

                        var hz = Path()
                        hz.move(to: CGPoint(x: 0, y: size.height * f))
                        hz.addLine(to: CGPoint(x: size.width, y: size.height * f))
                        ctx.stroke(hz, with: .color(.white.opacity(0.08)), lineWidth: 1)
                    }

                    // Identity diagonal
                    var diag = Path()
                    diag.move(to: CGPoint(x: 0, y: size.height))
                    diag.addLine(to: CGPoint(x: size.width, y: 0))
                    ctx.stroke(diag, with: .color(.white.opacity(0.16)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                    // Spline curve
                    var curve = Path()
                    let steps = 96
                    for i in 0...steps {
                        let x = Double(i) / Double(steps)
                        let y = min(1, max(0, fn(x)))
                        let pt = CGPoint(x: x * size.width, y: (1 - y) * size.height)
                        if i == 0 { curve.move(to: pt) } else { curve.addLine(to: pt) }
                    }
                    ctx.stroke(curve, with: .color(.cyan), lineWidth: 1.8)
                }

                // Control points
                ForEach(Array(pts.enumerated()), id: \.offset) { idx, pt in
                    Circle()
                        .fill(dragging == idx ? Color.cyan : Color.white)
                        .frame(width: dragging == idx ? 11 : 9, height: dragging == idx ? 11 : 9)
                        .overlay(Circle().stroke(.black.opacity(0.6), lineWidth: 1))
                        .position(x: pt.x * w, y: (1 - pt.y) * h)
                        .onTapGesture(count: 2) {
                            guard idx > 0 && idx < pts.count - 1 else { return }
                            var next = pts
                            next.remove(at: idx)
                            model.mutateGainMap { $0.curve = next }
                        }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 1))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let nx = min(1, max(0, v.location.x / max(1, w)))
                        let ny = min(1, max(0, 1 - v.location.y / max(1, h)))
                        var next = points
                        let idx: Int
                        if let d = dragging, d < next.count {
                            idx = d
                        } else if let hit = next.enumerated().min(by: {
                            hypot(($0.element.x - nx) * w, ($0.element.y - ny) * h)
                                < hypot(($1.element.x - nx) * w, ($1.element.y - ny) * h)
                        }), hypot((hit.element.x - nx) * w, (hit.element.y - ny) * h) < 16 {
                            idx = hit.offset
                            dragging = idx
                        } else {
                            let newPt = CurvePoint(x: nx, y: ny)
                            next.append(newPt)
                            next.sort { $0.x < $1.x }
                            idx = next.firstIndex(of: newPt) ?? 1
                            dragging = idx
                        }

                        if idx == 0 {
                            next[0] = CurvePoint(x: 0, y: ny)
                        } else if idx == next.count - 1 {
                            next[idx] = CurvePoint(x: 1, y: ny)
                        } else {
                            let lo = next[idx - 1].x + 0.02
                            let hi = next[idx + 1].x - 0.02
                            next[idx] = CurvePoint(x: min(hi, max(lo, nx)), y: ny)
                        }
                        model.mutateGainMap(coalesce: "gainMap.curve") { $0.curve = next }
                    }
                    .onEnded { _ in dragging = nil }
            )
        }
        .frame(height: 170)
    }
}

/// Non-destructive Heal / Dust Removal panel (Poisson seamless healing + Clone stamp).
struct HealControls: View {
    @Environment(AppModel.self) var model

    private var spots: [HealSpot] { model.primarySelection?.params.healSpots ?? [] }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: L("修补与除尘"), icon: "bandage") {
                model.mutate { $0.healSpots = [] }
                model.selectedHealSpotID = nil
            }

            Picker("", selection: Binding(
                get: { model.healMode },
                set: { m in
                    model.healMode = m
                    updateSelected { $0.mode = m }
                }
            )) {
                ForEach(HealMode.allCases) { m in
                    Text(m.label).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            BarSlider(
                label: L("大小"),
                value: Binding(
                    get: { model.healRadius * 100 },
                    set: { v in
                        let r = v / 100
                        model.healRadius = r
                        updateSelected(coalesce: "heal.radius") { $0.radius = r }
                    }
                ),
                range: 0.3...15.0,
                centered: false,
                fmt: "%.1f",
                unit: "%",
                resetValue: 1.8,
                onReset: {
                    model.healRadius = 0.018
                    updateSelected { $0.radius = 0.018 }
                }
            )

            BarSlider(
                label: L("羽化"),
                value: Binding(
                    get: { model.healFeather },
                    set: { v in
                        model.healFeather = v
                        updateSelected(coalesce: "heal.feather") { $0.feather = v }
                    }
                ),
                range: 0...1,
                centered: false,
                fmt: "%.2f",
                resetValue: 0.45,
                onReset: {
                    model.healFeather = 0.45
                    updateSelected { $0.feather = 0.45 }
                }
            )

            BarSlider(
                label: L("不透明度"),
                value: Binding(
                    get: { model.healOpacity },
                    set: { v in
                        model.healOpacity = v
                        updateSelected(coalesce: "heal.opacity") { $0.opacity = v }
                    }
                ),
                range: 0...1,
                centered: false,
                fmt: "%.2f",
                resetValue: 1.0,
                onReset: {
                    model.healOpacity = 1.0
                    updateSelected { $0.opacity = 1.0 }
                }
            )

            Divider().padding(.vertical, 6)

            Toggle(L("显尘视图"), isOn: Binding(
                get: { model.visualizeSpots },
                set: { model.setVisualizeSpots($0) }
            ))
            .toggleStyle(.switch)

            if model.visualizeSpots {
                BarSlider(
                    label: L("显尘灵敏度"),
                    value: Binding(
                        get: { model.visualizeSpotsSensitivity * 100 },
                        set: { model.setVisualizeSpotsSensitivity($0 / 100) }
                    ),
                    range: 0...100,
                    centered: false,
                    fmt: "%.0f",
                    unit: "%",
                    resetValue: 70,
                    onReset: { model.setVisualizeSpotsSensitivity(0.70) }
                )
            }

            Toggle(L("显示标记"), isOn: $model.showHealPins)
                .toggleStyle(.switch)

            HStack {
                Text(L("已修补 %d 处", spots.count))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if model.selectedHealSpotID != nil {
                    Button(L("删除选中")) { model.deleteSelectedHealSpot() }
                        .buttonStyle(.glass)
                }
            }
            .padding(.top, 4)

            if !spots.isEmpty {
                HStack {
                    Button(L("撤掉上一处")) {
                        model.mutate { if !$0.healSpots.isEmpty { $0.healSpots.removeLast() } }
                        model.selectedHealSpotID = model.primarySelection?.params.healSpots.last?.id
                    }
                    Spacer()
                    Button(L("全部清除")) {
                        model.mutate { $0.healSpots = [] }
                        model.selectedHealSpotID = nil
                    }
                }
                .buttonStyle(.glass)
            }

            Text(L("点击照片去除污点 · 拖动圆圈调整目标或取样源 · [ / ] 缩放画笔 · ⌥ 拖动画布"))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        }
    }

    private func updateSelected(coalesce: AnyHashable? = nil, _ f: @escaping (inout HealSpot) -> Void) {
        guard let id = model.selectedHealSpotID else { return }
        model.mutate(coalesce: coalesce) { p in
            if let idx = p.healSpots.firstIndex(where: { $0.id == id }) {
                f(&p.healSpots[idx])
            }
        }
    }
}

/// Lightroom-style local adjustment Masking panel:
/// Linear Gradient, Radial Gradient, Brush, Luminance Range, Color Range, AI Subject, and AI Sky,
/// with per-mask local exposure, tone, color, and detail sliders.
struct MaskControls: View {
    @Environment(AppModel.self) var model

    private var masks: [MaskLayer] { model.primarySelection?.params.masks ?? [] }
    private var selected: MaskLayer? { model.selectedMask }

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: L("蒙版"), icon: "circle.dashed") {
                model.mutate { $0.masks = [] }
                model.selectMask(nil)
            }

            // Quick-add mask buttons (2-column grid)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                ForEach(MaskKind.allCases) { kind in
                    Button {
                        model.addMask(kind)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: kind.icon)
                                .font(.system(size: 11))
                            Text(kind.label)
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.glass)
                }
            }

            // Mask layer list
            if !masks.isEmpty {
                Divider().padding(.vertical, 4)
                VStack(spacing: 4) {
                    ForEach(masks) { mask in
                        let isSelected = mask.id == model.selectedMaskID
                        HStack(spacing: 6) {
                            Button {
                                model.mutate { p in
                                    if let i = p.masks.firstIndex(where: { $0.id == mask.id }) {
                                        p.masks[i].enabled.toggle()
                                    }
                                }
                            } label: {
                                Image(systemName: mask.enabled ? "eye" : "eye.slash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(mask.enabled ? .primary : .tertiary)
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)

                            Image(systemName: mask.kind.icon)
                                .font(.system(size: 11))
                                .foregroundStyle(isSelected ? Color.cyan : .secondary)

                            Text(mask.name)
                                .font(.callout)
                                .lineLimit(1)
                                .foregroundStyle(mask.enabled ? .primary : .secondary)

                            Spacer(minLength: 4)

                            if mask.inverted {
                                Image(systemName: "circle.lefthalf.filled")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }

                            Button {
                                model.deleteMask(mask.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(isSelected ? Color.cyan.opacity(0.16) : Color.white.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7)
                                .stroke(isSelected ? Color.cyan.opacity(0.55) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { model.selectMask(mask.id) }
                    }
                }
            } else {
                Text(L("点击上方按钮创建蒙版，可对局部区域独立调整曝光、色彩与细节。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }

            if let mask = selected {
                Divider().padding(.vertical, 4)

                HStack {
                    Toggle(L("显示覆盖 (O)"), isOn: Binding(
                        get: { model.showMaskOverlay },
                        set: { _ in model.toggleMaskOverlay() }
                    ))
                    .toggleStyle(.switch)
                }

                Toggle(L("反转蒙版 (I)"), isOn: Binding(
                    get: { mask.inverted },
                    set: { v in model.mutateSelectedMask { $0.inverted = v } }
                ))
                .toggleStyle(.switch)

                BarSlider(
                    label: L("不透明度"),
                    value: Binding(
                        get: { mask.opacity },
                        set: { v in model.mutateSelectedMask(coalesce: "mask.opacity") { $0.opacity = v } }
                    ),
                    range: 0...1, centered: false, fmt: "%.2f", resetValue: 1.0,
                    onReset: { model.mutateSelectedMask { $0.opacity = 1.0 } }
                )

                // Kind-specific controls
                kindControls(mask)

                Divider().padding(.vertical, 4)

                SectionHeader(title: L("局部曝光与影调"), icon: "sun.max") {
                    model.mutateSelectedMask { $0.adjust = MaskAdjust() }
                }
                maskAdjustSlider(L("曝光"), \.exposure, -4...4, unit: " EV", fmt: "%+.2f", mask: mask)
                maskAdjustSlider(L("对比度"), \.contrast, -1...1, mask: mask)
                maskAdjustSlider(L("高光"), \.highlights, -1...1, mask: mask)
                maskAdjustSlider(L("阴影"), \.shadows, -1...1, mask: mask)
                maskAdjustSlider(L("白色"), \.whites, -1...1, mask: mask)
                maskAdjustSlider(L("黑色"), \.blacks, -1...1, mask: mask)

                SectionHeader(title: L("局部色彩"), icon: "paintpalette") {
                    model.mutateSelectedMask {
                        $0.adjust.temperature = 0; $0.adjust.tint = 0; $0.adjust.saturation = 0
                    }
                }
                .padding(.top, 6)
                maskAdjustSlider(L("色温"), \.temperature, -1...1, mask: mask)
                maskAdjustSlider(L("色调"), \.tint, -1...1, mask: mask)
                maskAdjustSlider(L("饱和度"), \.saturation, -1...1, mask: mask)

                SectionHeader(title: L("局部细节"), icon: "sparkles") {
                    model.mutateSelectedMask {
                        $0.adjust.texture = 0; $0.adjust.clarity = 0; $0.adjust.dehaze = 0; $0.adjust.sharpness = 0
                    }
                }
                .padding(.top, 6)
                maskAdjustSlider(L("纹理"), \.texture, -1...1, mask: mask)
                maskAdjustSlider(L("清晰度"), \.clarity, -1...1, mask: mask)
                maskAdjustSlider(L("去雾"), \.dehaze, -1...1, mask: mask)
                maskAdjustSlider(L("锐化"), \.sharpness, 0...1, centered: false, fmt: "%.2f", mask: mask)

                SectionHeader(title: L("局部去边"), icon: "camera.filters") {
                    model.mutateSelectedMask {
                        $0.adjust.defringePurple = 0; $0.adjust.defringePurpleHueLo = 225; $0.adjust.defringePurpleHueHi = 350
                        $0.adjust.defringeGreen = 0; $0.adjust.defringeGreenHueLo = 75; $0.adjust.defringeGreenHueHi = 175
                        $0.adjust.defringeRadius = 0.4
                    }
                }
                .padding(.top, 6)
                maskAdjustSlider(L("去紫边"), \.defringePurple, 0...1, centered: false, fmt: "%.2f", mask: mask)
                HueRangeSlider(
                    label: L("紫边色度"),
                    lo: mask.adjust.defringePurpleHueLo,
                    hi: mask.adjust.defringePurpleHueHi,
                    domain: 200...360,
                    onSet: { lo, hi in
                        model.mutateSelectedMask(coalesce: "mask.purpleHue") {
                            $0.adjust.defringePurpleHueLo = lo
                            $0.adjust.defringePurpleHueHi = hi
                        }
                    },
                    onReset: {
                        model.mutateSelectedMask {
                            $0.adjust.defringePurpleHueLo = 225
                            $0.adjust.defringePurpleHueHi = 350
                        }
                    }
                )
                maskAdjustSlider(L("去绿边"), \.defringeGreen, 0...1, centered: false, fmt: "%.2f", mask: mask)
                HueRangeSlider(
                    label: L("绿边色度"),
                    lo: mask.adjust.defringeGreenHueLo,
                    hi: mask.adjust.defringeGreenHueHi,
                    domain: 40...200,
                    onSet: { lo, hi in
                        model.mutateSelectedMask(coalesce: "mask.greenHue") {
                            $0.adjust.defringeGreenHueLo = lo
                            $0.adjust.defringeGreenHueHi = hi
                        }
                    },
                    onReset: {
                        model.mutateSelectedMask {
                            $0.adjust.defringeGreenHueLo = 75
                            $0.adjust.defringeGreenHueHi = 175
                        }
                    }
                )
                BarSlider(
                    label: L("边缘范围"),
                    value: Binding(
                        get: { mask.adjust.defringeRadius },
                        set: { v in model.mutateSelectedMask(coalesce: "mask.defringeRadius") { $0.adjust.defringeRadius = v } }
                    ),
                    range: 0...1, centered: false, fmt: "%.2f", resetValue: 0.4,
                    onReset: { model.mutateSelectedMask { $0.adjust.defringeRadius = 0.4 } }
                )
            }
        }
    }

    @ViewBuilder
    private func kindControls(_ mask: MaskLayer) -> some View {
        switch mask.kind {
        case .radial, .subject, .sky:
            BarSlider(
                label: L("羽化"),
                value: Binding(
                    get: { mask.feather },
                    set: { v in model.mutateSelectedMask(coalesce: "mask.feather") { $0.feather = v } }
                ),
                range: 0...1, centered: false, fmt: "%.2f", resetValue: 0.5,
                onReset: { model.mutateSelectedMask { $0.feather = 0.5 } }
            )
            if mask.kind == .radial {
                Text(L("拖动中心移动 · 拖动白点缩放半径 · 拖动青点旋转 · ⌥ 拖动画布"))
                    .font(.caption).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .linear:
            Text(L("拖动青/白端点调整渐变方向与范围 · 拖动黄点整体平移 · 空白处拖拽重画"))
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

        case .brush:
            Picker("", selection: Binding(
                get: { model.maskBrushErase },
                set: { model.maskBrushErase = $0 }
            )) {
                Text(L("画笔添加")).tag(false)
                Text(L("橡皮擦除")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            BarSlider(
                label: L("画笔大小"),
                value: Binding(
                    get: { model.maskBrushRadius * 100 },
                    set: { model.maskBrushRadius = $0 / 100 }
                ),
                range: 0.8...25.0, centered: false, fmt: "%.1f", unit: "%", resetValue: 4.5,
                onReset: { model.maskBrushRadius = 0.045 }
            )
            BarSlider(
                label: L("画笔羽化"),
                value: Binding(
                    get: { model.maskBrushFeather },
                    set: { model.maskBrushFeather = $0 }
                ),
                range: 0...1, centered: false, fmt: "%.2f", resetValue: 0.55,
                onReset: { model.maskBrushFeather = 0.55 }
            )
            BarSlider(
                label: L("流量"),
                value: Binding(
                    get: { model.maskBrushFlow },
                    set: { model.maskBrushFlow = $0 }
                ),
                range: 0.05...1, centered: false, fmt: "%.2f", resetValue: 0.85,
                onReset: { model.maskBrushFlow = 0.85 }
            )
            if !mask.strokes.isEmpty {
                HStack {
                    Button(L("撤销一笔")) {
                        model.mutateSelectedMask { if !$0.strokes.isEmpty { $0.strokes.removeLast() } }
                    }
                    Spacer()
                    Button(L("清空笔触")) {
                        model.mutateSelectedMask { $0.strokes = [] }
                    }
                }
                .buttonStyle(.glass)
            }
            Text(L("在照片上涂抹 · [ / ] 缩放画笔 · ⌥ 拖动画布"))
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

        case .luminance:
            BarSlider(
                label: L("暗部起点"),
                value: Binding(
                    get: { mask.lumaMin },
                    set: { v in model.mutateSelectedMask(coalesce: "mask.lumaMin") { $0.lumaMin = min(v, $0.lumaMax) } }
                ),
                range: 0...1, centered: false, fmt: "%.2f", resetValue: 0.55,
                onReset: { model.mutateSelectedMask { $0.lumaMin = 0.55 } }
            )
            BarSlider(
                label: L("亮部终点"),
                value: Binding(
                    get: { mask.lumaMax },
                    set: { v in model.mutateSelectedMask(coalesce: "mask.lumaMax") { $0.lumaMax = max(v, $0.lumaMin) } }
                ),
                range: 0...1, centered: false, fmt: "%.2f", resetValue: 1.0,
                onReset: { model.mutateSelectedMask { $0.lumaMax = 1.0 } }
            )
            BarSlider(
                label: L("羽化"),
                value: Binding(
                    get: { mask.feather },
                    set: { v in model.mutateSelectedMask(coalesce: "mask.feather") { $0.feather = v } }
                ),
                range: 0...1, centered: false, fmt: "%.2f", resetValue: 0.5,
                onReset: { model.mutateSelectedMask { $0.feather = 0.5 } }
            )

        case .color:
            HStack(spacing: 8) {
                Circle()
                    .fill(Color(hue: mask.targetHue / 360.0, saturation: mask.targetSat, brightness: max(0.25, mask.targetLuma)))
                    .frame(width: 16, height: 16)
                    .overlay(Circle().stroke(.white.opacity(0.6), lineWidth: 1))
                Text(L("点击照片吸取目标颜色"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            BarSlider(
                label: L("容差"),
                value: Binding(
                    get: { mask.colorTolerance },
                    set: { v in model.mutateSelectedMask(coalesce: "mask.colorTol") { $0.colorTolerance = v } }
                ),
                range: 0.05...1, centered: false, fmt: "%.2f", resetValue: 0.30,
                onReset: { model.mutateSelectedMask { $0.colorTolerance = 0.30 } }
            )
            BarSlider(
                label: L("羽化"),
                value: Binding(
                    get: { mask.feather },
                    set: { v in model.mutateSelectedMask(coalesce: "mask.feather") { $0.feather = v } }
                ),
                range: 0...1, centered: false, fmt: "%.2f", resetValue: 0.5,
                onReset: { model.mutateSelectedMask { $0.feather = 0.5 } }
            )
        }
    }

    private func maskAdjustSlider(_ label: String, _ key: WritableKeyPath<MaskAdjust, Double>,
                                  _ range: ClosedRange<Double>, unit: String = "",
                                  centered: Bool = true, fmt: String = "%+.2f",
                                  mask: MaskLayer) -> some View {
        BarSlider(
            label: label,
            value: Binding(
                get: { mask.adjust[keyPath: key] },
                set: { v in model.mutateSelectedMask(coalesce: key) { $0.adjust[keyPath: key] = v } }
            ),
            range: range,
            centered: centered,
            fmt: fmt,
            unit: unit,
            resetValue: 0.0,
            onReset: { model.mutateSelectedMask { $0.adjust[keyPath: key] = 0.0 } }
        )
    }
}

private enum WhiteBalancePreset: String, CaseIterable, Identifiable {
    case asShot, daylight, cloudy, shade, tungsten, fluorescent, flash, custom
    var id: String { rawValue }

    var label: String {
        switch self {
        case .asShot:      L("按拍摄设置")
        case .daylight:    L("日光")
        case .cloudy:      L("阴天")
        case .shade:       L("背阴")
        case .tungsten:    L("钨丝灯")
        case .fluorescent: L("荧光灯")
        case .flash:       L("闪光灯")
        case .custom:      L("自定义")
        }
    }

    var values: (temperature: Double, tint: Double)? {
        switch self {
        case .daylight:    (5500, 10)
        case .cloudy:      (6500, 10)
        case .shade:       (7500, 10)
        case .tungsten:    (2850, 0)
        case .fluorescent: (3800, 21)
        case .flash:       (5500, 0)
        case .asShot, .custom: nil
        }
    }

    static let standardPresets: [WhiteBalancePreset] = [.daylight, .cloudy, .shade, .tungsten, .fluorescent, .flash]

    static func match(params: Params, defaults: Params?) -> WhiteBalancePreset {
        if let d = defaults, abs(params.temperature - d.temperature) < 1.0, abs(params.tint - d.tint) < 0.5 {
            return .asShot
        }
        for preset in standardPresets {
            if let v = preset.values, abs(params.temperature - v.temperature) < 1.0, abs(params.tint - v.tint) < 0.5 {
                return preset
            }
        }
        return defaults == nil ? .asShot : .custom
    }
}

private struct WhiteBalancePresetRow: View {
    @Environment(AppModel.self) var model

    private var current: WhiteBalancePreset {
        guard let item = model.primarySelection else { return .asShot }
        return WhiteBalancePreset.match(params: item.params, defaults: item.defaults)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(L("预设"))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Picker("", selection: Binding(
                get: { current },
                set: { apply($0) }
            )) {
                Text(WhiteBalancePreset.asShot.label).tag(WhiteBalancePreset.asShot)
                Divider()
                ForEach(WhiteBalancePreset.standardPresets) { preset in
                    Text(preset.label).tag(preset)
                }
                if current == .custom {
                    Divider()
                    Text(WhiteBalancePreset.custom.label).tag(WhiteBalancePreset.custom)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 156)
        }
        .padding(.vertical, 2)
    }

    private func apply(_ preset: WhiteBalancePreset) {
        switch preset {
        case .asShot:
            model.resetGroup([\.temperature, \.tint])
        case .custom:
            break
        default:
            guard let v = preset.values else { return }
            model.mutate(title: "\(L("白平衡")) · \(preset.label)", icon: "thermometer.medium") {
                $0.temperature = v.temperature
                $0.tint = v.tint
            }
        }
    }
}

private struct ExposureAdviceBanner: View {
    let advice: Histogram.ExposureAssessment
    let onApply: () -> Void

    private var icon: String {
        switch advice.status {
        case .overexposed: "sun.max.trianglebadge.exclamationmark"
        case .underexposed: "moon.stars"
        case .balanced: "checkmark.circle"
        }
    }

    private var tint: Color {
        switch advice.status {
        case .overexposed: .orange
        case .underexposed: .cyan
        case .balanced: .secondary
        }
    }

    private var message: String {
        switch advice.status {
        case .overexposed: L("疑似过曝 · 建议 %+.2f EV", advice.suggestedDeltaEV)
        case .underexposed: L("疑似欠曝 · 建议 %+.2f EV", advice.suggestedDeltaEV)
        case .balanced: L("曝光基本正常")
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .font(.caption)
            Text(message)
                .font(.caption)
                .foregroundStyle(advice.status == .balanced ? .secondary : .primary)
            Spacer(minLength: 4)
            if advice.status != .balanced {
                Button(L("应用"), action: onApply)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
    }
}
