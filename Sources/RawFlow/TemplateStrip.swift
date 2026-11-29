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
            Text(L("调色模板")).font(.headline)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(Look.menu, id: \.id) { s in
                        LookRow(id: s.id, name: s.name, item: item, current: current == s.id)
                    }
                }
            }
            .scrollIndicators(.automatic)
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .disabled(item == nil)
    }
}

/// One template. The chosen one doubles as its strength slider: the accent fill
/// shows the amount, drag anywhere on the row to change it.
private struct LookRow: View {
    @Environment(AppModel.self) var model
    let id: String
    let name: String
    let item: ImageItem?
    let current: Bool
    @State private var width: CGFloat = 1
    @State private var start: Double?

    var adjustable: Bool { current && id != "none" }
    var amount: Double { item?.params.styleAmount ?? 1 }

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.white.opacity(0.06))
                .frame(width: 64, height: 48)
                .overlay {
                    Group {
                        if let cg = item?.templates[id] {
                            Image(decorative: cg, scale: 1)
                                .resizable()
                                .allowedDynamicRange(item?.params.hdr == true && !model.sdrProof ? .constrainedHigh : .standard)
                                .scaledToFit()
                        } else if let t = item?.thumbnail {
                            Image(nsImage: t).resizable().scaledToFit()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .padding(3)
                }
            Text(name)
                .lineLimit(1).minimumScaleFactor(0.8)
                .foregroundStyle(current ? .primary : .secondary)
            Spacer(minLength: 4)
            if adjustable {
                Text("\(Int((amount * 100).rounded()))%")
                    .font(.callout).monospacedDigit().foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            } else if current {
                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            }
        }
        .padding(4)
        .padding(.trailing, 6)
        .background {
            ZStack(alignment: .leading) {
                if current {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor.opacity(0.14))
                }
                if adjustable {
                    Rectangle().fill(Color.accentColor.opacity(0.4))
                        .frame(width: width * amount)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
        .contentShape(Rectangle())
        .onTapGesture { if !current { model.mutate { Look.switchTo(id, &$0) } } }
        .gesture(
            DragGesture(minimumDistance: 3)
                .onChanged { g in
                    guard adjustable else { return }
                    let s0 = start ?? amount
                    start = s0
                    let v = min(1, max(0, s0 + g.translation.width / width))
                    model.mutate(coalesce: "lookAmount") { Look.setAmount(v, &$0) }
                }
                .onEnded { _ in start = nil },
            isEnabled: adjustable
        )
        .help(adjustable ? L("↔ 拖动调节") : name)
        .onHover { hovering in
            if hovering {
                model.setTemplateHover("template-\(id)", hint: adjustable
                    ? L("↔ 拖动调节")
                    : L("点击应用此模板"))
            } else {
                model.clearTemplateHover("template-\(id)")
            }
        }
    }
}
