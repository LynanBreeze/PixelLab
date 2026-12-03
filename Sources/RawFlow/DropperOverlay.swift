import SwiftUI
import AppKit

/// Eyedropper on the photo. Exposure, curves and selective colour: press on a
/// spot and drag left/right to change that brightness or colour. White
/// balance: click a spot that should be neutral.
/// Supports zoom (pinch / scroll wheel / ⌘-scroll) and pan (two-finger scroll /
/// ⌥-drag / middle-drag) while active.
struct DropperOverlay: View {
    @Environment(AppModel.self) var model
    @Environment(ViewerState.self) var viewer
    @State private var mark: CGPoint?
    @State private var anchor: Anchor?
    @State private var pressing = false
    @State private var panning = false
    @State private var panStartOffset: CGSize = .zero
    @State private var lastDX: CGFloat = 0
    @State private var hovering = false
    @State private var optionDown = false
    @State private var eventMonitor: Any?

    /// What the press picked, and the value it started from.
    struct Anchor { var slot: Int; var start: Double; var key: WritableKeyPath<Params, Double>? = nil }

    var body: some View {
        if model.dropperActive, let item = model.primarySelection, viewer.frame.width > 0 {
            let f = viewer.fitted
            let w = f.width * viewer.scale, h = f.height * viewer.scale
            let photo = CGRect(x: viewer.frame.midX + viewer.offset.width - w / 2,
                               y: viewer.frame.midY + viewer.offset.height - h / 2, width: w, height: h)
            let area = photo.intersection(viewer.frame)
            ZStack {
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .frame(width: area.width, height: area.height)
                    .position(x: area.midX, y: area.midY)
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("root"))
                        .onChanged { v in changed(v, item: item, photo: photo) }
                        .onEnded { _ in
                            if panning {
                                panning = false
                                if hovering {
                                    (NSEvent.modifierFlags.contains(.option) ? NSCursor.openHand : NSCursor.crosshair).set()
                                }
                            }
                            pressing = false
                            anchor = nil
                        })
                    .onContinuousHover(coordinateSpace: .named("root")) { phase in
                        if case .active = phase {
                            hovering = true
                            optionDown = NSEvent.modifierFlags.contains(.option)
                            if !panning {
                                (optionDown ? NSCursor.openHand : NSCursor.crosshair).set()
                            }
                        } else {
                            hovering = false
                            NSCursor.arrow.set()
                        }
                    }
                if let m = mark {
                    Circle().stroke(.white, lineWidth: 1.5)
                        .background(Circle().stroke(.black.opacity(0.5), lineWidth: 3))
                        .frame(width: 18, height: 18)
                        .position(m)
                        .allowsHitTesting(false)
                }
            }
            .onAppear { installMonitor() }
            .onDisappear { removeMonitor() }
            .onChange(of: model.dropper) { mark = nil }
            .onChange(of: model.selection) { mark = nil }
            .onChange(of: viewer.scale) { mark = nil }
            .onChange(of: viewer.offset) { mark = nil }
        }
    }

    private func installMonitor() {
        removeMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify, .otherMouseDragged, .flagsChanged]) { e in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                if e.type == .flagsChanged {
                    let opt = e.modifierFlags.contains(.option)
                    if opt != optionDown {
                        optionDown = opt
                        if hovering && !panning {
                            (opt ? NSCursor.openHand : NSCursor.crosshair).set()
                        }
                    }
                    return false
                }
                guard let win = e.window, win.isKeyWindow,
                      let contentH = win.contentView?.bounds.height else { return false }
                let rootPt = CGPoint(x: e.locationInWindow.x, y: contentH - e.locationInWindow.y)
                guard viewer.frame.contains(rootPt) else { return false }
                let centered = CGPoint(x: rootPt.x - viewer.frame.midX, y: rootPt.y - viewer.frame.midY)
                switch e.type {
                case .scrollWheel:
                    if e.modifierFlags.contains(.command) || !e.hasPreciseScrollingDeltas {
                        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY * 0.01 : e.scrollingDeltaY * 0.1
                        viewer.zoom(by: exp(dy), at: centered)
                        return true
                    } else if viewer.scale > 1 {
                        viewer.pan(e.scrollingDeltaX, e.scrollingDeltaY)
                        return true
                    }
                    return false
                case .magnify:
                    viewer.zoom(by: 1 + e.magnification, at: centered)
                    return true
                case .otherMouseDragged:
                    viewer.pan(e.deltaX, e.deltaY)
                    return true
                default:
                    return false
                }
            }
            return consumed ? nil : e
        }
    }

    private func removeMonitor() {
        if let m = eventMonitor {
            NSEvent.removeMonitor(m)
            eventMonitor = nil
        }
        hovering = false
        panning = false
        NSCursor.arrow.set()
    }

    func changed(_ v: DragGesture.Value, item: ImageItem, photo: CGRect) {
        guard let mode = model.dropper else { return }
        if !pressing {
            pressing = true
            if NSEvent.modifierFlags.contains(.option) {
                panning = true
                panStartOffset = viewer.offset
                NSCursor.closedHand.set()
                return
            }
            lastDX = 0
            mark = v.startLocation
            let pt = CGPoint(x: (v.startLocation.x - photo.minX) / photo.width,
                             y: (v.startLocation.y - photo.minY) / photo.height)
            guard (0...1).contains(pt.x), (0...1).contains(pt.y) else { return }
            Task { await press(mode, item: item, at: pt) }
            return
        }
        if panning {
            viewer.offset = CGSize(width: panStartOffset.width + v.translation.width,
                                   height: panStartOffset.height + v.translation.height)
            viewer.clamp()
            return
        }
        lastDX = v.translation.width
        drag(mode, dx: lastDX)
    }

    func press(_ mode: DropperMode, item: ImageItem, at pt: CGPoint) async {
        let params = item.params
        if mode == .neutral {
            if let (t, n) = await Renderer.shared.neutralize(url: item.url, params: params, at: pt) {
                model.mutate { $0.temperature = t; $0.tint = n }
            }
            return
        }
        guard let c = await Renderer.shared.probe(url: item.url, params: params, at: pt, mode: mode),
              pressing else { return }
        switch mode {
        case .tone(let t):
            let l = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
            let target = t == .auto ? ToneTarget.pick(l) : t
            guard let key = target.key else { return }
            model.dropperNote = t == .auto ? "→ \(target.label)" : ""
            anchor = Anchor(slot: 0, start: params[keyPath: key], key: key)
        case .curve(let ch):
            let x = ch == .rgb ? 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z : [c.x, c.y, c.z][ch.rawValue - 1]
            let x0 = min(0.99, max(0.01, x))
            var pts = params.grade.curves[ch.rawValue]
            let i: Int
            if let j = pts.firstIndex(where: { abs($0.x - x0) < 0.025 }) {
                i = j
            } else {
                pts.append(CurvePoint(x: x0, y: Grading.spline(pts)(x0)))
                pts.sort { $0.x < $1.x }
                i = pts.firstIndex { $0.x == x0 }!
                model.mutate(coalesce: "dropper") { $0.grade.curves[ch.rawValue] = pts }
            }
            anchor = Anchor(slot: i, start: pts[i].y)
        case .hue, .saturation, .luminance:
            let peak = max(1.0, max(c.x, max(c.y, c.z)))
            let (h, s, _) = Grading.rgbToHsl((min(1, max(0, c.x / peak)), min(1, max(0, c.y / peak)), min(1, max(0, c.z / peak))))
            guard s > 0.04 else { return }   // grey: no colour to pick
            let slot = Int((h / 60).rounded()) % 6
            model.selectiveSlot = slot
            let a = params.grade.selective[slot]
            anchor = Anchor(slot: slot, start: mode == .hue ? a.hue : mode == .saturation ? a.saturation : a.luminance)
        case .defringe:
            let posR = max(0.0, c.x), posG = max(0.0, c.y), posB = max(0.0, c.z)
            let hdrScale = max(1.0, max(posR, max(posG, posB)))
            let r = HDRPipeline.linearToPerceptual(posR / hdrScale)
            let g = HDRPipeline.linearToPerceptual(posG / hdrScale)
            let b = HDRPipeline.linearToPerceptual(posB / hdrScale)
            let mx = max(r, max(g, b)), mn = min(r, min(g, b))
            let delta = mx - mn
            let sat = mx > 1e-5 ? delta / mx : 0.0
            guard sat >= 0.03, mx >= 1e-4 else {
                model.dropperNote = L("此处不是彩色边缘，请点击紫边或绿边")
                return
            }
            var h: Double
            if mx == r {
                h = 60.0 * ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
            } else if mx == g {
                h = 60.0 * ((b - r) / delta + 2.0)
            } else {
                h = 60.0 * ((r - g) / delta + 4.0)
            }
            if h < 0 { h += 360.0 }

            if h >= 195 || h <= 25 {
                let center = h <= 25 ? 360.0 : h
                let lo = max(200.0, min(350.0, center - 28.0))
                let hi = min(360.0, max(lo + 10.0, center + 28.0))
                let startAmt = params.defringePurple < 0.35
                    ? min(1.0, max(0.55, 0.35 + sat * 0.6))
                    : params.defringePurple
                model.mutate(coalesce: "dropper") {
                    $0.defringePurpleHueLo = lo
                    $0.defringePurpleHueHi = hi
                    $0.defringePurple = startAmt
                }
                model.dropperNote = L("已采样紫边 %.0f°", center)
                anchor = Anchor(slot: 0, start: startAmt, key: \.defringePurple)
            } else if h >= 40 && h < 195 {
                let lo = max(40.0, min(190.0, h - 28.0))
                let hi = min(200.0, max(lo + 10.0, h + 28.0))
                let startAmt = params.defringeGreen < 0.35
                    ? min(1.0, max(0.55, 0.35 + sat * 0.6))
                    : params.defringeGreen
                model.mutate(coalesce: "dropper") {
                    $0.defringeGreenHueLo = lo
                    $0.defringeGreenHueHi = hi
                    $0.defringeGreen = startAmt
                }
                model.dropperNote = L("已采样绿边 %.0f°", h)
                anchor = Anchor(slot: 1, start: startAmt, key: \.defringeGreen)
            } else {
                model.dropperNote = L("此处色相不在紫边/绿边范围内")
            }
        case .neutral:
            break
        }
        if lastDX != 0 { drag(mode, dx: lastDX) }
    }

    /// Right = more. 250 pt of travel covers one unit (2 EV for exposure).
    func drag(_ mode: DropperMode, dx: CGFloat) {
        guard let a = anchor else { return }
        switch mode {
        case .tone:
            guard let key = a.key else { return }
            let isEV = key == \Params.exposure
            let v = a.start + Double(dx) / (isEV ? 125 : 250)
            let r: ClosedRange<Double> = isEV ? -5...5 : -1...1
            model.mutate(coalesce: "dropper") { $0[keyPath: key] = min(r.upperBound, max(r.lowerBound, v)) }
        case .curve(let ch):
            let y = min(1, max(0, a.start + Double(dx) / 250))
            model.mutate(coalesce: "dropper") { p in
                guard a.slot < p.grade.curves[ch.rawValue].count else { return }
                p.grade.curves[ch.rawValue][a.slot].y = y
            }
        case .hue, .saturation, .luminance:
            let v = min(1, max(-1, a.start + Double(dx) / 125))
            model.mutate(coalesce: "dropper") { p in
                switch mode {
                case .hue: p.grade.selective[a.slot].hue = v
                case .saturation: p.grade.selective[a.slot].saturation = v
                default: p.grade.selective[a.slot].luminance = v
                }
            }
        case .defringe:
            guard let key = a.key else { return }
            let v = min(1, max(0, a.start + Double(dx) / 250))
            model.mutate(coalesce: "dropper") { $0[keyPath: key] = v }
        case .neutral:
            break
        }
    }
}

