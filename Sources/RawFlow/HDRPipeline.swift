import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import simd

struct EmbeddedGainMap: @unchecked Sendable {
    let image: CIImage
    let minStops: Float
    let maxStops: Float
    let gamma: Float
    let baseOffset: Float
    let alternateOffset: Float
    let alternateHeadroom: Float
}

/// GPU HDR grading kernel (Metal compute via `CIImageProcessorKernel`),
/// SDR tone-mapping helpers, and live display EDR headroom queries.
enum HDRPipeline {
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()
    static let workingSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    /// Shared non-caching Metal `CIContext` for auxiliary SDR tone-mapping, thumbnail downscaling,
    /// and smart mask evaluation, avoiding duplicate Metal command queues and intermediate pools.
    static let sharedNonCachingContext: CIContext = {
        let opts: [CIContextOption: Any] = [
            .workingColorSpace: workingSpace,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
        ]
        if let dev = device {
            return CIContext(mtlDevice: dev, options: opts)
        }
        return CIContext(options: opts)
    }()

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
    static func lumaHDRBoost(_ img: CIImage, ev: Float, extraHighlightEV: Float = 0, headroomEV: Float = 2.0) -> CIImage {
        guard abs(ev) > 0.0001 || extraHighlightEV > 0.0001 else { return img }
        if let res = try? HDRLumaBoostKernel.apply(
            withExtent: img.extent,
            inputs: [img],
            arguments: ["ev": ev, "extraHighlightEV": extraHighlightEV, "headroomEV": headroomEV]
        ) {
            return res
        }
        return img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
    }

    /// Removes purple/magenta and green axial chromatic aberration along high-contrast edges
    /// within configurable perceptual hue ranges using resolution-adaptive morphological
    /// edge detection and perceptual-space luminance-preserving chroma desaturation
    /// (zero sky halos, preserving blue sky, flat subjects, and HDR peaks).
    static func defringe(_ img: CIImage, purple: Double, green: Double, radius: Double,
                         purpleHue: (Double, Double) = (225, 350),
                         greenHue: (Double, Double) = (75, 175)) -> CIImage {
        guard purple > 0.001 || green > 0.001 else { return img }
        let e = img.extent
        let longEdge = max(e.width, e.height)
        let resScale = max(1.0, longEdge / 2000.0)
        // High-pass dark-edge detector (localAvg - cL > 0): strictly zero on open sky
        // (eliminating outer watermark rings) while catching even 1-2px wispy backlit twigs.
        let morphRadius = Float(max(2.0, min(18.0, (1.5 + min(1.0, max(0.0, radius)) * 5.5) * resScale)))
        let avgSigma = Double(max(2.0, morphRadius * 0.85))
        let sampleRadius = max(2, min(12, Int((morphRadius * 0.8).rounded())))
        let pLo = min(purpleHue.0, purpleHue.1), pHi = max(purpleHue.0, purpleHue.1)
        let gLo = min(greenHue.0, greenHue.1), gHi = max(greenHue.0, greenHue.1)

        guard let lumaImg = try? DefringeLumaKernel.apply(withExtent: e, inputs: [img], arguments: [:]) else {
            return img
        }
        let clampedLuma = lumaImg.clampedToExtent()
        let maxFilter = CIFilter.morphologyMaximum()
        maxFilter.inputImage = clampedLuma
        maxFilter.radius = morphRadius
        guard let rawMax = maxFilter.outputImage?.cropped(to: e) else {
            return img
        }
        let lumaMax = rawMax.clampedToExtent().applyingGaussianBlur(sigma: Double(max(1.0, morphRadius * 0.25))).cropped(to: e)
        let lumaAvg = clampedLuma.applyingGaussianBlur(sigma: avgSigma).cropped(to: e)

        let args: [String: Any] = [
            "purple": Float(min(1.0, max(0.0, purple))),
            "green": Float(min(1.0, max(0.0, green))),
            "pLo": Float(pLo),
            "pHi": Float(pHi),
            "gLo": Float(gLo),
            "gHi": Float(gHi),
            "radiusPx": sampleRadius,
        ]
        if let res = try? DefringeKernel.apply(
            withExtent: e,
            inputs: [img.clampedToExtent(), lumaMax, lumaAvg],
            arguments: args
        ) {
            return res
        }
        return img
    }

    /// Applies Lensfun optical correction (distortion, transverse chromatic aberration, vignetting)
    /// and manual radial R/B alignment in a single linear-space Metal pass.
    static func applyLensCorrection(_ img: CIImage, lens: LensCorrectionParams?,
                                    caRed: Double, caBlue: Double, distortion: Double = 0) -> CIImage {
        let hasCA = abs(caRed) > 1e-4 || abs(caBlue) > 1e-4 || abs(distortion) > 1e-4
        let hasLens = lens != nil && (lens!.distModel != .none || lens!.tcaModel != .none || lens!.hasVignetting)
        guard hasCA || hasLens else { return img }
        let e = img.extent
        let p = lens ?? LensCorrectionParams()
        let args: [String: Any] = [
            "params": p,
            "caRed": Float(caRed),
            "caBlue": Float(caBlue),
            "distortion": Float(distortion),
            "fullExtent": e,
        ]
        if let res = try? LensCorrectionKernel.apply(
            withExtent: e,
            inputs: [img.clampedToExtent()],
            arguments: args
        ) {
            return res
        }
        return img
    }

