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
                        if !value { model.setSDRProof(false) }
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
                SectionHeader(title: L("降噪"), icon: "circle.grid.3x3") { model.resetGroup([\.luminanceNR, \.colorNR, \.moire]) }.padding(.top, 10)
                SliderRow(L("亮度降噪"), \.luminanceNR, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("色彩降噪"), \.colorNR, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("摩尔纹"), \.moire, 0...1, fmt: "%.2f", centered: false)
                SectionHeader(title: L("去边"), icon: "camera.filters", dropper: .defringe) {
                    model.resetGroup([
                        \.defringePurple, \.defringePurpleHueLo, \.defringePurpleHueHi,
                        \.defringeGreen, \.defringeGreenHueLo, \.defringeGreenHueHi,
                        \.defringeRadius,
                    ])
                }
                .padding(.top, 10)
                SliderRow(L("去紫边"), \.defringePurple, 0...1, fmt: "%.2f", centered: false)
                HueRangeSlider(label: L("紫边色度"), loKey: \.defringePurpleHueLo, hiKey: \.defringePurpleHueHi, domain: 200...360)
                SliderRow(L("去绿边"), \.defringeGreen, 0...1, fmt: "%.2f", centered: false)
                HueRangeSlider(label: L("绿边色度"), loKey: \.defringeGreenHueLo, hiKey: \.defringeGreenHueHi, domain: 40...200)
                SliderRow(L("边缘范围"), \.defringeRadius, 0...1, fmt: "%.2f", centered: false)
                SectionHeader(title: L("颗粒"), icon: "aqi.medium") { model.resetGroup([\.grainAmount, \.grainSize, \.grainRoughness]) }.padding(.top, 10)
                SliderRow(L("数量"), \.grainAmount, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("大小"), \.grainSize, 0...1, fmt: "%.2f", centered: false)
                SliderRow(L("粗糙度"), \.grainRoughness, 0...1, fmt: "%.2f", centered: false)
            case .transform:
                TransformControls()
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
    let loKey: WritableKeyPath<Params, Double>
    let hiKey: WritableKeyPath<Params, Double>
    let domain: ClosedRange<Double>
    var minSpan: Double = 10

    private enum DragTarget { case lo, hi, band(startLo: Double, startHi: Double) }
    @State private var dragTarget: DragTarget?
    @State private var hovering = false

    private var lo: Double {
        let v = model.primarySelection?.params[keyPath: loKey] ?? domain.lowerBound
        return min(domain.upperBound - minSpan, max(domain.lowerBound, v))
    }

    private var hi: Double {
        let v = model.primarySelection?.params[keyPath: hiKey] ?? domain.upperBound
        return max(lo + minSpan, min(domain.upperBound, v))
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
            Button { model.resetGroup([loKey, hiKey]) } label: { ResetGlyph().frame(height: 30) }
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
                        model.mutate(coalesce: "hueRange") { $0[keyPath: loKey] = newLo }
                    case .hi:
                        let newHi = max(curLo + minSpan, min(domain.upperBound, degAtX))
                        model.mutate(coalesce: "hueRange") { $0[keyPath: hiKey] = newHi }
                    case .band(let startLo, let startHi):
                        let delta = Double(v.translation.width / w) * span
                        let width = startHi - startLo
                        let newLo = min(domain.upperBound - width, max(domain.lowerBound, startLo + delta))
                        model.mutate(coalesce: "hueRange") {
                            $0[keyPath: loKey] = newLo
                            $0[keyPath: hiKey] = newLo + width
                        }
                    case nil:
                        break
                    }
                }
                .onEnded { _ in dragTarget = nil })
            .onTapGesture(count: 2) { model.resetGroup([loKey, hiKey]) }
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
                Button { Task { await autoLevel() } } label: {
                    if detecting { ProgressView().controlSize(.small) } else { Label(L("自动水平"), systemImage: "level") }
                }
                .disabled(detecting)
                .help(L("识别地平线并自动拉直"))
            }
            .buttonStyle(.glass)
            if !note.isEmpty { Text(note).font(.caption).foregroundStyle(.secondary) }
            SliderRow(L("拉直"), \.straighten, -15...15, unit: "°", fmt: "%+.1f")

            SectionHeader(title: L("透视"), icon: "perspective") {
                model.mutate { $0.guides = [] }
            }
            .padding(.top, 10)
            PerspectiveControls()
            Toggle(L("镜头校正"), isOn: lens).toggleStyle(.switch)

            SectionHeader(title: L("暗角"), icon: "circle.dashed") { model.resetGroup([\.vignette]) }
                .padding(.top, 10)
            SliderRow(L("暗角"), \.vignette, -1...1)
        }
    }

    func autoLevel() async {
        detecting = true
        defer { detecting = false }
        var found = 0
        for item in model.selectedItems {
            if let a = await Renderer.shared.detectHorizon(url: item.url, params: item.params) {
                model.mutateItem(item) { $0.straighten = a }
                found += 1
            }
        }
        note = found == 0 ? L("没有识别到明确的水平线") : (model.selection.count > 1 ? L("已拉直 %d/%d 张", found, model.selection.count) : "")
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
