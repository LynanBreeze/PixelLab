import SwiftUI
import CryptoKit
import IOKit

/// Vertical glass tab bar on the right edge, in three groups:
/// export · adjustment tabs + panel toggle · undo/redo · compare · AI chat + API settings.
struct SideRail: View {
    @Environment(AppModel.self) var model
    @Environment(\.openWindow) private var openWindow
    @Namespace private var ns

    var body: some View {
        @Bindable var model = model
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 12) {
                group {
                    button("square.and.arrow.up", help: "导出与分享", on: false) { openWindow(id: "export") }
                }

                group {
                    ForEach(ToolTab.allCases) { item($0) }
                    Divider().frame(width: 24).padding(.vertical, 1)
                    button(model.panelCollapsed ? "sidebar.trailing" : "sidebar.right",
                           help: model.panelCollapsed ? "显示调参面板" : "收起调参面板",
                           on: !model.panelCollapsed) {
                        withAnimation(.smooth(duration: 0.35)) { model.panelCollapsed.toggle() }
                    }
                }

                group {
                    button("arrow.uturn.backward", help: "撤销 ⌘Z", on: false) { model.undo() }
                        .disabled(!model.canUndo)
                        .keyboardShortcut("z", modifiers: .command)
                    button("arrow.uturn.forward", help: "重做 ⇧⌘Z", on: false) { model.redo() }
                        .disabled(!model.canRedo)
                        .keyboardShortcut("z", modifiers: [.command, .shift])
                }

                group {
                    button("info.circle", help: model.showInfo ? "隐藏图像信息" : "显示图像信息", on: model.showInfo) {
                        model.showInfo.toggle()
                    }
                    button("waveform.path.ecg.rectangle", help: model.showScopes ? "隐藏示波器" : "显示示波器", on: model.showScopes) {
                        model.showScopes.toggle()
                    }
                }

                Spacer(minLength: 0)

                group {
                    button("rectangle.split.2x1", help: "调整前后对比", on: model.compareOn) {
                        withAnimation(.smooth) { model.compareOn.toggle() }
                    }
                }

                group {
                    button("sparkles", help: model.agentOpen ? "关闭 AI 对话" : "打开 AI 对话", on: model.agentOpen) {
                        withAnimation(.smooth(duration: 0.3)) { model.agentOpen.toggle() }
                    }
                    button("key", help: "API 设置", on: model.showAPISettings) { model.showAPISettings = true }
                        .popover(isPresented: $model.showAPISettings, arrowEdge: .leading) {
                            APISettingsView().environment(model)
                        }
                }
            }
        }
        .padding(.vertical, 12)
        .onChange(of: model.exportRequested) { _, v in
            if v { openWindow(id: "export"); model.exportRequested = false }
        }
        .onAppear {
            if Agent.loadSettings() == nil && !UserDefaults.standard.bool(forKey: "api.promptedOnce") {
                UserDefaults.standard.set(true, forKey: "api.promptedOnce")
                Task { try? await Task.sleep(for: .seconds(1)); model.showAPISettings = true }
            }
        }
    }

    func group<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(spacing: 4) { c() }
            .padding(4)
            .glassEffect(.regular.interactive(), in: .capsule)
    }

    /// Adjustment tabs can't be picked while the panel is hidden.
    func item(_ t: ToolTab) -> some View {
        let locked = model.panelCollapsed
        let selected = model.tab == t && !model.panelCollapsed
        return Button {
            model.switchTab(t)
        } label: {
            Image(systemName: t.icon).font(.system(size: 15))
            .frame(width: 40, height: 40)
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
        .help(locked ? "先显示调参面板" : t.label)
    }

    func button(_ icon: String, help: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 15))
                .frame(width: 40, height: 40)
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
    @Environment(AppModel.self) var model
    @AppStorage("agent.base") private var base = ""
    @AppStorage("agent.model") private var modelName = ""
    @State private var key = SecretStore.get() ?? ""
    @State private var pass = ""
    @State private var status = ""
    @State private var unlocked = Vault.unlocked() != nil
    @State private var custom = SecretStore.get() != nil || !Vault.available

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("API 设置").font(.headline)
            if Vault.available {
                Picker("", selection: $custom) {
                    Text("口令").tag(false)
                    Text("自己的 API").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if custom || !Vault.available { own } else { passphrase }
        }
        .padding(16)
        .frame(width: 320)
    }

    var passphrase: some View {
        VStack(alignment: .leading, spacing: 12) {
            if unlocked {
                Label("已解锁，AI 助手可以使用", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                Button("清除口令") {
                    SecretStore.setPassphrase(""); unlocked = false; pass = ""; status = ""
                    model.refreshAPI()
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("口令").font(.caption).foregroundStyle(.secondary)
                    SecureField("输入口令以使用内置 API", text: $pass)
                        .textFieldStyle(.roundedBorder).onSubmit(unlock)
                }
                HStack {
                    Text(status).font(.caption).foregroundStyle(.red)
                    Spacer()
                    Button("解锁", action: unlock).buttonStyle(.glassProminent).disabled(pass.isEmpty)
                }
            }
            Text("内置的 API 已加密，输入口令后才能使用。也可以切换到「自己的 API」。")
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    func unlock() {
        if Vault.unlock(pass) { unlocked = true; status = ""; pass = "" } else { status = "口令不对" }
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
            field("模型", $modelName, placeholder: "claude-opus-5-5")
            Text("Anthropic 兼容接口。Key 加密保存在本机 App 数据中。")
                .font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text(status).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("保存") {
                    SecretStore.set(key.trimmingCharacters(in: .whitespacesAndNewlines))
                    status = Agent.loadSettings() == nil ? "缺少 API Key" : "已保存"
                    model.refreshAPI()
                }
                .buttonStyle(.glassProminent)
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
