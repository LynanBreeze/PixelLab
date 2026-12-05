import SwiftUI
import CryptoKit
import IOKit

/// Vertical glass tab bar on the right edge, in three groups:
/// export · adjustment tabs + panel toggle · undo/redo · compare · AI chat + API settings.
struct SideRail: View {
    @Environment(AppModel.self) var model
    @Environment(\.openWindow) private var openWindow
    @Namespace private var ns
    @State private var showResetConfirm = false

    var body: some View {
        @Bindable var model = model
        GeometryReader { geo in
            let hdrOn = model.primarySelection?.params.hdr == true
            let metrics = RailMetrics.fit(height: geo.size.height, buttonCount: hdrOn ? 19 : 18)
            GlassEffectContainer(spacing: metrics.groupSpacing) {
                VStack(spacing: metrics.groupSpacing) {
                    group(metrics) {
                        button("square.and.arrow.up", help: L("导出与分享"), on: false, metrics: metrics) { openWindow(id: "export") }
                    }

                    group(metrics) {
                        ForEach(ToolTab.allCases) { item($0, metrics: metrics) }
                        Divider().frame(width: metrics.dividerWidth).padding(.vertical, 1)
                        button(model.panelCollapsed ? "sidebar.trailing" : "sidebar.right",
                               help: model.panelCollapsed ? L("显示调参面板") : L("收起调参面板"),
                               on: !model.panelCollapsed, metrics: metrics) {
                            withAnimation(.smooth(duration: 0.35)) { model.panelCollapsed.toggle() }
                        }
                    }

                    group(metrics) {
                        button("arrow.uturn.backward", help: L("撤销 ⌘Z"), on: false, metrics: metrics) { model.undo() }
                            .disabled(!model.canUndo)
                        button("arrow.uturn.forward", help: L("重做 ⇧⌘Z"), on: false, metrics: metrics) { model.redo() }
                            .disabled(!model.canRedo)
                        button("clock.arrow.circlepath", help: L("历史记录 ⇧⌘H"), on: model.showHistory, metrics: metrics) {
                            model.showHistory.toggle()
                        }
                        .disabled(model.primarySelection == nil)
                        .popover(isPresented: $model.showHistory, arrowEdge: .leading) {
                            HistoryPopoverView().environment(model)
                        }
                        Divider().frame(width: metrics.dividerWidth).padding(.vertical, 1)
                        button("arrow.counterclockwise", help: L("重置调整"), on: false, metrics: metrics) {
                            showResetConfirm = true
                        }
                        .disabled(!model.canResetSelected)
                    }

                    group(metrics) {
                        button("info.circle", help: model.showInfo ? L("隐藏图像信息") : L("显示图像信息"), on: model.showInfo, metrics: metrics) {
                            model.showInfo.toggle()
                        }
                        button("waveform.path.ecg.rectangle", help: model.showScopes ? L("隐藏示波器") : L("显示示波器"), on: model.showScopes, metrics: metrics) {
                            model.showScopes.toggle()
                        }
                    }

                    Spacer(minLength: 0)

                    group(metrics) {
                        button("rectangle.split.2x1", help: L("调整前后对比"), on: model.compareOn, metrics: metrics) {
                            withAnimation(.smooth) { model.compareOn.toggle() }
                        }
                        if hdrOn {
                            button(model.sdrProof ? "sun.min.fill" : "sun.min",
                                   help: L("SDR 兼容预览（模拟 iOS 低电量模式或非 HDR 应用） ⌥⌘H"),
                                   on: model.sdrProof, metrics: metrics) {
                                withAnimation(.smooth(duration: 0.2)) { model.toggleSDRProof() }
                            }
                        }
                    }

                    group(metrics) {
                        button("sparkles", help: model.agentOpen ? L("关闭 AI 对话") : L("打开 AI 对话"), on: model.agentOpen, metrics: metrics) {
                            withAnimation(.smooth(duration: 0.3)) { model.agentOpen.toggle() }
                        }
                        button("gearshape", help: L("设置 ⌘,"), on: false, metrics: metrics) { openWindow(id: "settings") }
                    }
                }
                .padding(.vertical, metrics.outerPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 48)
        .frame(maxHeight: .infinity)
        .onChange(of: model.exportRequested) { _, v in
            if v { openWindow(id: "export"); model.exportRequested = false }
        }
        .onChange(of: model.settingsRequested) { _, v in
            if v { openWindow(id: "settings"); model.settingsRequested = false }
        }
        .alert(L("重置调整"), isPresented: $showResetConfirm) {
            if model.canResetToOriginal {
                Button(L("恢复为初始值"), role: .destructive) {
                    model.resetSelectedToOriginal()
                }
            }
            if model.canResetToLastSaved {
                Button(L("恢复到上次修改")) {
                    model.resetSelectedToLastSaved()
                }
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            let count = model.selectedItems.count
            let both = model.canResetToOriginal && model.canResetToLastSaved
            if both {
                if count > 1 {
                    Text(L("选择要将选中的 %d 张照片恢复到的状态。", count))
                } else {
                    Text(L("选择要将当前照片恢复到的状态。"))
                }
            } else if model.canResetToOriginal {
                if count > 1 {
                    Text(L("确定将选中的 %d 张照片恢复为未调整的原始状态吗？", count))
                } else {
                    Text(L("确定将当前照片的所有调整恢复为未调整的原始状态吗？"))
                }
            } else {
                if count > 1 {
                    Text(L("确定将选中的 %d 张照片恢复到本次打开时的上次修改状态吗？", count))
                } else {
                    Text(L("确定将当前照片恢复到本次打开时的上次修改状态吗？"))
                }
            }
        }
        .onAppear {
            if model.agentOpen && Agent.loadSettings() == nil && !UserDefaults.standard.bool(forKey: "api.promptedOnce") {
                UserDefaults.standard.set(true, forKey: "api.promptedOnce")
                Task { try? await Task.sleep(for: .seconds(1)); model.openSettings(.api) }
            }
        }
    }

    private struct RailMetrics {
        let buttonSize: CGFloat
        let iconSize: CGFloat
        let itemSpacing: CGFloat
        let groupPadding: CGFloat
        let groupSpacing: CGFloat
        let outerPadding: CGFloat
        let dividerWidth: CGFloat

        static func fit(height: CGFloat, buttonCount: Int) -> RailMetrics {
            let outer: CGFloat = height < 760 ? 8 : 12
            let groupPad: CGFloat = height < 860 ? 3 : 4
            let groupSp: CGFloat = height < 800 ? 6 : (height < 920 ? 8 : 12)
            let itemSp: CGFloat = height < 800 ? 1 : (height < 920 ? 2 : 4)
            // 6 capsule groups, 2 dividers (~3pt each), (buttonCount - 6) internal gaps + 2 extra divider gaps
            let internalGaps = CGFloat(max(0, buttonCount - 6) + 2)
            let fixedOverhead = outer * 2 + 6 * (groupPad * 2) + 5 * groupSp + internalGaps * itemSp + 6
            let rawBtn = floor((max(300, height) - fixedOverhead) / CGFloat(max(1, buttonCount)))
            let btn = min(40, max(24, rawBtn))
            let icon = btn >= 36 ? 15 : (btn >= 30 ? 14 : 13)
            return RailMetrics(
                buttonSize: btn,
                iconSize: CGFloat(icon),
                itemSpacing: itemSp,
                groupPadding: groupPad,
                groupSpacing: groupSp,
                outerPadding: outer,
                dividerWidth: max(18, btn * 0.6)
            )
        }
    }

    private func group<C: View>(_ m: RailMetrics, @ViewBuilder _ c: () -> C) -> some View {
        VStack(spacing: m.itemSpacing) { c() }
            .padding(m.groupPadding)
            .glassEffect(.regular.interactive(), in: .capsule)
    }

    /// Adjustment tabs can't be picked while the panel is hidden.
    private func item(_ t: ToolTab, metrics m: RailMetrics) -> some View {
        let locked = model.panelCollapsed
        let selected = model.tab == t && !model.panelCollapsed
        return Button {
            model.switchTab(t)
        } label: {
            Image(systemName: t.icon).font(.system(size: m.iconSize))
            .frame(width: m.buttonSize, height: m.buttonSize)
            .background {
                if selected {
                    Circle().fill(.white.opacity(0.18))
                        .matchedGeometryEffect(id: "sel", in: ns)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(locked ? .tertiary : selected ? .primary : .secondary)
        .disabled(locked)
        .help(locked ? L("先显示调参面板") : t.label)
    }

    private func button(_ icon: String, help: String, on: Bool, metrics m: RailMetrics, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: m.iconSize))
                .frame(width: m.buttonSize, height: m.buttonSize)
                .background {
                    if on { Circle().fill(.white.opacity(0.12)) }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? .primary : .secondary)
        .help(help)
    }
}

struct APISettingsView: View {
    var embedded = false
    @Environment(AppModel.self) var model
    @AppStorage("agent.base") private var base = ""
    @AppStorage("agent.model") private var modelName = ""
    @AppStorage("agent.visionModel") private var visionName = ""
    /// Last fetched list, one id per line.
    @AppStorage("agent.models") private var modelList = ""
    @State private var fetching = false
    @State private var fetchStatus = ""
    @State private var key = SecretStore.get() ?? ""
    @State private var pass = ""
    @State private var status = ""
    @State private var unlocked = Vault.unlocked() != nil
    @State private var custom = SecretStore.get() != nil || !Vault.available

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !embedded {
                Text(L("API 设置")).font(.headline)
            }
            if Vault.available {
                Picker("", selection: $custom) {
                    Text(L("口令")).tag(false)
                    Text(L("自己的 API")).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if custom || !Vault.available { own } else { passphrase }
            if model.apiBound {
                Divider()
                models
            }
        }
        .padding(embedded ? 0 : 16)
        .frame(width: embedded ? nil : 320)
    }

    var passphrase: some View {
        VStack(alignment: .leading, spacing: 12) {
            if unlocked {
                Label(L("已解锁，AI 助手可以使用"), systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                Button(L("清除口令")) {
                    SecretStore.setPassphrase(""); unlocked = false; pass = ""; status = ""
                    model.refreshAPI()
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L("口令")).font(.caption).foregroundStyle(.secondary)
                    SecureField(L("输入口令以使用内置 API"), text: $pass)
                        .textFieldStyle(.roundedBorder).onSubmit(unlock)
                }
                HStack {
                    Text(status).font(.caption).foregroundStyle(.red)
                    Spacer()
                    Button(L("解锁"), action: unlock).buttonStyle(.glassProminent).disabled(pass.isEmpty)
                }
            }
            Text(L("内置的 API 已加密，输入口令后才能使用。也可以切换到「自己的 API」。"))
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    func unlock() {
        if Vault.unlock(pass) { unlocked = true; status = ""; pass = "" } else { status = L("口令不对") }
        model.refreshAPI()
    }

    var own: some View {
        let fb = Agent.claudeEnv()
        return VStack(alignment: .leading, spacing: 12) {
            field("Base URL", $base, placeholder: fb["ANTHROPIC_BASE_URL"] ?? "https://api.anthropic.com")
            VStack(alignment: .leading, spacing: 4) {
                Text("API Key").font(.caption).foregroundStyle(.secondary)
                SecureField("sk-…", text: $key).textFieldStyle(.roundedBorder)
            }
            Text(L("Anthropic 兼容接口。Key 加密保存在本机 App 数据中。"))
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("保存")) {
                    SecretStore.set(key.trimmingCharacters(in: .whitespacesAndNewlines))
                    status = Agent.loadSettings() == nil ? L("缺少 API Key") : L("已保存")
                    model.refreshAPI()
                }
                .buttonStyle(.glassProminent)
            }
        }
    }

    var models: some View {
        let s = Agent.loadSettings()
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("模型")).font(.subheadline.weight(.semibold))
                Spacer()
                if fetching { ProgressView().controlSize(.small) }
                Button(modelList.isEmpty ? L("获取模型列表") : L("刷新列表"), action: fetchModels)
                    .disabled(fetching)
            }
            modelField(L("推理模型"), L("对话调色，读懂要求并改参数"), $modelName, current: s?.model)
            modelField(L("识图模型"), L("看照片给出调色建议，需支持图片输入"), $visionName, current: s?.visionModel)
            Text(fetchStatus.isEmpty ? L("留空使用默认。识图模型选快一点的，建议出得更快。") : fetchStatus)
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: modelName) { model.refreshAPI() }
        .onChange(of: visionName) {
            model.refreshAPI()
            model.images.forEach { $0.suggestion = nil }
        }
    }

    func modelField(_ title: String, _ hint: String, _ v: Binding<String>, current: String?) -> some View {
        let list = modelList.split(separator: "\n").map(String.init)
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).help(hint)
            HStack(spacing: 6) {
                TextField(current ?? L("默认"), text: v).textFieldStyle(.roundedBorder)
                Menu {
                    Button(L("默认")) { v.wrappedValue = "" }
                    if !list.isEmpty { Divider() }
                    ForEach(list, id: \.self) { id in
                        Button { v.wrappedValue = id } label: {
                            if id == (v.wrappedValue.isEmpty ? current : v.wrappedValue) {
                                Label(id, systemImage: "checkmark")
                            } else { Text(id) }
                        }
                    }
                } label: { Image(systemName: "chevron.up.chevron.down") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .disabled(list.isEmpty)
                .help(list.isEmpty ? L("先获取模型列表") : L("从列表中选择"))
            }
        }
    }

