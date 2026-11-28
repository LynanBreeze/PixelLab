import SwiftUI

struct LibraryPanel: View {
    @Environment(AppModel.self) var model
    @AppStorage("libraryWidth") private var width: Double = 260
    @AppStorage("thumbSize") private var thumbSize: Double = 104
    @AppStorage("templatesHeight") private var templatesHeight: Double = 230

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if width >= 250 {
                    Text("图库").font(.headline).lineLimit(1).fixedSize()
                }
                Text(model.filter.isActive ? "\(model.visibleImages.count)/\(model.images.count)" : "\(model.images.count)")
                    .foregroundStyle(.secondary).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                FilterButton()
                Picker("", selection: $model.libraryView) {
                    Image(systemName: "square.grid.2x2").tag(LibraryView.grid)
                    Image(systemName: "list.bullet").tag(LibraryView.list)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 76)
                Button { importFolder() } label: { Image(systemName: "plus") }
                    .buttonStyle(.glass)
                    .help("导入文件夹")
            }
            .padding(.horizontal, 12).padding(.top, 40).padding(.bottom, 8)

            if model.images.isEmpty {
                ContentUnavailableView {
                    Label("还没有照片", systemImage: "photo.on.rectangle")
                } actions: {
                    Button("导入文件夹…") { importFolder() }.buttonStyle(.glass)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    if model.libraryView == .grid {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: thumbSize), spacing: 8)], spacing: 8) {
                            ForEach(model.visibleImages) { GridCell(item: $0) }
                        }
                        .padding(10)
                    } else {
                        LazyVStack(spacing: 2) {
                            ForEach(model.visibleImages) { ListRow(item: $0) }
                        }
                        .padding(8)
                    }
                    if model.visibleImages.isEmpty {
                        VStack(spacing: 8) {
                            Text("没有符合筛选的照片").foregroundStyle(.secondary)
                            Button("清除筛选") { model.filter = LibraryFilter() }.buttonStyle(.glass)
                        }
                        .padding(.top, 40)
                    }
                }
            }
            if model.libraryView == .grid, !model.images.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "photo").font(.caption2)
                    Slider(value: $thumbSize, in: 64...240).controlSize(.mini)
                    Image(systemName: "photo").font(.callout)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 4)
                .help("缩略图大小")
            }
            if !model.images.isEmpty {
                // Drag to change how much room the templates get.
                ZStack {
                    Divider()
                    Resizer(axis: .vertical, value: $templatesHeight, range: 90...620, sign: -1, reset: 230)
                }
                .frame(height: 10)
                TemplateStrip()
                    .frame(height: templatesHeight)
                Text("⌘ 点选 · ⇧ 连选 · ⌘A 全选").font(.caption).foregroundStyle(.tertiary).padding(.bottom, 8)
            }
        }
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .trailing) {
            Resizer(axis: .horizontal, value: $width, range: 180...520, reset: 260).offset(x: 5)
        }
    }

    func importFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true
        if p.runModal() == .OK, let u = p.url { model.importFolder(u) }
    }
}

private struct GridCell: View {
    @Environment(AppModel.self) var model
    let item: ImageItem
    var selected: Bool { model.selection.contains(item.id) }

    var body: some View {
        // Square tile; the whole photo shown at its true aspect ratio.
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.white.opacity(selected ? 0.14 : 0.06))
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let t = item.thumbnail {
                    Image(nsImage: t).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                        .padding(6)
                }
            }
        .overlay(alignment: .bottom) { RatingBadge(item: item).padding(5) }
        .opacity(item.flag == .reject ? 0.45 : 1)
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(selected ? Color.accentColor : .clear, lineWidth: 2)
        }
        .contentShape(Rectangle())
        .onTapGesture { model.select(item, modifiers: NSEvent.modifierFlags) }
        .onAppear { RenderService.shared.loadThumbnail(item) }
        .contextMenu { SettingsMenu(item: item) }
        .help(item.name)
    }
}

