import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import simd

/// GPU HDR grading kernel (Metal compute via `CIImageProcessorKernel`),
/// SDR tone-mapping helpers, and live display EDR headroom queries.
enum HDRPipeline {
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    static let workingSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    /// Applies HDR-safe tone, saturation/vibrance, extrapolated curves/levels,
    /// selective colour, and highlight headroom shoulder roll-off in one GPU pass.
    /// When `expandHDR` is true (standard camera RAW in HDR mode), a dedicated `HDRExpandKernel`
    /// monotonically scales true optical highlights (`> 1.0`) toward the target HDR headroom
    /// without lifting `[0, 1]` midtones/sky or inverting clipped specular cores.
    static func apply(_ img: CIImage, params p: Params, expandHDR: Bool = false) -> CIImage {
        var cur = img
        if let res = try? HDRGradeKernel.apply(withExtent: cur.extent, inputs: [cur], arguments: ["params": p]) {
            cur = res
        }
        if expandHDR && p.hdr && p.hdrHeadroom > 0.001,
           let expanded = try? HDRExpandKernel.apply(
               withExtent: cur.extent,
               inputs: [cur],
               arguments: ["headroomEV": Float(p.hdrHeadroom)]
           ) {
            cur = expanded
        }
        return cur
    }

    /// Luminance-monotonic HDR boost (inspired by `HDR_iOS17.swift`'s iPhone-style boost curve):
    /// applies a smooth, strictly monotonic exposure lift by perceptual luminance so low-headroom
    /// scenes (e.g. blue sky gradients) preserve a physically correct bright-horizon / darker-zenith
    /// Gain Map while high-headroom speculars (e.g. sunset sun) stay completely smooth and ring-free.
    static func lumaHDRBoost(_ img: CIImage, ev: Float) -> CIImage {
        guard abs(ev) > 0.0001 else { return img }
        if let res = try? HDRLumaBoostKernel.apply(
            withExtent: img.extent,
            inputs: [img],
            arguments: ["ev": ev]
        ) {
            return res
        }
        return img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
    }

    /// Removes purple/magenta and green axial chromatic aberration along high-contrast edges
    /// within configurable hue ranges while preserving flat subjects and HDR luminance.
    static func defringe(_ img: CIImage, purple: Double, green: Double, radius: Double,
                         purpleHue: (Double, Double) = (240, 350),
                         greenHue: (Double, Double) = (75, 175)) -> CIImage {
        guard purple > 0.001 || green > 0.001 else { return img }
        let radiusPx = max(2, min(6, Int((1.5 + min(1.0, max(0.0, radius)) * 4.5).rounded())))
        let pLo = min(purpleHue.0, purpleHue.1), pHi = max(purpleHue.0, purpleHue.1)
        let gLo = min(greenHue.0, greenHue.1), gHi = max(greenHue.0, greenHue.1)
        let args: [String: Any] = [
            "purple": Float(min(1.0, max(0.0, purple))),
            "green": Float(min(1.0, max(0.0, green))),
            "pLo": Float(pLo),
            "pHi": Float(pHi),
            "gLo": Float(gLo),
            "gHi": Float(gHi),
            "radiusPx": radiusPx,
        ]
        if let res = try? DefringeKernel.apply(withExtent: img.extent, inputs: [img.clampedToExtent()], arguments: args) {
            return res
        }
        return img
    }

    /// Extracts the normalized HDR Gain Map from `(hdr, sdr)` (or uses a pre-extracted Apple ISO Gain Map),
    /// shapes it with `GainMapParams`, and either returns the grayscale mask (`showMask == true`)
    /// or recomposites HDR from `sdr`.
    static func applyGainMap(hdr: CIImage, sdr: CIImage, params gm: GainMapParams,
                             headroomEV: Double, showMask: Bool, forceReconstruct: Bool = false,
                             appleGainMap: (image: CIImage, minStops: Double, maxStops: Double)? = nil) -> CIImage {
        guard !gm.isIdentity || showMask || forceReconstruct else { return hdr }
        let effHeadroom = max(0.1, headroomEV)
        var gainImg: CIImage
        let minStops: Float
        let maxStops: Float
        if let apple = appleGainMap {
            let sx = hdr.extent.width / max(1, apple.image.extent.width)
            let sy = hdr.extent.height / max(1, apple.image.extent.height)
            gainImg = apple.image
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: hdr.extent.minX - apple.image.extent.minX * sx,
                                                   y: hdr.extent.minY - apple.image.extent.minY * sy))
                .cropped(to: hdr.extent)
            minStops = Float(max(0.0, apple.minStops))
            maxStops = Float(max(apple.minStops + 0.05, apple.maxStops))
        } else {
            guard let extracted = try? GainMapExtractKernel.apply(
                withExtent: hdr.extent,
                inputs: [hdr, sdr],
                arguments: ["headroomEV": Float(effHeadroom)]
            ) else { return hdr }
            gainImg = extracted
            minStops = 0.0
            maxStops = Float(effHeadroom)
        }

        if gm.softness > 0.001 {
            let scale = max(hdr.extent.width, hdr.extent.height) / 2400.0
            let sigma = gm.softness * 24.0 * max(0.25, scale)
            gainImg = gainImg.clampedToExtent()
                .applyingGaussianBlur(sigma: sigma)
                .cropped(to: hdr.extent)
        }

        if let res = try? GainMapApplyKernel.apply(
            withExtent: hdr.extent,
            inputs: [sdr, gainImg],
            arguments: [
                "params": gm,
                "minStops": minStops,
                "maxStops": maxStops,
                "gainIsPerceptual": appleGainMap != nil,
                "showMask": showMask,
            ]
        ) {
            return res
        }
        return hdr
    }

    /// Applies non-destructive circular dust/spot healing and cloning in HDR linear Display P3
    /// using an analytical Poisson disk membrane solver for seamless gradient-preserving healing.
    static func applyHealSpots(_ img: CIImage, spots: [HealSpot]) -> CIImage {
        guard !spots.isEmpty else { return img }
        // Process in chunks of up to 64 spots per GPU pass if needed.
        var cur = img
        var idx = 0
        while idx < spots.count {
            let end = min(spots.count, idx + 64)
            let slice = Array(spots[idx..<end])
            if let res = try? HealKernel.apply(
                withExtent: cur.extent,
                inputs: [cur.clampedToExtent()],
                arguments: ["spots": slice, "extent": cur.extent]
            ) {
                cur = res
            }
            idx = end
        }
        return cur
    }

    /// High-contrast high-pass visualization ("Visualize Spots") that makes sensor dust
    /// pop out clearly against smooth skies and gradients.
    static func visualizeSpots(_ img: CIImage) -> CIImage {
        let blurred = img.clampedToExtent().applyingGaussianBlur(sigma: 4.5).cropped(to: img.extent)
        if let res = try? SpotVizKernel.apply(withExtent: img.extent, inputs: [img, blurred], arguments: [:]) {
            return res
        }
        return img
    }

    /// Maps an extended-linear HDR image to SDR `[0, 1]` using Apple's system tone mapper.
    static func toneMapToSDR(_ img: CIImage, ctx: CIContext) -> CIImage {
        let tagged = ctx.calculateHDRStats(for: img) ?? img
        let stm = CIFilter.systemToneMap()
        stm.inputImage = tagged
        stm.displayHeadroom = 1.0
        stm.preferredDynamicRange = .standard
        if let out = stm.outputImage { return out.cropped(to: img.extent) }

        let tmh = CIFilter.toneMapHeadroom()
        tmh.inputImage = tagged
        tmh.sourceHeadroom = max(1.0, tagged.contentHeadroom)
        tmh.targetHeadroom = 1.0
        return tmh.outputImage?.cropped(to: img.extent) ?? img
    }

    /// Extended sRGB/Display P3 OETF for `[0, 1]` and smooth continuous extension beyond `1.0`.
    static func linearToPerceptual(_ x: Double) -> Double {
        let ax = abs(x)
        let y = ax <= 0.0031308 ? 12.92 * ax : 1.055 * pow(ax, 1.0 / 2.4) - 0.055
        return x < 0 ? -y : y
    }

    /// C1-smooth curve transfer: exact sRGB OETF on `[0, 1]`, slope-matched log on `(1, +inf)` (`+4 EV` -> `1.5`).
    static func linearToCurve(_ x: Double) -> Double {
        let ax = abs(x)
        let y: Double
        if ax <= 0.0031308 {
            y = 12.92 * ax
        } else if ax <= 1.0 {
            y = 1.055 * pow(ax, 1.0 / 2.4) - 0.055
        } else {
            y = 1.0 + Grading.hdrLogA * log(1.0 + Grading.hdrLogB * (ax - 1.0))
        }
        return x < 0 ? -y : y
    }

    static func curveToLinear(_ u: Double) -> Double {
        let au = abs(u)
        let x: Double
        if au <= 0.04045 {
            x = au / 12.92
        } else if au <= 1.0 {
            x = pow((au + 0.055) / 1.055, 2.4)
        } else {
            x = 1.0 + (exp((au - 1.0) / Grading.hdrLogA) - 1.0) / Grading.hdrLogB
        }
        return u < 0 ? -x : x
    }
}

