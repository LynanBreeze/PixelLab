import SwiftUI

/// Menu bar: everything the library, side rail and context menu can do, with shortcuts.
struct AppCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L("导入文件夹…")) { model.chooseFolder() }
                .keyboardShortcut("o", modifiers: .command)
            Divider()
            Button(L("导出…")) { openWindow(id: "export") }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(model.images.isEmpty)
        }

        CommandGroup(replacing: .undoRedo) {
            Button(L("撤销")) { model.undo() }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!model.canUndo)
            Button(L("重做")) { model.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!model.canRedo)
            Divider()
            Toggle(L("历史记录"), isOn: Binding(get: { model.showHistory }, set: { model.showHistory = $0 }))
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(model.primarySelection == nil)
        }

        CommandGroup(replacing: .pasteboard) {
            let one = model.primarySelection
            Button(L("复制设置")) { if let i = one { model.copySettings(i) } }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(one == nil)
            Button(L("粘贴设置")) {
                if let p = model.copiedParams { model.paste(p, to: model.selectedItems, transform: false) }
            }
            .keyboardShortcut("v", modifiers: [.command, .shift])
            .disabled(model.copiedParams == nil || model.selection.isEmpty)
            Button(L("粘贴设置（含裁切、旋转与透视）")) {
                if let p = model.copiedParams { model.paste(p, to: model.selectedItems, transform: true) }
            }
            .keyboardShortcut("v", modifiers: [.command, .shift, .option])
            .disabled(model.copiedParams == nil || model.selection.isEmpty)
            Divider()
            Button(L("全选照片")) { model.selectAll() }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(model.images.isEmpty)
        }

        CommandMenu(L("照片")) {
            let none = model.selection.isEmpty
            Button(L("上一张") + "   ↑") { model.stepSelection(-1) }
                .disabled(model.visibleImages.isEmpty)
            Button(L("下一张") + "   ↓") { model.stepSelection(1) }
                .disabled(model.visibleImages.isEmpty)
            Divider()
            // Shortcuts here are shown only; the keys themselves are handled by
            // AppModel.installKeys so they don't fire while typing.
            Menu(L("星标")) {
                ForEach(0...5, id: \.self) { n in
                    Button(n == 0 ? L("无星标") : String(repeating: "★", count: n) + "   \(n)") { model.setRating(n) }
                }
            }
            .disabled(none)
            Menu(L("旗标")) {
                Button(L("留用") + "   P") { model.setFlag(.pick) }
                Button(L("弃用") + "   ⌫") { model.setFlag(.reject) }
                Button(L("无旗标") + "   U") { model.setFlag(.none) }
            }
            .disabled(none)
            Menu(L("色标")) {
                ForEach(ColorLabel.allCases.dropFirst()) { l in
                    Button(l.label + (l.rawValue <= 4 ? "   \(l.rawValue + 5)" : "")) { model.setLabel(l) }
                }
                Button(L("无色标")) { model.setLabel(.none) }
            }
            .disabled(none)
            Divider()
            Button(L("向左旋转")) { model.rotate(-1) }
                .keyboardShortcut("[", modifiers: .command).disabled(none)
            Button(L("向右旋转")) { model.rotate(1) }
                .keyboardShortcut("]", modifiers: .command).disabled(none)
            Divider()
            Button(L("恢复为原始设置")) { model.revertSelected() }.disabled(none)
            Divider()
            Button(L("清除筛选条件")) { model.filter = LibraryFilter() }
                .disabled(!model.filter.isActive)
        }

        CommandGroup(before: .sidebar) {
            Picker(L("显示方式"), selection: Binding(get: { model.libraryView }, set: { model.libraryView = $0 })) {
                Text(L("网格")).tag(LibraryView.grid)
                Text(L("列表")).tag(LibraryView.list)
            }
            .pickerStyle(.inline)
            Divider()
            Toggle(L("图库面板"), isOn: Binding(get: { !model.libraryCollapsed }, set: { v in
                withAnimation(.smooth(duration: 0.3)) { model.libraryCollapsed = !v }
            }))
            .keyboardShortcut("l", modifiers: [.command, .option])
            Toggle(L("调参面板"), isOn: Binding(get: { !model.panelCollapsed }, set: { v in
                withAnimation(.smooth(duration: 0.35)) { model.panelCollapsed = !v }
            }))
            .keyboardShortcut("p", modifiers: [.command, .option])
            Toggle(L("图像信息"), isOn: Binding(get: { model.showInfo }, set: { model.showInfo = $0 }))
                .keyboardShortcut("i", modifiers: .command)
            Toggle(L("示波器"), isOn: Binding(get: { model.showScopes }, set: { model.showScopes = $0 }))
                .keyboardShortcut("s", modifiers: [.command, .option])
            Toggle(L("调整前后对比"), isOn: Binding(get: { model.compareOn }, set: { model.compareOn = $0 }))
                .keyboardShortcut("y", modifiers: .command)
            Toggle(L("SDR 兼容预览"), isOn: Binding(get: { model.sdrProof }, set: { model.setSDRProof($0) }))
                .keyboardShortcut("h", modifiers: [.command, .option])
                .disabled(model.primarySelection?.params.hdr != true)
            Toggle(L("AI 对话"), isOn: Binding(get: { model.agentOpen }, set: { model.agentOpen = $0 }))
                .keyboardShortcut("k", modifiers: .command)
            Toggle(L("全屏预览") + "   Space", isOn: Binding(get: { model.fullScreenPreview }, set: { model.setFullScreenPreview($0) }))
                .disabled(model.visibleImages.isEmpty)
            Divider()
            Menu(L("调整")) {
                ForEach(ToolTab.allCases) { t in
                    Button(t.label) {
                        if model.panelCollapsed { model.panelCollapsed = false }
                        model.switchTab(t)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(t.rawValue + 1)")), modifiers: .command)
                }
            }
            Divider()
        }

        CommandGroup(after: .appSettings) {
            Button(L("API 设置") + "…") { model.showAPISettings = true }
                .keyboardShortcut(",", modifiers: .command)
        }
    }
}