private struct ListRow: View {
    @Environment(AppModel.self) var model
    let item: ImageItem
    var selected: Bool { model.selection.contains(item.id) }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let t = item.thumbnail { Image(nsImage: t).resizable().scaledToFit().padding(2) }
                else { Color.clear }
            }
            .frame(width: 40, height: 40)
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            Text(item.name).lineLimit(1)
            Spacer()
            RatingBadge(item: item, compact: false)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(selected ? Color.accentColor.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture { model.select(item, modifiers: NSEvent.modifierFlags) }
        .onAppear { RenderService.shared.loadThumbnail(item) }
        .contextMenu { SettingsMenu(item: item) }
    }
}

/// Right-click menu: copy / paste settings, and sync within a multi-selection.
private struct SettingsMenu: View {
    @Environment(AppModel.self) var model
    let item: ImageItem

    var body: some View {
        let targets = model.targets(for: item)
        let others = targets.filter { $0.id != item.id }
        Button("复制设置") { model.copySettings(item) }
        Button(targets.count > 1 ? "粘贴设置到 \(targets.count) 张照片" : "粘贴设置") {
            if let p = model.copiedParams { model.paste(p, to: targets, transform: false) }
        }
        .disabled(model.copiedParams == nil)
        Button("粘贴设置（含裁切、旋转与透视）") {
            if let p = model.copiedParams { model.paste(p, to: targets, transform: true) }
        }
        .disabled(model.copiedParams == nil)
        if !others.isEmpty {
            Divider()
            Button("将「\(item.name)」的设置同步到其他 \(others.count) 张") {
                model.paste(item.params, to: others, transform: false)
            }
            Button("同步（含裁切、旋转与透视）") {
                model.paste(item.params, to: others, transform: true)
            }
        }
        Divider()
        Menu("星标") {
            ForEach(0...5, id: \.self) { n in
                Button(n == 0 ? "无星标" : String(repeating: "★", count: n)) { model.setRating(n, for: targets) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: [])
            }
        }
        Menu("旗标") {
            Button("留用") { model.setFlag(.pick, for: targets) }.keyboardShortcut("p", modifiers: [])
            Button("弃用") { model.setFlag(.reject, for: targets) }.keyboardShortcut(.delete, modifiers: [])
            Button("无旗标") { model.setFlag(.none, for: targets) }.keyboardShortcut("u", modifiers: [])
        }
        Menu("色标") {
            ForEach(ColorLabel.allCases.dropFirst()) { l in
                Button { model.setLabel(l, for: targets) } label: {
                    Label { Text(l.label) } icon: { Image(systemName: "circle.fill").foregroundStyle(l.color) }
                }
                .keyboardShortcut(KeyEquivalent(Character("\(l.rawValue + 5)")), modifiers: [])
            }
            Button("无色标") { model.setLabel(.none, for: targets) }
        }
        if targets.count > 1 {
            Button("将「\(item.name)」的星标、旗标与色标同步到其他 \(others.count) 张") {
                model.setRating(item.rating, for: others)
                model.setFlag(item.flag, for: others)
                model.setLabel(item.label, for: others)
            }
        }
        Divider()
        Button("恢复为原始设置") {
            for t in targets {
                if let d = t.defaults { model.paste(d, to: [t], transform: true) }
            }
        }
    }
}

/// Stars, flag and colour label on a library tile; hidden when the photo has none.
private struct RatingBadge: View {
    let item: ImageItem
    var compact = true