enum DisplayEDR {
    /// Current and potential EDR headroom above SDR white, in stops (EV).
    @MainActor
    static func headroomEV(for screen: NSScreen? = nil) -> (current: Double, potential: Double) {
        let s = screen ?? NSApp?.keyWindow?.screen ?? NSScreen.main
        guard let s else { return (0, 0) }
        let cur = max(0, log2(max(1.0, Double(s.maximumExtendedDynamicRangeColorComponentValue))))
        let pot = max(0, log2(max(1.0, Double(s.maximumPotentialExtendedDynamicRangeColorComponentValue))))
        return (cur, pot)
    }
}

// Must match `HDRUniforms` in the MSL shader below.
private struct HDRUniforms {
    var highlights: Float
    var shadows: Float
    var whites: Float
    var blacks: Float

    var saturation: Float
    var vibrance: Float
    var headroomEV: Float
    var flags: UInt32   // bit 0 = hasGrade, bit 1 = hasSelective

    var dx: Int32
    var dy: Int32
    var hdrMaxP: Float
    var contrast: Float

    var y0: SIMD4<Float>
    var s0: SIMD4<Float>
    var y1: SIMD4<Float>
    var s1: SIMD4<Float>

    var sel0: SIMD4<Float>
    var sel1: SIMD4<Float>
    var sel2: SIMD4<Float>
    var sel3: SIMD4<Float>
    var sel4: SIMD4<Float>
    var sel5: SIMD4<Float>
}

