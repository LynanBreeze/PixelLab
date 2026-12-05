import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import Vision
import simd

// MARK: - Data Model

enum MaskKind: String, CaseIterable, Identifiable, Equatable, Sendable, Codable {
    case linear
    case radial
    case brush
    case luminance
    case color
    case subject
    case sky

    var id: String { rawValue }

    var label: String {
        switch self {
        case .linear: L("线性渐变")
        case .radial: L("径向渐变")
        case .brush: L("画笔")
        case .luminance: L("亮度范围")
        case .color: L("颜色范围")
        case .subject: L("主体")
        case .sky: L("天空")
        }
    }

    var icon: String {
        switch self {
        case .linear: "rectangle.bottomhalf.inset.filled"
        case .radial: "circle.inset.filled"
        case .brush: "paintbrush.pointed"
        case .luminance: "circle.lefthalf.filled"
        case .color: "eyedropper.halffull"
        case .subject: "person.and.background.dotted"
        case .sky: "cloud.sun"
        }
    }
}

struct MaskStroke: Identifiable, Equatable, Sendable, Codable {
    var id = UUID()
    /// Normalized post-crop image coordinates (top-left origin, y down).
    var points: [CGPoint] = []
    /// Radius normalized to `max(width, height)`.
    var radius: Double = 0.045
    var feather: Double = 0.55
    var flow: Double = 0.85
    var erase: Bool = false
}

struct MaskAdjust: Equatable, Sendable, Codable {
    // 曝光与影调
    var exposure: Double = 0.0
    var contrast: Double = 0.0
    var highlights: Double = 0.0
    var shadows: Double = 0.0
    var whites: Double = 0.0
    var blacks: Double = 0.0
    // 色彩 (相对偏移 -1...1)
    var temperature: Double = 0.0
    var tint: Double = 0.0
    var saturation: Double = 0.0
    // 细节
    var texture: Double = 0.0
    var clarity: Double = 0.0
    var dehaze: Double = 0.0
    var sharpness: Double = 0.0
    var defringePurple: Double = 0.0
    var defringePurpleHueLo: Double = 225.0
    var defringePurpleHueHi: Double = 350.0
    var defringeGreen: Double = 0.0
    var defringeGreenHueLo: Double = 75.0
    var defringeGreenHueHi: Double = 175.0
    var defringeRadius: Double = 0.4

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0
        highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? 0
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? 0
        whites = try c.decodeIfPresent(Double.self, forKey: .whites) ?? 0
        blacks = try c.decodeIfPresent(Double.self, forKey: .blacks) ?? 0
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0
        texture = try c.decodeIfPresent(Double.self, forKey: .texture) ?? 0
        clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? 0
        dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze) ?? 0
        sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness) ?? 0
        defringePurple = try c.decodeIfPresent(Double.self, forKey: .defringePurple) ?? 0
        defringePurpleHueLo = try c.decodeIfPresent(Double.self, forKey: .defringePurpleHueLo) ?? 225.0
        defringePurpleHueHi = try c.decodeIfPresent(Double.self, forKey: .defringePurpleHueHi) ?? 350.0
        defringeGreen = try c.decodeIfPresent(Double.self, forKey: .defringeGreen) ?? 0
        defringeGreenHueLo = try c.decodeIfPresent(Double.self, forKey: .defringeGreenHueLo) ?? 75.0
        defringeGreenHueHi = try c.decodeIfPresent(Double.self, forKey: .defringeGreenHueHi) ?? 175.0
        defringeRadius = try c.decodeIfPresent(Double.self, forKey: .defringeRadius) ?? 0.4
    }

    var hasToneColorOrBasicDetail: Bool {
        exposure != 0 || contrast != 0 || highlights != 0 || shadows != 0
            || whites != 0 || blacks != 0 || temperature != 0 || tint != 0
            || saturation != 0 || clarity != 0 || sharpness != 0
    }

    var hasDetailEffects: Bool {
        abs(texture) > 0.001 || abs(dehaze) > 0.001 || defringePurple > 0.001 || defringeGreen > 0.001
    }

    var isIdentity: Bool {
        !hasToneColorOrBasicDetail && !hasDetailEffects
    }
}

/// Non-destructive Lightroom-style local adjustment mask in normalized post-crop coordinates
/// (top-left origin, y down).
struct MaskLayer: Identifiable, Equatable, Sendable, Codable {
    var id = UUID()
    var name: String
    var kind: MaskKind
    var enabled: Bool = true
    var inverted: Bool = false
    var opacity: Double = 1.0

    // Linear gradient: 1.0 at `start`, smoothly transitions to 0.0 at `end`.
    var start: CGPoint = CGPoint(x: 0.5, y: 0.15)
    var end: CGPoint = CGPoint(x: 0.5, y: 0.58)

    // Radial gradient: centered at `center`, semi-axes (`radiusX`, `radiusY`), rotated by `angle` (radians).
    var center: CGPoint = CGPoint(x: 0.5, y: 0.5)
    var radiusX: Double = 0.28
    var radiusY: Double = 0.24
    var angle: Double = 0.0
    var feather: Double = 0.5

    // Brush strokes
    var strokes: [MaskStroke] = []

    // Luminance range (perceptual [0, 1])
    var lumaMin: Double = 0.55
    var lumaMax: Double = 1.0

    // Color range (hue 0...360, sat 0...1, luma 0...1, tolerance 0.05...1)
    var targetHue: Double = 210.0
    var targetSat: Double = 0.45
    var targetLuma: Double = 0.55
    var colorTolerance: Double = 0.30
    var colorSamplePoint: CGPoint? = nil