    var body: some View {
        if item.rating > 0 || item.flag != .none || item.label != .none {
            HStack(spacing: 4) {
                if item.label != .none {
                    Circle().fill(item.label.color).frame(width: 7, height: 7)
                }
                if item.rating > 0 {
                    HStack(spacing: 1) {
                        ForEach(0..<item.rating, id: \.self) { _ in Image(systemName: "star.fill") }
                    }
                    .foregroundStyle(.yellow)
                }
                if item.flag == .pick { Image(systemName: "flag.fill").foregroundStyle(.white) }
                if item.flag == .reject { Image(systemName: "xmark").foregroundStyle(.red) }
            }
            .font(.system(size: 8, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background { if compact { Capsule().fill(.black.opacity(0.55)) } }
        }
    }
}

/// Funnel in the library header: minimum stars, flags and colour labels.
private struct FilterButton: View {
    @Environment(AppModel.self) var model
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            Image(systemName: model.filter.isActive ? "line.3.horizontal.decrease.circle.fill"
                                                    : "line.3.horizontal.decrease.circle")
                .foregroundStyle(model.filter.isActive ? Color.accentColor : .primary)
        }
        .buttonStyle(.glass)
        .help("筛选")
        .popover(isPresented: $open, arrowEdge: .bottom) { FilterPopover().environment(model) }
    }
}

private struct FilterPopover: View {
    @Environment(AppModel.self) var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("筛选").font(.headline)
                Spacer()
                Button("清除") { model.filter = LibraryFilter() }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .disabled(!model.filter.isActive)
            }
            section("星级") {
                HStack(spacing: 4) {
                    ForEach(1...5, id: \.self) { n in
                        Button {
                            model.filter.minStars = model.filter.minStars == n ? 0 : n
                        } label: {
                            Image(systemName: n <= model.filter.minStars ? "star.fill" : "star")
                                .foregroundStyle(n <= model.filter.minStars ? .yellow : .secondary)
                                .frame(width: 20, height: 20).contentShape(Rectangle())
                        }
                    }
                    Text(model.filter.minStars == 0 ? "不限" : "\(model.filter.minStars) 星及以上")
                        .font(.caption).foregroundStyle(.secondary).padding(.leading, 4)
                }
            }
            section("旗标") {
                HStack(spacing: 4) {
                    toggle(model.filter.flags.contains(Flag.pick.rawValue), "留用") { flip(\.flags, Flag.pick.rawValue) }
                    toggle(model.filter.flags.contains(Flag.none.rawValue), "无旗标") { flip(\.flags, Flag.none.rawValue) }
                    toggle(model.filter.flags.contains(Flag.reject.rawValue), "弃用") { flip(\.flags, Flag.reject.rawValue) }
                }
            }
            section("色标") {
                HStack(spacing: 6) {
                    ForEach(ColorLabel.allCases.dropFirst()) { l in
                        let on = model.filter.labels.contains(l.rawValue)
                        Button { flip(\.labels, l.rawValue) } label: {
                            Circle().fill(l.color.opacity(on ? 1 : 0.35))
                                .frame(width: 16, height: 16)
                                .overlay { if on { Circle().stroke(.white, lineWidth: 2) } }
                                .frame(width: 22, height: 22).contentShape(Rectangle())
                        }
                        .help(l.label)
                    }
                    toggle(model.filter.labels.contains(ColorLabel.none.rawValue), "无色标") {
                        flip(\.labels, ColorLabel.none.rawValue)
                    }
                }
            }
            Text("同一行可多选，满足任意一项即显示；不同行需同时满足。")
                .font(.caption).foregroundStyle(.tertiary)
        }
        .buttonStyle(.plain)
        .padding(14)
        .frame(width: 280)
    }

    func section<C: View>(_ t: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(t).font(.caption).foregroundStyle(.secondary)
            c()
        }
    }

    func toggle(_ on: Bool, _ t: String, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Chip(text: t, on: on) }
    }

    func flip(_ k: WritableKeyPath<LibraryFilter, Set<Int>>, _ v: Int) {
        if model.filter[keyPath: k].contains(v) { model.filter[keyPath: k].remove(v) }
        else { model.filter[keyPath: k].insert(v) }
    }
}
