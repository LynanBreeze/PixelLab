import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum TemplateCategory: String, CaseIterable, Identifiable {
    case camera, custom
    var id: String { rawValue }
    var label: String {
        switch self {
        case .camera: L("机内")
        case .custom: L("自选")
        }
    }
}

/// Look templates under the library, split into In-Camera (Sony Creative Looks +
/// embedded JPEG 3D LUT match) and Custom (user-imported `.cube` LUTs + built-in styles).
struct TemplateStrip: View {
    @Environment(AppModel.self) var model
    @AppStorage("template.category") private var category: TemplateCategory = .camera
    @State private var customLUTs: [CustomLUTItem] = CustomLUTStore.shared.list()

    var body: some View {
        let item = model.primarySelection
        let current = item?.params.style ?? "none"
        let hasCameraOrLUT = (item?.params.cameraLook == true) || !(item?.params.customLUT.isEmpty ?? true)
        let isSelected: (String) -> Bool = { id in
            id == "none" ? (current == "none" && !hasCameraOrLUT) : (current == id)
        }
        // In-Camera looks are tuned for Sony RAW; other files only get Custom.
        let cameraAvailable = item?.isSonyRAW ?? true
        let shown: TemplateCategory = cameraAvailable ? category : .custom
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.smooth(duration: 0.25)) {
                        model.templatesExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(model.templatesExpanded ? 90 : 0))
                        Text(L("调色模板")).font(.headline)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.templatesExpanded ? L("收起调色模板") : L("展开调色模板"))
                Spacer(minLength: 4)
                if model.templatesExpanded {
                    if cameraAvailable {
                        Picker("", selection: $category) {
                            ForEach(TemplateCategory.allCases) { c in
                                Text(c.label).tag(c)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 112)
                    } else {
                        Text(TemplateCategory.custom.label)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }

            if model.templatesExpanded {
                if shown == .camera {
                if let item, item.info?.hasEmbeddedPreview == true || !(item.info?.creativeLook.isEmpty ?? true) {
                    CameraLookRow(item: item)
                }
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(Look.cameraMenu, id: \.id) { s in
                            LookRow(id: s.id, name: s.name, item: item, current: isSelected(s.id))
                        }
                    }
                }
                .scrollIndicators(.automatic)
            } else {
                Button(action: importLUTs) {
                    Label(L("导入 LUT (.cube)…"), systemImage: "plus.square.on.square")
                        .font(.callout)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.glass)

                ScrollView {
                    LazyVStack(spacing: 4) {
                        // ProRAW keeps its in-camera color match (Photographic Style / Smart HDR).
                        if !cameraAvailable, let item,
                           item.defaults?.cameraLook == true || item.params.cameraLook {
                            CameraLookRow(item: item)
                            Divider().padding(.vertical, 4)
                        }
                        if !customLUTs.isEmpty {
                            ForEach(customLUTs) { lut in
                                CustomLUTRow(lut: lut, item: item) {
                                    deleteLUT(lut)
                                }
                            }
                            Divider().padding(.vertical, 4)
                        }
                        ForEach(Look.customMenu, id: \.id) { s in
                            LookRow(id: s.id, name: s.name, item: item, current: isSelected(s.id))
                        }
                    }
                }
                    .scrollIndicators(.automatic)
                }
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .disabled(model.templatesExpanded && item == nil)
        .onAppear { customLUTs = CustomLUTStore.shared.list() }
    }

    private func importLUTs() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .data]
        panel.prompt = L("导入 LUT")
        guard panel.runModal() == .OK else { return }
        let added = CustomLUTStore.shared.importFiles(panel.urls)
        customLUTs = CustomLUTStore.shared.list()
        if let first = added.first {
            model.mutate {
                if $0.style != "none" || $0.styleAmount != 1 { Look.switchTo("none", &$0) }
                $0.cameraLook = false
                $0.customLUT = first.id
                $0.customLUTAmount = 1.0
            }
        }
    }

    private func deleteLUT(_ lut: CustomLUTItem) {
        if model.primarySelection?.params.customLUT == lut.id {
            model.mutate { $0.customLUT = "" }
        }
        CustomLUTStore.shared.delete(id: lut.id)
        customLUTs = CustomLUTStore.shared.list()
    }
}

/// One template. The chosen one doubles as its strength slider: the accent fill
/// shows the amount, drag anywhere on the row to change it.
private struct LookRow: View {
    @Environment(AppModel.self) var model
    let id: String
    let name: String
    let item: ImageItem?
    let current: Bool
    @State private var width: CGFloat = 1
    @State private var start: Double?