    // Local adjustments
    var adjust: MaskAdjust = MaskAdjust()

    static func make(_ kind: MaskKind, index: Int) -> MaskLayer {
        MaskLayer(name: "\(kind.label) \(index)", kind: kind)
    }
}

// MARK: - Smart Vision Mask Cache (Subject & Sky)

private final class SmartMaskCache: @unchecked Sendable {
    static let shared = SmartMaskCache()
    private let lock = NSLock()
    private var cache: [String: CIImage] = [:]
    private var order: [String] = []
    private let maxEntries = 16

    func get(_ key: String) -> CIImage? {
        lock.lock(); defer { lock.unlock() }
        return cache[key]
    }

    func set(_ key: String, image: CIImage) {
        lock.lock(); defer { lock.unlock() }
        cache[key] = image
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > maxEntries {
            cache.removeValue(forKey: order.removeFirst())
        }
    }
}

// MARK: - Mask Pipeline

private final class RadialDabCache: @unchecked Sendable {
    struct Key: Hashable {
        let size: Int
        let featherStep: Int
        let flowStep: Int
        let erase: Bool
    }
    static let shared = RadialDabCache()
    private let lock = NSLock()
    private var cache: [Key: CGImage] = [:]
    private var order: [Key] = []
    private let maxEntries = 64

    func get(_ key: Key) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return cache[key]
    }

    func set(_ key: Key, image: CGImage) {
        lock.lock(); defer { lock.unlock() }
        cache[key] = image
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > maxEntries {
            cache.removeValue(forKey: order.removeFirst())
        }
    }
}

enum MaskPipeline {
    private static var evalCtx: CIContext { HDRPipeline.sharedNonCachingContext }