    /// HDR-safe perceptual-luminance unsharp mask sharpening with detail-controlled radius
    /// and micro-texture weighting (works uniformly on ARW, DNG, and SDR/HDR images).
    static func sharpen(_ img: CIImage, amount: Double, detail: Double) -> CIImage {
        let amt = min(1.0, max(0.0, amount))
        guard amt > 0.001 else { return img }
        let det = min(1.0, max(0.0, detail))
        let e = img.extent
        let scale = max(0.6, Double(max(e.width, e.height)) / 2400.0)
        // High detail uses a tighter radius (~0.8px) for crisp micro-detail; low detail (~1.7px) emphasizes broader edges.
        let sigma = (1.7 - det * 0.9) * scale
        let blurred = img.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: e)
        let args: [String: Any] = [
            "amount": Float(amt),
            "detail": Float(det),
        ]
        if let res = try? SharpenKernel.apply(
            withExtent: e,
            inputs: [img.clampedToExtent(), blurred],
            arguments: args
        ) {
            return res
        }
        return img
    }

    /// Reconstructs HDR linear Display P3 from an SDR base image and an embedded ISO 21496-1
    /// Gain Map (e.g. Apple ProRAW DNG), weighted smoothly by target `headroomEV`.
    static func applyEmbeddedISOGainMap(_ img: CIImage, gainMap gm: EmbeddedGainMap, headroomEV: Double) -> CIImage {
        let weight = Float(min(1.0, max(0.0, headroomEV / Double(max(0.05, gm.alternateHeadroom)))))
        guard weight > 0.0001 else { return img }
        let e = img.extent
        let sx = e.width / max(1, gm.image.extent.width)
        let sy = e.height / max(1, gm.image.extent.height)
        let alignedGM = gm.image
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: e.minX - gm.image.extent.minX * sx,
                                               y: e.minY - gm.image.extent.minY * sy))
            .cropped(to: e)
        if let res = try? EmbeddedISOGainMapKernel.apply(
            withExtent: e,
            inputs: [img, alignedGM],
            arguments: ["gainMap": gm, "weight": weight]
        ) {
            return res
        }
        return img
    }

    /// Extracts the normalized HDR Gain Map from `(hdr, sdr)` (or uses a pre-extracted Apple ISO Gain Map),
    /// shapes it with `GainMapParams`, and either returns the grayscale mask (`showMask == true`)
    /// or recomposites HDR from `sdr`.
    static func applyGainMap(hdr: CIImage, sdr: CIImage, params gm: GainMapParams,
                             headroomEV: Double, showMask: Bool, forceReconstruct: Bool = false,
                             appleGainMap: (image: CIImage, minStops: Double, maxStops: Double, gamma: Double)? = nil) -> CIImage {
        guard !gm.isIdentity || showMask || forceReconstruct else { return hdr }
        let effHeadroom = max(0.1, headroomEV)
        var gainImg: CIImage
        let minStops: Float
        let maxStops: Float
        let gainGamma: Float
        if let apple = appleGainMap {
            let sx = hdr.extent.width / max(1, apple.image.extent.width)
            let sy = hdr.extent.height / max(1, apple.image.extent.height)
            gainImg = apple.image
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .transformed(by: CGAffineTransform(translationX: hdr.extent.minX - apple.image.extent.minX * sx,
                                                   y: hdr.extent.minY - apple.image.extent.minY * sy))
                .cropped(to: hdr.extent)
            minStops = Float(max(-4.0, apple.minStops))
            maxStops = Float(max(apple.minStops + 0.05, apple.maxStops))
            gainGamma = Float(max(0.05, apple.gamma))
        } else {
            guard let extracted = try? GainMapExtractKernel.apply(
                withExtent: hdr.extent,
                inputs: [hdr, sdr],
                arguments: ["headroomEV": Float(effHeadroom)]
            ) else { return hdr }
            let gmScale = gm.scale.scale
            if gmScale < 0.999, hdr.extent.width > 2, hdr.extent.height > 2 {
                let tw = max(1.0, (hdr.extent.width * gmScale).rounded())
                let th = max(1.0, (hdr.extent.height * gmScale).rounded())
                let down = extracted
                    .clampedToExtent()
                    .transformed(by: CGAffineTransform(translationX: -hdr.extent.minX, y: -hdr.extent.minY))
                    .transformed(by: CGAffineTransform(scaleX: tw / hdr.extent.width, y: th / hdr.extent.height))
                    .cropped(to: CGRect(x: 0, y: 0, width: tw, height: th))
                gainImg = down
                    .clampedToExtent()
                    .transformed(by: CGAffineTransform(scaleX: hdr.extent.width / tw, y: hdr.extent.height / th))
                    .transformed(by: CGAffineTransform(translationX: hdr.extent.minX, y: hdr.extent.minY))
                    .cropped(to: hdr.extent)
            } else {
                gainImg = extracted
            }
            minStops = 0.0
            maxStops = Float(effHeadroom)
            gainGamma = 1.0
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
                "gamma": gainGamma,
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

    /// Multi-scale, resolution-adaptive "Visualize Spots" view (Lightroom-style) that suppresses
    /// pixel grain/JPEG artifacts while making both sharp small dust specks and broad out-of-focus
    /// sensor dust blobs pop cleanly against smooth skies and gradients.
    static func visualizeSpots(_ img: CIImage, sensitivity: Double = 0.70) -> CIImage {
        let e = img.extent
        let longEdge = max(e.width, e.height)
        guard longEdge >= 4 else { return img }
        let clamped = img.clampedToExtent()

        // 1. Pre-denoise fine Gaussian: suppresses single-pixel sensor grain & JPEG 8×8 ringing
        //    while keeping small f/22 dust spots crisp.
        let sFine = min(3.0, max(0.8, longEdge * 0.00075))
        let fineBlur = clamped.applyingGaussianBlur(sigma: sFine).cropped(to: e)

        // 2. Medium local background: catches small/sharp dust spots (radius ~3–14px at 2400px).
        let sMid = min(14.0, max(3.5, longEdge * 0.0040))
        let midBlur = clamped.applyingGaussianBlur(sigma: sMid).cropped(to: e)

        // 3. Wide local background (downsampled to <= 512px for O(1) GPU speed):
        //    catches large, soft out-of-focus sensor dust blobs (radius ~14–60px at 2400px)
        //    while tracking smooth sky gradients with zero false response.
        let wideBlur: CIImage
        let scale = min(1.0, 512.0 / longEdge)
        if scale < 0.999 {
            let small = clamped
                .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            let sw = max(4.0, (e.width * scale).rounded())
            let sh = max(4.0, (e.height * scale).rounded())
            let sr = CGRect(x: 0, y: 0, width: sw, height: sh)
            let sigmaSmall = max(3.0, max(sw, sh) * 0.018)
            let blurredSmall = small.cropped(to: sr)
                .clampedToExtent()
                .applyingGaussianBlur(sigma: sigmaSmall)
                .cropped(to: sr)
            let sx = e.width / max(1.0, sw)
            let sy = e.height / max(1.0, sh)
            wideBlur = blurredSmall.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy)
                    .concatenating(CGAffineTransform(translationX: e.minX, y: e.minY)))
                .cropped(to: e)
        } else {
            let sWide = max(7.0, longEdge * 0.018)
            wideBlur = clamped.applyingGaussianBlur(sigma: sWide).cropped(to: e)
        }

        let sens = Float(min(1.0, max(0.0, sensitivity)))
        if let res = try? SpotVizKernel.apply(
            withExtent: e,
            inputs: [fineBlur, midBlur, wideBlur],
            arguments: ["sensitivity": sens]
        ) {
            return res
        }
        return img
    }

    /// Camera Raw-style HDR-safe Dehaze (-1…1) using Dark Channel Prior atmospheric scattering
    /// with Fast Guided Filter edge-preserving transmission refinement.
    /// Positive values remove atmospheric haze and restore depth/contrast; negative values add mist.
    static func dehaze(_ img: CIImage, amount: Double) -> CIImage {
        let amt = Float(min(1.0, max(-1.0, amount)))
        guard abs(amt) > 0.001 else { return img }
        let e = img.extent
        let longEdge = max(e.width, e.height)
        guard longEdge >= 4 else { return img }

        // Downsample to <= 384px for fast, resolution-independent airlight & guided transmission.
        let scale = min(1.0, 384.0 / longEdge)
        let small: CIImage
        if scale < 0.999 {
            let scaled = img.clampedToExtent()
                .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                    .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
            let sw = max(4, (e.width * scale).rounded())
            let sh = max(4, (e.height * scale).rounded())
            small = scaled.cropped(to: CGRect(x: 0, y: 0, width: sw, height: sh))
        } else {
            small = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
        }
        let sr = small.extent
        let smallLong = max(sr.width, sr.height)

        // 1. Estimate global atmospheric light A via dark-channel-weighted average (pure GPU, no readback).
        guard let airWeighted = try? DehazeAirWeightKernel.apply(withExtent: sr, inputs: [small], arguments: [:]) else {
            return img
        }
        let areaAvg = CIFilter.areaAverage()
        areaAvg.inputImage = airWeighted
        areaAvg.extent = sr
        guard let air1x1 = areaAvg.outputImage else { return img }
        let airFieldSmall = air1x1.clampedToExtent().cropped(to: sr)
        let airFieldFull = air1x1.clampedToExtent().cropped(to: e)

        // 2. Normalized dark channel + local patch minimum.
        guard let darkNorm = try? DehazeDarkNormKernel.apply(withExtent: sr, inputs: [small, airFieldSmall], arguments: [:]) else {
            return img
        }
        let morph = CIFilter.morphologyMinimum()
        morph.inputImage = darkNorm.clampedToExtent()
        morph.radius = Float(max(2.0, (smallLong * 0.013).rounded()))
        guard let minDark = morph.outputImage?.cropped(to: sr) else { return img }

        // 3. Fast Guided Filter on transmission map (zero-halo edge preservation).
        guard let gtPack = try? DehazeGuidedPackKernel.apply(
            withExtent: sr,
            inputs: [darkNorm, minDark],
            arguments: ["amount": amt]
        ) else { return img }

        let sigma = Double(max(2.0, smallLong * 0.032))
        let meanPack = gtPack.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: sr)
        guard let ab = try? DehazeGuidedABKernel.apply(withExtent: sr, inputs: [meanPack], arguments: [:]) else {
            return img
        }
        let meanABSmall = ab.clampedToExtent().applyingGaussianBlur(sigma: sigma).cropped(to: sr)

        // Upscale smooth (meanA, meanB) coefficients back to full resolution.
        let sx = e.width / max(1.0, sr.width)
        let sy = e.height / max(1.0, sr.height)
        let meanABFull = meanABSmall.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy)
                .concatenating(CGAffineTransform(translationX: e.minX, y: e.minY)))
            .cropped(to: e)

        // 4. Full-resolution atmospheric scattering recovery / veil synthesis (HDR-safe).
        if let res = try? DehazeApplyKernel.apply(
            withExtent: e,
            inputs: [img, meanABFull, airFieldFull],
            arguments: ["amount": amt]
        ) {
            return res
        }
        return img
    }

    /// Camera Raw-style HDR-safe Texture (-1…1, micro-detail band-pass) and Clarity (-1…1,
    /// midtone local contrast) with edge-aware halo suppression.
    static func textureClarity(_ img: CIImage, texture: Double, clarity: Double) -> CIImage {
        let tex = Float(min(1.0, max(-1.0, texture)))
        let clar = Float(min(1.0, max(-1.0, clarity)))
        guard abs(tex) > 0.001 || abs(clar) > 0.001 else { return img }
        let e = img.extent
        let longEdge = max(e.width, e.height)
        guard longEdge >= 4 else { return img }

        let clamped = img.clampedToExtent()
        // Texture band: fine vs medium Gaussian on perceptual luminance (resolution-relative)
        let fineBlur: CIImage
        let medBlur: CIImage
        if abs(tex) > 0.001 {
            let sFine = min(4.5, max(1.0, longEdge * 0.0012))
            let sMed = min(14.0, max(3.5, longEdge * 0.0045))
            fineBlur = clamped.applyingGaussianBlur(sigma: sFine).cropped(to: e)
            medBlur = clamped.applyingGaussianBlur(sigma: sMed).cropped(to: e)
        } else {
            fineBlur = img
            medBlur = img
        }

        // Clarity band: broad local contrast Gaussian (computed at downsampled scale for O(1) speed on huge exports)
        let clarBlur: CIImage
        if abs(clar) > 0.001 {
            let scale = min(1.0, 512.0 / longEdge)
            if scale < 0.999 {
                let small = clamped
                    .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                        .concatenating(CGAffineTransform(scaleX: scale, y: scale)))
                let sw = max(4, (e.width * scale).rounded())
                let sh = max(4, (e.height * scale).rounded())
                let sr = CGRect(x: 0, y: 0, width: sw, height: sh)
                let sigmaSmall = max(4.0, max(sw, sh) * 0.035)
                let blurredSmall = small.cropped(to: sr)
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: sigmaSmall)
                    .cropped(to: sr)
                let sx = e.width / max(1.0, sw)
                let sy = e.height / max(1.0, sh)
                clarBlur = blurredSmall.clampedToExtent()
                    .transformed(by: CGAffineTransform(scaleX: sx, y: sy)
                        .concatenating(CGAffineTransform(translationX: e.minX, y: e.minY)))
                    .cropped(to: e)
            } else {
                let sigma = min(80.0, max(10.0, longEdge * 0.035))
                clarBlur = clamped.applyingGaussianBlur(sigma: sigma).cropped(to: e)
            }
        } else {
            clarBlur = img
        }

        if let res = try? TextureClarityKernel.apply(
            withExtent: e,
            inputs: [img, fineBlur, medBlur, clarBlur],
            arguments: ["texture": tex, "clarity": clar]
        ) {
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
    var extraHighlightEV: Float
    var headroomEV: Float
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
            extraHighlightEV: arguments?["extraHighlightEV"] as? Float ?? 0.0,
            headroomEV: arguments?["headroomEV"] as? Float ?? 2.0,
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
        float extraHighlightEV;
        float headroomEV;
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
        float totalEV = u.ev * evScale;
        if (u.extraHighlightEV > 0.0001f) {
            // Broad perceptual-luminance ramp matching iPhone ProRAW's empirical gain curve:
            // keeps shadows anchored, gives blue sky a gentle gradient, and lifts clouds/snow
            // smoothly without local contrast exaggeration or harsh cloud edges.
            float L = pow(max(luma, 0.0f), 0.42f);
            float hiRamp = smoothstep(0.42f, 0.96f, L);
            totalEV += u.extraHighlightEV * hiRamp;
        }
        rgb *= exp2(totalEV);

        if (u.extraHighlightEV > 0.0001f) {
            float ceiling = exp2(clamp(u.headroomEV, 0.0f, 4.0f));
            float peak = max(rgb.r, max(rgb.g, rgb.b));
            float knee = 0.82f * ceiling;
            if (peak > knee && peak > 1e-5f) {
                float span = max(1e-4f, ceiling - knee);
                float compressed = knee + span * tanh((peak - knee) / span);
                rgb *= (compressed / peak);
            }
        }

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
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
    var dx2: Int32
    var dy2: Int32
    var pad0: Int32 = 0
}