    func fetchModels() {
        guard let s = Agent.loadSettings() else { fetchStatus = L("请先绑定 API"); return }
        fetching = true; fetchStatus = ""
        Task {
            defer { fetching = false }
            do {
                let ids = try await Agent.listModels(base: s.base, key: s.key)
                modelList = ids.joined(separator: "\n")
                fetchStatus = ids.isEmpty ? L("接口没有返回模型") : L("共 %d 个模型", ids.count)
            } catch {
                fetchStatus = error.localizedDescription + L("。也可以直接手动填写模型名。")
            }
        }
    }

    func field(_ title: String, _ v: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(placeholder, text: v).textFieldStyle(.roundedBorder)
        }
    }
}

/// API key stored inside the app's own data, encrypted with AES-GCM. The key
/// is derived (HKDF-SHA256) from this Mac's hardware UUID plus an app salt, so
/// the file is useless when copied to another machine, and unlike the Keychain
/// it doesn't ask for a password every time the app is re-signed.
enum SecretStore {
    static var file: URL { file("agent.key") }

    static func file(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PixelLab", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    /// The passphrase that opens the API settings bundled with the app.
    static func passphrase() -> String? { read(file("agent.pass")) }
    static func setPassphrase(_ v: String) { write(v, to: file("agent.pass")) }

    private static var key: SymmetricKey {
        let ikm = SymmetricKey(data: Data(hardwareUUID().utf8))
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: Data("com.rawflow.app.agent".utf8),
                                      info: Data("PixelLab API key v1".utf8), outputByteCount: 32)
    }

    static func get() -> String? {
        if !FileManager.default.fileExists(atPath: file.path) { migrateFromKeychain() }
        return read(file)
    }

    static func set(_ value: String) { write(value, to: file) }

    private static func read(_ url: URL) -> String? {
        guard let d = try? Data(contentsOf: url), let box = try? AES.GCM.SealedBox(combined: d),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    private static func write(_ value: String, to url: URL) {
        guard !value.isEmpty else { try? FileManager.default.removeItem(at: url); return }
        guard let box = try? AES.GCM.seal(Data(value.utf8), using: key), let d = box.combined else { return }
        try? d.write(to: url, options: [.atomic, .completeFileProtection])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Earlier builds kept the key in the Keychain: move it over once and delete it there.
    private static func migrateFromKeychain() {
        let done = "agent.keyMigrated"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        UserDefaults.standard.set(true, forKey: done)
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.rawflow.app.agent",
                                  kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let v = String(data: d, encoding: .utf8), !v.isEmpty else { return }
        set(v)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "com.rawflow.app.agent"] as CFDictionary)
    }

    private static func hardwareUUID() -> String {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(entry) }
        let v = IORegistryEntryCreateCFProperty(entry, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        return v ?? NSUserName()
    }
}