    var adjustable: Bool { current && id != "none" }
    var amount: Double { item?.params.styleAmount ?? 1 }

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.white.opacity(0.06))
                .frame(width: 64, height: 48)
                .overlay {
                    Group {
                        if let cg = item?.templates[id] {
                            Image(decorative: cg, scale: 1)
                                .resizable()
                                .allowedDynamicRange(item?.params.hdr == true && !model.sdrProof ? .constrainedHigh : .standard)
                                .scaledToFit()
                        } else if let t = item?.thumbnail {
                            Image(nsImage: t).resizable().scaledToFit()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .padding(3)
                }
            Text(name)
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(current ? .primary : .secondary)
            Spacer(minLength: 4)
            if adjustable {
                Text("\(Int((amount * 100).rounded()))%")
                    .font(.callout).monospacedDigit().foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else if current {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            }
        }
        .padding(4)
        .padding(.trailing, 6)
        .background {
            ZStack(alignment: .leading) {
                if current {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.14))
                }
                if adjustable {
                    Rectangle().fill(Color.accentColor.opacity(0.4))
                        .frame(width: width * amount)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
        .contentShape(Rectangle())
        .onTapGesture {
            if !current {
                model.mutate {
                    Look.switchTo(id, &$0)
                    if id == "none" {
                        $0.cameraLook = false
                        $0.customLUT = ""
                    }
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { g in
                    guard adjustable else { return }
                    let s0 = start ?? amount
                    start = s0
                    let v = min(1, max(0, s0 + g.translation.width / width))
                    model.mutate(coalesce: "lookAmount") { Look.setAmount(v, &$0) }
                }
                .onEnded { _ in start = nil },
            isEnabled: adjustable
        )
        .help(adjustable ? L("↔ 拖动调节") : name)
        .onHover { hovering in
            if hovering {
                model.setTemplateHover("template-\(id)", hint: adjustable
                    ? L("↔ 拖动调节")
                    : L("点击应用此模板"))
            } else {
                model.clearTemplateHover("template-\(id)")
            }
        }
    }
}

/// Toggle + drag-to-adjust strength row that matches the RAW's in-camera Creative Look
/// (e.g. Sony FL / FL2 / FL3) via a 3D LUT fitted from its embedded JPEG preview.
private struct CameraLookRow: View {
    @Environment(AppModel.self) var model
    let item: ImageItem
    @State private var width: CGFloat = 1
    @State private var start: Double?

    var active: Bool { item.params.cameraLook }
    var amount: Double { item.params.cameraLookAmount }
    var label: String {
        if let code = item.info?.creativeLook, !code.isEmpty {
            return L("机内直出 · %@", code)
        }
        return L("匹配机内直出色彩")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "camera.filters")
                .font(.callout)
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 22)
            Text(label)
                .font(.callout)
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(active ? .primary : .secondary)
            Spacer(minLength: 4)
            if active {
                Text("\(Int((amount * 100).rounded()))%")
                    .font(.caption).monospacedDigit().foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(0.16) : Color.white.opacity(0.06))
                if active {
                    Rectangle().fill(Color.accentColor.opacity(0.38))
                        .frame(width: width * amount)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
        .contentShape(Rectangle())
        .onTapGesture {
            model.mutate {
                $0.cameraLook.toggle()
                if $0.cameraLook {
                    if $0.style != "none" || $0.styleAmount != 1 { Look.switchTo("none", &$0) }
                    $0.customLUT = ""
                    if $0.cameraLookAmount <= 0.01 { $0.cameraLookAmount = 1.0 }
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { g in
                    guard active else { return }
                    let s0 = start ?? amount
                    start = s0
                    let v = min(1, max(0, s0 + g.translation.width / width))
                    model.mutate(coalesce: "cameraLookAmount") { $0.cameraLookAmount = v }
                }
                .onEnded { _ in start = nil },
            isEnabled: active
        )
        .help(active ? L("点击关闭 · ↔ 拖动调节机内创意外观强度") : L("从 RAW 内嵌机内预览拟合 3D LUT，还原拍摄时的创意外观（保留 HDR 高光）"))
    }
}


/// Clickable + drag-to-adjust strength row for a user-imported `.cube` 3D LUT.
private struct CustomLUTRow: View {
    @Environment(AppModel.self) var model
    let lut: CustomLUTItem
    let item: ImageItem?
    let onDelete: () -> Void
    @State private var width: CGFloat = 1
    @State private var start: Double?

    var active: Bool { item?.params.customLUT == lut.id }
    var amount: Double { item?.params.customLUTAmount ?? 1.0 }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "cube.fill")
                .font(.callout)
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 22)
            Text(lut.name)
                .font(.callout)
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(active ? .primary : .secondary)
            Spacer(minLength: 4)
            if active {
                Text("\(Int((amount * 100).rounded()))%")
                    .font(.caption).monospacedDigit().foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(active ? Color.accentColor.opacity(0.16) : Color.white.opacity(0.06))
                if active {
                    Rectangle().fill(Color.accentColor.opacity(0.38))
                        .frame(width: width * amount)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
        .contentShape(Rectangle())
        .onTapGesture {
            model.mutate {
                if $0.customLUT == lut.id {
                    $0.customLUT = ""
                } else {
                    if $0.style != "none" || $0.styleAmount != 1 { Look.switchTo("none", &$0) }
                    $0.cameraLook = false
                    $0.customLUT = lut.id
                    if $0.customLUTAmount <= 0.01 { $0.customLUTAmount = 1.0 }
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { g in
                    guard active else { return }
                    let s0 = start ?? amount
                    start = s0
                    let v = min(1, max(0, s0 + g.translation.width / width))
                    model.mutate(coalesce: "customLUTAmount") { $0.customLUTAmount = v }
                }
                .onEnded { _ in start = nil },
            isEnabled: active
        )
        .contextMenu {
            Button(L("删除 LUT"), role: .destructive, action: onDelete)
        }
        .help(active ? L("点击关闭 · ↔ 拖动调节 LUT 强度 · 右键删除") : L("点击应用此 LUT · 右键删除"))
    }
}
