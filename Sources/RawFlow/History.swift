import SwiftUI

/// One recorded state in a photo's edit history.
struct HistoryEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    var title: String
    var detail: String?
    var icon: String
    var timestamp: Date
    var params: Params
    var isBaseline: Bool = false
}

/// Infers a human-readable action title, value summary and icon by diffing two `Params`.
enum HistoryDescriber {
    struct Summary: Sendable {
        let title: String
        let detail: String?
        let icon: String
    }

    static func describe(from old: Params, to new: Params) -> Summary {
        // Style template switch or strength change (touches many tone/curve fields at once)
        if old.cameraLook != new.cameraLook {
            return Summary(title: L("匹配机内创意外观"), detail: new.cameraLook ? L("开启") : L("关闭"), icon: "camera.filters")
        }
        if abs(old.cameraLookAmount - new.cameraLookAmount) > 1e-6 && new.cameraLook {
            return Summary(title: L("机内创意外观强度"), detail: String(format: "%.0f%%", new.cameraLookAmount * 100), icon: "camera.filters")
        }
        if old.customLUT != new.customLUT {
            let name = new.customLUT.isEmpty ? L("关闭") : (new.customLUT as NSString).deletingPathExtension
            return Summary(title: L("自选 LUT"), detail: name, icon: "cube")
        }
        if abs(old.customLUTAmount - new.customLUTAmount) > 1e-6 && !new.customLUT.isEmpty {
            return Summary(title: L("LUT 强度"), detail: String(format: "%.0f%%", new.customLUTAmount * 100), icon: "cube")
        }
        if old.style != new.style {
            let name = new.style == "none" ? L("无风格") : (Look.find(new.style)?.name ?? new.style)
            return Summary(title: L("应用风格"), detail: name, icon: "paintpalette")
        }
        if abs(old.styleAmount - new.styleAmount) > 1e-6 && new.style != "none" {
            return Summary(title: L("风格强度"), detail: String(format: "%.0f%%", new.styleAmount * 100), icon: "paintpalette")
        }

        // Heal spots
        if old.healSpots != new.healSpots {
            if new.healSpots.count > old.healSpots.count {
                return Summary(title: L("添加修复污点"), detail: L("共 %d 处", new.healSpots.count), icon: "bandage")
            } else if new.healSpots.count < old.healSpots.count {
                if new.healSpots.isEmpty {
                    return Summary(title: L("清除修复污点"), detail: nil, icon: "bandage")
                }
                return Summary(title: L("删除修复污点"), detail: L("剩余 %d 处", new.healSpots.count), icon: "bandage")
            } else {
                return Summary(title: L("调整修复污点"), detail: nil, icon: "bandage")
            }
        }

        // Masks
        if old.masks != new.masks {
            return describeMasks(from: old.masks, to: new.masks)
        }

        // Collect all changed fields with category
        enum Category { case exposure, color, detail, transform, grading, gainMap }
        var changes: [(Category, Summary)] = []

        func add(_ cat: Category, _ title: String, _ detail: String?, _ icon: String) {
            changes.append((cat, Summary(title: title, detail: detail, icon: icon)))
        }
        func diff(_ a: Double, _ b: Double) -> Bool { abs(a - b) > 1e-6 }
        func pct(_ v: Double) -> String { String(format: "%+.0f", v * 100) }
        func posPct(_ v: Double) -> String { String(format: "%.0f", v * 100) }
        func ev(_ v: Double) -> String { String(format: "%+.2f EV", v) }

        // Exposure / HDR
        if old.hdr != new.hdr {
            add(.exposure, L("HDR"), new.hdr ? L("开启") : L("关闭"), "sparkles.rectangle.stack")
        }
        if diff(old.hdrHeadroom, new.hdrHeadroom) {
            add(.exposure, L("HDR 峰值亮度"), String(format: "+%.1f EV", new.hdrHeadroom), "sun.max")
        }
        if diff(old.exposure, new.exposure) { add(.exposure, L("曝光"), ev(new.exposure), "sun.max") }
        if diff(old.contrast, new.contrast) { add(.exposure, L("对比度"), pct(new.contrast), "circle.lefthalf.filled") }
        if diff(old.boost, new.boost) { add(.exposure, L("增强"), String(format: "%.0f%%", new.boost * 100), "sun.max") }
        if diff(old.highlights, new.highlights) { add(.exposure, L("高光"), pct(new.highlights), "sun.max") }
        if diff(old.shadows, new.shadows) { add(.exposure, L("阴影"), pct(new.shadows), "sun.max") }
        if diff(old.whites, new.whites) { add(.exposure, L("白色色阶"), pct(new.whites), "sun.max") }
        if diff(old.blacks, new.blacks) { add(.exposure, L("黑色色阶"), pct(new.blacks), "sun.max") }

        // Color
        if diff(old.temperature, new.temperature) {
            add(.color, L("色温"), String(format: "%.0f K", new.temperature), "thermometer.medium")
        }
        if diff(old.tint, new.tint) {
            add(.color, L("色调"), String(format: "%+.0f", new.tint), "drop.halffull")
        }
        if diff(old.saturation, new.saturation) { add(.color, L("饱和度"), pct(new.saturation), "paintpalette") }
        if diff(old.vibrance, new.vibrance) { add(.color, L("自然饱和度"), pct(new.vibrance), "paintpalette") }

        // Detail
        if diff(old.sharpness, new.sharpness) { add(.detail, L("锐度"), posPct(new.sharpness), "triangle") }
        if diff(old.detail, new.detail) { add(.detail, L("细节"), posPct(new.detail), "triangle") }
        if old.aiDenoise != new.aiDenoise { add(.detail, L("AI 降噪"), new.aiDenoise ? L("开启") : L("关闭"), "sparkles") }
        if diff(old.luminanceNR, new.luminanceNR) { add(.detail, L("明度降噪"), posPct(new.luminanceNR), "sparkle") }
        if diff(old.colorNR, new.colorNR) { add(.detail, L("杂色降噪"), posPct(new.colorNR), "sparkle") }
        if diff(old.moire, new.moire) { add(.detail, L("去摩尔纹"), posPct(new.moire), "sparkle") }
        if diff(old.defringePurple, new.defringePurple) || diff(old.defringePurpleHueLo, new.defringePurpleHueLo) || diff(old.defringePurpleHueHi, new.defringePurpleHueHi) {
            add(.detail, L("去紫边"), posPct(new.defringePurple), "sparkle")
        }
        if diff(old.defringeGreen, new.defringeGreen) || diff(old.defringeGreenHueLo, new.defringeGreenHueLo) || diff(old.defringeGreenHueHi, new.defringeGreenHueHi) {
            add(.detail, L("去绿边"), posPct(new.defringeGreen), "sparkle")
        }
        if diff(old.defringeRadius, new.defringeRadius) {
            add(.detail, L("去边半径"), posPct(new.defringeRadius), "sparkle")
        }
        if diff(old.caRed, new.caRed) { add(.detail, L("红/青色差"), pct(new.caRed), "camera.filters") }
        if diff(old.caBlue, new.caBlue) { add(.detail, L("蓝/黄色差"), pct(new.caBlue), "camera.filters") }
        if diff(old.grainAmount, new.grainAmount) { add(.detail, L("颗粒数量"), posPct(new.grainAmount), "circle.grid.3x3") }
        if diff(old.grainSize, new.grainSize) { add(.detail, L("颗粒大小"), posPct(new.grainSize), "circle.grid.3x3") }
        if diff(old.grainRoughness, new.grainRoughness) { add(.detail, L("颗粒粗糙度"), posPct(new.grainRoughness), "circle.grid.3x3") }
        if diff(old.texture, new.texture) { add(.detail, L("纹理"), pct(new.texture), "aqi.medium") }
        if diff(old.clarity, new.clarity) { add(.detail, L("清晰度"), pct(new.clarity), "circle.lefthalf.filled") }
        if diff(old.dehaze, new.dehaze) { add(.detail, L("去雾"), pct(new.dehaze), "cloud.fog") }

        // Transform
        if old.lensCorrection != new.lensCorrection {
            add(.transform, L("镜头校正"), new.lensCorrection ? L("开启") : L("关闭"), "camera.aperture")
        }
        if diff(old.distortion, new.distortion) {
            add(.transform, L("畸变"), pct(new.distortion), "camera.aperture")
        }
        if old.quarterTurns != new.quarterTurns {
            let deg = ((new.quarterTurns % 4) + 4) % 4 * 90
            add(.transform, L("旋转"), "\(deg)°", "rotate.right")
        }
        if old.flipH != new.flipH {
            add(.transform, L("水平翻转"), new.flipH ? L("已翻转") : L("还原"), "arrow.left.and.right.righttriangle.left.righttriangle.right")
        }
        if diff(old.straighten, new.straighten) {
            add(.transform, L("拉直"), String(format: "%+.1f°", new.straighten), "angle")
        }
        if old.guides != new.guides {
            add(.transform, L("透视引导线"), L("%d 条", new.guides.count), "trapezoid.and.line.vertical")
        }
        if old.crop != new.crop || old.aspect != new.aspect {
            let aspectText = new.aspect == "free" ? nil : new.aspect.replacingOccurrences(of: "|v", with: "")
            add(.transform, L("裁切"), aspectText, "crop")
        }
        if diff(old.vignette, new.vignette) { add(.transform, L("暗角"), pct(new.vignette), "circle.dashed") }

        // Grading
        if old.grade.curves != new.grade.curves {
            add(.grading, L("色调曲线"), nil, "point.topleft.down.to.point.bottomright.curvepath")
        }
        if old.grade.levels != new.grade.levels {
            add(.grading, L("色阶"), nil, "chart.bar.fill")
        }
        if old.grade.selective != new.grade.selective {
            add(.grading, L("可选颜色"), nil, "paintpalette")
        }

        // Gain Map (ignore auto-reset when main layer changed)
        let mainLayerChanged = !changes.isEmpty
        if old.gainMap != new.gainMap && (!mainLayerChanged || !new.gainMap.isIdentity) {
            if new.gainMap == GainMapParams() {
                add(.gainMap, L("重置增益图"), nil, "sun.max.trianglebadge.exclamationmark")
            } else if old.gainMap.scale != new.gainMap.scale {
                add(.gainMap, L("增益图倍率"), new.gainMap.scale.shortLabel, "sun.max.trianglebadge.exclamationmark")
            } else if diff(old.gainMap.strength, new.gainMap.strength) {
                add(.gainMap, L("增益强度"), String(format: "%.0f%%", new.gainMap.strength * 100), "sun.max.trianglebadge.exclamationmark")
            } else if diff(old.gainMap.contrast, new.gainMap.contrast) {
                add(.gainMap, L("增益对比度"), pct(new.gainMap.contrast), "sun.max.trianglebadge.exclamationmark")
            } else if diff(old.gainMap.threshold, new.gainMap.threshold) {
                add(.gainMap, L("增益阈值"), posPct(new.gainMap.threshold), "sun.max.trianglebadge.exclamationmark")
            } else if diff(old.gainMap.softness, new.gainMap.softness) {
                add(.gainMap, L("增益柔和度"), posPct(new.gainMap.softness), "sun.max.trianglebadge.exclamationmark")
            } else {
                add(.gainMap, L("增益图曲线"), nil, "sun.max.trianglebadge.exclamationmark")
            }
        }

        if changes.isEmpty {
            return Summary(title: L("参数调整"), detail: nil, icon: "slider.horizontal.3")
        }
        if changes.count == 1 {
            return changes[0].1
        }

        // Special case: white balance (temperature + tint)
        if changes.count == 2 && diff(old.temperature, new.temperature) && diff(old.tint, new.tint) {
            return Summary(
                title: L("白平衡"),
                detail: String(format: "%.0f K · %+.0f", new.temperature, new.tint),
                icon: "thermometer.medium"
            )
        }
        // Special case: rotate resets crop
        if old.quarterTurns != new.quarterTurns && changes.allSatisfy({ $0.0 == .transform }) {
            let deg = ((new.quarterTurns % 4) + 4) % 4 * 90
            return Summary(title: L("旋转"), detail: "\(deg)°", icon: "rotate.right")
        }

        let categories = Set(changes.map(\.0))
        if categories.count == 1, let only = categories.first {
            let countDetail = L("%d 项参数", changes.count)
            switch only {
            case .exposure: return Summary(title: L("曝光调整"), detail: countDetail, icon: "sun.max")
            case .color: return Summary(title: L("颜色调整"), detail: countDetail, icon: "paintpalette")
            case .detail: return Summary(title: L("细节调整"), detail: countDetail, icon: "triangle")
            case .transform: return Summary(title: L("变换调整"), detail: countDetail, icon: "crop")
            case .grading: return Summary(title: L("调色调整"), detail: countDetail, icon: "point.topleft.down.to.point.bottomright.curvepath")
            case .gainMap: return Summary(title: L("增益图调整"), detail: countDetail, icon: "sun.max.trianglebadge.exclamationmark")
            }
        }

        return Summary(title: L("多项参数调整"), detail: L("%d 项参数", changes.count), icon: "slider.horizontal.3")
    }