private final class HDRGradeKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "hdrGrade") else { return nil }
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
              let p = arguments?["params"] as? Params else { return }

        let dx = Int32((output.region.minX - inp.region.minX).rounded())
        let dy = Int32((inp.region.maxY - output.region.maxY).rounded())

        let hasCurveOrLevels = p.grade.curves.contains { $0 != CurvePoint.identity }
            || p.grade.levels.contains { !$0.isIdentity }
        let hasSelective = !p.grade.selective.allSatisfy(\.isIdentity)
        let table = hasCurveOrLevels ? Grading.table1D(p.grade) : Grading.identityTable1D

        func selVec(_ i: Int) -> SIMD4<Float> {
            let a = p.grade.selective[i]
            return SIMD4(Float(a.hue), Float(a.saturation), Float(a.luminance), Float(a.range))
        }

        var uniforms = HDRUniforms(
            highlights: Float(p.highlights),
            shadows: Float(p.shadows),
            whites: Float(p.whites),
            blacks: Float(p.blacks),
            saturation: Float(p.saturation),
            vibrance: Float(p.vibrance),
            headroomEV: Float(p.hdr ? p.hdrHeadroom : 2.0),
            flags: (hasCurveOrLevels ? 1 : 0) | (hasSelective ? 2 : 0),
            dx: dx,
            dy: dy,
            hdrMaxP: Float(Grading.hdrMaxCurve),
            contrast: Float(p.contrast),
            y0: SIMD4(table.y0, 0),
            s0: SIMD4(table.s0, 0),
            y1: SIMD4(table.y1, 0),
            s1: SIMD4(table.s1, 0),
            sel0: selVec(0), sel1: selVec(1), sel2: selVec(2),
            sel3: selVec(3), sel4: selVec(4), sel5: selVec(5)
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&uniforms, length: MemoryLayout<HDRUniforms>.stride, index: 0)
        table.lut.withUnsafeBytes { buf in
            if let ptr = buf.baseAddress {
                enc.setBytes(ptr, length: buf.count, index: 1)
            }
        }

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HDRUniforms {
        float highlights;
        float shadows;
        float whites;
        float blacks;

        float saturation;
        float vibrance;
        float headroomEV;
        uint flags;

        int dx;
        int dy;
        float hdrMaxP;
        float contrast;

        float4 y0;
        float4 s0;
        float4 y1;
        float4 s1;

        float4 sel[6];
    };

    inline float linToPerceptual1(float x) {
        float ax = fabs(x);
        float y = ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
        return x < 0.0f ? -y : y;
    }

    inline float3 linToPerceptual(float3 c) {
        return float3(linToPerceptual1(c.r), linToPerceptual1(c.g), linToPerceptual1(c.b));
    }

    inline float perceptualToLin1(float y) {
        float ay = fabs(y);
        float x = ay <= 0.04045f ? ay / 12.92f : pow((ay + 0.055f) / 1.055f, 2.4f);
        return y < 0.0f ? -x : x;
    }

    inline float3 perceptualToLin(float3 c) {
        return float3(perceptualToLin1(c.r), perceptualToLin1(c.g), perceptualToLin1(c.b));
    }

    inline float linToCurve1(float x) {
        float ax = fabs(x);
        float y;
        if (ax <= 0.0031308f) {
            y = 12.92f * ax;
        } else if (ax <= 1.0f) {
            y = 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
        } else {
            y = 1.0f + 0.125652252f * log(1.0f + 3.498411910f * (ax - 1.0f));
        }
        return x < 0.0f ? -y : y;
    }

    inline float3 linToCurve(float3 c) {
        return float3(linToCurve1(c.r), linToCurve1(c.g), linToCurve1(c.b));
    }

    inline float curveToLin1(float u) {
        float au = fabs(u);
        float x;
        if (au <= 0.04045f) {
            x = au / 12.92f;
        } else if (au <= 1.0f) {
            x = pow((au + 0.055f) / 1.055f, 2.4f);
        } else {
            x = 1.0f + (exp((au - 1.0f) / 0.125652252f) - 1.0f) / 3.498411910f;
        }
        return u < 0.0f ? -x : x;
    }

    inline float3 curveToLin(float3 c) {
        return float3(curveToLin1(c.r), curveToLin1(c.g), curveToLin1(c.b));
    }

    inline float sampleChannel(float x, int ch, constant float4 *lut, float hdrMaxP, float y0, float s0, float y1, float s1) {
        if (x < 0.0f) {
            return y0 + s0 * x;
        }
        if (x > hdrMaxP) {
            return y1 + s1 * (x - hdrMaxP);
        }
        float f = (x / max(1.0f, hdrMaxP)) * 191.0f;
        int i0 = clamp(int(floor(f)), 0, 190);
        float t = f - float(i0);
        float a = lut[i0][ch];
        float b = lut[i0 + 1][ch];
        return mix(a, b, t);
    }

    inline float3 rgbToHsl(float3 c) {
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float l = 0.5f * (mx + mn);
        float d = mx - mn;
        if (d < 1e-6f) return float3(0.0f, 0.0f, l);
        float s = l > 0.5f ? d / max(1e-6f, 2.0f - mx - mn) : d / max(1e-6f, mx + mn);
        float h = 0.0f;
        if (mx == c.r) {
            h = (c.g - c.b) / d + (c.g < c.b ? 6.0f : 0.0f);
        } else if (mx == c.g) {
            h = (c.b - c.r) / d + 2.0f;
        } else {
            h = (c.r - c.g) / d + 4.0f;
        }
        return float3(h * 60.0f, s, l);
    }

    inline float hueHelper(float p, float q, float t0) {
        float t = t0;
        if (t < 0.0f) t += 1.0f;
        if (t > 1.0f) t -= 1.0f;
        if (t < 1.0f / 6.0f) return p + (q - p) * 6.0f * t;
        if (t < 0.5f) return q;
        if (t < 2.0f / 3.0f) return p + (q - p) * (2.0f / 3.0f - t) * 6.0f;
        return p;
    }

    inline float3 hslToRgb(float h, float s, float l) {
        if (s <= 0.0f) return float3(l);
        float q = l < 0.5f ? l * (1.0f + s) : l + s - l * s;
        float p = 2.0f * l - q;
        float hh = h / 360.0f;
        return float3(
            hueHelper(p, q, hh + 1.0f / 3.0f),
            hueHelper(p, q, hh),
            hueHelper(p, q, hh - 1.0f / 3.0f)
        );
    }

    inline float3 applySelective(float3 c, constant float4 *sel) {
        float M = max(max(c.r, max(c.g, c.b)), 1.0f);
        float3 cn = clamp(c / M, 0.0f, 1.0f);
        float3 hsl = rgbToHsl(cn);
        float h = hsl.x, s = hsl.y, l = hsl.z;
        if (s <= 0.002f) return c;
        float protect = min(1.0f, s * 3.0f);
        float dh = 0.0f, ds = 0.0f, dl = 0.0f;
        for (int i = 0; i < 6; ++i) {
            float4 a = sel[i];
            if (a.x == 0.0f && a.y == 0.0f && a.z == 0.0f) continue;
            float d = fmod(fabs(h - float(i) * 60.0f), 360.0f);
            if (d > 180.0f) d = 360.0f - d;
            float width = 60.0f * max(0.1f, a.w);
            if (d >= width) continue;
            float w = 0.5f * (1.0f + cos(M_PI_F * d / width)) * protect;
            dh += w * a.x * 30.0f;
            ds += w * a.y;
            dl += w * a.z;
        }
        h = fmod(h + dh + 360.0f, 360.0f);
        s = clamp(s * (1.0f + ds), 0.0f, 1.0f);
        float lOut = clamp(l + dl * 0.3f * (dl > 0.0f ? 1.0f - l : l) * 2.0f, 0.0f, 1.0f);
        float3 rgbOut = hslToRgb(h, s, lOut);
        if (M > 1.0f) {
            float mGain = exp2(dl * 0.45f * smoothstep(1.0f, 1.8f, M));
            M *= mGain;
        }
        return rgbOut * M;
    }

    kernel void hdrGrade(texture2d<float, access::read> inTex [[texture(0)]],
                         texture2d<float, access::write> outTex [[texture(1)]],
                         constant HDRUniforms &u [[buffer(0)]],
                         constant float4 *lut [[buffer(1)]],
                         uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx, 0, int(inTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy, 0, int(inTex.get_height()) - 1);
        float4 px = inTex.read(uint2(sx, sy));
        float3 rgb = px.rgb;

        // 1. HDR-safe Tone (highlights, shadows, whites, blacks)
        if (u.highlights != 0.0f || u.shadows != 0.0f || u.whites != 0.0f || u.blacks != 0.0f) {
            // Display P3 luminance coefficients
            const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
            float Y = max(0.0f, dot(rgb, lumaW));
            float L = linToPerceptual1(Y);

            // Shadows & blacks strictly act below mid-highs (L < 0.65)
            float shW = (1.0f - smoothstep(0.10f, 0.62f, L)) * smoothstep(0.0f, 0.06f, L + 0.015f);
            float blW = 1.0f - smoothstep(0.02f, 0.32f, L);
            float shadowScale = u.shadows >= 0.0f ? 2.40f : 1.35f;
            float shadowEV = u.shadows * shadowScale * shW + u.blacks * 0.85f * blW;

            // Highlights & whites act smoothly across upper-mids & HDR headroom
            float hiW = smoothstep(0.35f, 0.85f, L) * (1.0f - 0.30f * smoothstep(1.35f, 3.2f, L));
            float whW = smoothstep(0.45f, 1.15f, L);
            float hiEV = u.highlights * 0.90f * hiW + u.whites * 0.65f * whW;

            float gain = exp2(shadowEV + hiEV);
            float3 scaled = rgb * gain;

            // Gently tame black lift at near-zero luminance
            if (u.blacks > 0.0f) {
                float lift = u.blacks * 0.025f * blW;
                scaled += float3(lift);
            } else if (u.blacks < 0.0f) {
                scaled = max(scaled, float3(0.0f));
            }

            // Highlight compression chrominance protection
            if (u.highlights < 0.0f && Y > 0.35f) {
                float Ynew = max(0.0f, dot(scaled, lumaW));
                float desat = clamp(-u.highlights * 0.16f * hiW, 0.0f, 0.25f);
                scaled = mix(scaled, float3(Ynew), desat);
            }
            rgb = scaled;
        }

        // 1b. HDR-safe Global Contrast around 18% grey (L ≈ 0.46) in C1-smooth curve space
        if (fabs(u.contrast) > 0.0001f) {
            const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
            float Y = max(0.0f, dot(max(rgb, 0.0f), lumaW));
            if (Y > 1e-5f) {
                float L = linToCurve1(Y);
                float slope = exp2(u.contrast * 0.72f);
                float Lnew = max(0.0f, 0.46f + (L - 0.46f) * slope);
                float Ynew = curveToLin1(Lnew);
                rgb *= (Ynew / Y);
            }
        }

        // 2. Saturation & Vibrance in HDR linear Display P3
        if (u.saturation != 0.0f || u.vibrance != 0.0f) {
            const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
            float Y = dot(rgb, lumaW);
            float mx = max(rgb.r, max(rgb.g, rgb.b));
            float mn = min(rgb.r, min(rgb.g, rgb.b));
            float chroma = mx > 1e-5f ? clamp((mx - mn) / max(mx, 1e-4f), 0.0f, 1.0f) : 0.0f;
            float satF = max(0.0f, 1.0f + u.saturation + u.vibrance * (1.0f - chroma) * 0.75f);
            rgb = mix(float3(Y), rgb, satF);
        }

        // 3. Curves, Levels & Selective Colour in C1-smooth HDR curve space
        if ((u.flags & 3u) != 0u) {
            float3 perc = linToCurve(rgb);
            if ((u.flags & 1u) != 0u) {
                perc.r = sampleChannel(perc.r, 0, lut, u.hdrMaxP, u.y0.x, u.s0.x, u.y1.x, u.s1.x);
                perc.g = sampleChannel(perc.g, 1, lut, u.hdrMaxP, u.y0.y, u.s0.y, u.y1.y, u.s1.y);
                perc.b = sampleChannel(perc.b, 2, lut, u.hdrMaxP, u.y0.z, u.s0.z, u.y1.z, u.s1.z);
            }
            if ((u.flags & 2u) != 0u) {
                perc = applySelective(perc, u.sel);
            }
            rgb = curveToLin(perc);
        }

        // 4. HDR Headroom shoulder roll-off (preserves hue in specular peaks)
        float H = exp2(clamp(u.headroomEV, 0.0f, 4.0f));
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        float knee = 0.75f * H;
        if (peak > knee && peak > 1e-5f) {
            float span = max(1e-4f, H - knee);
            float compressed = knee + span * tanh((peak - knee) / span);
            rgb *= (compressed / peak);
        }

        outTex.write(float4(rgb, px.a), gid);
    }
    """
}

private struct HDRExpandUniforms {
    var headroomEV: Float
    var dx: Int32
    var dy: Int32
    var pad0: Int32 = 0
}

private final class HDRExpandKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "hdrExpand") else { return nil }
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

        var u = HDRExpandUniforms(
            headroomEV: arguments?["headroomEV"] as? Float ?? 2.0,
            dx: Int32((output.region.minX - inp.region.minX).rounded()),
            dy: Int32((inp.region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<HDRExpandUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HDRExpandUniforms {
        float headroomEV;
        int dx;
        int dy;
        int pad0;
    };

    kernel void hdrExpand(texture2d<float, access::read> inTex [[texture(0)]],
                          texture2d<float, access::write> outTex [[texture(1)]],
                          constant HDRExpandUniforms &u [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx, 0, int(inTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy, 0, int(inTex.get_height()) - 1);
        float4 px = inTex.read(uint2(sx, sy));
        float3 rgb = px.rgb;

        if (u.headroomEV > 0.001f) {
            float3 pos = max(rgb, 0.0f);
            float M = max(pos.r, max(pos.g, pos.b));
            if (M > 1.0f) {
                // C1-smooth above-1.0 highlight scaling driven solely by peak channel M:
                // zero value & zero slope at M=1.0 (no kink on sky/halo transition) and no Y/M
                // switching seam across saturated sun rims into clipped white cores.
                float e = log2(M);
                float smoothE = (e * e) / (e + 0.35f);
                float extraScale = max(0.0f, min(u.headroomEV, 4.0f) / 1.45f - 1.0f);
                rgb *= exp2(smoothE * extraScale);
            }

            // Re-apply smooth HDR shoulder roll-off so expanded peaks stay cleanly within headroomEV.
            float H = exp2(clamp(u.headroomEV, 0.0f, 4.0f));
            float peak = max(rgb.r, max(rgb.g, rgb.b));
            float knee = 0.78f * H;
            if (peak > knee && peak > 1e-5f) {
                float span = max(1e-4f, H - knee);
                float compressed = knee + span * tanh((peak - knee) / span);
                rgb *= (compressed / peak);
            }
        }

        outTex.write(float4(rgb, px.a), gid);
    }
    """
}