/// Top bar while the eyedropper is on: what it changes, a hint, and close.
struct DropperBar: View {
    @Environment(AppModel.self) var model
    @Namespace private var ns

    var body: some View {
        if let mode = model.dropper, let group = model.dropperGroup {
            VStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "eyedropper.full").padding(.leading, 8).foregroundStyle(.secondary)
                    if group.modes.count > 1 {
                        ForEach(group.modes, id: \.self) { m in
                            Button { withAnimation(.smooth(duration: 0.25)) { model.setDropper(m) } } label: {
                                Text(m.label).font(.callout)
                                    .padding(.horizontal, 12).frame(height: 28)
                                    .background {
                                        if m == mode {
                                            Capsule().fill(.white.opacity(0.2)).matchedGeometryEffect(id: "m", in: ns)
                                        }
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        Text(mode.label).font(.callout).padding(.horizontal, 8)
                    }
                    if !model.dropperNote.isEmpty {
                        Text(model.dropperNote).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 4)
                    }
                    Button { withAnimation(.smooth) { model.dropper = nil } } label: {
                        Image(systemName: "xmark").font(.caption.weight(.semibold))
                            .frame(width: 28, height: 28).contentShape(Circle())
                    }
                    .buttonStyle(.plain).help(L("关闭吸管 (esc)"))
                    .keyboardShortcut(.escape, modifiers: [])
                }
                .padding(4)
                .glassEffect(.regular.interactive(), in: .capsule)
                Text(model.selection.count == 1 ? mode.hint : L("吸管只能用于单张照片"))
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .glassEffect(.regular, in: .capsule)
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}