    private static func describeMasks(from old: [MaskLayer], to new: [MaskLayer]) -> Summary {
        if new.count > old.count, let added = new.last {
            return Summary(title: L("添加蒙版"), detail: added.name, icon: "theatermasks")
        }
        if new.count < old.count {
            let newIDs = Set(new.map(\.id))
            let removed = old.first { !newIDs.contains($0.id) }
            return Summary(title: L("删除蒙版"), detail: removed?.name, icon: "theatermasks")
        }
        for (a, b) in zip(old, new) where a != b {
            if a.enabled != b.enabled {
                return Summary(title: b.enabled ? L("启用蒙版") : L("隐藏蒙版"), detail: b.name, icon: "theatermasks")
            }
            if a.inverted != b.inverted {
                return Summary(title: L("反转蒙版"), detail: b.name, icon: "theatermasks")
            }
            if a.strokes != b.strokes {
                return Summary(title: L("蒙版画笔"), detail: b.name, icon: "paintbrush")
            }
            if abs(a.opacity - b.opacity) > 1e-6 {
                return Summary(title: L("蒙版不透明度"), detail: String(format: "%.0f%%", b.opacity * 100), icon: "theatermasks")
            }
            return Summary(title: L("调整蒙版"), detail: b.name, icon: "theatermasks")
        }
        return Summary(title: L("调整蒙版"), detail: nil, icon: "theatermasks")
    }
}

