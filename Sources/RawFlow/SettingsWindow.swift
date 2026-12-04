import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, api
    var id: String { rawValue }
    var label: String {
        switch self {
        case .general: L("通用")
        case .api: L("API 设置")
        }
    }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .api: "key"
        }
    }
}

/// Separate settings window: general preferences (e.g. default AI chat state)
/// and AI API / model configuration.
struct SettingsWindow: View {
    @Environment(AppModel.self) var model
    @AppStorage(AppModel.agentOpenByDefaultKey) private var agentOpenByDefault = true

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 16) {
            Picker("", selection: $model.settingsTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Label(tab.label, systemImage: tab.icon).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch model.settingsTab {
            case .general:
                generalSettings
            case .api:
                APISettingsView(embedded: true)
                    .environment(model)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 34)
        .padding(.bottom, 22)
        .frame(width: 400)
        .background(.ultraThinMaterial)
        .onDisappear { model.refreshAPI() }
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L("默认开启 AI 对话"), isOn: $agentOpenByDefault)
                    .toggleStyle(.switch)
                Text(L("启动应用时自动展开底部的 AI 对话栏。随时仍可通过 ⌘K 或右侧按钮手动切换。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }
}