    /// Applies all enabled masks sequentially in HDR linear Display P3.
    /// When `overlayMaskID` is non-nil (interactive editing preview only), composites a
    /// Lightroom-style translucent red rubylith overlay over that mask.
    static func apply(_ img: CIImage, masks: [MaskLayer], cacheKeyPrefix: String = "",
                      overlayMaskID: UUID? = nil) -> CIImage {
        guard !masks.isEmpty else { return img }
        var cur = img
        for mask in masks {
            let needsOverlay = (overlayMaskID == mask.id)
            let needsAdjust = mask.enabled && !mask.adjust.isIdentity && mask.opacity > 0.001
            guard needsAdjust || needsOverlay else { continue }

            guard let maskImg = buildMaskImage(for: mask, source: cur, cacheKeyPrefix: cacheKeyPrefix) else {
                continue
            }

            if needsAdjust {
                if mask.adjust.hasToneColorOrBasicDetail {
                    let needsBlur = abs(mask.adjust.clarity) > 0.001 || mask.adjust.sharpness > 0.001
                    let blurred: CIImage
                    if needsBlur {
                        let scale = max(cur.extent.width, cur.extent.height) / 2400.0
                        let sigma = (abs(mask.adjust.clarity) > 0.001 ? 14.0 : 2.2) * max(0.35, scale)
                        blurred = cur.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: cur.extent)
                    } else {
                        blurred = cur
                    }
                    if let res = try? MaskAdjustKernel.apply(
                        withExtent: cur.extent,
                        inputs: [cur, blurred, maskImg],
                        arguments: ["adjust": mask.adjust]
                    ) {
                        cur = res
                    }
                }
                if mask.adjust.hasDetailEffects {
                    var fx = cur
                    if mask.adjust.defringePurple > 0.001 || mask.adjust.defringeGreen > 0.001 {
                        fx = HDRPipeline.defringe(
                            fx,
                            purple: mask.adjust.defringePurple,
                            green: mask.adjust.defringeGreen,
                            radius: mask.adjust.defringeRadius,
                            purpleHue: (mask.adjust.defringePurpleHueLo, mask.adjust.defringePurpleHueHi),
                            greenHue: (mask.adjust.defringeGreenHueLo, mask.adjust.defringeGreenHueHi)
                        )
                    }
                    if abs(mask.adjust.dehaze) > 0.001 {
                        fx = HDRPipeline.dehaze(fx, amount: mask.adjust.dehaze)
                    }
                    if abs(mask.adjust.texture) > 0.001 {
                        fx = HDRPipeline.textureClarity(fx, texture: mask.adjust.texture, clarity: 0)
                    }
                    if let blended = try? MaskBlendKernel.apply(
                        withExtent: cur.extent,
                        inputs: [cur, fx, maskImg],
                        arguments: [:]
                    ) {
                        cur = blended
                    }
                }
            }

            if needsOverlay {
                if let ov = try? MaskRubylithKernel.apply(
                    withExtent: cur.extent,
                    inputs: [cur, maskImg],
                    arguments: [:]
                ) {
                    cur = ov
                }
            }
        }
        return cur
    }

    /// Composites only the translucent red rubylith overlay for a single mask onto `img`
    /// (used in interactive preview after HDR/SDR tone mapping so the overlay never affects Gain Maps).
    static func applyOverlay(_ img: CIImage, mask: MaskLayer, cacheKeyPrefix: String = "") -> CIImage {
        guard let maskImg = buildMaskImage(for: mask, source: img, cacheKeyPrefix: cacheKeyPrefix),
              let ov = try? MaskRubylithKernel.apply(withExtent: img.extent, inputs: [img, maskImg], arguments: [:])
        else { return img }
        return ov
    }

    /// Generates a single-channel [0, 1] mask CIImage aligned with `source.extent`
    /// with `inverted` and `opacity` already applied.
    static func buildMaskImage(for mask: MaskLayer, source: CIImage, cacheKeyPrefix: String = "") -> CIImage? {
        let extent = source.extent
        guard extent.width >= 1, extent.height >= 1 else { return nil }

        let baseMask: CIImage?
        switch mask.kind {
        case .linear, .radial, .luminance, .color:
            baseMask = try? MaskShapeKernel.apply(
                withExtent: extent,
                inputs: [source],
                arguments: ["mask": mask, "extent": extent]
            )
        case .brush:
            baseMask = rasterizeBrushMask(mask.strokes, extent: extent)
        case .subject:
            baseMask = smartSubjectMask(for: source, cacheKey: "\(cacheKeyPrefix)|subject|\(Int(extent.width))x\(Int(extent.height))")
        case .sky:
            baseMask = smartSkyMask(for: source, cacheKey: "\(cacheKeyPrefix)|sky|\(Int(extent.width))x\(Int(extent.height))")
        }

        guard let rawMask = baseMask else { return nil }
        if mask.kind == .linear || mask.kind == .radial || mask.kind == .luminance || mask.kind == .color {
            // MaskShapeKernel already applies `inverted` and `opacity`.
            return rawMask
        }
        // Apply `inverted`, `feather` (for smart masks), and `opacity` for brush/smart masks.
        var m = rawMask
        if (mask.kind == .subject || mask.kind == .sky) && mask.feather > 0.02 {
            let scale = max(extent.width, extent.height) / 2400.0
            let sigma = mask.feather * 12.0 * max(0.35, scale)
            m = m.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: extent)
        }
        if let finalized = try? MaskFinalizeKernel.apply(
            withExtent: extent,
            inputs: [m],
            arguments: [
                "inverted": mask.inverted,
                "opacity": Float(min(1.0, max(0.0, mask.opacity))),
            ]
        ) {
            return finalized
        }
        return m
    }

    // MARK: Brush Rasterization

    private static func brushCacheKey(_ strokes: [MaskStroke], extent: CGRect) -> String {
        var h = Hasher()
        h.combine(Int(extent.width.rounded()))
        h.combine(Int(extent.height.rounded()))
        for s in strokes {
            h.combine(s.id)
            h.combine(s.points.count)
            h.combine(s.erase)
            if let last = s.points.last {
                h.combine(Int((last.x * 1000).rounded()))
                h.combine(Int((last.y * 1000).rounded()))
            }
        }
        return "brush|\(h.finalize())"
    }

    private static func makeRadialDab(size: Int, feather: CGFloat, flow: CGFloat, erase: Bool) -> CGImage? {
        let s = max(8, size)
        let key = RadialDabCache.Key(
            size: s,
            featherStep: Int((feather * 100).rounded()),
            flowStep: Int((flow * 100).rounded()),
            erase: erase
        )
        if let cached = RadialDabCache.shared.get(key) { return cached }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let c = CGFloat(s) * 0.5
        let innerR = c * (1.0 - feather)
        let v: CGFloat = erase ? 0.0 : 1.0
        let colors = [
            CGColor(red: v, green: v, blue: v, alpha: flow),
            CGColor(red: v, green: v, blue: v, alpha: 0.0),
        ] as CFArray
        var locs: [CGFloat] = [innerR / max(c, 0.001), 1.0]
        if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: &locs) {
            ctx.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: c, y: c), startRadius: 0,
                endCenter: CGPoint(x: c, y: c), endRadius: c,
                options: []
            )
        }
        guard let img = ctx.makeImage() else { return nil }
        RadialDabCache.shared.set(key, image: img)
        return img
    }

    private static func rasterizeBrushMask(_ strokes: [MaskStroke], extent: CGRect) -> CIImage? {
        guard !strokes.isEmpty else {
            return CIImage(color: .black).cropped(to: extent)
        }
        let key = brushCacheKey(strokes, extent: extent)
        if let cached = SmartMaskCache.shared.get(key) {
            return cached
        }

        let maxSide: CGFloat = 512
        let scale = min(1.0, maxSide / max(extent.width, extent.height, 1))
        let w = max(2, Int((extent.width * scale).rounded()))
        let h = max(2, Int((extent.height * scale).rounded()))
        let longEdge = CGFloat(max(w, h))

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let cgCtx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        cgCtx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        cgCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        for stroke in strokes where !stroke.points.isEmpty {
            let r = max(2.0, CGFloat(stroke.radius) * longEdge)
            let feather = CGFloat(min(0.98, max(0.02, stroke.feather)))
            let flow = CGFloat(min(1.0, max(0.05, stroke.flow)))
            let dabSize = min(256, max(16, Int((r * 2).rounded())))
            guard let dab = makeRadialDab(size: dabSize, feather: feather, flow: flow, erase: stroke.erase) else {
                continue
            }
            let step = max(2.0, r * 0.32)

            func stamp(at p: CGPoint) {
                let cx = p.x * CGFloat(w)
                let cy = (1.0 - p.y) * CGFloat(h)
                cgCtx.draw(dab, in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            }

            stamp(at: stroke.points[0])
            for i in 1..<stroke.points.count {
                let a = stroke.points[i - 1]
                let b = stroke.points[i]
                let dx = (b.x - a.x) * CGFloat(w)
                let dy = (b.y - a.y) * CGFloat(h)
                let dist = hypot(dx, dy)
                let count = max(1, Int(ceil(dist / step)))
                for s in 1...count {
                    let t = CGFloat(s) / CGFloat(count)
                    stamp(at: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                }
            }
        }

        guard let cg = cgCtx.makeImage() else { return nil }
        let ci = CIImage(cgImage: cg)
        let sx = extent.width / CGFloat(w)
        let sy = extent.height / CGFloat(h)
        let aligned = ci
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY))
            .cropped(to: extent)
        SmartMaskCache.shared.set(key, image: aligned)
        return aligned
    }

    // MARK: Vision Smart Subject & Sky Masks

    private static func renderSmallSDR(_ source: CIImage, maxEdge: CGFloat = 768) -> CGImage? {
        let e = source.extent
        let k = min(1.0, maxEdge / max(e.width, e.height, 1))
        let small = source
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: k, y: k))
        let mapped = HDRPipeline.toneMapToSDR(small, ctx: evalCtx)
        return evalCtx.createCGImage(mapped, from: mapped.extent.integral, format: .RGBA8,
                                     colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false)
    }

    private static func smartSubjectMask(for source: CIImage, cacheKey: String) -> CIImage? {
        if !cacheKey.isEmpty, let cached = SmartMaskCache.shared.get(cacheKey) {
            return cached
        }
        guard let cg = renderSmallSDR(source, maxEdge: 768) else { return nil }
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        do {
            try handler.perform([req])
            guard let obs = req.results?.first else { return nil }
            let buf = try obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
            let maskCI = CIImage(cvPixelBuffer: buf)
            let e = source.extent
            let sx = e.width / max(1, maskCI.extent.width)
            let sy = e.height / max(1, maskCI.extent.height)
            let aligned = maskCI
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
                .cropped(to: e)
            if !cacheKey.isEmpty { SmartMaskCache.shared.set(cacheKey, image: aligned) }
            return aligned
        } catch {
            return nil
        }
    }

    /// Sky selection combining Vision foreground exclusion with upper-frame bright/sky-region
    /// luminance & chrominance continuity so horizons and mountain silhouettes separate cleanly.
    private static func smartSkyMask(for source: CIImage, cacheKey: String) -> CIImage? {
        if !cacheKey.isEmpty, let cached = SmartMaskCache.shared.get(cacheKey) {
            return cached
        }
        let e = source.extent
        let fgMask = smartSubjectMask(for: source, cacheKey: cacheKey.replacingOccurrences(of: "|sky|", with: "|subject|"))
        let fgInput = fgMask ?? CIImage(color: .black).cropped(to: e)
        guard let skyCI = try? SmartSkyKernel.apply(
            withExtent: e,
            inputs: [source, fgInput],
            arguments: ["extent": e]
        ) else { return nil }

        let scale = max(e.width, e.height) / 2400.0
        let smoothed = skyCI.clampedToExtent()
            .applyingGaussianBlur(sigma: 4.0 * max(0.35, scale))
            .cropped(to: e)
        if !cacheKey.isEmpty { SmartMaskCache.shared.set(cacheKey, image: smoothed) }
        return smoothed
    }
}