/// Adobe-style per-photo operation history popover attached to the right side rail.
struct HistoryPopoverView: View {
    @Environment(AppModel.self) var model
    @State private var tab: Tab = .timeline

    private enum Tab: Hashable {
        case timeline, active
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        let active = model.primarySelection?.activeAdjustments ?? []
        VStack(alignment: .leading, spacing: 0) {
            header(activeCount: active.count)
            tabBar(activeCount: active.count)
            Divider()
            if let item = model.primarySelection {
                switch tab {
                case .timeline:
                    historyList(for: item)
                    Divider()
                    footer(for: item)
                case .active:
                    activeList(for: item, items: active)
                    Divider()
                    activeFooter(for: item, items: active)
                }
            } else {
                ContentUnavailableView(
                    L("未选择照片"),
                    systemImage: "clock.arrow.circlepath",
                    description: Text(L("选中照片后可查看并恢复操作历史"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 312, height: 420)
    }

    private func tabBar(activeCount: Int) -> some View {
        Picker("", selection: $tab) {
            Text(L("操作历史")).tag(Tab.timeline)
            Text(activeCount > 0 ? L("生效调整 (%d)", activeCount) : L("生效调整")).tag(Tab.active)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    private func header(activeCount: Int) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(L("历史记录")).font(.headline)
                    if tab == .timeline, let item = model.primarySelection, !item.history.isEmpty {
                        Text("\(item.historyIndex + 1)/\(item.history.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    } else if tab == .active, activeCount > 0 {
                        Text("\(activeCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: Capsule())
                    }
                }
                if let item = model.primarySelection {
                    Text(item.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 4)
            if tab == .timeline, let item = model.primarySelection, item.history.count > 1 {
                Button {
                    model.clearHistory(for: item)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(L("清空历史记录（保留当前状态）"))
            } else if tab == .active, let item = model.primarySelection, activeCount > 0 {
                let anyBypassed = !item.bypassedAdjustments.isEmpty
                Button {
                    model.setAllAdjustmentsBypassed(!anyBypassed, for: item)
                } label: {
                    Image(systemName: anyBypassed ? "eye" : "eye.slash")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(anyBypassed ? Color.accentColor : .secondary)
                .help(anyBypassed ? L("全部开启") : L("全部关闭对比"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func historyList(for item: ImageItem) -> some View {
        let entries = Array(item.history.enumerated()).reversed()
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(entries), id: \.element.id) { idx, entry in
                        row(entry: entry, index: idx, currentIndex: item.historyIndex, item: item)
                            .id(entry.id)
                    }
                }
                .padding(8)
            }
            .onAppear {
                item.ensureHistoryBaseline()
                if item.history.indices.contains(item.historyIndex) {
                    proxy.scrollTo(item.history[item.historyIndex].id, anchor: .center)
                }
            }
            .onChange(of: item.historyIndex) { _, newIdx in
                if item.history.indices.contains(newIdx) {
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo(item.history[newIdx].id, anchor: .center)
                    }
                }
            }
        }
    }

    private func row(entry: HistoryEntry, index: Int, currentIndex: Int, item: ImageItem) -> some View {
        let isCurrent = index == currentIndex
        let isFuture = index > currentIndex

        return Button {
            model.jumpToHistory(index, for: item)
        } label: {
            HStack(spacing: 8) {
                // Timeline dot
                Circle()
                    .fill(isCurrent ? Color.accentColor : (isFuture ? Color.secondary.opacity(0.25) : Color.secondary.opacity(0.6)))
                    .frame(width: isCurrent ? 7 : 5, height: isCurrent ? 7 : 5)
                    .frame(width: 10)

                Image(systemName: entry.icon)
                    .font(.system(size: 11))
                    .frame(width: 15)
                    .foregroundStyle(isCurrent ? AnyShapeStyle(Color.accentColor) : (isFuture ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary)))

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.title)
                        .font(.system(size: 12.5, weight: isCurrent ? .semibold : .regular))
                        .lineLimit(1)
                    if let detail = entry.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                Text(Self.timeFormatter.string(from: entry.timestamp))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 0.5)
                        }
                }
            }
            .contentShape(Rectangle())
            .opacity(isFuture ? 0.45 : 1.0)
        }
        .buttonStyle(.plain)
    }

    private func footer(for item: ImageItem) -> some View {
        HStack {
            Text(L("点击任意节点可恢复到该状态"))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
            HStack(spacing: 6) {
                Button {
                    model.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(item.canUndo ? .primary : .tertiary)
                .disabled(!item.canUndo)
                .help(L("撤销 ⌘Z"))

                Button {
                    model.redo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .foregroundStyle(item.canRedo ? .primary : .tertiary)
                .disabled(!item.canRedo)
                .help(L("重做 ⇧⌘Z"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func activeList(for item: ImageItem, items: [ActiveAdjustmentItem]) -> some View {
        if items.isEmpty {
            ContentUnavailableView(
                L("暂无生效调整"),
                systemImage: "slider.horizontal.3",
                description: Text(L("当前照片与原始状态一致"))
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(AdjustmentCategory.allCases) { cat in
                        let catItems = items.filter { $0.category == cat }
                        if !catItems.isEmpty {
                            Text(cat.label)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .textCase(.uppercase)
                                .padding(.horizontal, 8)
                                .padding(.top, 6)
                                .padding(.bottom, 2)
                            ForEach(catItems) { adj in
                                activeRow(adj: adj, item: item)
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    private func activeRow(adj: ActiveAdjustmentItem, item: ImageItem) -> some View {
        let isBypassed = item.bypassedAdjustments.contains(adj.key)

        return Button {
            model.toggleAdjustmentBypass(adj.key, for: item)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isBypassed ? "eye.slash" : "eye")
                    .font(.system(size: 11.5))
                    .frame(width: 16)
                    .foregroundStyle(isBypassed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.accentColor))

                Image(systemName: adj.icon)
                    .font(.system(size: 11))
                    .frame(width: 15)
                    .foregroundStyle(isBypassed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))

                Text(adj.title)
                    .font(.system(size: 12.5, weight: isBypassed ? .regular : .medium))
                    .strikethrough(isBypassed, color: .secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let detail = adj.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(isBypassed ? .tertiary : .secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                if !isBypassed {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                }
            }
            .contentShape(Rectangle())
            .opacity(isBypassed ? 0.5 : 1.0)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                model.toggleAdjustmentBypass(adj.key, for: item)
            } label: {
                Label(isBypassed ? L("开启此调整") : L("关闭此调整对比"), systemImage: isBypassed ? "eye" : "eye.slash")
            }
            Divider()
            Button(role: .destructive) {
                model.resetSingleAdjustment(adj, for: item)
            } label: {
                Label(L("还原此项"), systemImage: "arrow.counterclockwise")
            }
        }
    }

    private func activeFooter(for item: ImageItem, items: [ActiveAdjustmentItem]) -> some View {
        let bypassedCount = items.filter { item.bypassedAdjustments.contains($0.key) }.count
        return HStack {
            if bypassedCount > 0 {
                Text(L("已暂停 %d/%d 项对比中", bypassedCount, items.count))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text(L("点击小眼睛可关闭调整对比效果"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            if !items.isEmpty {
                let anyBypassed = bypassedCount > 0
                Button {
                    model.setAllAdjustmentsBypassed(!anyBypassed, for: item)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: anyBypassed ? "eye" : "eye.slash")
                            .font(.system(size: 10.5))
                        Text(anyBypassed ? L("全部开启") : L("全部关闭"))
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary.opacity(0.6), in: Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(anyBypassed ? Color.accentColor : .secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}