private final class DefringeLumaKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "defringeLuma") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inp = inputs?.first,
              let inTex = inp.metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var offset = SIMD2<Int32>(
            Int32((output.region.minX - inp.region.minX).rounded()),
            Int32((inp.region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&offset, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void defringeLuma(texture2d<float, access::read> inTex [[texture(0)]],
                             texture2d<float, access::write> outTex [[texture(1)]],
                             constant int2 &offset [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int2 maxC = int2(int(inTex.get_width()) - 1, int(inTex.get_height()) - 1);
        int2 sc = clamp(int2(gid) + offset, int2(0), maxC);
        float3 rgb = max(inTex.read(uint2(sc)).rgb, float3(0.0f));
        float y = dot(rgb, float3(0.2289746f, 0.6917385f, 0.0792869f));
        float l = log2(1.0f + max(0.0f, y) * 4.0f);
        outTex.write(float4(l, l, l, 1.0f), gid);
    }
    """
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
        if input == 0 {
            let r = CGFloat(arguments?["radiusPx"] as? Int ?? 4)
            return outputRect.insetBy(dx: -r, dy: -r)
        }
        return outputRect
    }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inputs, inputs.count >= 3,
              let inTex = inputs[0].metalTexture,
              let maxTex = inputs[1].metalTexture,
              let minTex = inputs[2].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        let purple = arguments?["purple"] as? Float ?? 0
        let green = arguments?["green"] as? Float ?? 0
        let pLo = arguments?["pLo"] as? Float ?? 225
        let pHi = arguments?["pHi"] as? Float ?? 350
        let gLo = arguments?["gLo"] as? Float ?? 75
        let gHi = arguments?["gHi"] as? Float ?? 175
        let radius = Int32(arguments?["radiusPx"] as? Int ?? 6)

        var uniforms = DefringeUniforms(
            purple: purple, green: green, pLo: pLo, pHi: pHi, gLo: gLo, gHi: gHi, radius: radius,
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded()),
            dx2: Int32((output.region.minX - inputs[2].region.minX).rounded()),
            dy2: Int32((inputs[2].region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(maxTex, index: 1)
        enc.setTexture(minTex, index: 2)
        enc.setTexture(outTex, index: 3)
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
        int dx0; int dy0;
        int dx1; int dy1;
        int dx2; int dy2;
        int pad0;
    };

    constant float3 kLumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);

    inline float logLuma(float3 rgb) {
        float y = max(0.0f, dot(max(rgb, 0.0f), kLumaW));
        return log2(1.0f + y * 4.0f);
    }

    inline float linToPerc(float x) {
        float ax = clamp(x, 0.0f, 1.0f);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    inline void perceptualHS(float3 rgb, thread float &outH, thread float &outS) {
        float3 pos = max(rgb, float3(0.0f));
        float hdrScale = max(1.0f, max(pos.r, max(pos.g, pos.b)));
        float3 norm = pos / hdrScale;
        float3 p = float3(linToPerc(norm.r), linToPerc(norm.g), linToPerc(norm.b));
        float mx = max(p.r, max(p.g, p.b));
        float mn = min(p.r, min(p.g, p.b));
        float delta = mx - mn;
        outS = mx > 1e-5f ? (delta / mx) : 0.0f;
        float h = 0.0f;
        if (delta > 1e-6f) {
            if (mx == p.r) h = fmod((p.g - p.b) / delta, 6.0f);
            else if (mx == p.g) h = (p.b - p.r) / delta + 2.0f;
            else h = (p.r - p.g) / delta + 4.0f;
            h *= 60.0f;
            if (h < 0.0f) h += 360.0f;
        }
        outH = h;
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

    inline float percToLin(float u) {
        float au = max(0.0f, u);
        return au <= 0.04045f ? au / 12.92f : pow((au + 0.055f) / 1.055f, 2.4f);
    }

    inline float fringeScore(float3 rgb, constant DefringeUniforms &u, thread float &outH, thread float &outS, thread bool &isPurple) {
        perceptualHS(rgb, outH, outS);
        if (outS < 0.04f) return 0.0f;
        float pBell = u.purple > 0.001f ? (hueRangeMask(outH, u.pLo, u.pHi, 18.0f) * u.purple) : 0.0f;
        float gBell = u.green  > 0.001f ? (hueRangeMask(outH, u.gLo, u.gHi, 18.0f) * u.green)  : 0.0f;
        isPurple = (pBell >= gBell);
        return max(pBell, gBell) * smoothstep(0.03f, 0.11f, outS);
    }

    kernel void defringe(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::read> maxTex [[texture(1)]],
        texture2d<float, access::read> minTex [[texture(2)]],
        texture2d<float, access::write> outTex [[texture(3)]],
        constant DefringeUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int2 maxCoord0 = int2(int(inTex.get_width()) - 1, int(inTex.get_height()) - 1);
        int2 cCoord = clamp(int2(int(gid.x) + u.dx0, int(gid.y) + u.dy0), int2(0), maxCoord0);
        float4 px = inTex.read(uint2(cCoord));
        float3 rgb = px.rgb;

        float h = 0.0f, sat = 0.0f;
        bool isPurple = true;
        float chromaMask = fringeScore(rgb, u, h, sat, isPurple);
        if (chromaMask < 1e-4f) {
            outTex.write(px, gid);
            return;
        }

        int2 maxCoord1 = int2(int(maxTex.get_width()) - 1, int(maxTex.get_height()) - 1);
        int2 maxCoord2 = int2(int(minTex.get_width()) - 1, int(minTex.get_height()) - 1);
        float lMax = maxTex.read(uint2(clamp(int2(int(gid.x) + u.dx1, int(gid.y) + u.dy1), int2(0), maxCoord1))).r;
        float lAvg = minTex.read(uint2(clamp(int2(int(gid.x) + u.dx2, int(gid.y) + u.dy2), int2(0), maxCoord2))).r;

        float3 pos = max(rgb, float3(0.0f));
        float cL = logLuma(rgb);
        // Same-metric (lMax - cL): strictly 0 on open blue/lavender sky (no outer watermark ring)
        // and 0 on flat purple objects, while strongly positive on all fringe pixels & thin twigs.
        float belowPeak = smoothstep(0.14f, 0.48f, lMax - cL);
        float highlightNearby = smoothstep(0.32f, 0.70f, lMax);
        // Extra guard against bright sky pixels sitting next to a dark tree (cL > lAvg near lMax).
        float skySideGuard = 1.0f - smoothstep(0.04f, 0.18f, cL - lAvg) * (1.0f - smoothstep(0.08f, 0.28f, lMax - cL));
        // Protect bright cloud-to-blue-sky transitions (bright blue sky where cL > 1.25 and hue in 195°…248°).
        float isBrightSky = (h >= 195.0f && h < 248.0f)
            ? smoothstep(1.15f, 1.45f, cL) * (1.0f - smoothstep(235.0f, 248.0f, h))
            : 0.0f;
        float cloudGuard = mix(1.0f, smoothstep(0.28f, 0.55f, lAvg - cL), isBrightSky);

        float strength = clamp(chromaMask * belowPeak * highlightNearby * skySideGuard * cloudGuard, 0.0f, 1.0f);
        if (strength < 1e-4f) {
            outTex.write(px, gid);
            return;
        }

        // Recover true interior subject color from nearby UNAFFECTED darker/same-luma pixels
        // (e.g. green pine needles or dark bark inside the branch, never brighter sky).
        int r = max(2, u.radius);
        int r2 = max(1, r / 2);
        const int2 offsets[12] = {
            int2( r,  0), int2(-r,  0), int2( 0,  r), int2( 0, -r),
            int2( r,  r), int2(-r,  r), int2( r, -r), int2(-r, -r),
            int2( r2, 0), int2(-r2, 0), int2( 0, r2), int2( 0, -r2)
        };
        float3 interiorRatioSum = float3(0.0f);
        float wSum = 0.0f;
        for (int i = 0; i < 12; ++i) {
            int2 sc = clamp(cCoord + offsets[i], int2(0), maxCoord0);
            float3 nRGB = max(inTex.read(uint2(sc)).rgb, float3(0.0f));
            float nY = dot(nRGB, kLumaW);
            if (nY < 1e-4f) continue;
            float nL = log2(1.0f + nY * 4.0f);
            // Strictly interior (same or darker than current pixel, never sky)
            if (nL > cL + 0.05f) continue;
            float nH = 0.0f, nS = 0.0f;
            bool nP = false;
            float nFringe = fringeScore(nRGB, u, nH, nS, nP);
            if (nFringe > 0.12f) continue;
            // Reject any residual blue/purple sky-like tint when defringing purple
            if (isPurple && nS > 0.06f && (nH >= 195.0f || nH <= 15.0f)) continue;
            if (!isPurple && nS > 0.06f && (nH >= 40.0f && nH <= 200.0f)) continue;
            float w = exp(-fabs(nL - cL) * 2.5f);
            interiorRatioSum += (nRGB / nY) * w;
            wSum += w;
        }

        // Base neutral target in perceptual space (eliminates visual purple completely)
        float hdrScale = max(1.0f, max(pos.r, max(pos.g, pos.b)));
        float3 norm = pos / hdrScale;
        float3 perc = float3(linToPerc(norm.r), linToPerc(norm.g), linToPerc(norm.b));
        float percY = dot(perc, kLumaW);
        float3 desatPerc = mix(perc, float3(percY), strength);
        float3 desatLin = float3(percToLin(desatPerc.r), percToLin(desatPerc.g), percToLin(desatPerc.b)) * hdrScale;

        // Preserve exact luminance (with gentle recovery of interior subject hue when clean interior pixels exist)
        float origY = dot(pos, kLumaW);
        float newY = dot(desatLin, kLumaW);
        float3 neutralOut = newY > 1e-5f ? (desatLin * (origY / newY)) : float3(origY);

        float3 targetOut = neutralOut;
        if (wSum > 0.15f) {
            float3 avgRatio = interiorRatioSum / wSum;
            float rNorm = dot(avgRatio, kLumaW);
            if (rNorm > 1e-4f) {
                float3 interiorTint = clamp(avgRatio / rNorm, float3(0.45f), float3(1.65f));
                float blendInterior = clamp(wSum * 0.5f, 0.0f, 0.75f) * strength;
                targetOut = mix(neutralOut, interiorTint * origY, blendInterior);
            }
        }
        outTex.write(float4(targetOut, px.a), gid);
    }
    """
}

private struct EmbeddedISOGainMapUniforms {
    var minStops: Float
    var maxStops: Float
    var gamma: Float
    var baseOffset: Float
    var alternateOffset: Float
    var weight: Float
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
}

private final class EmbeddedISOGainMapKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "applyEmbeddedISOGainMap") else { return nil }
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
              let gmTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder(),
              let gm = arguments?["gainMap"] as? EmbeddedGainMap else { return }

        var u = EmbeddedISOGainMapUniforms(
            minStops: gm.minStops,
            maxStops: gm.maxStops,
            gamma: gm.gamma,
            baseOffset: gm.baseOffset,
            alternateOffset: gm.alternateOffset,
            weight: arguments?["weight"] as? Float ?? 1.0,
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(sdrTex, index: 0)
        enc.setTexture(gmTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<EmbeddedISOGainMapUniforms>.stride, index: 0)
        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct EmbeddedISOGainMapUniforms {
        float minStops;
        float maxStops;
        float gamma;
        float baseOffset;
        float alternateOffset;
        float weight;
        int dx0;
        int dy0;
        int dx1;
        int dy1;
    };

    kernel void applyEmbeddedISOGainMap(texture2d<float, access::read> sdrTex [[texture(0)]],
                                        texture2d<float, access::read> gmTex [[texture(1)]],
                                        texture2d<float, access::write> outTex [[texture(2)]],
                                        constant EmbeddedISOGainMapUniforms &u [[buffer(0)]],
                                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx0, 0, int(sdrTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy0, 0, int(sdrTex.get_height()) - 1);
        int gx = clamp(int(gid.x) + u.dx1, 0, int(gmTex.get_width()) - 1);
        int gy = clamp(int(gid.y) + u.dy1, 0, int(gmTex.get_height()) - 1);

        float4 px = sdrTex.read(uint2(sx, sy));
        float g = clamp(gmTex.read(uint2(gx, gy)).r, 0.0f, 1.0f);
        float gGamma = pow(g, 1.0f / max(0.05f, u.gamma));
        float logGain = u.minStops + (u.maxStops - u.minStops) * gGamma;
        float gain = exp2(logGain * clamp(u.weight, 0.0f, 1.0f));
        float altOff = mix(u.baseOffset, u.alternateOffset, clamp(u.weight, 0.0f, 1.0f));
        float3 hdr = (px.rgb + u.baseOffset) * gain - altOff;
        outTex.write(float4(hdr, px.a), gid);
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
    var gamma: Float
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
            gamma: arguments?["gamma"] as? Float ?? 1.0,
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
        float gamma;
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

        float gGamma = pow(clamp(g, 0.0f, 1.0f), 1.0f / max(0.05f, u.gamma));
        float rangeStops = max(0.05f, u.maxStops - u.minStops);
        float gate = (u.minStops > 0.0f)
            ? smoothstep(0.0f, 0.015f, g + (u.threshold <= 0.0001f && u.contrast <= 0.0001f ? 0.02f : 0.0f))
            : 1.0f;
        float rawStops = (u.minStops + gGamma * rangeStops) * gate;
        float effStops = clamp(rawStops * max(0.0f, u.strength), u.minStops < 0.0f ? -4.0f : 0.0f, 4.0f);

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
        guard let full = arguments?["extent"] as? CGRect,
              let spots = arguments?["spots"] as? [HealSpot],
              !spots.isEmpty else { return outputRect }
        let w = max(1.0, full.width), h = max(1.0, full.height)
        let longEdge = max(w, h)
        var needed = outputRect
        for s in spots {
            let r = max(1.5, s.radius * longEdge)
            let feather = min(0.98, max(0.02, s.feather))
            let pad = ceil(r * (1.0 + 0.65 * feather) * 1.16) + 4.0
            let tBox = CGRect(
                x: full.minX + s.target.x * w - pad,
                y: full.maxY - s.target.y * h - pad,
                width: pad * 2.0,
                height: pad * 2.0
            )
            if tBox.intersects(outputRect) {
                let sBox = CGRect(
                    x: full.minX + s.source.x * w - pad,
                    y: full.maxY - s.source.y * h - pad,
                    width: pad * 2.0,
                    height: pad * 2.0
                )
                needed = needed.union(tBox).union(sBox)
            }
        }
        let clamped = needed.integral.intersection(full)
        return clamped.isEmpty ? outputRect : clamped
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
    var dx2: Int32
    var dy2: Int32
    var sensitivity: Float
    var pad0: Int32 = 0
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
              let inputs, inputs.count >= 3,
              let in0 = inputs[0].metalTexture,
              let in1 = inputs[1].metalTexture,
              let in2 = inputs[2].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = SpotVizUniforms(
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded()),
            dx2: Int32((output.region.minX - inputs[2].region.minX).rounded()),
            dy2: Int32((inputs[2].region.maxY - output.region.maxY).rounded()),
            sensitivity: arguments?["sensitivity"] as? Float ?? 0.70
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(in0, index: 0)
        enc.setTexture(in1, index: 1)
        enc.setTexture(in2, index: 2)
        enc.setTexture(outTex, index: 3)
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
        int dx0; int dy0;
        int dx1; int dy1;
        int dx2; int dy2;
        float sensitivity;
        int pad0;
    };

    inline float linToPerc(float x) {
        float ax = max(0.0f, x);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    inline float percMean(float3 rgb) {
        // Equal-weight perceptual RGB mean: averages all 3 channels to suppress chroma noise
        // while preserving strong dust contrast on blue skies (where standard luma weights B at only 7.9%).
        float3 p = float3(linToPerc(rgb.r), linToPerc(rgb.g), linToPerc(rgb.b));
        return (p.r + p.g + p.b) * (1.0f / 3.0f);
    }

    kernel void spotViz(texture2d<float, access::read> fineTex [[texture(0)]],
                        texture2d<float, access::read> midTex [[texture(1)]],
                        texture2d<float, access::read> wideTex [[texture(2)]],
                        texture2d<float, access::write> outTex [[texture(3)]],
                        constant SpotVizUniforms &u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int x0 = clamp(int(gid.x) + u.dx0, 0, int(fineTex.get_width()) - 1);
        int y0 = clamp(int(gid.y) + u.dy0, 0, int(fineTex.get_height()) - 1);
        int x1 = clamp(int(gid.x) + u.dx1, 0, int(midTex.get_width()) - 1);
        int y1 = clamp(int(gid.y) + u.dy1, 0, int(midTex.get_height()) - 1);
        int x2 = clamp(int(gid.x) + u.dx2, 0, int(wideTex.get_width()) - 1);
        int y2 = clamp(int(gid.y) + u.dy2, 0, int(wideTex.get_height()) - 1);

        float yFine = percMean(fineTex.read(uint2(x0, y0)).rgb);
        float yMid  = percMean(midTex.read(uint2(x1, y1)).rgb);
        float yWide = percMean(wideTex.read(uint2(x2, y2)).rgb);

        // Dark sensor-dust depressions (positive when darker than local surround)
        float darkMid  = max(0.0f, yMid - yFine);
        float darkWide = max(0.0f, yWide - yFine);
        // Bright specks & scene contours for orientation
        float edgeMid  = fabs(yFine - yMid);
        float edgeWide = fabs(yFine - yWide);

        float dust = max(darkMid * 1.40f, darkWide * 1.30f);
        float contour = max(edgeMid * 0.85f, edgeWide * 0.45f);
        float sig = max(dust, contour);

        float s = clamp(u.sensitivity, 0.0f, 1.0f);
        float noiseFloor = mix(0.022f, 0.0005f, pow(s, 0.55f));
        float gain = mix(18.0f, 145.0f, s * s);
        float v = clamp((sig - noiseFloor) * gain, 0.0f, 1.0f);
        v = pow(v, 0.78f);
        float lin = v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
        outTex.write(float4(lin, lin, lin, 1.0f), gid);
    }
    """
}

// MARK: - Camera Raw-style Fast Guided-Filter Dark Channel Dehaze

private enum DehazeShaders {
    static let library: MTLLibrary? = {
        guard let dev = HDRPipeline.device else { return nil }
        return try? dev.makeLibrary(source: mslSource, options: nil)
    }()

    static func pipeline(_ name: String) -> MTLComputePipelineState? {
        guard let dev = HDRPipeline.device,
              let fn = library?.makeFunction(name: name) else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }

    static let airWeight = pipeline("dehazeAirWeight")
    static let darkNorm = pipeline("dehazeDarkNorm")
    static let guidedPack = pipeline("dehazeGuidedPack")
    static let guidedAB = pipeline("dehazeGuidedAB")
    static let apply = pipeline("dehazeApply")

    struct Uniforms {
        var dx0: Int32 = 0; var dy0: Int32 = 0
        var dx1: Int32 = 0; var dy1: Int32 = 0
        var dx2: Int32 = 0; var dy2: Int32 = 0
        var amount: Float = 0
    }

    static func dispatch(pso: MTLComputePipelineState?,
                         inputs: [CIImageProcessorInput]?,
                         output: CIImageProcessorOutput,
                         amount: Float = 0) {
        guard let pso, let inputs, !inputs.isEmpty,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = Uniforms(amount: amount)
        enc.setComputePipelineState(pso)
        for (idx, inp) in inputs.enumerated() {
            guard let tex = inp.metalTexture else { enc.endEncoding(); return }
            enc.setTexture(tex, index: idx)
            let dx = Int32((output.region.minX - inp.region.minX).rounded())
            let dy = Int32((inp.region.maxY - output.region.maxY).rounded())
            if idx == 0 { u.dx0 = dx; u.dy0 = dy }
            else if idx == 1 { u.dx1 = dx; u.dy1 = dy }
            else if idx == 2 { u.dx2 = dx; u.dy2 = dy }
        }
        enc.setTexture(outTex, index: inputs.count)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DehazeUniforms {
        int dx0; int dy0;
        int dx1; int dy1;
        int dx2; int dy2;
        float amount;
    };

    constant float3 kLumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);

    inline float linToPerc(float x) {
        float ax = clamp(x, 0.0f, 1.0f);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    inline float3 linToPerc3(float3 c) {
        return float3(linToPerc(c.r), linToPerc(c.g), linToPerc(c.b));
    }

    inline float percToLin(float u) {
        float au = max(0.0f, u);
        return au <= 0.04045f ? au / 12.92f : pow((au + 0.055f) / 1.055f, 2.4f);
    }

    inline float3 percToLin3(float3 c) {
        return float3(percToLin(c.r), percToLin(c.g), percToLin(c.b));
    }

    inline float3 resolveAirlight(float4 airAvg) {
        float3 A = airAvg.a > 1e-5f ? (airAvg.rgb / airAvg.a) : float3(0.92f);
        A = clamp(A, float3(0.72f), float3(0.98f));
        float aLuma = dot(A, kLumaW);
        return mix(A, float3(aLuma), 0.35f);
    }

    inline uint2 sampleCoord(uint2 gid, int dx, int dy, texture2d<float, access::read> tex) {
        int x = clamp(int(gid.x) + dx, 0, int(tex.get_width()) - 1);
        int y = clamp(int(gid.y) + dy, 0, int(tex.get_height()) - 1);
        return uint2(x, y);
    }

    kernel void dehazeAirWeight(texture2d<float, access::read> inTex [[texture(0)]],
                                texture2d<float, access::write> outTex [[texture(1)]],
                                constant DehazeUniforms &u [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float3 p = linToPerc3(inTex.read(sampleCoord(gid, u.dx0, u.dy0, inTex)).rgb);
        float d = min(p.r, min(p.g, p.b));
        float w = pow(clamp(d, 0.0f, 1.0f), 6.0f);
        outTex.write(float4(p * w, w), gid);
    }

    kernel void dehazeDarkNorm(texture2d<float, access::read> inTex [[texture(0)]],
                               texture2d<float, access::read> airTex [[texture(1)]],
                               texture2d<float, access::write> outTex [[texture(2)]],
                               constant DehazeUniforms &u [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float3 p = linToPerc3(inTex.read(sampleCoord(gid, u.dx0, u.dy0, inTex)).rgb);
        float3 A = resolveAirlight(airTex.read(sampleCoord(gid, u.dx1, u.dy1, airTex)));
        float3 norm = p / max(A, float3(0.1f));
        float dNorm = clamp(min(norm.r, min(norm.g, norm.b)), 0.0f, 1.0f);
        float G = dot(p, kLumaW);
        outTex.write(float4(dNorm, G, G * G, 1.0f), gid);
    }

    kernel void dehazeGuidedPack(texture2d<float, access::read> darkNormTex [[texture(0)]],
                                 texture2d<float, access::read> minDarkTex [[texture(1)]],
                                 texture2d<float, access::write> outTex [[texture(2)]],
                                 constant DehazeUniforms &u [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 dn = darkNormTex.read(sampleCoord(gid, u.dx0, u.dy0, darkNormTex));
        float minD = minDarkTex.read(sampleCoord(gid, u.dx1, u.dy1, minDarkTex)).r;
        float G = dn.g;
        float tRaw;
        if (u.amount >= 0.0f) {
            float omega = 0.88f * clamp(u.amount, 0.0f, 1.0f);
            tRaw = clamp(1.0f - omega * minD, 0.22f, 1.0f);
        } else {
            float k = clamp(-u.amount, 0.0f, 1.0f);
            tRaw = clamp(1.0f - 0.65f * k * (0.45f + 0.55f * minD), 0.25f, 1.0f);
        }
        outTex.write(float4(G, tRaw, G * G, G * tRaw), gid);
    }

    kernel void dehazeGuidedAB(texture2d<float, access::read> meanTex [[texture(0)]],
                               texture2d<float, access::write> outTex [[texture(1)]],
                               constant DehazeUniforms &u [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 m = meanTex.read(sampleCoord(gid, u.dx0, u.dy0, meanTex));
        float meanG = m.r;
        float meanT = m.g;
        float meanGG = m.b;
        float meanGT = m.a;
        float varG = max(meanGG - meanG * meanG, 0.0f);
        float covGT = meanGT - meanG * meanT;
        float a = covGT / (varG + 0.015f);
        float b = meanT - a * meanG;
        outTex.write(float4(a, b, 0.0f, 1.0f), gid);
    }

    kernel void dehazeApply(texture2d<float, access::read> imgTex [[texture(0)]],
                            texture2d<float, access::read> abTex [[texture(1)]],
                            texture2d<float, access::read> airTex [[texture(2)]],
                            texture2d<float, access::write> outTex [[texture(3)]],
                            constant DehazeUniforms &u [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 px = imgTex.read(sampleCoord(gid, u.dx0, u.dy0, imgTex));
        float2 ab = abTex.read(sampleCoord(gid, u.dx1, u.dy1, abTex)).rg;
        float3 A = resolveAirlight(airTex.read(sampleCoord(gid, u.dx2, u.dy2, airTex)));

        float3 rgb = px.rgb;
        float3 hdrExcess = max(rgb - float3(1.0f), float3(0.0f));
        float3 p = linToPerc3(rgb);
        float G = dot(p, kLumaW);

        float3 resPerc;
        if (u.amount >= 0.0f) {
            float t = clamp(ab.x * G + ab.y, 0.22f, 1.0f);
            float3 J = (p - A) / t + A;
            // Smooth shadow toe to avoid hard black clipping on heavy haze removal
            float3 softJ = max(J, float3(0.0f));
            float3 toe = select(softJ, softJ * softJ / 0.06f * 0.5f + softJ * 0.5f, softJ < float3(0.06f));
            resPerc = clamp(mix(softJ, toe, 0.25f * u.amount), float3(0.0f), float3(1.0f));
        } else {
            float t = clamp(ab.x * G + ab.y, 0.25f, 1.0f);
            float3 veil = mix(A, float3(0.92f), 0.5f);
            resPerc = clamp(p * t + veil * (1.0f - t), float3(0.0f), float3(1.0f));
        }

        float3 outLin = percToLin3(resPerc) + hdrExcess;
        outTex.write(float4(outLin, px.a), gid);
    }
    """
}

private final class DehazeAirWeightKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }
    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        DehazeShaders.dispatch(pso: DehazeShaders.airWeight, inputs: inputs, output: output)
    }
}

