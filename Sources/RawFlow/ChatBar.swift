import SwiftUI

/// Glass chat at the bottom center. Collapsed it shows only the latest reply;
/// the expand button reveals the whole conversation above the input.
struct ChatBar: View {
    @Environment(AppModel.self) var model
    @State private var input = ""
    @FocusState private var focused: Bool
    @State private var keyMonitor: Any?
    @AppStorage("chatHeight") private var chatHeight: Double = 320
    @AppStorage("chatWidth") private var chatWidth: Double = 560

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 8) {
            if model.chatExpanded {
                Resizer(axis: .vertical, value: $chatHeight, range: 120...700, sign: -1, reset: 320, showsBar: true)
                    .frame(maxWidth: .infinity)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(model.chat) { bubble($0).id($0.id) }
                        }
                        .padding(.horizontal, 4)
                    }
                    .frame(maxHeight: chatHeight)
                    .onAppear { proxy.scrollTo(model.chat.last?.id, anchor: .bottom) }
                    .onChange(of: model.chat.count) { proxy.scrollTo(model.chat.last?.id, anchor: .bottom) }
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if let last = model.chat.last {
                Text(last.text)
                    .font(.callout)
                    .foregroundStyle(last.role == "user" ? .secondary : .primary)
                    .lineLimit(2)
                    .padding(.horizontal, 6)
                    .transition(.opacity)
            }

            HStack(spacing: 8) {
                Button {
                    withAnimation(.smooth(duration: 0.3)) { model.chatExpanded.toggle() }
                } label: {
                    Image(systemName: model.chatExpanded ? "chevron.down" : "chevron.up")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(model.chat.isEmpty)
                .help(model.chatExpanded ? "收起对话" : "显示完整对话")

                if showsTabHint {
                    Chip(text: "Tab").help("按 Tab 填入建议")
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }
                // Placeholder drawn by hand so the suggestion can float up into place.
                TextField("", text: $input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($focused)
                    .onSubmit(submit)

                    .disabled(!model.apiBound)
                    .overlay(alignment: .leading) {
                        if input.isEmpty {
                            Text(placeholder)
                                .lineLimit(1)
                                .foregroundStyle(.tertiary)
                                .allowsHitTesting(false)
                                .id(placeholder)
                                .transition(showsTabHint
                                    ? .asymmetric(insertion: .offset(y: 10).combined(with: .opacity), removal: .opacity)
                                    : .opacity)
                        }
                    }
                    .animation(.spring(duration: 0.45, bounce: 0.25), value: placeholder)
                    // Without an API, a click opens the binding popover instead.
                    .overlay {
                        if !model.apiBound {
                            Color.clear.contentShape(Rectangle())
                                .onTapGesture { model.showAPISettings = true }
                        }
                    }

                if model.agentBusy {
                    ProgressView().controlSize(.small).frame(width: 28, height: 28)
                } else {
                    Button(action: submit) {
                        Image(systemName: "arrow.up.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(input.trimmingCharacters(in: .whitespaces).isEmpty ? .tertiary : .primary)
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .task(id: suggestKey) { await fetchSuggestion() }
        // The text field's editor eats Tab and Backspace before SwiftUI sees
        // them, so they're caught at the app level while the field is focused.
        .onAppear {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
                let code = e.keyCode
                let plain = e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
                let eaten = MainActor.assumeIsolated { handleKey(code, plain: plain) }
                return eaten ? nil : e
            }
        }
        .onDisappear { if let m = keyMonitor { NSEvent.removeMonitor(m) }; keyMonitor = nil }
        .animation(.smooth(duration: 0.2), value: showsTabHint)
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: chatWidth)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        // Centered, so each edge moves by half the change.
        .overlay(alignment: .leading) {
            Resizer(axis: .horizontal, value: $chatWidth, range: 360...1100, sign: -2, reset: 560).offset(x: -5)
        }
        .overlay(alignment: .trailing) {
            Resizer(axis: .horizontal, value: $chatWidth, range: 360...1100, sign: 2, reset: 560).offset(x: 5)
        }
    }

    func bubble(_ m: ChatMessage) -> some View {
        HStack {
            if m.role == "user" { Spacer(minLength: 60) }
            Text(m.text)
                .font(.callout)
                .textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(m.role == "user" ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if m.role == "assistant" { Spacer(minLength: 60) }
        }
    }

    var suggestion: String? {
        guard model.selection.count == 1, let i = model.primarySelection, !i.suggestionDismissed,
              let s = i.suggestion, !s.isEmpty else { return nil }
        return s
    }

    /// Tab fills in the suggestion; Backspace or forward delete dismisses it.
    /// Only while the field is focused and empty, otherwise keys pass through.
    func handleKey(_ code: UInt16, plain: Bool) -> Bool {
        guard focused, input.isEmpty, plain, let s = suggestion,
              let item = model.primarySelection else { return false }
        switch code {
        case 48: input = s                              // Tab
        case 51, 117: item.suggestionDismissed = true   // Backspace, forward delete
        default: return false
        }
        return true
    }

    var showsTabHint: Bool { model.apiBound && focused && input.isEmpty && suggestion != nil }

    var placeholder: String {
        if !model.apiBound { return "请绑定 API，点击这里设置" }
        if focused, input.isEmpty, let s = suggestion { return s }
        if model.selection.count > 1 { return "描述想要的效果，会作用于选中的 \(model.selection.count) 张…" }
        return "描述想要的效果"
    }

    /// Changes when a new photo is shown, its preview first arrives, the API is
    /// bound, or an AI edit clears the old suggestion.
    var suggestKey: String {
        guard model.apiBound, model.selection.count == 1, let i = model.primarySelection,
              i.preview != nil, i.suggestion == nil else { return "" }
        return i.id.uuidString
    }

    func fetchSuggestion() async {
        guard !suggestKey.isEmpty, let item = model.primarySelection else { return }
        // Let the preview settle, and skip photos the user only flicks past.
        try? await Task.sleep(for: .milliseconds(800))
        guard !Task.isCancelled, item.suggestion == nil, let cg = item.preview,
              let settings = Agent.loadSettings() else { return }
        if let s = try? await Agent.suggest(cg, settings: settings), !s.isEmpty, !Task.isCancelled {
            item.suggestion = s
        }
    }

    func submit() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !model.agentBusy else { return }
        input = ""
        Task { await AgentRunner.submit(t, model: model) }
    }
}
