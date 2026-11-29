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
                VStack(alignment: .leading, spacing: 5) {
                    Text(last.text)
                        .font(.callout)
                        .foregroundStyle(last.role == "user" ? .secondary : .primary)
                        .lineLimit(2)
                    if last.role == "assistant" && !last.targets.isEmpty {
                        targetChips(last.targets)
                    }
                }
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
                .help(model.chatExpanded ? L("收起对话") : L("显示完整对话"))

                if showsTabHint {
                    Chip(text: "Tab").help(L("按 Tab 填入建议"))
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
        // The text field's editor eats Tab before SwiftUI sees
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
        .onChange(of: model.selection) {
            focused = false
            model.clearTextFocus()
        }
        .onChange(of: model.agentOpen) { _, open in
            if !open {
                focused = false
                model.clearTextFocus()
            }
        }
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
            VStack(alignment: .leading, spacing: 6) {
                Text(m.text)
                    .font(.callout)
                    .textSelection(.enabled)
                if m.role == "assistant" && !m.targets.isEmpty {
                    targetChips(m.targets)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(m.role == "user" ? Color.accentColor.opacity(0.35) : Color.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if m.role == "assistant" { Spacer(minLength: 60) }
        }
    }

    @ViewBuilder
    func targetChips(_ targets: [ChatTarget]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                if targets.count > 1 {
                    let allSelected = model.selection == Set(targets.map(\.id))
                    Button {
                        focused = false
                        model.jumpToAll(targets.map(\.id))
                    } label: {
                        Text(L("全部 %d 张", targets.count))
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(allSelected ? Color.accentColor.opacity(0.32) : Color.white.opacity(0.10),
                                        in: Capsule())
                            .overlay(Capsule().stroke(allSelected ? Color.accentColor.opacity(0.7) : Color.white.opacity(0.14), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                }
                ForEach(targets) { t in
                    let exists = model.images.contains(where: { $0.id == t.id })
                    let isSelected = model.selection == [t.id]
                    Button {
                        focused = false
                        model.jumpTo(t.id)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "photo").font(.system(size: 10))
                            Text(t.name).font(.caption2.weight(.medium)).lineLimit(1)
                        }
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(isSelected ? Color.accentColor.opacity(0.32) : Color.white.opacity(0.10),
                                    in: Capsule())
                        .overlay(Capsule().stroke(isSelected ? Color.accentColor.opacity(0.7) : Color.white.opacity(0.14), lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                    .disabled(!exists)
                    .opacity(exists ? 1 : 0.45)
                    .help(L("跳转到 %@", t.name))
                }
            }
        }
    }

    var suggestion: String? {
        guard model.selection.count == 1, let s = model.primarySelection?.suggestion, !s.isEmpty else { return nil }
        return s
    }

    /// Tab fills in the suggestion while the field is focused and empty; Esc exits chat focus.
    func handleKey(_ code: UInt16, plain: Bool) -> Bool {
        if code == 53, focused, plain {
            focused = false
            model.clearTextFocus()
            return true
        }
        guard code == 48, focused, input.isEmpty, plain, let s = suggestion else { return false }
        input = s
        return true
    }

    var showsTabHint: Bool { model.apiBound && focused && input.isEmpty && suggestion != nil }

    var placeholder: String {
        if !model.apiBound { return L("请绑定 API，点击这里设置") }
        if focused, input.isEmpty, let s = suggestion { return s }
        return ""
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
        focused = false
        model.clearTextFocus()
        Task { await AgentRunner.submit(t, model: model) }
    }
}