private final class DehazeDarkNormKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }
    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        DehazeShaders.dispatch(pso: DehazeShaders.darkNorm, inputs: inputs, output: output)
    }
}

private final class DehazeGuidedPackKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }
    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        let amt = arguments?["amount"] as? Float ?? 0
        DehazeShaders.dispatch(pso: DehazeShaders.guidedPack, inputs: inputs, output: output, amount: amt)
    }
}

private final class DehazeGuidedABKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }
    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        DehazeShaders.dispatch(pso: DehazeShaders.guidedAB, inputs: inputs, output: output)
    }
}

private final class DehazeApplyKernel: CIImageProcessorKernel {
    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }
    override class func process(with inputs: [CIImageProcessorInput]?, arguments: [String: Any]?, output: CIImageProcessorOutput) throws {
        let amt = arguments?["amount"] as? Float ?? 0
        DehazeShaders.dispatch(pso: DehazeShaders.apply, inputs: inputs, output: output, amount: amt)
    }
}

// MARK: - Camera Raw-style Texture & Clarity Kernel

private struct TextureClarityUniforms {
    var dx0: Int32 = 0; var dy0: Int32 = 0
    var dx1: Int32 = 0; var dy1: Int32 = 0
    var dx2: Int32 = 0; var dy2: Int32 = 0
    var dx3: Int32 = 0; var dy3: Int32 = 0
    var texture: Float = 0
    var clarity: Float = 0
}