private struct HDRLumaBoostUniforms {
    var ev: Float
    var dx: Int32
    var dy: Int32
    var pad0: Int32 = 0
}

private final class HDRLumaBoostKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "hdrLumaBoost") else { return nil }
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

        var u = HDRLumaBoostUniforms(
            ev: arguments?["ev"] as? Float ?? 0.35,
            dx: Int32((output.region.minX - inp.region.minX).rounded()),
            dy: Int32((inp.region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<HDRLumaBoostUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HDRLumaBoostUniforms {
        float ev;
        int dx;
        int dy;
        int pad0;
    };

    kernel void hdrLumaBoost(texture2d<float, access::read> inTex [[texture(0)]],
                             texture2d<float, access::write> outTex [[texture(1)]],
                             constant HDRLumaBoostUniforms &u [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx, 0, int(inTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy, 0, int(inTex.get_height()) - 1);
        float4 px = inTex.read(uint2(sx, sy));
        float3 rgb = px.rgb;

        const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
        float luma = max(0.0f, dot(max(rgb, 0.0f), lumaW));
        float toe = smoothstep(0.02f, 0.18f, luma);
        float mid = smoothstep(0.18f, 0.60f, luma);
        float high = smoothstep(0.55f, 0.95f, luma);
        float evScale = mix(0.25f, 0.55f, toe);
        evScale = mix(evScale, 0.90f, mid);
        evScale = mix(evScale, 1.15f, high);
        rgb *= exp2(u.ev * evScale);

        outTex.write(float4(rgb, px.a), gid);
    }
    """
}

private struct DefringeUniforms {
    var purple: Float
    var green: Float
    var pLo: Float
    var pHi: Float
    var gLo: Float
    var gHi: Float
    var radius: Int32
    var dx: Int32
    var dy: Int32
    var pad0: Int32 = 0
}

private final class DefringeKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "defringe") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        let r = CGFloat(arguments?["radiusPx"] as? Int ?? 3)
        return outputRect.insetBy(dx: -r, dy: -r)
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

        let purple = arguments?["purple"] as? Float ?? 0
        let green = arguments?["green"] as? Float ?? 0
        let pLo = arguments?["pLo"] as? Float ?? 240
        let pHi = arguments?["pHi"] as? Float ?? 350
        let gLo = arguments?["gLo"] as? Float ?? 75
        let gHi = arguments?["gHi"] as? Float ?? 175
        let radius = Int32(arguments?["radiusPx"] as? Int ?? 3)
        let dx = Int32((output.region.minX - inp.region.minX).rounded())
        let dy = Int32((inp.region.maxY - output.region.maxY).rounded())

        var uniforms = DefringeUniforms(purple: purple, green: green, pLo: pLo, pHi: pHi, gLo: gLo, gHi: gHi, radius: radius, dx: dx, dy: dy)
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&uniforms, length: MemoryLayout<DefringeUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DefringeUniforms {
        float purple;
        float green;
        float pLo;
        float pHi;
        float gLo;
        float gHi;
        int radius;
        int dx;
        int dy;
        int pad0;
    };

    inline float logLuma(float3 rgb) {
        float y = max(0.0f, dot(max(rgb, 0.0f), float3(0.2126f, 0.7152f, 0.0722f)));
        return log2(1.0f + y * 4.0f);
    }

    inline float hueRangeMask(float h, float lo, float hi, float feather) {
        if (h >= lo && h <= hi) return 1.0f;
        float dLo = fabs(h - lo);
        dLo = min(dLo, 360.0f - dLo);
        float dHi = fabs(h - hi);
        dHi = min(dHi, 360.0f - dHi);
        float d = min(dLo, dHi);
        if (d >= feather) return 0.0f;
        return 0.5f * (1.0f + cos(3.14159265f * d / feather));
    }

    kernel void defringe(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant DefringeUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int2 maxCoord = int2(int(inTex.get_width()) - 1, int(inTex.get_height()) - 1);
        int2 cCoord = clamp(int2(int(gid.x) + u.dx, int(gid.y) + u.dy), int2(0), maxCoord);
        float4 px = inTex.read(uint2(cCoord));
        float3 rgb = px.rgb;

        float3 pos = max(rgb, 0.0f);
        float mx = max(pos.r, max(pos.g, pos.b));
        float mn = min(pos.r, min(pos.g, pos.b));
        float delta = mx - mn;
        float sat = mx > 1e-5f ? (delta / mx) : 0.0f;

        if (sat < 0.06f || mx < 1e-4f) {
            outTex.write(px, gid);
            return;
        }

        float h = 0.0f;
        if (delta > 1e-6f) {
            if (mx == pos.r) h = fmod((pos.g - pos.b) / delta, 6.0f);
            else if (mx == pos.g) h = (pos.b - pos.r) / delta + 2.0f;
            else h = (pos.r - pos.g) / delta + 4.0f;
            h *= 60.0f;
            if (h < 0.0f) h += 360.0f;
        }

        float pBell = u.purple > 0.001f ? (hueRangeMask(h, u.pLo, u.pHi, 16.0f) * u.purple) : 0.0f;
        float gBell = u.green  > 0.001f ? (hueRangeMask(h, u.gLo, u.gHi, 16.0f) * u.green)  : 0.0f;
        float chromaMask = max(pBell, gBell) * smoothstep(0.06f, 0.32f, sat);

        if (chromaMask < 1e-4f) {
            outTex.write(px, gid);
            return;
        }

        float cL = logLuma(rgb);
        float lMin = cL, lMax = cL;
        int r = max(1, u.radius);
        int r2 = max(1, r / 2);
        const int2 offsets[12] = {
            int2( r,  0), int2(-r,  0), int2( 0,  r), int2( 0, -r),
            int2( r,  r), int2(-r,  r), int2( r, -r), int2(-r, -r),
            int2( r2, 0), int2(-r2, 0), int2( 0, r2), int2( 0, -r2)
        };
        for (int i = 0; i < 12; ++i) {
            int2 sc = clamp(cCoord + offsets[i], int2(0), maxCoord);
            float nl = logLuma(inTex.read(uint2(sc)).rgb);
            lMin = min(lMin, nl);
            lMax = max(lMax, nl);
        }

        float edgeWeight = smoothstep(0.32f, 1.25f, lMax - lMin) * smoothstep(0.35f, 0.85f, lMax);
        float strength = clamp(chromaMask * edgeWeight, 0.0f, 1.0f);
        float y = max(0.0f, dot(pos, float3(0.2126f, 0.7152f, 0.0722f)));
        float3 neutral = float3(y);
        float3 outRGB = mix(rgb, neutral, strength);
        outTex.write(float4(outRGB, px.a), gid);
    }
    """
}

private struct GainMapExtractUniforms {
    var headroomEV: Float
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
    var pad0: Int32 = 0
}

private final class GainMapExtractKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "extractGainMap") else { return nil }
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
              let hdrTex = inputs[0].metalTexture,
              let sdrTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = GainMapExtractUniforms(
            headroomEV: arguments?["headroomEV"] as? Float ?? 2.0,
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(hdrTex, index: 0)
        enc.setTexture(sdrTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<GainMapExtractUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GainMapExtractUniforms {
        float headroomEV;
        int dx0;
        int dy0;
        int dx1;
        int dy1;
        int pad0;
    };

    kernel void extractGainMap(texture2d<float, access::read> hdrTex [[texture(0)]],
                               texture2d<float, access::read> sdrTex [[texture(1)]],
                               texture2d<float, access::write> outTex [[texture(2)]],
                               constant GainMapExtractUniforms &u [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int hx = clamp(int(gid.x) + u.dx0, 0, int(hdrTex.get_width()) - 1);
        int hy = clamp(int(gid.y) + u.dy0, 0, int(hdrTex.get_height()) - 1);
        int sx = clamp(int(gid.x) + u.dx1, 0, int(sdrTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy1, 0, int(sdrTex.get_height()) - 1);

        const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
        const float k = 0.015625f; // 1/64 standard ISO 21496-1 offset
        float3 hRGB = max(hdrTex.read(uint2(hx, hy)).rgb, 0.0f);
        float3 sRGB = max(sdrTex.read(uint2(sx, sy)).rgb, 0.0f);
        float yHDR = max(0.0f, dot(hRGB, lumaW));
        float ySDR = max(0.0f, dot(sRGB, lumaW));
        float stops = max(0.0f, log2((yHDR + k) / (ySDR + k)));
        float g = clamp(stops / max(0.1f, u.headroomEV), 0.0f, 1.0f);
        outTex.write(float4(g, g, g, 1.0f), gid);
    }
    """
}

private struct GainMapApplyUniforms {
    var strength: Float
    var contrast: Float
    var threshold: Float
    var minStops: Float
    var maxStops: Float
    var showMask: UInt32
    var hasCurve: UInt32
    var gainIsPerceptual: UInt32
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
}

private final class GainMapApplyKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "applyGainMap") else { return nil }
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
              let sdrTex = inputs[0].metalTexture,
              let gainTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder(),
              let gm = arguments?["params"] as? GainMapParams else { return }

        let hasCurve = gm.curve != CurvePoint.identity
        let f = hasCurve ? Grading.spline(gm.curve) : nil
        var lut = [Float](repeating: 0, count: 128)
        for i in 0..<128 {
            let x = Double(i) / 127.0
            lut[i] = Float(min(1.0, max(0.0, f?(x) ?? x)))
        }

        var u = GainMapApplyUniforms(
            strength: Float(gm.strength),
            contrast: Float(gm.contrast),
            threshold: Float(gm.threshold),
            minStops: arguments?["minStops"] as? Float ?? 0.0,
            maxStops: arguments?["maxStops"] as? Float ?? 2.0,
            showMask: (arguments?["showMask"] as? Bool ?? false) ? 1 : 0,
            hasCurve: hasCurve ? 1 : 0,
            gainIsPerceptual: (arguments?["gainIsPerceptual"] as? Bool ?? false) ? 1 : 0,
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(sdrTex, index: 0)
        enc.setTexture(gainTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<GainMapApplyUniforms>.stride, index: 0)
        lut.withUnsafeBytes { buf in
            if let ptr = buf.baseAddress {
                enc.setBytes(ptr, length: buf.count, index: 1)
            }
        }

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct GainMapApplyUniforms {
        float strength;
        float contrast;
        float threshold;
        float minStops;
        float maxStops;
        uint showMask;
        uint hasCurve;
        uint gainIsPerceptual;
        int dx0;
        int dy0;
        int dx1;
        int dy1;
    };

    inline float perceptualToLin1(float y) {
        float ay = clamp(y, 0.0f, 1.0f);
        return ay <= 0.04045f ? ay / 12.92f : pow((ay + 0.055f) / 1.055f, 2.4f);
    }

    inline float linToPerceptual1(float x) {
        float ax = clamp(x, 0.0f, 1.0f);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    kernel void applyGainMap(texture2d<float, access::read> sdrTex [[texture(0)]],
                             texture2d<float, access::read> gainTex [[texture(1)]],
                             texture2d<float, access::write> outTex [[texture(2)]],
                             constant GainMapApplyUniforms &u [[buffer(0)]],
                             constant float *lut [[buffer(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx0, 0, int(sdrTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy0, 0, int(sdrTex.get_height()) - 1);
        int gx = clamp(int(gid.x) + u.dx1, 0, int(gainTex.get_width()) - 1);
        int gy = clamp(int(gid.y) + u.dy1, 0, int(gainTex.get_height()) - 1);

        float4 sdrPx = sdrTex.read(uint2(sx, sy));
        float gRaw = clamp(gainTex.read(uint2(gx, gy)).r, 0.0f, 1.0f);
        // Apple ISO Gain Map CGImage is gamma-tagged so CoreImage linearizes it into workingSpace;
        // recover its normalized [0, 1] code value before shaping.
        float g = (u.gainIsPerceptual != 0u) ? linToPerceptual1(gRaw) : gRaw;

        if (u.threshold > 0.0001f) {
            g = clamp((g - u.threshold) / max(1e-4f, 1.0f - u.threshold), 0.0f, 1.0f);
        }
        if (u.contrast > 0.0001f) {
            // Positive contrast: symmetric S-curve around 0.5 darkens lows & sharpens highlight peaks.
            float k = exp2(u.contrast * 2.0f);
            if (g < 0.5f) {
                g = 0.5f * pow(max(0.0f, 2.0f * g), k);
            } else {
                g = 1.0f - 0.5f * pow(max(0.0f, 2.0f * (1.0f - g)), k);
            }
        } else if (u.contrast < -0.0001f) {
            // Negative contrast: broaden the Gain Map smoothly into the SDR layer's luminance
            // structure (instead of lifting flat black into flat grey), revealing SDR tonal detail
            // in clouds/midtones while keeping deep shadows anchored near 0.
            const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
            float ySDR = max(0.0f, dot(max(sdrPx.rgb, 0.0f), lumaW));
            float lSDR = linToPerceptual1(ySDR);
            float sdrDetail = pow(clamp(lSDR, 0.0f, 1.0f), 1.35f);
            float t = clamp(-u.contrast, 0.0f, 1.0f);
            g = clamp(mix(g, sdrDetail, 0.65f * t), 0.0f, 1.0f);
        }
        if (u.hasCurve != 0u) {
            float f = clamp(g, 0.0f, 1.0f) * 127.0f;
            int i0 = clamp(int(floor(f)), 0, 126);
            float t = f - float(i0);
            g = clamp(mix(lut[i0], lut[i0 + 1], t), 0.0f, 1.0f);
        }

        float rangeStops = max(0.05f, u.maxStops - u.minStops);
        float rawStops = (u.minStops + g * rangeStops) * smoothstep(0.0f, 0.015f, g + (u.minStops > 0.0f && u.threshold <= 0.0001f && u.contrast <= 0.0001f ? 0.02f : 0.0f));
        float effStops = clamp(rawStops * max(0.0f, u.strength), 0.0f, 4.0f);

        if (u.showMask != 0u) {
            float v = clamp(g * max(0.0f, u.strength), 0.0f, 1.0f);
            float linV = perceptualToLin1(v);
            outTex.write(float4(linV, linV, linV, 1.0f), gid);
            return;
        }

        const float k = 0.00001f;
        float gainLinear = exp2(effStops);
        float3 hdrOut = max(float3(0.0f), (max(sdrPx.rgb, 0.0f) + k) * gainLinear - k);
        outTex.write(float4(hdrOut, sdrPx.a), gid);
    }
    """
}

private struct HealUniforms {
    var spotCount: Int32
    var imgW: Float
    var imgH: Float
    var outOriginX: Float
    var outOriginY: Float
    var inOriginX: Float
    var inOriginY: Float
    var pad0: Int32 = 0
}

private struct GPUHealSpot {
    var target: SIMD2<Float>
    var source: SIMD2<Float>
    var radius: Float
    var feather: Float
    var opacity: Float
    var mode: UInt32 // 0 = heal (Poisson disk), 1 = clone
}

private final class HealKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "healSpots") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        (arguments?["extent"] as? CGRect) ?? outputRect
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
              let spots = arguments?["spots"] as? [HealSpot],
              !spots.isEmpty else { return }

        let full = (arguments?["extent"] as? CGRect) ?? output.region
        let w = Float(max(1, full.width))
        let h = Float(max(1, full.height))
        let longEdge = max(w, h)

        let gpuSpots: [GPUHealSpot] = spots.map { s in
            GPUHealSpot(
                target: SIMD2(Float(s.target.x) * w, Float(s.target.y) * h),
                source: SIMD2(Float(s.source.x) * w, Float(s.source.y) * h),
                radius: max(1.5, Float(s.radius) * longEdge),
                feather: Float(min(0.98, max(0.02, s.feather))),
                opacity: Float(min(1.0, max(0.0, s.opacity))),
                mode: s.mode == .clone ? 1 : 0
            )
        }

        var u = HealUniforms(
            spotCount: Int32(gpuSpots.count),
            imgW: w,
            imgH: h,
            outOriginX: Float(output.region.minX - full.minX),
            outOriginY: Float(full.maxY - output.region.maxY),
            inOriginX: Float(inp.region.minX - full.minX),
            inOriginY: Float(full.maxY - inp.region.maxY)
        )

        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<HealUniforms>.stride, index: 0)
        gpuSpots.withUnsafeBytes { buf in
            if let ptr = buf.baseAddress {
                enc.setBytes(ptr, length: buf.count, index: 1)
            }
        }

        let ow = outTex.width, oh = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((ow + 15) / 16) * 16, height: ((oh + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct HealUniforms {
        int spotCount;
        float imgW;
        float imgH;
        float outOriginX;
        float outOriginY;
        float inOriginX;
        float inOriginY;
        int pad0;
    };

    struct GPUHealSpot {
        float2 target;
        float2 source;
        float radius;
        float feather;
        float opacity;
        uint mode;
    };

    inline float3 sampleBilinear(texture2d<float, access::read> tex, float2 coord) {
        int maxX = int(tex.get_width()) - 1;
        int maxY = int(tex.get_height()) - 1;
        float2 c = clamp(coord - 0.5f, float2(0.0f), float2(float(maxX), float(maxY)));
        int x0 = int(floor(c.x)), y0 = int(floor(c.y));
        int x1 = min(x0 + 1, maxX), y1 = min(y0 + 1, maxY);
        float fx = c.x - float(x0), fy = c.y - float(y0);
        float3 c00 = tex.read(uint2(x0, y0)).rgb;
        float3 c10 = tex.read(uint2(x1, y0)).rgb;
        float3 c01 = tex.read(uint2(x0, y1)).rgb;
        float3 c11 = tex.read(uint2(x1, y1)).rgb;
        return mix(mix(c00, c10, fx), mix(c01, c11, fx), fy);
    }

    kernel void healSpots(texture2d<float, access::read> inTex [[texture(0)]],
                          texture2d<float, access::write> outTex [[texture(1)]],
                          constant HealUniforms &u [[buffer(0)]],
                          constant GPUHealSpot *spots [[buffer(1)]],
                          uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;

        float2 p = float2(u.outOriginX + float(gid.x) + 0.5f,
                          u.outOriginY + float(gid.y) + 0.5f);
        float2 inOrigin = float2(u.inOriginX, u.inOriginY);
        float2 curCoord = clamp(p - inOrigin - 0.5f, float2(0.0f),
                                float2(float(inTex.get_width() - 1), float(inTex.get_height() - 1)));
        float4 basePx = inTex.read(uint2(int(round(curCoord.x)), int(round(curCoord.y))));
        float3 rgb = basePx.rgb;

        for (int i = 0; i < u.spotCount; ++i) {
            GPUHealSpot s = spots[i];
            float2 dVec = p - s.target;
            float dist = length(dVec);
            // Keep a solid core inside the brush circle so 100% feather still removes the dust completely,
            // and extend the soft feather transition outward beyond the core.
            float innerR = s.radius * (1.0f - 0.25f * s.feather);
            float outerR = s.radius * (1.0f + 0.65f * s.feather);
            if (dist >= outerR) continue;

            float alpha = (1.0f - smoothstep(innerR, outerR, dist)) * s.opacity;
            if (alpha <= 1e-4f) continue;

            // Snap source-to-target translation to integer pixels so 1:1 sensor grain & high-frequency
            // texture transfer without bilinear softening (which would show as a smooth dark patch in Visualize Spots).
            float2 shift = round(s.source - s.target);
            int2 srcInt = clamp(int2(int(round(curCoord.x + shift.x)), int(round(curCoord.y + shift.y))),
                                int2(0), int2(int(inTex.get_width()) - 1, int(inTex.get_height()) - 1));
            float3 srcCol = inTex.read(uint2(srcInt)).rgb;

            float3 healed = srcCol;
            if (s.mode == 0u) {
                // Analytical Poisson integral formula for a disk (16 boundary samples, 2-ring denoised):
                // samples outside `outerR` so dust halo never contaminates the harmonic membrane.
                float ringR1 = outerR * 1.04f;
                float ringR2 = outerR * 1.14f;
                float r2 = dist * dist;
                float R2 = ringR1 * ringR1;
                float numFactor = max(1e-3f, R2 - r2);
                float3 sumDelta = float3(0.0f);
                float sumW = 0.0f;
                const int N = 16;
                for (int k = 0; k < N; ++k) {
                    float ang = float(k) * (2.0f * M_PI_F / float(N));
                    float2 uDir = float2(cos(ang), sin(ang));
                    float2 bk1 = s.target + uDir * ringR1;
                    float2 bk2 = s.target + uDir * ringR2;
                    float2 sk1 = s.source + uDir * ringR1;
                    float2 sk2 = s.source + uDir * ringR2;
                    float3 bCol = 0.5f * (sampleBilinear(inTex, bk1 - inOrigin) + sampleBilinear(inTex, bk2 - inOrigin));
                    float3 sCol = 0.5f * (sampleBilinear(inTex, sk1 - inOrigin) + sampleBilinear(inTex, sk2 - inOrigin));
                    float3 diff = bCol - sCol;
                    float2 bp = bk1 - p;
                    float w = numFactor / max(1e-2f, dot(bp, bp));
                    sumDelta += w * diff;
                    sumW += w;
                }
                healed = max(float3(0.0f), srcCol + sumDelta / max(1e-5f, sumW));
            }
            if (alpha > 0.01f && alpha < 0.99f) {
                // Variance-preserving frequency-separated feather blend:
                // linear alpha-blending two noisy patches drops noise std-dev by 1/sqrt(2) at alpha=0.5,
                // leaving a faint smooth ring in Visualize Spots. Preserving high-frequency variance eliminates it.
                int maxX = int(inTex.get_width()) - 1;
                int maxY = int(inTex.get_height()) - 1;
                int2 cInt = int2(int(round(curCoord.x)), int(round(curCoord.y)));
                float3 lowX = 0.25f * (
                    inTex.read(uint2(clamp(cInt + int2( 2, 0), int2(0), int2(maxX, maxY)))).rgb +
                    inTex.read(uint2(clamp(cInt + int2(-2, 0), int2(0), int2(maxX, maxY)))).rgb +
                    inTex.read(uint2(clamp(cInt + int2( 0, 2), int2(0), int2(maxX, maxY)))).rgb +
                    inTex.read(uint2(clamp(cInt + int2( 0,-2), int2(0), int2(maxX, maxY)))).rgb
                );
                float3 lowSrc = 0.25f * (
                    inTex.read(uint2(clamp(srcInt + int2( 2, 0), int2(0), int2(maxX, maxY)))).rgb +
                    inTex.read(uint2(clamp(srcInt + int2(-2, 0), int2(0), int2(maxX, maxY)))).rgb +
                    inTex.read(uint2(clamp(srcInt + int2( 0, 2), int2(0), int2(maxX, maxY)))).rgb +
                    inTex.read(uint2(clamp(srcInt + int2( 0,-2), int2(0), int2(maxX, maxY)))).rgb
                );
                float3 lowY = lowSrc + (healed - srcCol);
                float3 highX = rgb - lowX;
                float3 highY = healed - lowY;
                float invNorm = rsqrt(max(0.5f, (1.0f - alpha) * (1.0f - alpha) + alpha * alpha));
                rgb = max(float3(0.0f), mix(lowX, lowY, alpha) + mix(highX, highY, alpha) * invNorm);
            } else {
                rgb = mix(rgb, healed, alpha);
            }
        }

        outTex.write(float4(rgb, basePx.a), gid);
    }
    """
}

private struct SpotVizUniforms {
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
}

private final class SpotVizKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "spotViz") else { return nil }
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
              let in0 = inputs[0].metalTexture,
              let in1 = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = SpotVizUniforms(
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(in0, index: 0)
        enc.setTexture(in1, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<SpotVizUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SpotVizUniforms {
        int dx0; int dy0; int dx1; int dy1;
    };

    inline float linToPerc(float x) {
        float ax = max(0.0f, x);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    kernel void spotViz(texture2d<float, access::read> origTex [[texture(0)]],
                        texture2d<float, access::read> blurTex [[texture(1)]],
                        texture2d<float, access::write> outTex [[texture(2)]],
                        constant SpotVizUniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int x0 = clamp(int(gid.x) + u.dx0, 0, int(origTex.get_width()) - 1);
        int y0 = clamp(int(gid.y) + u.dy0, 0, int(origTex.get_height()) - 1);
        int x1 = clamp(int(gid.x) + u.dx1, 0, int(blurTex.get_width()) - 1);
        int y1 = clamp(int(gid.y) + u.dy1, 0, int(blurTex.get_height()) - 1);
        const float3 lumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);
        float yA = linToPerc(dot(max(origTex.read(uint2(x0, y0)).rgb, 0.0f), lumaW));
        float yB = linToPerc(dot(max(blurTex.read(uint2(x1, y1)).rgb, 0.0f), lumaW));
        float edge = clamp(fabs(yA - yB) * 18.0f, 0.0f, 1.0f);
        float lin = edge <= 0.04045f ? edge / 12.92f : pow((edge + 0.055f) / 1.055f, 2.4f);
        outTex.write(float4(lin, lin, lin, 1.0f), gid);
    }
    """
}
