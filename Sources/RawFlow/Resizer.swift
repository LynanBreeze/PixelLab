import SwiftUI
import AppKit

/// Thin invisible strip that resizes a stored dimension by dragging.
/// `sign` is +1 when dragging right/down grows the value, -1 otherwise.
/// Double-click restores `reset`.
struct Resizer: View {
    enum Axis { case horizontal, vertical }
    let axis: Axis
    @Binding var value: Double
    let range: ClosedRange<Double>
    var sign: Double = 1
    var reset: Double
    var showsBar = false
    @State private var start: Double?
    @State private var hovering = false

    var body: some View {
        ZStack {
            Color.clear
            if showsBar || hovering || start != nil {
                Capsule().fill(.white.opacity(start != nil ? 0.5 : 0.25))
                    .frame(width: axis == .horizontal ? 3 : 36, height: axis == .horizontal ? 36 : 3)
            }
        }
        .frame(width: axis == .horizontal ? 10 : nil, height: axis == .vertical ? 10 : nil)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            let c: NSCursor = axis == .horizontal ? .resizeLeftRight : .resizeUpDown
            if inside { c.push() } else { NSCursor.pop() }
        }
        .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
            .onChanged { v in
                let s = start ?? value
                start = s
                let d = axis == .horizontal ? v.translation.width : v.translation.height
                value = min(range.upperBound, max(range.lowerBound, s + sign * d))
            }
            .onEnded { _ in start = nil })
        .onTapGesture(count: 2) { withAnimation(.smooth) { value = reset } }
    }
}