private final class TextureClarityKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "textureClarity") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inputs, inputs.count >= 4,
              let t0 = inputs[0].metalTexture,
              let t1 = inputs[1].metalTexture,
              let t2 = inputs[2].metalTexture,
              let t3 = inputs[3].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = TextureClarityUniforms(
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded()),
            dx2: Int32((output.region.minX - inputs[2].region.minX).rounded()),
            dy2: Int32((inputs[2].region.maxY - output.region.maxY).rounded()),
            dx3: Int32((output.region.minX - inputs[3].region.minX).rounded()),
            dy3: Int32((inputs[3].region.maxY - output.region.maxY).rounded()),
            texture: arguments?["texture"] as? Float ?? 0,
            clarity: arguments?["clarity"] as? Float ?? 0
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(t0, index: 0)
        enc.setTexture(t1, index: 1)
        enc.setTexture(t2, index: 2)
        enc.setTexture(t3, index: 3)
        enc.setTexture(outTex, index: 4)
        enc.setBytes(&u, length: MemoryLayout<TextureClarityUniforms>.stride, index: 0)

        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct TextureClarityUniforms {
        int dx0; int dy0;
        int dx1; int dy1;
        int dx2; int dy2;
        int dx3; int dy3;
        float texture;
        float clarity;
    };

    constant float3 kLumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);

    inline float linToPerc(float x) {
        float ax = clamp(x, 0.0f, 1.0f);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    inline float percToLin(float u) {
        float au = max(0.0f, u);
        return au <= 0.04045f ? au / 12.92f : pow((au + 0.055f) / 1.055f, 2.4f);
    }

    inline uint2 sampleCoord(uint2 gid, int dx, int dy, texture2d<float, access::read> tex) {
        int x = clamp(int(gid.x) + dx, 0, int(tex.get_width()) - 1);
        int y = clamp(int(gid.y) + dy, 0, int(tex.get_height()) - 1);
        return uint2(x, y);
    }

    inline float percLuma(float3 rgb) {
        float y = dot(max(rgb, float3(0.0f)), kLumaW);
        return linToPerc(y);
    }

    kernel void textureClarity(texture2d<float, access::read> origTex [[texture(0)]],
                               texture2d<float, access::read> fineTex [[texture(1)]],
                               texture2d<float, access::read> medTex [[texture(2)]],
                               texture2d<float, access::read> clarTex [[texture(3)]],
                               texture2d<float, access::write> outTex [[texture(4)]],
                               constant TextureClarityUniforms &u [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 px = origTex.read(sampleCoord(gid, u.dx0, u.dy0, origTex));
        float3 rgb = px.rgb;
        float3 hdrExcess = max(rgb - float3(1.0f), float3(0.0f));
        float3 sdrLin = clamp(rgb, float3(0.0f), float3(1.0f));

        float yOrigLin = dot(sdrLin, kLumaW);
        float yOrig = linToPerc(yOrigLin);
        float delta = 0.0f;

        // 1. Texture: medium-high frequency band-pass with strong edge-aware damping (no silhouette halos)
        if (fabs(u.texture) > 0.001f) {
            float yFine = percLuma(fineTex.read(sampleCoord(gid, u.dx1, u.dy1, fineTex)).rgb);
            float yMed = percLuma(medTex.read(sampleCoord(gid, u.dx2, u.dy2, medTex)).rgb);
            float band = yFine - yMed;
            // Suppress large silhouette jumps so texture targets micro-detail only
            float damped = band / (1.0f + 8.0f * fabs(band));
            float gain = u.texture >= 0.0f ? (1.35f * u.texture) : (1.15f * u.texture);
            delta += gain * damped;
        }

        // 2. Clarity: broad midtone local contrast with shadow/highlight rolloff and halo compression
        if (fabs(u.clarity) > 0.001f) {
            float yClar = percLuma(clarTex.read(sampleCoord(gid, u.dx3, u.dy3, clarTex)).rgb);
            float band = yOrig - yClar;
            float damped = band / (1.0f + 2.5f * fabs(band));
            float midMask = smoothstep(0.0f, 0.22f, yOrig) * (1.0f - smoothstep(0.78f, 1.0f, yOrig));
            float weight = 0.25f + 0.75f * midMask;
            float gain = u.clarity >= 0.0f ? (1.15f * u.clarity) : (0.95f * u.clarity);
            delta += gain * weight * damped;
        }

        float yNew = clamp(yOrig + delta, 0.0f, 1.0f);
        float yNewLin = percToLin(yNew);
        float scale = yOrigLin > 1e-4f ? clamp(yNewLin / yOrigLin, 0.25f, 3.0f) : 1.0f;
        float3 outSdr = sdrLin * scale;
        // Softly keep SDR channels in [0, 1] while preserving HDR excess linearly
        outSdr = clamp(outSdr, float3(0.0f), float3(1.0f));
        outTex.write(float4(outSdr + hdrExcess, px.a), gid);
    }
    """
}

private struct LensCorrectionUniforms {
    var cx: Float
    var cy: Float
    var ox: Float
    var oy: Float
    var invHalfH: Float
    var invHalfDiag: Float
    var cropRatio: Float
    var distModel: Int32
    var distA: Float
    var distB: Float
    var distC: Float
    var tcaModel: Int32
    var br: Float
    var cr: Float
    var vr: Float
    var bb: Float
    var cb: Float
    var vb: Float
    var hasVignetting: Int32
    var vk1: Float
    var vk2: Float
    var vk3: Float
    var caRed: Float
    var caBlue: Float
    var distortion: Float
    var autoScale: Float
}

private final class LensCorrectionKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "lensCorrection") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }

    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect {
        let full = (arguments?["fullExtent"] as? CGRect) ?? outputRect
        let pad = max(64.0, max(full.width, full.height) * 0.12)
        return outputRect.insetBy(dx: -pad, dy: -pad).intersection(full)
    }

    /// Computes the minimum zoom factor `>= 1.0` (matching Lensfun `GetAutoScale` / Lightroom)
    /// so pincushion distortion or TCA never samples outside the input texture bounds.
    private static func computeAutoScale(full: CGRect, p: LensCorrectionParams, distortion: Float) -> Float {
        let distModel = p.distModel.rawValue
        guard distModel != 0 || abs(distortion) > 1e-5 else { return 1.0 }
        let halfW = max(1.0, Float(full.width * 0.5))
        let halfH = max(1.0, Float(full.height * 0.5))
        let invMinHalf = 1.0 / min(halfW, halfH)
        let cropRatio = Float(p.cropRatio)
        let distA = Float(p.distA), distB = Float(p.distB), distC = Float(p.distC)

        func maxBoundaryRatio(scale: Float) -> Float {
            var maxRatio: Float = 0
            func check(_ dx: Float, _ dy: Float) {
                let sdx = dx / scale, sdy = dy / scale
                let r = hypot(sdx, sdy) * invMinHalf * cropRatio
                let r2 = r * r
                var kDist: Float = 1.0
                if distModel == 1 {
                    kDist = distA * r2 + (1.0 - distA)
                } else if distModel == 2 {
                    kDist = 1.0 + distA * r2 + distB * r2 * r2
                } else if distModel == 3 {
                    kDist = distA * r2 * r + distB * r2 + distC * r + (1.0 - distA - distB - distC)
                }
                kDist *= (1.0 - distortion * 0.12 * (r2 - 1.0))
                let rx = abs(sdx * kDist) / halfW
                let ry = abs(sdy * kDist) / halfH
                maxRatio = max(maxRatio, max(rx, ry))
            }
            let steps = 16
            for i in 0...steps {
                let t = Float(i) / Float(steps)
                check(halfW * t, halfH)
                check(halfW, halfH * t)
            }
            return maxRatio
        }

        if maxBoundaryRatio(scale: 1.0) <= 1.0001 { return 1.0 }
        var lo: Float = 1.0, hi: Float = 1.5
        while maxBoundaryRatio(scale: hi) > 1.0 && hi < 3.0 { hi *= 1.5 }
        for _ in 0..<12 {
            let mid = 0.5 * (lo + hi)
            if maxBoundaryRatio(scale: mid) > 1.0 { lo = mid } else { hi = mid }
        }
        return hi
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

        let p = arguments?["params"] as? LensCorrectionParams ?? LensCorrectionParams()
        let full = arguments?["fullExtent"] as? CGRect ?? output.region
        let caRed = arguments?["caRed"] as? Float ?? 0
        let caBlue = arguments?["caBlue"] as? Float ?? 0
        let distortion = arguments?["distortion"] as? Float ?? 0
        let halfH = max(1.0, Float(min(full.width, full.height) * 0.5))
        let halfDiag = max(1.0, Float(hypot(full.width, full.height) * 0.5))

        let autoScale = computeAutoScale(full: full, p: p, distortion: distortion)

        var u = LensCorrectionUniforms(
            cx: Float(full.midX - inp.region.minX),
            cy: Float(inp.region.maxY - full.midY),
            ox: Float(output.region.minX - inp.region.minX),
            oy: Float(inp.region.maxY - output.region.maxY),
            invHalfH: 1.0 / halfH,
            invHalfDiag: 1.0 / halfDiag,
            cropRatio: Float(p.cropRatio),
            distModel: p.distModel.rawValue,
            distA: Float(p.distA), distB: Float(p.distB), distC: Float(p.distC),
            tcaModel: p.tcaModel.rawValue,
            br: Float(p.br), cr: Float(p.cr), vr: Float(p.vr),
            bb: Float(p.bb), cb: Float(p.cb), vb: Float(p.vb),
            hasVignetting: p.hasVignetting ? 1 : 0,
            vk1: Float(p.vk1), vk2: Float(p.vk2), vk3: Float(p.vk3),
            caRed: caRed, caBlue: caBlue, distortion: distortion,
            autoScale: autoScale
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<LensCorrectionUniforms>.stride, index: 0)
        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct LensCorrectionUniforms {
        float cx; float cy;
        float ox; float oy;
        float invHalfH;
        float invHalfDiag;
        float cropRatio;
        int distModel;
        float distA; float distB; float distC;
        int tcaModel;
        float br; float cr; float vr;
        float bb; float cb; float vb;
        int hasVignetting;
        float vk1; float vk2; float vk3;
        float caRed; float caBlue;
        float distortion;
        float autoScale;
    };

    kernel void lensCorrection(
        texture2d<float, access::sample> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant LensCorrectionUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

        float2 pxPos = float2(u.ox + float(gid.x) + 0.5f, u.oy + float(gid.y) + 0.5f);
        float2 center = float2(u.cx, u.cy);
        float2 d = (pxPos - center) / max(1.0f, u.autoScale);
        float r = length(d) * u.invHalfH * u.cropRatio;
        float r2 = r * r;

        float kDist = 1.0f;
        if (u.distModel == 1) {
            kDist = u.distA * r2 + (1.0f - u.distA);
        } else if (u.distModel == 2) {
            kDist = 1.0f + u.distA * r2 + u.distB * r2 * r2;
        } else if (u.distModel == 3) {
            kDist = u.distA * r2 * r + u.distB * r2 + u.distC * r + (1.0f - u.distA - u.distB - u.distC);
        }
        kDist *= (1.0f - u.distortion * 0.12f * (r2 - 1.0f));

        float rDist = r * kDist;
        float rDist2 = rDist * rDist;
        float kr = 1.0f, kb = 1.0f;
        if (u.tcaModel == 1) {
            kr = u.vr;
            kb = u.vb;
        } else if (u.tcaModel == 2) {
            kr = u.br * rDist2 + u.cr * rDist + u.vr;
            kb = u.bb * rDist2 + u.cb * rDist + u.vb;
        }
        kr *= (1.0f + u.caRed * 0.005f);
        kb *= (1.0f + u.caBlue * 0.005f);

        float2 invTex = 1.0f / float2(float(inTex.get_width()), float(inTex.get_height()));
        float2 posG = (center + d * kDist) * invTex;
        float2 posR = (center + d * (kDist * kr)) * invTex;
        float2 posB = (center + d * (kDist * kb)) * invTex;

        float4 gSample = inTex.sample(s, posG);
        float rVal = inTex.sample(s, posR).r;
        float bVal = inTex.sample(s, posB).b;
        float3 rgb = float3(rVal, gSample.g, bVal);

        if (u.hasVignetting != 0) {
            float rVig = length(d) * u.invHalfDiag * u.cropRatio;
            float rV2 = rVig * rVig;
            float rV4 = rV2 * rV2;
            float denom = 1.0f + u.vk1 * rV2 + u.vk2 * rV4 + u.vk3 * rV4 * rV2;
            if (denom > 0.1f) { rgb /= denom; }
        }
        outTex.write(float4(rgb, gSample.a), gid);
    }
    """
}

private struct SharpenUniforms {
    var amount: Float
    var detail: Float
    var dx0: Int32
    var dy0: Int32
    var dx1: Int32
    var dy1: Int32
}

private final class SharpenKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "sharpen") else { return nil }
        return try? dev.makeComputePipelineState(function: fn)
    }()

    override class func formatForInput(at input: Int32) -> CIFormat { .RGBAh }
    override class var outputFormat: CIFormat { .RGBAh }
    override class var synchronizeInputs: Bool { false }
    override class func roi(forInput input: Int32, arguments: [String: Any]?, outputRect: CGRect) -> CGRect { outputRect }

    override class func process(with inputs: [CIImageProcessorInput]?,
                                arguments: [String: Any]?,
                                output: CIImageProcessorOutput) throws {
        guard let pso = pipelineState,
              let inputs, inputs.count >= 2,
              let inTex = inputs[0].metalTexture,
              let blurTex = inputs[1].metalTexture,
              let outTex = output.metalTexture,
              let cmd = output.metalCommandBuffer,
              let enc = cmd.makeComputeCommandEncoder() else { return }

        var u = SharpenUniforms(
            amount: arguments?["amount"] as? Float ?? 0,
            detail: arguments?["detail"] as? Float ?? 0.5,
            dx0: Int32((output.region.minX - inputs[0].region.minX).rounded()),
            dy0: Int32((inputs[0].region.maxY - output.region.maxY).rounded()),
            dx1: Int32((output.region.minX - inputs[1].region.minX).rounded()),
            dy1: Int32((inputs[1].region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(blurTex, index: 1)
        enc.setTexture(outTex, index: 2)
        enc.setBytes(&u, length: MemoryLayout<SharpenUniforms>.stride, index: 0)
        let w = outTex.width, h = outTex.height
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((w + 15) / 16) * 16, height: ((h + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SharpenUniforms {
        float amount;
        float detail;
        int dx0; int dy0;
        int dx1; int dy1;
    };

    constant float3 kLumaW = float3(0.2289746f, 0.6917385f, 0.0792869f);

    inline float linToPerc(float y) {
        float ay = clamp(y, 0.0f, 1.0f);
        return ay <= 0.0031308f ? 12.92f * ay : 1.055f * pow(ay, 1.0f / 2.4f) - 0.055f;
    }

    inline float percToLin(float u) {
        float au = clamp(u, 0.0f, 1.0f);
        return au <= 0.04045f ? au / 12.92f : pow((au + 0.055f) / 1.055f, 2.4f);
    }

    inline uint2 sampleCoord(uint2 gid, int dx, int dy, texture2d<float, access::read> tex) {
        int2 c = int2(gid) + int2(dx, dy);
        int2 mx = int2(int(tex.get_width()) - 1, int(tex.get_height()) - 1);
        return uint2(clamp(c, int2(0), mx));
    }

    kernel void sharpen(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::read> blurTex [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        constant SharpenUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]])
    {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        float4 px = inTex.read(sampleCoord(gid, u.dx0, u.dy0, inTex));
        float3 pos = max(px.rgb, float3(0.0f));
        float3 sdrLin = min(pos, float3(1.0f));
        float3 hdrExcess = pos - sdrLin;

        float yOrigLin = max(0.0f, dot(sdrLin, kLumaW));
        float yOrig = linToPerc(yOrigLin);

        float3 blurRGB = clamp(blurTex.read(sampleCoord(gid, u.dx1, u.dy1, blurTex)).rgb, float3(0.0f), float3(1.0f));
        float yBlur = linToPerc(max(0.0f, dot(blurRGB, kLumaW)));

        float diff = yOrig - yBlur;
        // Soft noise-floor threshold so flat skies/shadows don't amplify sensor grain
        float thr = mix(0.008f, 0.002f, u.detail);
        float mask = smoothstep(thr, thr + 0.015f, fabs(diff));
        float gain = u.amount * (1.2f + 1.4f * u.detail);
        float delta = clamp(diff * gain * mask, -0.22f, 0.22f);

        float yNew = clamp(yOrig + delta, 0.0f, 1.0f);
        float yNewLin = percToLin(yNew);
        float scale = yOrigLin > 1e-4f ? clamp(yNewLin / yOrigLin, 0.3f, 2.5f) : 1.0f;
        float3 outSdr = clamp(sdrLin * scale, float3(0.0f), float3(1.0f));
        outTex.write(float4(outSdr + hdrExcess, px.a), gid);
    }
    """
}
