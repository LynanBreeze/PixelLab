import SwiftUI

/// Look templates under the library as a vertical list, each previewed on the
/// current photo. Choosing one writes its values into the photo's own sliders,
/// curves and selective colour.
struct TemplateStrip: View {
    @Environment(AppModel.self) var model

    var body: some View {
        let item = model.primarySelection
        let current = item?.params.style ?? "none"
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("调色模板")).font(.headline)
                Spacer()
                if current != "none" {
                    Text(String(format: L("强度 %.0f%%"), (item?.params.styleAmount ?? 1) * 100))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Look.menu, id: \.id) { s in
                        Button { model.mutate { Look.switchTo(s.id, &$0) } } label: {
                            HStack(spacing: 10) {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(.white.opacity(0.06))
                                    .frame(width: 64, height: 48)
                                    .overlay {
                                        Group {
                                            if let cg = item?.templates[s.id] {
                                                Image(decorative: cg, scale: 1).resizable().scaledToFit()
                                            } else if let t = item?.thumbnail {
                                                Image(nsImage: t).resizable().scaledToFit()
                                            }
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                                        .padding(3)
                                    }
                                Text(s.name)
                                    .lineLimit(1).minimumScaleFactor(0.8)
                                    .foregroundStyle(current == s.id ? .primary : .secondary)
                                Spacer()
                                if current == s.id {
                                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                }
                            }
                            .padding(4)
                            .background(current == s.id ? Color.accentColor.opacity(0.22) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.automatic)
            if let look = Look.find(current) {
                BarSlider(label: L("强度"),
                          value: Binding(get: { item?.params.styleAmount ?? 1 },
                                         set: { v in model.mutate(coalesce: "lookAmount") { Look.setAmount(v, &$0) } }),
                          range: 0...1, centered: false, fmt: "%.2f",
                          onReset: { model.mutate { Look.setAmount(1, &$0) } })
                Text(look.summary)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .disabled(item == nil)
    }
}