// MARK: - GPU Kernels

private struct MaskShapeUniforms {
    var kind: UInt32 // 0=linear, 1=radial, 2=luminance, 3=color
    var inverted: UInt32
    var opacity: Float
    var feather: Float

    var p0: SIMD2<Float>     // linear start / radial center
    var p1: SIMD2<Float>     // linear end / radial (radiusX, radiusY)

    var param0: Float        // radial angle / lumaMin / targetHue
    var param1: Float        // lumaMax / targetSat
    var param2: Float        // targetLuma
    var param3: Float        // colorTolerance

    var imgW: Float
    var imgH: Float
    var outOriginX: Float
    var outOriginY: Float

    var dx: Int32
    var dy: Int32
    var pad0: Int32 = 0
    var pad1: Int32 = 0
}

private final class MaskShapeKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "maskShape") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inp = inputs?.first,
              let inTex = inp.metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder(),
              let mask = arguments?["mask"] as? MaskLayer else { return }

        let full = (arguments?["extent"] as? CGRect) ?? output.region
        let kindCode: UInt32 = switch mask.kind {
        case .linear: 0
        case .radial: 1
        case .luminance: 2
        case .color: 3
        default: 0
        }

        let p0: SIMD2<Float> = mask.kind == .linear
            ? SIMD2(Float(mask.start.x), Float(mask.start.y))
            : SIMD2(Float(mask.center.x), Float(mask.center.y))
        let p1: SIMD2<Float> = mask.kind == .linear
            ? SIMD2(Float(mask.end.x), Float(mask.end.y))
            : SIMD2(Float(max(0.01, mask.radiusX)), Float(max(0.01, mask.radiusY)))

        let param0: Float = switch mask.kind {
        case .radial: Float(mask.angle)
        case .luminance: Float(min(mask.lumaMin, mask.lumaMax))
        case .color: Float(mask.targetHue)
        default: 0
        }
        let param1: Float = switch mask.kind {
        case .luminance: Float(max(mask.lumaMin, mask.lumaMax))
        case .color: Float(mask.targetSat)
        default: 0
        }

        var u = MaskShapeUniforms(
            kind: kindCode,
            inverted: mask.inverted ? 1 : 0,
            opacity: Float(min(1.0, max(0.0, mask.opacity))),
            feather: Float(min(1.0, max(0.0, mask.feather))),
            p0: p0,
            p1: p1,
            param0: param0,
            param1: param1,
            param2: Float(mask.targetLuma),
            param3: Float(max(0.02, mask.colorTolerance)),
            imgW: Float(max(1.0, full.width)),
            imgH: Float(max(1.0, full.height)),
            outOriginX: Float(output.region.minX - full.minX),
            outOriginY: Float(full.maxY - output.region.maxY),
            dx: Int32((output.region.minX - inp.region.minX).rounded()),
            dy: Int32((inp.region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<MaskShapeUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MaskShapeUniforms {
        uint kind;
        uint inverted;
        float opacity;
        float feather;

        float2 p0;
        float2 p1;

        float param0;
        float param1;
        float param2;
        float param3;

        float imgW;
        float imgH;
        float outOriginX;
        float outOriginY;

        int dx;
        int dy;
        int pad0;
        int pad1;
    };

    inline float linToPerceptual1(float x) {
        float ax = max(0.0f, x);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    inline float3 rgbToHsl(float3 c) {
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float l = 0.5f * (mx + mn);
        float d = mx - mn;
        if (d < 1e-6f) return float3(0.0f, 0.0f, l);
        float s = l > 0.5f ? d / max(1e-6f, 2.0f - mx - mn) : d / max(1e-6f, mx + mn);
        float h = 0.0f;
        if (mx == c.r) h = (c.g - c.b) / d + (c.g < c.b ? 6.0f : 0.0f);
        else if (mx == c.g) h = (c.b - c.r) / d + 2.0f;
        else h = (c.r - c.g) / d + 4.0f;
        return float3(h * 60.0f, s, l);
    }

    kernel void maskShape(texture2d<float, access::read> inTex [[texture(0)]],
                          texture2d<float, access::write> outTex [[texture(1)]],
                          constant MaskShapeUniforms &u [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;

        // Normalized top-left coordinates (0..1, y down)
        float2 uv = float2((u.outOriginX + float(gid.x) + 0.5f) / u.imgW,
                           (u.outOriginY + float(gid.y) + 0.5f) / u.imgH);
        float aspect = u.imgW / max(1.0f, u.imgH);
        float m = 0.0f;

        if (u.kind == 0u) {
            // Linear gradient: 1.0 at p0, smooth transition to 0.0 at p1
            float2 a = float2(u.p0.x * aspect, u.p0.y);
            float2 b = float2(u.p1.x * aspect, u.p1.y);
            float2 p = float2(uv.x * aspect, uv.y);
            float2 v = b - a;
            float len2 = max(1e-6f, dot(v, v));
            float t = clamp(dot(p - a, v) / len2, 0.0f, 1.0f);
            m = 1.0f - (t * t * (3.0f - 2.0f * t));
        } else if (u.kind == 1u) {
            // Radial gradient: rotated ellipse at p0 with semi-axes p1
            float2 d = float2((uv.x - u.p0.x) * aspect, uv.y - u.p0.y);
            float ca = cos(-u.param0), sa = sin(-u.param0);
            float2 rd = float2(d.x * ca - d.y * sa, d.x * sa + d.y * ca);
            float rx = max(1e-4f, u.p1.x * aspect);
            float ry = max(1e-4f, u.p1.y);
            float dist = length(float2(rd.x / rx, rd.y / ry));
            float inner = clamp(1.0f - u.feather, 0.0f, 0.99f);
            m = 1.0f - smoothstep(inner, 1.0f, dist);
        } else {
            int sx = clamp(int(gid.x) + u.dx, 0, int(inTex.get_width()) - 1);
            int sy = clamp(int(gid.y) + u.dy, 0, int(inTex.get_height()) - 1);
            float3 rgb = max(inTex.read(uint2(sx, sy)).rgb, 0.0f);
            const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
            float Y = max(0.0f, dot(rgb, lumaW));
            float L = clamp(linToPerceptual1(min(Y, 1.0f)), 0.0f, 1.0f);
            if (u.kind == 2u) {
                // Luminance range [param0, param1] with smooth feather
                float f = max(0.01f, u.feather * 0.35f);
                float lo = smoothstep(u.param0 - f, u.param0 + f * 0.25f, L);
                float hi = 1.0f - smoothstep(u.param1 - f * 0.25f, u.param1 + f, L);
                if (u.param1 >= 0.995f && Y >= 1.0f) hi = 1.0f;
                if (u.param0 <= 0.005f) lo = 1.0f;
                m = clamp(lo * hi, 0.0f, 1.0f);
            } else {
                // Color range in perceptual HSL
                float peak = max(1.0f, max(rgb.r, max(rgb.g, rgb.b)));
                float3 perc = float3(linToPerceptual1(rgb.r / peak),
                                     linToPerceptual1(rgb.g / peak),
                                     linToPerceptual1(rgb.b / peak));
                float3 hsl = rgbToHsl(perc);
                float dh = fabs(hsl.x - u.param0);
                dh = min(dh, 360.0f - dh) / 180.0f;
                float ds = fabs(hsl.y - u.param1);
                float dl = fabs(hsl.z - u.param2);
                // Weight hue more strongly when target is chromatic
                float hueW = mix(0.25f, 1.6f, smoothstep(0.08f, 0.30f, u.param1));
                float dist = sqrt(dh * dh * hueW * hueW + ds * ds * 0.7f + dl * dl * 0.55f);
                float tol = max(0.03f, u.param3 * 0.75f);
                float f = max(0.02f, u.feather * tol);
                m = 1.0f - smoothstep(max(0.0f, tol - f * 0.5f), tol + f, dist);
            }
        }

        if (u.inverted != 0u) m = 1.0f - m;
        m = clamp(m * u.opacity, 0.0f, 1.0f);
        outTex.write(float4(m, m, m, 1.0f), gid);
    }
    """
}

private struct MaskFinalizeUniforms {
    var inverted: UInt32
    var opacity: Float
    var dx: Int32
    var dy: Int32
}

private final class MaskFinalizeKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "maskFinalize") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inp = inputs?.first,
              let inTex = inp.metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = MaskFinalizeUniforms(
            inverted: (arguments?["inverted"] as? Bool ?? false) ? 1 : 0,
            opacity: arguments?["opacity"] as? Float ?? 1.0,
            dx: Int32((output.region.minX - inp.region.minX).rounded()),
            dy: Int32((inp.region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<MaskFinalizeUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MaskFinalizeUniforms {
        uint inverted;
        float opacity;
        int dx;
        int dy;
    };

    kernel void maskFinalize(texture2d<float, access::read> inTex [[texture(0)]],
                             texture2d<float, access::write> outTex [[texture(1)]],
                             constant MaskFinalizeUniforms &u [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx, 0, int(inTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy, 0, int(inTex.get_height()) - 1);
        float m = clamp(inTex.read(uint2(sx, sy)).r, 0.0f, 1.0f);
        if (u.inverted != 0u) m = 1.0f - m;
        m = clamp(m * u.opacity, 0.0f, 1.0f);
        outTex.write(float4(m, m, m, 1.0f), gid);
    }
    """
}

private struct SmartSkyUniforms {
    var imgW: Float
    var imgH: Float
    var outOriginX: Float
    var outOriginY: Float
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
}

private final class SmartSkyKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "smartSky") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inputs, inputs.count >= 2,
              let imgTex = inputs[0].metalTexture,
              let fgTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        let full = (arguments?["extent"] as? CGRect) ?? output.region
        var u = SmartSkyUniforms(
            imgW: Float(max(1.0, full.width)),
            imgH: Float(max(1.0, full.height)),
            outOriginX: Float(output.region.minX - full.minX),
            outOriginY: Float(full.maxY - output.region.maxY),
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(imgTex, index: 0)
        enc.setTexture(fgTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<SmartSkyUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SmartSkyUniforms {
        float imgW;
        float imgH;
        float outOriginX;
        float outOriginY;
        int dx0; int dy0;
        int dx1; int dy1;
    };

    inline float linToPerc(float x) {
        float ax = max(0.0f, x);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    kernel void smartSky(texture2d<float, access::read> imgTex [[texture(0)]],
                         texture2d<float, access::read> fgTex [[texture(1)]],
                         texture2d<float, access::write> outTex [[texture(2)]],
                         constant SmartSkyUniforms &u [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int x0 = clamp(int(gid.x) + u.dx0, 0, int(imgTex.get_width()) - 1);
        int y0 = clamp(int(gid.y) + u.dy0, 0, int(imgTex.get_height()) - 1);
        int x1 = clamp(int(gid.x) + u.dx1, 0, int(fgTex.get_width()) - 1);
        int y1 = clamp(int(gid.y) + u.dy1, 0, int(fgTex.get_height()) - 1);

        float v = (u.outOriginY + float(gid.y) + 0.5f) / u.imgH; // 0 = top, 1 = bottom
        float3 rgb = max(imgTex.read(uint2(x0, y0)).rgb, 0.0f);
        float fg = clamp(fgTex.read(uint2(x1, y1)).r, 0.0f, 1.0f);

        const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
        float Y = max(0.0f, dot(rgb, lumaW));
        float L = linToPerc(min(Y, 1.0f));

        // Sky prior: upper portion of frame, excludes Vision foreground subject,
        // favors bright/blue/sunset sky over dark terrain/foliage.
        float vertPrior = 1.0f - smoothstep(0.45f, 0.78f, v);
        float brightScore = smoothstep(0.32f, 0.58f, L);
        float blueBonus = smoothstep(0.02f, 0.22f, rgb.b - max(rgb.r, rgb.g) * 0.85f) * smoothstep(0.18f, 0.38f, L);
        float warmSkyBonus = smoothstep(0.08f, 0.30f, rgb.r - rgb.b) * smoothstep(0.30f, 0.55f, L);
        float skyLikelihood = clamp(max(brightScore, max(blueBonus, warmSkyBonus)), 0.0f, 1.0f);
        float m = clamp(vertPrior * skyLikelihood * (1.0f - fg * 0.92f), 0.0f, 1.0f);
        outTex.write(float4(m, m, m, 1.0f), gid);
    }
    """
}

private struct MaskAdjustUniforms {
    var exposure: Float
    var contrast: Float
    var highlights: Float
    var shadows: Float
    var whites: Float
    var blacks: Float
    var temperature: Float
    var tint: Float
    var saturation: Float
    var clarity: Float
    var sharpness: Float
    var pad0: Float = 0
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
    var dx2: Int32
    var dy2: Int32
    var pad1: Int32 = 0
    var pad2: Int32 = 0
}

private final class MaskAdjustKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "maskAdjust") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inputs, inputs.count >= 3,
              let imgTex = inputs[0].metalTexture,
              let blurTex = inputs[1].metalTexture,
              let maskTex = inputs[2].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder(),
              let adj = arguments?["adjust"] as? MaskAdjust else { return }

        var u = MaskAdjustUniforms(
            exposure: Float(adj.exposure),
            contrast: Float(adj.contrast),
            highlights: Float(adj.highlights),
            shadows: Float(adj.shadows),
            whites: Float(adj.whites),
            blacks: Float(adj.blacks),
            temperature: Float(adj.temperature),
            tint: Float(adj.tint),
            saturation: Float(adj.saturation),
            clarity: Float(adj.clarity),
            sharpness: Float(adj.sharpness),
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded()),
            dx2: Int32((output.region.minX - inputs[2].region.minX).rounded()),
            dy2: Int32((inputs[2].region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(imgTex, index: 0)
        enc.setTexture(blurTex, index: 1)
        enc.setTexture(maskTex, index: 2)
        enc.setTexture(outTex, index: 3)
        enc.setBytes(&u, length: MemoryLayout<MaskAdjustUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MaskAdjustUniforms {
        float exposure;
        float contrast;
        float highlights;
        float shadows;
        float whites;
        float blacks;
        float temperature;
        float tint;
        float saturation;
        float clarity;
        float sharpness;
        float pad0;
        int dx0; int dy0;
        int dx1; int dy1;
        int dx2; int dy2;
        int pad1; int pad2;
    };

    inline float linToPerceptual1(float x) {
        float ax = fabs(x);
        float y = ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
        return x < 0.0f ? -y : y;
    }

    inline float linToCurve1(float x) {
        float ax = fabs(x);
        float y;
        if (ax <= 0.0031308f) y = 12.92f * ax;
        else if (ax <= 1.0f) y = 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
        else y = 1.0f + 0.125652252f * log(1.0f + 3.498411910f * (ax - 1.0f));
        return x < 0.0f ? -y : y;
    }

    inline float curveToLin1(float u) {
        float au = fabs(u);
        float x;
        if (au <= 0.04045f) x = au / 12.92f;
        else if (au <= 1.0f) x = pow((au + 0.055f) / 1.055f, 2.4f);
        else x = 1.0f + (exp((au - 1.0f) / 0.125652252f) - 1.0f) / 3.498411910f;
        return u < 0.0f ? -x : x;
    }

    kernel void maskAdjust(texture2d<float, access::read> imgTex [[texture(0)]],
                           texture2d<float, access::read> blurTex [[texture(1)]],
                           texture2d<float, access::read> maskTex [[texture(2)]],
                           texture2d<float, access::write> outTex [[texture(3)]],
                           constant MaskAdjustUniforms &u [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int x0 = clamp(int(gid.x) + u.dx0, 0, int(imgTex.get_width()) - 1);
        int y0 = clamp(int(gid.y) + u.dy0, 0, int(imgTex.get_height()) - 1);
        int x2 = clamp(int(gid.x) + u.dx2, 0, int(maskTex.get_width()) - 1);
        int y2 = clamp(int(gid.y) + u.dy2, 0, int(maskTex.get_height()) - 1);

        float4 px = imgTex.read(uint2(x0, y0));
        float m = clamp(maskTex.read(uint2(x2, y2)).r, 0.0f, 1.0f);
        if (m <= 1e-4f) {
            outTex.write(px, gid);
            return;
        }

        const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
        float3 orig = px.rgb;
        float3 rgb = orig;

        // 1. Local Exposure
        if (fabs(u.exposure) > 0.0001f) {
            rgb *= exp2(u.exposure);
        }

        // 2. Local Highlights / Shadows / Whites / Blacks
        if (u.highlights != 0.0f || u.shadows != 0.0f || u.whites != 0.0f || u.blacks != 0.0f) {
            float Y = max(0.0f, dot(max(rgb, 0.0f), lumaW));
            float L = linToPerceptual1(Y);
            float shW = (1.0f - smoothstep(0.10f, 0.62f, L)) * smoothstep(0.0f, 0.06f, L + 0.015f);
            float blW = 1.0f - smoothstep(0.02f, 0.32f, L);
            float shadowScale = u.shadows >= 0.0f ? 2.40f : 1.35f;
            float shadowEV = u.shadows * shadowScale * shW + u.blacks * 0.85f * blW;

            float hiW = smoothstep(0.35f, 0.85f, L) * (1.0f - 0.30f * smoothstep(1.35f, 3.2f, L));
            float whW = smoothstep(0.45f, 1.15f, L);
            float hiEV = u.highlights * 0.90f * hiW + u.whites * 0.65f * whW;

            float3 scaled = rgb * exp2(shadowEV + hiEV);
            if (u.blacks > 0.0f) {
                scaled += float3(u.blacks * 0.025f * blW);
            } else if (u.blacks < 0.0f) {
                scaled = max(scaled, float3(0.0f));
            }
            rgb = scaled;
        }

        // 3. Local Contrast around 18% grey
        if (fabs(u.contrast) > 0.0001f) {
            float Y = max(0.0f, dot(max(rgb, 0.0f), lumaW));
            if (Y > 1e-5f) {
                float L = linToCurve1(Y);
                float slope = exp2(u.contrast * 0.72f);
                float Lnew = max(0.0f, 0.46f + (L - 0.46f) * slope);
                rgb *= (curveToLin1(Lnew) / Y);
            }
        }

        // 4. Local Temperature & Tint
        if (fabs(u.temperature) > 0.0001f || fabs(u.tint) > 0.0001f) {
            float3 wb = float3(
                exp2(u.temperature * 0.35f + u.tint * 0.14f),
                exp2(-u.tint * 0.22f),
                exp2(-u.temperature * 0.35f + u.tint * 0.14f)
            );
            float yBefore = max(1e-5f, dot(max(rgb, 0.0f), lumaW));
            rgb *= wb;
            float yAfter = max(1e-5f, dot(max(rgb, 0.0f), lumaW));
            rgb *= (yBefore / yAfter);
        }

        // 5. Local Saturation
        if (fabs(u.saturation) > 0.0001f) {
            float Y = dot(rgb, lumaW);
            rgb = mix(float3(Y), rgb, max(0.0f, 1.0f + u.saturation));
        }

        // 6. Local Clarity & Sharpness (high-pass detail in perceptual luminance)
        if (fabs(u.clarity) > 0.0001f || u.sharpness > 0.0001f) {
            int x1 = clamp(int(gid.x) + u.dx1, 0, int(blurTex.get_width()) - 1);
            int y1 = clamp(int(gid.y) + u.dy1, 0, int(blurTex.get_height()) - 1);
            float3 blurRGB = max(blurTex.read(uint2(x1, y1)).rgb, 0.0f);
            float yOrig = max(1e-5f, dot(max(orig, 0.0f), lumaW));
            float yBlur = max(1e-5f, dot(blurRGB, lumaW));
            float hp = linToCurve1(yOrig) - linToCurve1(yBlur);
            // Clarity acts strongest on midtones; sharpness acts broadly across fine edges
            float L = linToCurve1(yOrig);
            float midWeight = smoothstep(0.05f, 0.25f, L) * (1.0f - smoothstep(0.85f, 1.25f, L));
            float detailDelta = hp * (u.clarity * 0.55f * midWeight + u.sharpness * 0.90f);
            float Ycur = max(1e-5f, dot(max(rgb, 0.0f), lumaW));
            float Lcur = linToCurve1(Ycur);
            float Ynew = curveToLin1(max(0.0f, Lcur + detailDelta));
            rgb *= (Ynew / Ycur);
        }

        float3 outRGB = mix(orig, rgb, m);
        outTex.write(float4(outRGB, px.a), gid);
    }
    """
}

private struct MaskRubylithUniforms {
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
}

private final class MaskRubylithKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "maskRubylith") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inputs, inputs.count >= 2,
              let imgTex = inputs[0].metalTexture,
              let maskTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = MaskRubylithUniforms(
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(imgTex, index: 0)
        enc.setTexture(maskTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<MaskRubylithUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MaskRubylithUniforms {
        int dx0; int dy0;
        int dx1; int dy1;
    };

    kernel void maskRubylith(texture2d<float, access::read> imgTex [[texture(0)]],
                             texture2d<float, access::read> maskTex [[texture(1)]],
                             texture2d<float, access::write> outTex [[texture(2)]],
                             constant MaskRubylithUniforms &u [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int x0 = clamp(int(gid.x) + u.dx0, 0, int(imgTex.get_width()) - 1);
        int y0 = clamp(int(gid.y) + u.dy0, 0, int(imgTex.get_height()) - 1);
        int x1 = clamp(int(gid.x) + u.dx1, 0, int(maskTex.get_width()) - 1);
        int y1 = clamp(int(gid.y) + u.dy1, 0, int(maskTex.get_height()) - 1);

        float4 px = imgTex.read(uint2(x0, y0));
        float m = clamp(maskTex.read(uint2(x1, y1)).r, 0.0f, 1.0f);
        float3 tint = float3(0.85f, 0.04f, 0.04f);
        float3 outRGB = mix(px.rgb, tint, m * 0.45f);
        outTex.write(float4(outRGB, px.a), gid);
    }
    """
}

// MARK: - Mask Detail Blend Kernel

private struct MaskBlendUniforms {
    var dx0: Int32; var dy0: Int32
    var dx1: Int32; var dy1: Int32
    var dx2: Int32; var dy2: Int32
}

private final class MaskBlendKernel: CIImageProcessorKernel {
    private static let pso: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "maskBlend") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso, let inputs, inputs.count >= 3,
              let baseTex = inputs[0].metalTexture,
              let fxTex = inputs[1].metalTexture,
              let maskTex = inputs[2].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = MaskBlendUniforms(
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded()),
            dx2: Int32((output.region.minX - inputs[2].region.minX).rounded()),
            dy2: Int32((inputs[2].region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(baseTex, index: 0)
        enc.setTexture(fxTex, index: 1)
        enc.setTexture(maskTex, index: 2)
        enc.setTexture(outTex, index: 3)
        enc.setBytes(&u, length: MemoryLayout<MaskBlendUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MaskBlendUniforms {
        int dx0; int dy0;
        int dx1; int dy1;
        int dx2; int dy2;
    };

    kernel void maskBlend(texture2d<float, access::read> baseTex [[texture(0)]],
                          texture2d<float, access::read> fxTex [[texture(1)]],
                          texture2d<float, access::read> maskTex [[texture(2)]],
                          texture2d<float, access::write> outTex [[texture(3)]],
                          constant MaskBlendUniforms &u [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int x0 = clamp(int(gid.x) + u.dx0, 0, int(baseTex.get_width()) - 1);
        int y0 = clamp(int(gid.y) + u.dy0, 0, int(baseTex.get_height()) - 1);
        int x1 = clamp(int(gid.x) + u.dx1, 0, int(fxTex.get_width()) - 1);
        int y1 = clamp(int(gid.y) + u.dy1, 0, int(fxTex.get_height()) - 1);
        int x2 = clamp(int(gid.x) + u.dx2, 0, int(maskTex.get_width()) - 1);
        int y2 = clamp(int(gid.y) + u.dy2, 0, int(maskTex.get_height()) - 1);

        float4 base = baseTex.read(uint2(x0, y0));
        float4 fx = fxTex.read(uint2(x1, y1));
        float m = clamp(maskTex.read(uint2(x2, y2)).r, 0.0f, 1.0f);
        outTex.write(float4(mix(base.rgb, fx.rgb, m), base.a), gid);
    }
    """
}
