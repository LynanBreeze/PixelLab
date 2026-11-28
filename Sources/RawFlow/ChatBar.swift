import SwiftUI

/// Glass chat at the bottom center. Collapsed it shows only the latest reply;
/// the expand button reveals the whole conversation above the input.
struct ChatBar: View {
    @Environment(AppModel.self) var model
    @State private var input = ""
    @FocusState private var focused: Bool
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

                TextField(model.selection.count > 1 ? "描述想要的效果，会作用于选中的 \(model.selection.count) 张…"
                                                    : "描述想要的效果，例如「暖一点，秋天胶片感」",
                          text: $input, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...4)
                    .focused($focused)
                    .onSubmit(submit)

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

    func submit() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !model.agentBusy else { return }
        input = ""
        Task { await AgentRunner.submit(t, model: model) }
    }
}
