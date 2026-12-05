import Accelerate
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Steps left out of a preview so the on-photo editors can draw on the
/// uncorrected frame.
struct RenderSkip: OptionSet, Sendable {
    let rawValue: Int
    static let crop = RenderSkip(rawValue: 1)
    static let straighten = RenderSkip(rawValue: 2)
}

struct Rendered: @unchecked Sendable { let image: CGImage; var histogram: Histogram? = nil }
struct Templates: @unchecked Sendable { let images: [String: CGImage] }

/// Apple RAW (CIRAWFilter) + Core Image on the GPU. Decoded filters are
/// cached at preview scale, so a parameter change only re-runs the GPU graph.
actor Renderer {
    static let shared = Renderer()
    static let previewLongEdge: CGFloat = 2400
    private var previewLongEdgePx: CGFloat = Renderer.previewLongEdge

    /// Updates the preview decode long-edge to match the live viewport's physical pixels
    /// (quantized to 256px buckets in [1024, 5120] so window resizes don't thrash caches).
    func setPreviewLongEdge(_ longEdge: CGFloat) {
        let clamped = min(5120, max(2048, (longEdge / 256).rounded(.up) * 256))
        guard abs(clamped - previewLongEdgePx) >= 1 else { return }
        previewLongEdgePx = clamped
        filters.removeAll()
        order.removeAll()
        rasterCache.removeAll()
        rasterOrder.removeAll()
        gainMapPreviewCache = nil
    }

    private let ctx: CIContext = {
        let opts: [CIContextOption: Any] = [
            .workingColorSpace: HDRPipeline.workingSpace,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: true,
        ]
        if let dev = HDRPipeline.device {
            return CIContext(mtlDevice: dev, options: opts)
        }
        return CIContext(options: opts)
    }()
    private static var sdrDownscaleCtx: CIContext { HDRPipeline.sharedNonCachingContext }
    private struct RasterSource {
        let sdr: CIImage
        let hdr: CIImage?
        let nativeSize: CGSize
        let hasNativeHDR: Bool
    }

    private enum DecodeSource {
        case raw(CIRAWFilter, EmbeddedGainMap?)
        case raster(RasterSource)

        var isLocalToneMapSupported: Bool {
            switch self {
            case .raw(let f, _): f.isLocalToneMapSupported
            case .raster: false
            }
        }

        var hasEmbeddedGainMap: Bool {
            switch self {
            case .raw(_, let gm): gm != nil
            case .raster: false
            }
        }

        var usesAppleISOGainMapPipeline: Bool {
            !isLocalToneMapSupported || hasEmbeddedGainMap
        }

        var skipLumaHDRBoost: Bool {
            switch self {
            case .raw(let f, let gm): f.isLocalToneMapSupported || gm != nil
            case .raster(let r): r.hasNativeHDR
            }
        }

        var nativeSize: CGSize {
            switch self {
            case .raw(let f, _): f.nativeSize
            case .raster(let r): r.nativeSize
            }
        }
    }

    private var filters: [URL: CIRAWFilter] = [:]
    private var order: [URL] = []
    private var initialDefaultsCache: [URL: Params] = [:]
    private var aiDenoiseCache: [URL: Bool] = [:]
    private var embeddedGainMapCache: [URL: EmbeddedGainMap?] = [:]
    private var rasterCache: [URL: RasterSource] = [:]
    private var rasterOrder: [URL] = []
    private let maxCached = 10
    private var fullResCache: (url: URL, filter: CIRAWFilter)?
    private var fullResRasterCache: (url: URL, raster: RasterSource)?
    private var raw9ResourcesReady: Set<String> = []

    private struct GainMapPreviewKey: Equatable {
        let url: URL
        let baseParams: Params
        let skip: RenderSkip
        let fullRes: Bool
    }

    private struct GainMapPreviewCache {
        let key: GainMapPreviewKey
        let hdr: CIImage
        let sdr: CIImage
        let gmData: Data?
        let appleGM: (cgImage: CGImage, minStops: Double, maxStops: Double, gamma: Double, resized: Bool)?
    }

    private var gainMapPreviewCache: GainMapPreviewCache?

    /// Returns the Apple RAW 9 AI demosaic/denoise decoder version if supported for this Bayer RAW.
    /// Apple ProRAW (`isLocalToneMapSupported`) is excluded because it is already linear RGB
    /// and `9.dng` can crop when downscaled.
    static func raw9DecoderVersion(for f: CIRAWFilter) -> CIRAWDecoderVersion? {
        guard !f.isLocalToneMapSupported else { return nil }
        return f.supportedDecoderVersions.first { $0.rawValue == "9" || $0.rawValue == "9.dng" }
    }

    static func standardDecoderVersion(for f: CIRAWFilter) -> CIRAWDecoderVersion? {
        f.supportedDecoderVersions.last { !$0.rawValue.hasPrefix("9") }
    }

    struct PreparedMetadata: Sendable {
        let defaults: Params
        let lensProfileName: String?
        let supportsAIDenoise: Bool
    }

    /// Single-hop metadata preparation that shares the cached preview `CIRAWFilter`
    /// instead of instantiating `CIRAWFilter` separately for defaults, AI denoise, and preview.
    func prepareMetadata(for url: URL) -> PreparedMetadata? {
        guard let d = defaults(for: url) else { return nil }
        return PreparedMetadata(
            defaults: d,
            lensProfileName: LensfunDB.shared.match(url: url)?.lensName,
            supportsAIDenoise: supportsAIDenoise(for: url)
        )
    }

    func supportsAIDenoise(for url: URL) -> Bool {
        if let cached = aiDenoiseCache[url] { return cached }
        guard AppModel.isRAW(url) else { return false }
        _ = previewFilter(url)
        return aiDenoiseCache[url] ?? false
    }

    private func ensureRAW9Resources(for f: CIRAWFilter, version: CIRAWDecoderVersion) {
        guard !raw9ResourcesReady.contains(version.rawValue) else { return }
        if #available(macOS 27.0, *) {
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            _ = f.downloadResources(timeout: 30) { err in
                ok = (err == nil)
                sem.signal()
            }
            sem.wait()
            if ok { raw9ResourcesReady.insert(version.rawValue) }
        } else {
            raw9ResourcesReady.insert(version.rawValue)
        }
    }

    private func snapshotRAWDefaults(from f: CIRAWFilter, url: URL) -> Params {
        var p = Params()
        p.temperature = Double(f.neutralTemperature)
        p.tint = Double(f.neutralTint)
        p.contrast = 0
        p.boost = Double(f.boostAmount)
        p.sharpness = 0   // no sharpening unless the user asks for it
        p.detail = f.isDetailSupported ? Double(f.detailAmount) : 0.5
        p.luminanceNR = Double(f.luminanceNoiseReductionAmount)
        p.colorNR = Double(f.colorNoiseReductionAmount)
        p.moire = Double(f.moireReductionAmount)
        p.lensCorrection = f.isLensCorrectionEnabled || (LensfunDB.shared.match(url: url) != nil)
        if let gm = embeddedGainMap(for: url) {
            if gm.alternateHeadroom > 2.0 {
                p.hdrHeadroom = min(4.0, (Double(gm.alternateHeadroom) * 10.0).rounded(.up) / 10.0)
            }
            if f.isLocalToneMapSupported && CameraLookMatcher.hasEmbeddedPreview(url) {
                // Apple ProRAW embeds Photographic Style / Smart HDR tone & color in its
                // preview JPEG and computes the ISO Gain Map strictly against that preview.
                p.cameraLook = true
            }
        }
        return p
    }

    func defaults(for url: URL) -> Params? {
        if let cached = initialDefaultsCache[url] { return cached }
        if AppModel.isRAW(url) {
            guard previewFilter(url) != nil else { return nil }
            return initialDefaultsCache[url]
        }
        guard CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) != nil else { return nil }
        var p = Params()
        p.temperature = 6500
        p.tint = 0
        p.contrast = 0
        p.boost = 1
        p.sharpness = 0
        p.detail = 0.5
        p.luminanceNR = 0
        p.colorNR = 0
        p.moire = 0
        p.lensCorrection = (LensfunDB.shared.match(url: url) != nil)
        initialDefaultsCache[url] = p
        return p
    }

    func lensProfileName(for url: URL) -> String? {
        LensfunDB.shared.match(url: url)?.lensName
    }

    private func makeRAWFilter(_ url: URL) -> CIRAWFilter? {
        guard let f = CIRAWFilter(imageURL: url) else { return nil }
        if f.isLocalToneMapSupported,
           let calBE = CameraLookMatcher.shared.calibratedBaselineExposure(for: url, context: ctx) {
            f.baselineExposure = calBE
        }
        return f
    }

    private func previewFilter(_ url: URL) -> CIRAWFilter? {
        if let f = filters[url] {
            order.removeAll { $0 == url }; order.append(url)
            return f
        }
        guard let f = makeRAWFilter(url) else { return nil }
        if initialDefaultsCache[url] == nil {
            initialDefaultsCache[url] = snapshotRAWDefaults(from: f, url: url)
        }
        if aiDenoiseCache[url] == nil {
            aiDenoiseCache[url] = Self.raw9DecoderVersion(for: f) != nil
        }
        let long = max(f.nativeSize.width, f.nativeSize.height, 1)
        // CIRAWFilter falls back to a noticeably softer half-res pre-demosaic bin when scaleFactor <= 0.5;
        // keep scaleFactor > 0.5 (up to 3840px, or previewLongEdgePx on 5K/6K displays) for crisp Retina previews.
        let demosaicFloor = min(3840.0, long * 0.52)
        let targetLong = max(previewLongEdgePx, demosaicFloor)
        f.scaleFactor = Float(min(1, targetLong / long))
        filters[url] = f
        order.append(url)
        if order.count > maxCached { filters[order.removeFirst()] = nil }
        return f
    }

    private func fullResFilter(_ url: URL) -> CIRAWFilter? {
        if let c = fullResCache, c.url == url { return c.filter }
        guard let f = makeRAWFilter(url) else { return nil }
        f.scaleFactor = 1
        fullResCache = (url, f)
        return f
    }

    private func decodeRaster(_ url: URL, maxLongEdge: CGFloat?) -> RasterSource? {
        guard var sdr = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        let nativeSize = sdr.extent.size
        sdr = sdr.transformed(by: CGAffineTransform(translationX: -sdr.extent.minX, y: -sdr.extent.minY))
        var hdr: CIImage? = nil
        var hasNativeHDR = false
        if var expanded = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
            expanded = expanded.transformed(by: CGAffineTransform(translationX: -expanded.extent.minX, y: -expanded.extent.minY))
            if Self.estimateHeadroomEV(expanded, ctx: ctx) > 0.08 {
                hasNativeHDR = true
                hdr = expanded
            }
        }
        if let maxLongEdge {
            sdr = Self.lanczosDownscale(sdr, maxLongEdge: maxLongEdge)
            if let h = hdr { hdr = Self.lanczosDownscale(h, maxLongEdge: maxLongEdge) }
        }
        return RasterSource(sdr: sdr, hdr: hdr, nativeSize: nativeSize, hasNativeHDR: hasNativeHDR)
    }

    private func previewSource(_ url: URL) -> DecodeSource? {
        if AppModel.isRAW(url), let f = previewFilter(url) { return .raw(f, embeddedGainMap(for: url)) }
        if let r = rasterCache[url] {
            rasterOrder.removeAll { $0 == url }; rasterOrder.append(url)
            return .raster(r)
        }
        guard let r = decodeRaster(url, maxLongEdge: previewLongEdgePx) else { return nil }
        rasterCache[url] = r
        rasterOrder.append(url)
        if rasterOrder.count > maxCached { rasterCache[rasterOrder.removeFirst()] = nil }
        return .raster(r)
    }

    private func fullResSource(_ url: URL) -> DecodeSource? {
        if AppModel.isRAW(url), let f = fullResFilter(url) { return .raw(f, embeddedGainMap(for: url)) }
        if let c = fullResRasterCache, c.url == url { return .raster(c.raster) }
        guard let r = decodeRaster(url, maxLongEdge: nil) else { return nil }
        fullResRasterCache = (url, r)
        return .raster(r)
    }

    private func embeddedGainMap(for url: URL) -> EmbeddedGainMap? {
        if let cached = embeddedGainMapCache[url] { return cached }
        let gm = Self.loadEmbeddedGainMap(for: url)
        embeddedGainMapCache[url] = gm
        return gm
    }

    static func loadEmbeddedGainMap(for url: URL) -> EmbeddedGainMap? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let isoAux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any]
        let hdrAux = isoAux == nil
            ? (CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) as? [CFString: Any])
            : nil
        guard let aux = isoAux ?? hdrAux,
              let desc = aux[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
              let rawData = aux[kCGImageAuxiliaryDataInfoData] as? Data,
              let w = (desc["Width"] as? NSNumber)?.intValue, w > 0,
              let h = (desc["Height"] as? NSNumber)?.intValue, h > 0,
              let bpr = (desc["BytesPerRow"] as? NSNumber)?.intValue, bpr >= w,
              let provider = CGDataProvider(data: rawData as CFData)
        else { return nil }

        let linGray = CGColorSpace(name: CGColorSpace.linearGray) ?? CGColorSpaceCreateDeviceGray()
        guard let cg = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: bpr,
            space: linGray, bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ) else { return nil }

        var ci = CIImage(cgImage: cg)
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.int32Value, orient != 1 {
            ci = ci.oriented(forExifOrientation: orient)
        }
        ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.minX, y: -ci.extent.minY))

        var xmp = ""
        if let obj = aux[kCGImageAuxiliaryDataInfoMetadata] {
            let ref = obj as CFTypeRef
            if CFGetTypeID(ref) == CGImageMetadataGetTypeID(),
               let data = CGImageMetadataCreateXMPData(ref as! CGImageMetadata, nil) as Data?,
               let s = String(data: data, encoding: .utf8) { xmp = s }
        }
        if isoAux != nil {
            let minStops = Float(xmlTag("HDRToneMap:GainMapMin", in: xmp).flatMap(Double.init) ?? 0.0)
            let maxStops = Float(xmlTag("HDRToneMap:GainMapMax", in: xmp).flatMap(Double.init) ?? 2.0)
            let gamma = Float(max(0.05, xmlTag("HDRToneMap:Gamma", in: xmp).flatMap(Double.init) ?? 1.0))
            let baseOff = Float(max(0.0, xmlTag("HDRToneMap:BaseOffset", in: xmp).flatMap(Double.init) ?? 1e-5))
            let altOff = Float(max(0.0, xmlTag("HDRToneMap:AlternateOffset", in: xmp).flatMap(Double.init) ?? Double(baseOff)))
            let altH = Float(max(0.05, xmlTag("HDRToneMap:AlternateHeadroom", in: xmp).flatMap(Double.init) ?? Double(maxStops)))
            guard maxStops > 0.05 else { return nil }
            return EmbeddedGainMap(image: ci, minStops: minStops, maxStops: maxStops, gamma: gamma,
                                   baseOffset: baseOff, alternateOffset: altOff, alternateHeadroom: altH)
        }
        let linH = xmlTag("HDRGainMap:HDRGainMapHeadroom", in: xmp).flatMap(Double.init) ?? 2.0
        let stops = Float(max(0.05, log2(max(1.05, linH))))
        return EmbeddedGainMap(image: ci, minStops: 0, maxStops: stops, gamma: 1.0,
                               baseOffset: 0, alternateOffset: 0, alternateHeadroom: stops)
    }

    /// True when the source image has more pixels than `previewLongEdge`, so a 1:1
    /// full-resolution render provides sharper detail than the standard preview.
    func hasHigherNativeResolution(url: URL) -> Bool {
        guard let src = previewSource(url) else { return false }
        let long = max(src.nativeSize.width, src.nativeSize.height)
        return long > previewLongEdgePx + 1
    }

    /// Produces the SDR base `CIImage` for SDR soft-proofing, Gain Map extraction, and SDR export.
    /// Always decodes/grades with `hdr = false` (skipping ProRAW EDR and standard-RAW HDR highlight expansion)
    /// so SDR soft-proof, Gain Map SDR base, and HDR-off preview are bit-for-bit identical.
    private func maskCacheKey(url: URL, params p: Params) -> String {
        "\(url.path)|\(p.quarterTurns)|\(p.flipH)|\(p.crop.origin.x),\(p.crop.origin.y),\(p.crop.size.width),\(p.crop.size.height)"
    }

    private func sdrBaseImage(for src: DecodeSource, url: URL, params: Params, hdrImg: CIImage,
                              cacheKeyPrefix: String = "", skip: RenderSkip = []) -> CIImage {
        if params.hdr {
            var sdrParams = params
            sdrParams.hdr = false
            if let sdrRaw = build(src, sdrParams, url: url, cacheKeyPrefix: cacheKeyPrefix, skip: skip) {
                return HDRPipeline.toneMapToSDR(sdrRaw, ctx: ctx)
            }
        }
        return HDRPipeline.toneMapToSDR(hdrImg, ctx: ctx)
    }

    private func gainMapPreviewEntry(
        for f: DecodeSource, url: URL, params: Params,
        maskKey: String, skip: RenderSkip, fullRes: Bool,
        onStage: (@Sendable (String) -> Void)?
    ) -> GainMapPreviewCache? {
        var base = params
        base.gainMap = GainMapParams(scale: params.gainMap.scale)
        let key = GainMapPreviewKey(url: url, baseParams: base, skip: skip, fullRes: fullRes)
        if let hit = gainMapPreviewCache, hit.key == key {
            return hit
        }

        onStage?(params.cameraLook ? L("匹配机内色彩…") : L("应用调色管线…"))
        guard var hdr = build(f, params, url: url, cacheKeyPrefix: maskKey, skip: skip) else { return nil }
        if let hdrCG = ctx.createCGImage(hdr, from: hdr.extent, format: .RGBAh,
                                         colorSpace: HDRPipeline.workingSpace,
                                         deferred: false, calculateHDRStats: true) {
            hdr = CIImage(cgImage: hdrCG)
        }
        let sdrRaw = sdrBaseImage(for: f, url: url, params: params, hdrImg: hdr, cacheKeyPrefix: maskKey, skip: skip)
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)
        let sdr: CIImage
        if let p3, let sdrCG = ctx.createCGImage(sdrRaw, from: sdrRaw.extent, format: .RGBA8,
                                                 colorSpace: p3, deferred: false) {
            sdr = CIImage(cgImage: sdrCG)
        } else {
            sdr = sdrRaw
        }

        var gmData: Data? = nil
        var appleGM: (cgImage: CGImage, minStops: Double, maxStops: Double, gamma: Double, resized: Bool)? = nil
        if f.usesAppleISOGainMapPipeline, let p3 {
            onStage?(L("生成 HDR Gain Map…"))
            let gmScale = params.gainMap.scale.scale
            if let data = encodeAppleISOGainMap(hdr: hdr, sdr: sdr, colorSpace: p3, quality: 0.92, gainMapScale: gmScale) {
                gmData = data
                appleGM = Self.extractISOGainMap(
                    from: data,
                    primaryWidth: Int(hdr.extent.width.rounded()),
                    primaryHeight: Int(hdr.extent.height.rounded()),
                    gainMapScale: gmScale
                )
            }
        }
        let entry = GainMapPreviewCache(key: key, hdr: hdr, sdr: sdr, gmData: gmData, appleGM: appleGM)
        gainMapPreviewCache = entry
        return entry
    }

    func preview(url: URL, params: Params, histogram: Bool = true, skip: RenderSkip = [],
                 sdrProof: Bool = false, gainMapMask: Bool = false, visualizeSpots: Bool = false,
                 maskOverlayID: UUID? = nil, fullRes: Bool = false,
                 interactiveHDR: Bool = false,
                 onStage: (@Sendable (String) -> Void)? = nil) -> Rendered? {
        onStage?(fullRes ? L("解码全分辨率图像…") : (AppModel.isRAW(url) ? L("解码 RAW 图像…") : L("解码图像…")))
        guard let f = fullRes ? fullResSource(url) : previewSource(url) else { return nil }
        let maskKey = maskCacheKey(url: url, params: params)
        let overlayMask = maskOverlayID.flatMap { id in params.masks.first { $0.id == id } }
        if visualizeSpots {
            onStage?(L("生成显尘视图…"))
            var vizParams = params
            vizParams.hdr = false
            guard let img = build(f, vizParams, url: url, cacheKeyPrefix: maskKey, skip: skip) else { return nil }
            let viz = HDRPipeline.visualizeSpots(img)
            guard let cg = ctx.createCGImage(viz, from: viz.extent, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false)
            else { return nil }
            return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: false) : nil)
        }
        if params.hdr && sdrProof && !gainMapMask {
            onStage?(L("渲染 SDR 兼容预览…"))
            var sdrParams = params
            sdrParams.hdr = false
            guard let sdrImg = build(f, sdrParams, url: url, cacheKeyPrefix: maskKey, skip: skip) else { return nil }
            var output = HDRPipeline.toneMapToSDR(sdrImg, ctx: ctx)
            if let ov = overlayMask { output = MaskPipeline.applyOverlay(output, mask: ov, cacheKeyPrefix: maskKey) }
            guard let cg = ctx.createCGImage(output, from: output.extent, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false)
            else { return nil }
            return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: true) : nil)
        }
        if params.hdr && (gainMapMask || !sdrProof) {
            // Fast single-pass HDR path during interactive edits: skips the redundant SDR rebuild
            // and ISO Gain Map JPEG encode/decode; RenderService refines after edits settle.
            if interactiveHDR && !gainMapMask && params.gainMap.isIdentity {
                onStage?(params.cameraLook ? L("匹配机内色彩…") : L("应用调色管线…"))
                guard var finalImg = build(f, params, url: url, cacheKeyPrefix: maskKey, skip: skip) else { return nil }
                onStage?(L("渲染 HDR 预览…"))
                if let ov = overlayMask { finalImg = MaskPipeline.applyOverlay(finalImg, mask: ov, cacheKeyPrefix: maskKey) }
                guard let cg = ctx.createCGImage(finalImg, from: finalImg.extent, format: .RGBAh,
                                                 colorSpace: HDRPipeline.workingSpace, deferred: false, calculateHDRStats: true)
                else { return nil }
                return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: true) : nil)
            }
            guard let entry = gainMapPreviewEntry(for: f, url: url, params: params,
                                                  maskKey: maskKey, skip: skip, fullRes: fullRes, onStage: onStage)
            else { return nil }
            let img = entry.hdr
            let sdr = entry.sdr
            if gainMapMask {
                onStage?(L("计算 Gain Map 视图…"))
                if let appleGM = entry.appleGM, let p3 = CGColorSpace(name: CGColorSpace.displayP3) {
                    if params.gainMap.isIdentity {
                        return Rendered(image: appleGM.cgImage, histogram: histogram ? Self.histogram(appleGM.cgImage, hdr: false) : nil)
                    }
                    let mask = HDRPipeline.applyGainMap(
                        hdr: img, sdr: sdr, params: params.gainMap,
                        headroomEV: params.hdrHeadroom, showMask: true,
                        appleGainMap: (CIImage(cgImage: appleGM.cgImage), appleGM.minStops, appleGM.maxStops, appleGM.gamma)
                    )
                    if let cg = ctx.createCGImage(mask, from: mask.extent, format: .RGBA8, colorSpace: p3, deferred: false) {
                        return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: false) : nil)
                    }
                }
                let mask = HDRPipeline.applyGainMap(hdr: img, sdr: sdr, params: params.gainMap,
                                                    headroomEV: params.hdrHeadroom, showMask: true)
                guard let cg = ctx.createCGImage(mask, from: mask.extent, format: .RGBA8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false)
                else { return nil }
                return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: false) : nil)
            }

            var finalImg = img
            if f.usesAppleISOGainMapPipeline {
                if let gmData = entry.gmData {
                    onStage?(L("合成 HDR Gain Map…"))
                    if let appleGM = entry.appleGM {
                        if params.gainMap.isIdentity && !appleGM.resized,
                           let appleHDR = CIImage(data: gmData, options: [.expandToHDR: true]) {
                            finalImg = appleHDR
                        } else {
                            finalImg = HDRPipeline.applyGainMap(
                                hdr: img, sdr: sdr, params: params.gainMap,
                                headroomEV: params.hdrHeadroom, showMask: false,
                                forceReconstruct: true,
                                appleGainMap: (CIImage(cgImage: appleGM.cgImage), appleGM.minStops, appleGM.maxStops, appleGM.gamma)
                            )
                        }
                    } else if params.gainMap.isIdentity,
                              let appleHDR = CIImage(data: gmData, options: [.expandToHDR: true]) {
                        finalImg = appleHDR
                    }
                } else if !params.gainMap.isIdentity {
                    finalImg = HDRPipeline.applyGainMap(hdr: img, sdr: sdr, params: params.gainMap,
                                                        headroomEV: params.hdrHeadroom, showMask: false)
                }
            } else if !params.gainMap.isIdentity || params.gainMap.scale != .half {
                onStage?(L("合成 HDR Gain Map…"))
                finalImg = HDRPipeline.applyGainMap(hdr: img, sdr: sdr, params: params.gainMap,
                                                    headroomEV: params.hdrHeadroom, showMask: false,
                                                    forceReconstruct: true)
            }
            onStage?(L("渲染 HDR 预览…"))
            if let ov = overlayMask { finalImg = MaskPipeline.applyOverlay(finalImg, mask: ov, cacheKeyPrefix: maskKey) }
            guard let cg = ctx.createCGImage(finalImg, from: finalImg.extent, format: .RGBAh,
                                             colorSpace: HDRPipeline.workingSpace, deferred: false, calculateHDRStats: true)
            else { return nil }
            return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: true) : nil)
        }
        onStage?(params.cameraLook ? L("匹配机内色彩…") : L("应用调色管线…"))
        guard let img = build(f, params, url: url, cacheKeyPrefix: maskKey, skip: skip) else { return nil }
        onStage?(L("色调映射并渲染预览…"))
        var output = HDRPipeline.toneMapToSDR(img, ctx: ctx)
        if let ov = overlayMask { output = MaskPipeline.applyOverlay(output, mask: ov, cacheKeyPrefix: maskKey) }
        guard let cg = ctx.createCGImage(output, from: output.extent, format: .RGBA8,
                                         colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false)
        else { return nil }
        return Rendered(image: cg, histogram: histogram ? Self.histogram(cg, hdr: params.hdr) : nil)
    }

    /// Renders a single look preview thumbnail for `lookID`, allowing callers to yield
    /// the Renderer actor between templates so interactive previews are never blocked.
    func template(url: URL, params: Params, lookID: String) -> Rendered? {
        guard let f = previewSource(url) else { return nil }
        var p = params
        Look.switchTo(lookID, &p)
        guard let img = build(f, p) else { return nil }
        let k = 260 / max(img.extent.width, img.extent.height)
        let small = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        if p.hdr {
            guard let cg = ctx.createCGImage(small, from: small.extent.integral, format: .RGBAh,
                                             colorSpace: HDRPipeline.workingSpace, deferred: false, calculateHDRStats: true) else { return nil }
            return Rendered(image: cg)
        } else {
            let cs = CGColorSpace(name: CGColorSpace.displayP3)
            let mapped = HDRPipeline.toneMapToSDR(small, ctx: ctx)
            guard let cg = ctx.createCGImage(mapped, from: mapped.extent.integral, format: .RGBA8, colorSpace: cs, deferred: false) else { return nil }
            return Rendered(image: cg)
        }
    }

    /// Small previews of every look on this image: its own edits with the
    /// current look swapped for each template, rendered through the normal graph.
    func templates(url: URL, params: Params) -> Templates {
        var out: [String: CGImage] = [:]
        // In-Camera (Sony) looks are only offered on Sony RAW, so skip rendering them elsewhere.
        let sony = ["arw", "srf", "sr2"].contains(url.pathExtension.lowercased())
        for s in Look.menu where sony || !s.id.hasPrefix("sony_") {
            if let r = template(url: url, params: params, lookID: s.id) {
                out[s.id] = r.image
            }
        }
        return Templates(images: out)
    }

    static func histogram(_ cg: CGImage, hdr: Bool = false) -> Histogram {
        let w = 320, h = max(1, w * cg.height / max(1, cg.width))
        if hdr {
            var px = [Float](repeating: 0, count: w * h * 4)
            let info = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let ok = px.withUnsafeMutableBytes { buf -> Bool in
                guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 32,
                                        bytesPerRow: w * 16, space: HDRPipeline.workingSpace, bitmapInfo: info)
                else { return false }
                c.interpolationQuality = .low
                c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            let sdrBins = 120, hdrBins = 60, totalBins = sdrBins + hdrBins
            var r = [Float](repeating: 0, count: totalBins), g = r, b = r, l = r
            guard ok else { return Histogram(r: r, g: g, b: b, l: l, sdrSplit: Double(sdrBins) / Double(totalBins)) }
            func bin(_ lin: Float) -> Int {
                let u = min(Grading.hdrMaxCurve, max(0.0, HDRPipeline.linearToCurve(Double(lin))))
                return min(totalBins - 1, Int((u / Grading.hdrMaxCurve) * Double(totalBins - 1)))
            }
            var maxLin = 1.0
            var hdrPixels = 0
            for i in stride(from: 0, to: px.count, by: 4) {
                let R = px[i], G = px[i + 1], B = px[i + 2]
                let Y = Float(max(0.0, 0.2289746 * Double(R) + 0.6917385 * Double(G) + 0.0792869 * Double(B)))
                let mx = Double(max(R, max(G, B)))
                if mx > 1.0 { hdrPixels += 1 }
                if mx > maxLin { maxLin = mx }
                r[bin(R)] += 1; g[bin(G)] += 1; b[bin(B)] += 1; l[bin(Y)] += 1
            }
            return Histogram(
                r: r, g: g, b: b, l: l,
                sdrSplit: Double(sdrBins) / Double(totalBins),
                peakHeadroomEV: maxLin > 1.0 ? min(6.0, log2(maxLin)) : 0,
                hdrPixelRatio: Double(hdrPixels) / Double(max(1, w * h))
            )
        }

        var px = [UInt8](repeating: 0, count: w * h * 4)
        let bins = 128
        var r = [Float](repeating: 0, count: bins), g = r, b = r, l = r
        px.withUnsafeMutableBytes { buf in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            c.interpolationQuality = .low
            c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        for i in stride(from: 0, to: px.count, by: 4) {
            let R = Int(px[i]), G = Int(px[i + 1]), B = Int(px[i + 2])
            r[R >> 1] += 1; g[G >> 1] += 1; b[B >> 1] += 1
            l[min(255, (R * 54 + G * 183 + B * 19) >> 8) >> 1] += 1
        }
        return Histogram(r: r, g: g, b: b, l: l)
    }

    private static func lanczosDownscale(_ img: CIImage, maxLongEdge: CGFloat) -> CIImage {
        let w = img.extent.width, h = img.extent.height
        let long = max(w, h)
        guard maxLongEdge < long, w > 0, h > 0 else { return img }
        let ratio = maxLongEdge / long
        let targetW = max(1, Int((w * ratio).rounded()))
        let targetH = max(1, Int((h * ratio).rounded()))
        let sy = CGFloat(targetH) / h
        let sx = CGFloat(targetW) / w
        let origin = img.extent.origin
        let shifted = (origin.x != 0 || origin.y != 0)
            ? img.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
            : img
        let l = CIFilter.lanczosScaleTransform()
        l.inputImage = shifted.clampedToExtent()
        l.scale = Float(sy)
        l.aspectRatio = Float(sx / sy)
        return l.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH)) ?? img
    }

    func export(url: URL, params: Params, folder: URL, options o: ExportOptions) -> URL? {
        let maskKey = maskCacheKey(url: url, params: params)
        let f: DecodeSource
        if AppModel.isRAW(url), let rawF = makeRAWFilter(url) {
            if o.size != .original && params.guides.isEmpty {
                let nativeLong = max(rawF.nativeSize.width, rawF.nativeSize.height, 1)
                let cropMin = max(0.05, min(params.crop.width, params.crop.height))
                let rotMargin: CGFloat = params.straighten != 0 ? 1.2 : 1.0
                let neededLong = CGFloat(o.size.rawValue) / cropMin * rotMargin * 1.15
                let rawScale = min(1.0, neededLong / nativeLong)
                if rawScale < 0.98 { rawF.scaleFactor = Float(rawScale) }
            }
            f = .raw(rawF, embeddedGainMap(for: url))
        } else {
            guard let raster = decodeRaster(url, maxLongEdge: nil) else { return nil }
            f = .raster(raster)
        }
        guard var img = build(f, params, url: url, cacheKeyPrefix: maskKey) else { return nil }
        if o.size != .original {
            img = Self.lanczosDownscale(img, maxLongEdge: CGFloat(o.size.rawValue))
        }

        let (ext, type): (String, UTType) = switch o.format {
        case .jpeg: ("jpg", .jpeg)
        case .heif: ("heic", .heic)
        case .png: ("png", .png)
        case .tiff: ("tif", .tiff)
        case .exr: ("exr", .exr)
        }
        let out = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(ext)

        // Carry EXIF/GPS/TIFF metadata over; pixels are already upright.
        var props: [CFString: Any] = [:]
        if o.keepMetadata, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let meta = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary,
                        kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary] {
                if let v = meta[key] { props[key] = v }
            }
        }
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            props[kCGImagePropertyTIFFDictionary] = tiff
        }
        props[kCGImagePropertyOrientation] = 1
        let ciMeta = Dictionary(uniqueKeysWithValues: props.map { ($0.key as String, $0.value) })

        let wantsHDR = params.hdr && o.hdrMode != .sdr
        if wantsHDR {
            // Materialize the HDR graph once (with HDR stats) before mutating `f` for SDR base,
            // avoiding redundant full-resolution RAW/Metal re-evaluations during Gain Map encoding.
            var needsHDRStats = true
            if let hdrCG = ctx.createCGImage(img, from: img.extent, format: .RGBAh,
                                             colorSpace: HDRPipeline.workingSpace,
                                             deferred: false, calculateHDRStats: true) {
                img = CIImage(cgImage: hdrCG)
                needsHDRStats = false
            }

            var sdrParams = params
            sdrParams.hdr = false
            var sdrRaw = build(f, sdrParams, url: url, cacheKeyPrefix: maskKey) ?? img
            if o.size != .original {
                sdrRaw = Self.lanczosDownscale(sdrRaw, maxLongEdge: CGFloat(o.size.rawValue))
            }
            if let sdrRawCG = ctx.createCGImage(sdrRaw, from: sdrRaw.extent, format: .RGBAh,
                                                colorSpace: HDRPipeline.workingSpace,
                                                deferred: false, calculateHDRStats: true) {
                sdrRaw = CIImage(cgImage: sdrRawCG)
            }
            let base = HDRPipeline.toneMapToSDR(sdrRaw, ctx: ctx)
            let sdrBaseForGainMap: CIImage? = base
            let isGainMapExport = o.format == .jpeg || (o.format == .heif && o.hdrMode == .gainMap)
            if f.usesAppleISOGainMapPipeline, let sdrBase = sdrBaseForGainMap {
                // Gain Map HEIC/JPEG exports with default GainMapParams go straight into
                // `writeDualGainMap`'s `encodeAppleISOGainMap` (single-pass, exact HDR_iOS17 pipeline).
                // Direct HDR exports or custom GainMapParams reconstruct through Apple's ISO Gain Map first.
                if !isGainMapExport || !params.gainMap.isIdentity {
                    if let p3 = CGColorSpace(name: CGColorSpace.displayP3),
                       let gmData = encodeAppleISOGainMap(hdr: img, sdr: sdrBase, colorSpace: p3, quality: max(0.92, o.quality)) {
                        if params.gainMap.isIdentity,
                           let appleHDR = CIImage(data: gmData, options: [.expandToHDR: true]) {
                            img = appleHDR
                            needsHDRStats = true
                        } else if let appleGM = Self.extractISOGainMap(from: gmData) {
                            img = HDRPipeline.applyGainMap(
                                hdr: img, sdr: sdrBase, params: params.gainMap,
                                headroomEV: params.hdrHeadroom, showMask: false,
                                appleGainMap: (CIImage(cgImage: appleGM.cgImage), appleGM.minStops, appleGM.maxStops, appleGM.gamma)
                            )
                            needsHDRStats = true
                        }
                    } else if !params.gainMap.isIdentity {
                        img = HDRPipeline.applyGainMap(hdr: img, sdr: sdrBase, params: params.gainMap,
                                                       headroomEV: params.hdrHeadroom, showMask: false)
                        needsHDRStats = true
                    }
                }
            } else if !params.gainMap.isIdentity, let sdrBase = sdrBaseForGainMap {
                img = HDRPipeline.applyGainMap(hdr: img, sdr: sdrBase, params: params.gainMap,
                                               headroomEV: params.hdrHeadroom, showMask: false)
                needsHDRStats = true
            }
            let hdrImg = (needsHDRStats ? (ctx.calculateHDRStats(for: img) ?? img) : img).settingProperties(ciMeta)
            let pqName: CFString = o.colorSpace == .rec2020 ? CGColorSpace.itur_2100_PQ : CGColorSpace.displayP3_PQ

            let gmScale = (o.gainMapScale ?? params.gainMap.scale).scale
            switch o.format {
            case .jpeg:
                return writeDualGainMap(hdrImg: hdrImg, sdrBase: sdrBaseForGainMap, to: out, type: .jpeg,
                                        colorSpace: o.colorSpace, quality: o.quality,
                                        gainMapScale: gmScale, baseProps: props)

            case .heif:
                if o.hdrMode == .gainMap {
                    return writeDualGainMap(hdrImg: hdrImg, sdrBase: sdrBaseForGainMap, to: out, type: .heic,
                                            colorSpace: o.colorSpace, quality: o.quality,
                                            gainMapScale: gmScale, baseProps: props)
                } else {
                    guard let pqCS = CGColorSpace(name: pqName) else { return nil }
                    let repOpts: [CIImageRepresentationOption: Any] = [
                        CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): o.quality,
                    ]
                    do {
                        try ctx.writeHEIF10Representation(of: hdrImg, to: out, colorSpace: pqCS, options: repOpts)
                        return out
                    } catch { return nil }
                }

            case .png:
                guard let pqCS = CGColorSpace(name: pqName),
                      let cg = ctx.createCGImage(hdrImg, from: hdrImg.extent, format: .RGBA16, colorSpace: pqCS, deferred: false, calculateHDRStats: true),
                      let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil)
                else { return nil }
                CGImageDestinationAddImage(dest, cg, props as CFDictionary)
                return CGImageDestinationFinalize(dest) ? out : nil

            case .tiff:
                let linName = o.colorSpace == .rec2020 ? CGColorSpace.extendedLinearITUR_2020 : CGColorSpace.extendedLinearDisplayP3
                guard let linCS = CGColorSpace(name: linName),
                      let cg = ctx.createCGImage(hdrImg, from: hdrImg.extent, format: .RGBAh, colorSpace: linCS, deferred: false, calculateHDRStats: true),
                      let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil)
                else { return nil }
                CGImageDestinationAddImage(dest, cg, props as CFDictionary)
                return CGImageDestinationFinalize(dest) ? out : nil

            case .exr:
                do {
                    try ctx.writeOpenEXRRepresentation(of: hdrImg, to: out, options: [:])
                    return out
                } catch { return nil }
            }
        }

        // SDR export (ProRAW uses edr=0 base matching Preview.app; standard RAW uses unified EDR + systemToneMap)
        var sdrImg = sdrBaseImage(for: f, url: url, params: params, hdrImg: img, cacheKeyPrefix: maskKey)
        if o.size != .original {
            sdrImg = Self.lanczosDownscale(sdrImg, maxLongEdge: CGFloat(o.size.rawValue))
        }
        if o.format == .exr {
            do {
                try ctx.writeOpenEXRRepresentation(of: sdrImg.settingProperties(ciMeta), to: out, options: [:])
                return out
            } catch { return nil }
        }
        let sdrSpace: CFString = switch o.colorSpace {
        case .sRGB: CGColorSpace.sRGB
        case .p3: CGColorSpace.displayP3
        case .rec2020: CGColorSpace.itur_2020_sRGBGamma
        }
        let opaqueSDR = o.format.lossy ? sdrImg.settingAlphaOne(in: sdrImg.extent) : sdrImg
        let ciFormat: CIFormat = o.format == .tiff ? .RGBA16 : (o.format.lossy ? .RGBX8 : .RGBA8)
        guard let cs = CGColorSpace(name: sdrSpace),
              let cg = ctx.createCGImage(opaqueSDR, from: opaqueSDR.extent, format: ciFormat, colorSpace: cs),
              let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil)
        else { return nil }
        if o.format.lossy {
            props[kCGImageDestinationLossyCompressionQuality] = o.quality
            props[kCGImageDestinationEmbedThumbnail] = true
        }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out : nil
    }

    static func clampedGainMapScale(_ gainMapScale: CGFloat) -> CGFloat {
        CGFloat(min(1.0, max(0.1, Double(gainMapScale))))
    }

    static func heifGainMapSubsampleFactor(for gainMapScale: CGFloat) -> Int {
        let clampedScale = Double(clampedGainMapScale(gainMapScale))
        return min(10, max(1, Int((1.0 / clampedScale).rounded())))
    }

    static func alignedGainMapBytesPerRow(width: Int) -> Int {
        ((max(1, width) + 63) / 64) * 64
    }

    /// Encodes an `(hdr, sdr)` pair using Apple's native ISO 21496-1 Gain Map pipeline
    /// (`kCGImageDestinationEncodeToISOGainmap`), using fast JPEG encoding (identical ISO Gain Map
    /// & XMP metadata to HEIF, ~5x faster than HEVC encode/decode).
    private func encodeAppleISOGainMap(hdr: CIImage, sdr: CIImage, colorSpace: CGColorSpace, quality: Double,
                                       gainMapScale: CGFloat = 0.5) -> Data? {
        let hdrOpaque = hdr.settingAlphaOne(in: hdr.extent)
        let sdrOpaque = sdr.settingAlphaOne(in: hdrOpaque.extent)
        let subsampleFactor = Self.heifGainMapSubsampleFactor(for: gainMapScale)
        let encodeOpts: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
            CIImageRepresentationOption(rawValue: kCGImageDestinationEncodeRequest as String): kCGImageDestinationEncodeToISOGainmap,
            CIImageRepresentationOption(rawValue: kCGImageDestinationEncodeRequestOptions as String): [
                kCGImageDestinationEncodeBaseIsSDR: true,
                "kCGImageDestinationEncodeBaseColorSpace": colorSpace,
                "kCGImageDestinationEncodeAlternateColorSpace": colorSpace,
                "kCGImageDestinationEncodeGainMapSubsampleFactor": subsampleFactor,
                kCGImagePropertyColorModel: kCGImagePropertyColorModelGray,
            ] as [AnyHashable: Any],
            .hdrImage: hdrOpaque,
        ]
        return ctx.jpegRepresentation(of: sdrOpaque, colorSpace: colorSpace, options: encodeOpts)
            ?? ctx.heifRepresentation(of: sdrOpaque, format: .RGBA8, colorSpace: colorSpace, options: encodeOpts)
    }

    private static func extractISOGainMap(
        from data: Data,
        primaryWidth: Int? = nil,
        primaryHeight: Int? = nil,
        gainMapScale: CGFloat? = nil
    ) -> (cgImage: CGImage, minStops: Double, maxStops: Double, gamma: Double, resized: Bool)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              var aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any]
        else { return nil }

        let origW = ((aux[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any])?["Width"] as? NSNumber)?.intValue
        if let pw = primaryWidth, let ph = primaryHeight, let scale = gainMapScale {
            aux = resized8BitGainMapAuxiliaryInfo(aux, primaryWidth: pw, primaryHeight: ph, gainMapScale: scale)
        }
        guard let desc = aux[kCGImageAuxiliaryDataInfoDataDescription] as? [CFString: Any],
              let rawData = aux[kCGImageAuxiliaryDataInfoData] as? Data,
              let w = desc[kCGImagePropertyWidth] as? Int,
              let h = desc[kCGImagePropertyHeight] as? Int,
              let bpr = desc[kCGImagePropertyBytesPerRow] as? Int,
              let provider = CGDataProvider(data: rawData as CFData)
        else { return nil }
        let grayCS = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2) ?? CGColorSpaceCreateDeviceGray()
        guard let cg = CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: bpr,
            space: grayCS, bitmapInfo: CGBitmapInfo(rawValue: 0),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ) else { return nil }

        var minStops = 0.0
        var maxStops = 2.0
        var gamma = 1.0
        if let obj = aux[kCGImageAuxiliaryDataInfoMetadata] {
            let ref = obj as CFTypeRef
            if CFGetTypeID(ref) == CGImageMetadataGetTypeID(),
               let metaData = CGImageMetadataCreateXMPData(ref as! CGImageMetadata, nil) as Data?,
               let xmp = String(data: metaData, encoding: .utf8) {
                if let mn = xmlTag("HDRToneMap:GainMapMin", in: xmp).flatMap(Double.init) { minStops = max(-4.0, mn) }
                if let mx = xmlTag("HDRToneMap:GainMapMax", in: xmp).flatMap(Double.init) { maxStops = max(minStops + 0.05, mx) }
                if let gm = xmlTag("HDRToneMap:Gamma", in: xmp).flatMap(Double.init) { gamma = max(0.05, gm) }
            }
        }
        return (cg, minStops, maxStops, gamma, origW != nil && origW != w)
    }

    /// Bilinearly downsamples an 8-bit grayscale Gain Map auxiliary dictionary when ImageIO
    /// outputs a gain map larger than `gainMapScale` (for example, macOS ImageIO ignores
    /// `kCGImageDestinationEncodeGainMapSubsampleFactor` when the primary long edge is < 1500px).
    static func resized8BitGainMapAuxiliaryInfo(
        _ info: [CFString: Any],
        primaryWidth: Int,
        primaryHeight: Int,
        gainMapScale: CGFloat
    ) -> [CFString: Any] {
        guard let description = info[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
              let data = info[kCGImageAuxiliaryDataInfoData] as? Data else {
            return info
        }
        let sourceWidth = (description["Width"] as? NSNumber)?.intValue ?? 0
        let sourceHeight = (description["Height"] as? NSNumber)?.intValue ?? 0
        let sourceBytesPerRow = (description["BytesPerRow"] as? NSNumber)?.intValue ?? sourceWidth
        guard sourceWidth > 0, sourceHeight > 0,
              sourceBytesPerRow >= sourceWidth,
              data.count >= sourceBytesPerRow * sourceHeight,
              primaryWidth > 0, primaryHeight > 0 else {
            return info
        }

        let requestedScale = clampedGainMapScale(gainMapScale)
        let currentScale = max(CGFloat(sourceWidth) / CGFloat(primaryWidth),
                               CGFloat(sourceHeight) / CGFloat(primaryHeight))
        guard currentScale > requestedScale + 0.001 else {
            return info
        }

        let targetWidth = max(1, Int((CGFloat(primaryWidth) * requestedScale).rounded()))
        let targetHeight = max(1, Int((CGFloat(primaryHeight) * requestedScale).rounded()))
        let targetBytesPerRow = alignedGainMapBytesPerRow(width: targetWidth)
        var resizedData = Data(count: targetBytesPerRow * targetHeight)

        let vImageOK: Bool = data.withUnsafeBytes { srcRaw in
            resizedData.withUnsafeMutableBytes { dstRaw in
                guard let srcPtr = srcRaw.baseAddress, let dstPtr = dstRaw.baseAddress else { return false }
                var srcBuf = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: srcPtr),
                    height: vImagePixelCount(sourceHeight),
                    width: vImagePixelCount(sourceWidth),
                    rowBytes: sourceBytesPerRow
                )
                var dstBuf = vImage_Buffer(
                    data: dstPtr,
                    height: vImagePixelCount(targetHeight),
                    width: vImagePixelCount(targetWidth),
                    rowBytes: targetBytesPerRow
                )
                return vImageScale_Planar8(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageHighQualityResampling)) == kvImageNoError
            }
        }
        guard vImageOK else { return info }

        var updatedDescription = description
        updatedDescription["Width"] = targetWidth
        updatedDescription["Height"] = targetHeight
        updatedDescription["BytesPerRow"] = targetBytesPerRow
        var updatedInfo = info
        updatedInfo[kCGImageAuxiliaryDataInfoDataDescription] = updatedDescription
        updatedInfo[kCGImageAuxiliaryDataInfoData] = resizedData
        return updatedInfo
    }

    /// Writes an 8-bit SDR base image (matching `SDR 兼容预览` tone mapping) plus BOTH
    /// ISO 21496-1 (`ISOGainMap`) and Apple/Ultra HDR (`HDRGainMap` + `GContainer` / `hdrgm`)
    /// metadata for cross-device compatibility across Apple Photos, Xiaomi/Android, and WeChat.
    private func writeDualGainMap(hdrImg: CIImage, sdrBase: CIImage? = nil, to out: URL, type: UTType,
                                  colorSpace: ExportColorSpace, quality: Double,
                                  gainMapScale: CGFloat = 0.5,
                                  baseProps: [CFString: Any]) -> URL? {
        let hdrOpaque = hdrImg.settingAlphaOne(in: hdrImg.extent)
        let sdrBaseCI = (sdrBase ?? HDRPipeline.toneMapToSDR(hdrOpaque, ctx: ctx)).settingAlphaOne(in: hdrOpaque.extent)
        let baseCSName = colorSpace == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3
        guard let baseCS = CGColorSpace(name: baseCSName) else { return nil }

        // Render the clean 8-bit SDR base image once directly (avoiding HEVC decode & double lossy compression)
        guard let baseSDR = ctx.createCGImage(sdrBaseCI, from: hdrOpaque.extent, format: .RGBX8, colorSpace: baseCS, deferred: false),
              let tmpGM = encodeAppleISOGainMap(hdr: hdrOpaque, sdr: CIImage(cgImage: baseSDR), colorSpace: baseCS,
                                                quality: max(0.90, quality), gainMapScale: gainMapScale),
              let tmpSrc = CGImageSourceCreateWithData(tmpGM as CFData, nil),
              let rawIsoAux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(tmpSrc, 0, kCGImageAuxiliaryDataTypeISOGainMap) as? [CFString: Any]
        else { return nil }

        let isoAux = Self.resized8BitGainMapAuxiliaryInfo(
            rawIsoAux,
            primaryWidth: baseSDR.width,
            primaryHeight: baseSDR.height,
            gainMapScale: gainMapScale
        )

        let fallbackStops = max(0.1, log2(Double(max(1.05, hdrImg.contentHeadroom))))
        let isoMeta: CGImageMetadata? = isoAux[kCGImageAuxiliaryDataInfoMetadata].flatMap { obj in
            let ref = obj as CFTypeRef
            return CFGetTypeID(ref) == CGImageMetadataGetTypeID() ? (ref as! CGImageMetadata) : nil
        }
        let isoXMP: String = {
            guard let isoMeta,
                  let data = CGImageMetadataCreateXMPData(isoMeta, nil) as Data?,
                  let s = String(data: data, encoding: .utf8)
            else { return "" }
            return s
        }()

        let altHeadroom = Self.xmlTag("HDRToneMap:AlternateHeadroom", in: isoXMP) ?? String(format: "%.6f", fallbackStops)
        let gmMin = Self.xmlTag("HDRToneMap:GainMapMin", in: isoXMP) ?? "0.000000"
        let gmMax = Self.xmlTag("HDRToneMap:GainMapMax", in: isoXMP) ?? altHeadroom
        let gamma = Self.xmlTag("HDRToneMap:Gamma", in: isoXMP) ?? "1.000000"
        let baseOff = Self.xmlTag("HDRToneMap:BaseOffset", in: isoXMP) ?? "0.015625"
        let altOff = Self.xmlTag("HDRToneMap:AlternateOffset", in: isoXMP) ?? "0.015625"
        let stops = max(0.05, Double(altHeadroom) ?? fallbackStops)
        let capMax = String(format: "%.6f", stops)
        let appleHeadroomLinear = String(format: "%.6f", exp2(stops))

        let appleMeta = CGImageMetadataCreateMutable()
        CGImageMetadataRegisterNamespaceForPrefix(appleMeta, "http://ns.apple.com/HDRGainMap/1.0/" as CFString, "HDRGainMap" as CFString, nil)
        CGImageMetadataRegisterNamespaceForPrefix(appleMeta, "http://ns.adobe.com/hdr-gain-map/1.0/" as CFString, "hdrgm" as CFString, nil)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "HDRGainMap:HDRGainMapVersion" as CFString, "131072" as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "HDRGainMap:HDRGainMapHeadroom" as CFString, appleHeadroomLinear as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:Version" as CFString, "1.0" as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:BaseRenditionIsHDR" as CFString, "False" as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:HDRCapacityMin" as CFString, "0.0" as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:HDRCapacityMax" as CFString, capMax as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:GainMapMin" as CFString, gmMin as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:GainMapMax" as CFString, gmMax as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:Gamma" as CFString, gamma as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:OffsetSDR" as CFString, baseOff as CFString)
        CGImageMetadataSetValueWithPath(appleMeta, nil, "hdrgm:OffsetHDR" as CFString, altOff as CFString)

        var appleAux = isoAux
        appleAux[kCGImageAuxiliaryDataInfoMetadata] = appleMeta

        // Apple legacy MakerApple headroom curve keys (33 & 48)
        let clampedStops = min(3.0, max(0.1, stops))
        let maker33: Double
        let maker48: Double
        if clampedStops >= 2.303 {
            maker33 = 1.0; maker48 = max(0.0, (3.0 - clampedStops) / 70.0)
        } else if clampedStops >= 1.80 {
            maker33 = 1.0; maker48 = (2.303 - clampedStops) / 0.303
        } else if clampedStops >= 1.601 {
            maker33 = 0.0; maker48 = (1.80 - clampedStops) / 20.0
        } else {
            maker33 = 0.0; maker48 = min(15.0, (1.601 - clampedStops) / 0.101)
        }

        var finalProps = baseProps
        finalProps[kCGImageDestinationLossyCompressionQuality] = quality
        finalProps[kCGImageDestinationEmbedThumbnail] = true
        finalProps[kCGImagePropertyMakerAppleDictionary] = ["33": maker33, "48": maker48]

        let rawOut = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(rawOut, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, baseSDR, finalProps as CFDictionary)
        CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeISOGainMap, isoAux as CFDictionary)
        CGImageDestinationAddAuxiliaryDataInfo(dest, kCGImageAuxiliaryDataTypeHDRGainMap, appleAux as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }

        var finalData = rawOut as Data
        if type == .jpeg,
           let patched = Self.patchUltraHDRJPEG(finalData,
                                                gmMin: gmMin, gmMax: gmMax, gamma: gamma,
                                                baseOff: baseOff, altOff: altOff,
                                                capMax: capMax, appleHeadroomLinear: appleHeadroomLinear,
                                                thumbJPEG: Self.makeThumbnailJPEG(baseSDR, colorSpace: baseCS)) {
            finalData = patched
        }
        do {
            try finalData.write(to: out, options: .atomic)
            return out
        } catch {
            return nil
        }
    }

    private static func xmlTag(_ name: String, in xmp: String) -> String? {
        guard let r1 = xmp.range(of: "<\(name)>"),
              let r2 = xmp.range(of: "</\(name)>", range: r1.upperBound..<xmp.endIndex)
        else { return nil }
        return String(xmp[r1.upperBound..<r2.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeAPP1XMP(_ xmp: String) -> [UInt8] {
        let header = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
        let body = Array(xmp.utf8)
        let segLen = 2 + header.count + body.count
        var out: [UInt8] = [0xFF, 0xE1, UInt8((segLen >> 8) & 0xFF), UInt8(segLen & 0xFF)]
        out.append(contentsOf: header)
        out.append(contentsOf: body)
        return out
    }

    /// Walks JPEG markers by segment length (skipping embedded EXIF thumbnails) and returns
    /// the byte index immediately following the image's EOI (`FF D9`) marker.
    static func findJPEGBoundary(_ b: [UInt8], from start: Int) -> Int? {
        guard start + 2 <= b.count, b[start] == 0xFF, b[start + 1] == 0xD8 else { return nil }
        var i = start + 2
        while i + 1 < b.count {
            if b[i] != 0xFF { i += 1; continue }
            while i < b.count && b[i] == 0xFF { i += 1 }
            if i >= b.count { return nil }
            let marker = b[i]
            i += 1
            if marker == 0xD9 { return i }
            if marker == 0x00 || (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 { continue }
            guard i + 2 <= b.count else { return nil }
            let segLen = (Int(b[i]) << 8) | Int(b[i + 1])
            guard segLen >= 2, i + segLen <= b.count else { return nil }
            if marker == 0xDA {
                i += segLen
                while i + 1 < b.count {
                    if b[i] == 0xFF {
                        let next = b[i + 1]
                        if next == 0x00 || (next >= 0xD0 && next <= 0xD7) { i += 2; continue }
                        if next == 0xFF { i += 1; continue }
                        if next == 0xD9 { return i + 2 }
                    }
                    i += 1
                }
                return nil
            }
            i += segLen
        }
        return nil
    }

    private static func makeThumbnailJPEG(_ cg: CGImage, colorSpace: CGColorSpace) -> [UInt8]? {
        let w = max(1, cg.width), h = max(1, cg.height)
        let k = min(1.0, 240.0 / Double(max(w, h)))
        let tw = max(1, Int((Double(w) * k).rounded()))
        let th = max(1, Int((Double(h) * k).rounded()))
        guard let ctx = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let thumbCG = ctx.makeImage() else { return nil }
        let thumbData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(thumbData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, thumbCG, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return [UInt8](thumbData as Data)
    }

    private static func injectExifThumbnailIfMissing(_ exifSeg: [UInt8], thumbJPEG: [UInt8]) -> [UInt8]? {
        let exifSig: [UInt8] = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00]
        guard exifSeg.count >= 18,
              exifSeg[0] == 0xFF, exifSeg[1] == 0xE1,
              Array(exifSeg[4..<10]) == exifSig
        else { return nil }

        var seg = exifSeg
        let tiff = 10
        let le = (seg[tiff] == 0x49 && seg[tiff + 1] == 0x49)
        func r16(_ o: Int) -> Int { le ? (Int(seg[o]) | (Int(seg[o + 1]) << 8)) : ((Int(seg[o]) << 8) | Int(seg[o + 1])) }
        func r32(_ o: Int) -> Int {
            le ? (Int(seg[o]) | (Int(seg[o + 1]) << 8) | (Int(seg[o + 2]) << 16) | (Int(seg[o + 3]) << 24))
               : ((Int(seg[o]) << 24) | (Int(seg[o + 1]) << 16) | (Int(seg[o + 2]) << 8) | Int(seg[o + 3]))
        }
        func u16Bytes(_ v: UInt16) -> [UInt8] {
            le ? [UInt8(v & 0xFF), UInt8(v >> 8)] : [UInt8(v >> 8), UInt8(v & 0xFF)]
        }
        func u32Bytes(_ v: UInt32) -> [UInt8] {
            le ? [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)]
               : [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        }

        let ifd0 = tiff + r32(tiff + 4)
        guard ifd0 >= tiff, ifd0 + 2 <= seg.count else { return nil }
        let cnt0 = r16(ifd0)
        let nextIFDPos = ifd0 + 2 + cnt0 * 12
        guard nextIFDPos + 4 <= seg.count else { return nil }
        if r32(nextIFDPos) != 0 { return nil }

        if seg.count % 2 == 1 { seg.append(0) }
        let ifd1Rel = UInt32(seg.count - tiff)
        let thumbRel = ifd1Rel + 42

        let relBytes = u32Bytes(ifd1Rel)
        for k in 0..<4 { seg[nextIFDPos + k] = relBytes[k] }

        seg.append(contentsOf: u16Bytes(3))
        // Compression = 6 (JPEG), left-aligned SHORT in 4-byte TIFF field
        seg.append(contentsOf: u16Bytes(0x0103))
        seg.append(contentsOf: u16Bytes(3))
        seg.append(contentsOf: u32Bytes(1))
        seg.append(contentsOf: u16Bytes(6))
        seg.append(contentsOf: [0, 0])
        // JPEGInterchangeFormat
        seg.append(contentsOf: u16Bytes(0x0201))
        seg.append(contentsOf: u16Bytes(4))
        seg.append(contentsOf: u32Bytes(1))
        seg.append(contentsOf: u32Bytes(thumbRel))
        // JPEGInterchangeFormatLength
        seg.append(contentsOf: u16Bytes(0x0202))
        seg.append(contentsOf: u16Bytes(4))
        seg.append(contentsOf: u32Bytes(1))
        seg.append(contentsOf: u32Bytes(UInt32(thumbJPEG.count)))
        seg.append(contentsOf: u32Bytes(0))
        seg.append(contentsOf: thumbJPEG)

        let newSegLen = seg.count - 2
        guard newSegLen <= 65535 else { return nil }
        seg[2] = UInt8((newSegLen >> 8) & 0xFF)
        seg[3] = UInt8(newSegLen & 0xFF)
        return seg
    }

    /// Injects Google/Android Ultra HDR `GContainer` APP1 XMP into the primary JPEG,
    /// `hdrgm` attribute XMP + Apple `HDRGainMap` into the secondary gain-map JPEG,
    /// ensures an EXIF IFD1 thumbnail exists, and synchronizes `APP2 MPF` `MPEntry` lengths and offset.
    static func patchUltraHDRJPEG(
        _ raw: Data,
        gmMin: String, gmMax: String, gamma: String,
        baseOff: String, altOff: String, capMax: String, appleHeadroomLinear: String,
        thumbJPEG: [UInt8]? = nil
    ) -> Data? {
        let b = [UInt8](raw)
        guard let primaryEnd = findJPEGBoundary(b, from: 0),
              primaryEnd < b.count,
              let secondaryEnd = findJPEGBoundary(b, from: primaryEnd)
        else { return nil }

        let xapSig = Array("http://ns.adobe.com/xap/1.0/\0".utf8)
        let mpfSig: [UInt8] = [0x4D, 0x50, 0x46, 0x00]

        let secXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:apdi="http://ns.apple.com/pixeldatainfo/1.0/"
            xmlns:HDRGainMap="http://ns.apple.com/HDRGainMap/1.0/"
            xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"
            hdrgm:Version="1.0"
            hdrgm:BaseRenditionIsHDR="False"
            hdrgm:HDRCapacityMin="0.0"
            hdrgm:HDRCapacityMax="\(capMax)"
            hdrgm:GainMapMin="\(gmMin)"
            hdrgm:GainMapMax="\(gmMax)"
            hdrgm:Gamma="\(gamma)"
            hdrgm:OffsetSDR="\(baseOff)"
            hdrgm:OffsetHDR="\(altOff)">
           <apdi:AuxiliaryImageType>urn:com:apple:photo:2020:aux:hdrgainmap</apdi:AuxiliaryImageType>
           <apdi:NativeFormat>1278226488</apdi:NativeFormat>
           <apdi:StoredFormat>1278226488</apdi:StoredFormat>
           <HDRGainMap:HDRGainMapVersion>131072</HDRGainMap:HDRGainMapVersion>
           <HDRGainMap:HDRGainMapHeadroom>\(appleHeadroomLinear)</HDRGainMap:HDRGainMapHeadroom>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let secAPP1 = makeAPP1XMP(secXMP)
        var newSec: [UInt8] = [0xFF, 0xD8]
        var insertedSecXMP = false
        var si = primaryEnd + 2
        while si + 1 < secondaryEnd {
            guard b[si] == 0xFF else { break }
            let marker = b[si + 1]
            if marker == 0xDA {
                if !insertedSecXMP { newSec.append(contentsOf: secAPP1); insertedSecXMP = true }
                newSec.append(contentsOf: b[si..<secondaryEnd])
                break
            }
            guard si + 4 <= secondaryEnd else { break }
            let segLen = (Int(b[si + 2]) << 8) | Int(b[si + 3])
            let segEnd = si + 2 + segLen
            guard segLen >= 2, segEnd <= secondaryEnd else { break }
            let payloadStart = si + 4
            if marker == 0xE1,
               payloadStart + xapSig.count <= segEnd,
               Array(b[payloadStart..<(payloadStart + xapSig.count)]) == xapSig {
                if !insertedSecXMP { newSec.append(contentsOf: secAPP1); insertedSecXMP = true }
            } else {
                newSec.append(contentsOf: b[si..<segEnd])
            }
            si = segEnd
        }
        guard insertedSecXMP else { return nil }

        let priXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="XMP Core 6.0.0">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:hdrgm="http://ns.adobe.com/hdr-gain-map/1.0/"
            xmlns:Container="http://ns.google.com/photos/1.0/container/"
            xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
            hdrgm:Version="1.0">
           <Container:Directory>
            <rdf:Seq>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Semantic="Primary" Item:Mime="image/jpeg"/>
             </rdf:li>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Semantic="GainMap" Item:Mime="image/jpeg" Item:Length="\(newSec.count)"/>
             </rdf:li>
            </rdf:Seq>
           </Container:Directory>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let priAPP1 = makeAPP1XMP(priXMP)
        var newPri: [UInt8] = [0xFF, 0xD8]
        var insertedPriXMP = false
        var mpfTiffOffset: Int?
        var pi = 2
        while pi + 1 < primaryEnd {
            guard b[pi] == 0xFF else { break }
            let marker = b[pi + 1]
            if marker == 0xDA {
                if !insertedPriXMP { newPri.append(contentsOf: priAPP1); insertedPriXMP = true }
                newPri.append(contentsOf: b[pi..<primaryEnd])
                break
            }
            guard pi + 4 <= primaryEnd else { break }
            let segLen = (Int(b[pi + 2]) << 8) | Int(b[pi + 3])
            let segEnd = pi + 2 + segLen
            guard segLen >= 2, segEnd <= primaryEnd else { break }
            let payloadStart = pi + 4
            if marker == 0xE1,
               payloadStart + xapSig.count <= segEnd,
               Array(b[payloadStart..<(payloadStart + xapSig.count)]) == xapSig {
                if !insertedPriXMP { newPri.append(contentsOf: priAPP1); insertedPriXMP = true }
            } else if marker == 0xE1,
                      let thumbJPEG,
                      let patchedExif = injectExifThumbnailIfMissing(Array(b[pi..<segEnd]), thumbJPEG: thumbJPEG) {
                newPri.append(contentsOf: patchedExif)
            } else {
                if marker == 0xE2,
                   payloadStart + 4 <= segEnd,
                   Array(b[payloadStart..<(payloadStart + 4)]) == mpfSig {
                    if !insertedPriXMP { newPri.append(contentsOf: priAPP1); insertedPriXMP = true }
                    mpfTiffOffset = newPri.count + 8 // FF E2 lenH lenL M P F \0
                }
                newPri.append(contentsOf: b[pi..<segEnd])
            }
            pi = segEnd
        }

        if let tiff = mpfTiffOffset, tiff + 8 <= newPri.count {
            let le = (newPri[tiff] == 0x49 && newPri[tiff + 1] == 0x49)
            func r16(_ o: Int) -> Int {
                le ? (Int(newPri[o]) | (Int(newPri[o + 1]) << 8)) : ((Int(newPri[o]) << 8) | Int(newPri[o + 1]))
            }
            func r32(_ o: Int) -> Int {
                le ? (Int(newPri[o]) | (Int(newPri[o + 1]) << 8) | (Int(newPri[o + 2]) << 16) | (Int(newPri[o + 3]) << 24))
                   : ((Int(newPri[o]) << 24) | (Int(newPri[o + 1]) << 16) | (Int(newPri[o + 2]) << 8) | Int(newPri[o + 3]))
            }
            func w32(_ o: Int, _ val: UInt32) {
                if le {
                    newPri[o] = UInt8(val & 0xFF); newPri[o + 1] = UInt8((val >> 8) & 0xFF)
                    newPri[o + 2] = UInt8((val >> 16) & 0xFF); newPri[o + 3] = UInt8((val >> 24) & 0xFF)
                } else {
                    newPri[o] = UInt8((val >> 24) & 0xFF); newPri[o + 1] = UInt8((val >> 16) & 0xFF)
                    newPri[o + 2] = UInt8((val >> 8) & 0xFF); newPri[o + 3] = UInt8(val & 0xFF)
                }
            }
            let ifdOff = tiff + r32(tiff + 4)
            if ifdOff + 2 <= newPri.count {
                let cnt = r16(ifdOff)
                for e in 0..<cnt {
                    let eo = ifdOff + 2 + e * 12
                    guard eo + 12 <= newPri.count else { break }
                    if r16(eo) == 0xB002 && r32(eo + 4) >= 32 {
                        let mpOff = tiff + r32(eo + 8)
                        if mpOff + 32 <= newPri.count {
                            w32(mpOff + 4, UInt32(newPri.count))
                            w32(mpOff + 20, UInt32(newSec.count))
                            w32(mpOff + 24, UInt32(newPri.count - tiff))
                        }
                    }
                }
            }
        }

        var out = Data(capacity: newPri.count + newSec.count)
        out.append(contentsOf: newPri)
        out.append(contentsOf: newSec)
        return out
    }

    /// Edited thumbnail from a small decode, not kept in the preview cache.
    func thumbnail(url: URL, params: Params) -> CGImage? {
        let src: DecodeSource
        if AppModel.isRAW(url), let f = makeRAWFilter(url) {
            let long = max(f.nativeSize.width, f.nativeSize.height, 1)
            f.scaleFactor = Float(min(1, 400 / long))
            f.isDraftModeEnabled = true
            src = .raw(f, nil)
        } else if let r = decodeRaster(url, maxLongEdge: 400) {
            src = .raster(r)
        } else {
            return nil
        }
        var thumbParams = params
        thumbParams.hdr = false
        guard let img = build(src, thumbParams, url: url) else { return nil }
        let e = img.extent
        let k = min(1, 400 / max(e.width, e.height, 1))
        let w = max(1, Int((e.width * k).rounded())), h = max(1, Int((e.height * k).rounded()))
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let scaled = img
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: k, y: k))
            .cropped(to: rect)
        let small = HDRPipeline.toneMapToSDR(scaled, ctx: ctx).cropped(to: rect)
        return ctx.createCGImage(small, from: rect, format: .RGBA8,
                                 colorSpace: CGColorSpace(name: CGColorSpace.displayP3), deferred: false)
    }

    /// Tone-maps any HDR, wide-bit-depth, or extended-range image to 8-bit Display P3 SDR.
    static func ensureSDR(_ cg: CGImage) -> CGImage {
        let isExtended = cg.bitsPerComponent > 8
            || (cg.colorSpace.map { CGColorSpaceUsesExtendedRange($0) || $0.isHDR() } ?? false)
            || cg.contentHeadroom > 1.01
        guard isExtended else { return cg }
        let ci = CIImage(cgImage: cg)
        let mapped = HDRPipeline.toneMapToSDR(ci, ctx: sdrDownscaleCtx)
        return sdrDownscaleCtx.createCGImage(mapped, from: mapped.extent.integral, format: .RGBA8,
                                             colorSpace: CGColorSpace(name: CGColorSpace.displayP3)) ?? cg
    }

    static func downscale(_ cg: CGImage, maxEdge: Int) -> CGImage? {
        let isExtended = cg.bitsPerComponent > 8
            || (cg.colorSpace.map { CGColorSpaceUsesExtendedRange($0) || $0.isHDR() } ?? false)
            || cg.contentHeadroom > 1.01
        if isExtended {
            let k = min(1, CGFloat(maxEdge) / CGFloat(max(cg.width, cg.height, 1)))
            let w = max(1, Int((CGFloat(cg.width) * k).rounded()))
            let h = max(1, Int((CGFloat(cg.height) * k).rounded()))
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            let ci = CIImage(cgImage: cg)
                .clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: k, y: k))
                .cropped(to: rect)
            let mapped = HDRPipeline.toneMapToSDR(ci, ctx: sdrDownscaleCtx).cropped(to: rect)
            return sdrDownscaleCtx.createCGImage(mapped, from: rect, format: .RGBA8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
        }
        let k = min(1, Double(maxEdge) / Double(max(cg.width, cg.height)))
        let w = max(1, Int(Double(cg.width) * k)), h = max(1, Int(Double(cg.height) * k))
        let space = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()
    }

    /// Fast embedded JPEG thumbnail from the RAW/image file without invoking RawCamera.
    static func embeddedThumbnail(_ url: URL, maxEdge: Int) -> Rendered? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return Rendered(image: ensureSDR(cg))
    }

    /// Parallel ImageIO thumbnail decoded directly from a non-RAW raster file with EXIF orientation applied.
    static func rasterThumbnail(_ url: URL, maxEdge: Int) -> Rendered? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return Rendered(image: ensureSDR(cg))
    }

    /// Actor-serialized fallback when a file lacks an embedded JPEG thumbnail, avoiding concurrent RawCamera calls.
    func fallbackThumbnail(url: URL, maxEdge: Int) -> Rendered? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return Rendered(image: Self.ensureSDR(cg))
    }

    // MARK: processing graph

    /// Computes the Core Image `straighten` angle (CCW degrees, clamped to `[-15, 15]`)
    /// from an Apple CoreMotion `AccelerationVector` `(ax, ay, az)` and EXIF orientation.
    /// Returns `nil` for flat-lay/overhead shots (`inPlane < 0.25`) where roll is ill-defined.
    static func accelerometerHorizonAngle(ax: Double, ay: Double, az: Double,
                                          exifOrientation: Int, flipH: Bool = false) -> Double? {
        _ = az
        let gu: Double
        let gv: Double
        switch exifOrientation {
        case 1, 2: gu = -ay; gv = ax
        case 3, 4: gu = ay; gv = -ax
        case 6, 5: gu = ax; gv = ay
        case 8, 7: gu = -ax; gv = -ay
        default:   gu = -ay; gv = ax
        }
        guard hypot(gu, gv) >= 0.25 else { return nil }
        var deg = -atan2(gu, -gv) * 180.0 / .pi
        if flipH { deg = -deg }
        guard abs(deg) <= 45 else { return nil }
        return min(15, max(-15, deg))
    }

    /// Reads hardware gravity/accelerometer roll metadata (e.g. iPhone `MakerApple["8"]`
    /// `AccelerationVector`) without decoding pixels. Returns `nil` if absent (e.g. Sony ARW).
    static func metadataHorizonAngle(for url: URL, flipH: Bool = false) -> Double? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let apple = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any],
              let vec = apple["8"] as? [Any], vec.count >= 3 else { return nil }
        func num(_ v: Any) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }
        guard let ax = num(vec[0]), let ay = num(vec[1]), let az = num(vec[2]) else { return nil }
        let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return accelerometerHorizonAngle(ax: ax, ay: ay, az: az, exifOrientation: orient, flipH: flipH)
    }

    /// Angle in degrees to put into `straighten` so the horizon is level, or nil.
    /// Prefers embedded hardware gravity/accelerometer metadata (iPhone RAW/HEIC/JPG)
    /// and falls back to Vision horizon detection (Sony ARW, overhead shots, etc.).
    func detectHorizon(url: URL, params: Params) -> Double? {
        if params.guides.isEmpty,
           let gyroAngle = Self.metadataHorizonAngle(for: url, flipH: params.flipH) {
            return gyroAngle
        }
        var p = params
        p.straighten = 0
        guard let f = previewSource(url), let img = build(f, p, skip: .crop) else { return nil }
        let k = 1024 / max(img.extent.width, img.extent.height)
        let small = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cg = ctx.createCGImage(small, from: small.extent.integral) else { return nil }
        let r = VNDetectHorizonRequest()
        try? VNImageRequestHandler(cgImage: cg).perform([r])
        guard let a = r.results?.first?.angle else { return nil }
        return min(15, max(-15, a * 180 / .pi))
    }

    private static func estimateHeadroomEV(_ img: CIImage, ctx: CIContext) -> Double {
        let e = img.extent
        guard e.width > 0, e.height > 0 else { return 0 }
        let long = max(e.width, e.height)
        let sample: CIImage
        if long > 320 {
            let s = 320.0 / long
            sample = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        } else {
            sample = img
        }
        let tagged = ctx.calculateHDRStats(for: sample) ?? sample
        return max(0.0, log2(max(1.0, Double(tagged.contentHeadroom))))
    }

    private func build(_ src: DecodeSource, _ p: Params, url: URL? = nil, cacheKeyPrefix: String = "", skip: RenderSkip = []) -> CIImage? {
        let lensProfile = p.lensCorrection ? url.flatMap { LensfunDB.shared.match(url: $0) } : nil
        var img: CIImage
        switch src {
        case .raw(let f, let embeddedGM):
            if p.aiDenoise, let v9 = Self.raw9DecoderVersion(for: f) {
                if f.decoderVersion != v9 { f.decoderVersion = v9 }
                ensureRAW9Resources(for: f, version: v9)
            } else if f.decoderVersion.rawValue.hasPrefix("9"), let std = Self.standardDecoderVersion(for: f) {
                f.decoderVersion = std
            }
            f.exposure = Float(p.exposure)
            if embeddedGM != nil {
                // Apple ProRAW DNG with embedded ISO 21496-1 Gain Map:
                // Decode with edr = 0 (exact ProRAW Local Tone Map base matching Preview.app SDR)
                // and expand HDR via the embedded Gain Map below (CIRAWFilter's edr > 0 ignores
                // the embedded Gain Map and darkens midtones).
                f.extendedDynamicRangeAmount = 0
            } else if f.isLocalToneMapSupported {
                f.extendedDynamicRangeAmount = p.hdr && p.hdrHeadroom > 0
                    ? Float(min(1.0, max(0.0, 0.5 + p.hdrHeadroom * 0.25)))
                    : 0
            } else {
                // Standard camera RAWs: decode SDR with edr = 0 so highlights roll off smoothly
                // (matching ImageIO / Preview.app without systemToneMap halo artifacts), and decode HDR
                // with edr capped at 1.0 (0.9 at default 2.0 EV headroom) to preserve true optical
                // highlights while avoiding CIRAWFilter's >1.0 red-channel halo overshoot.
                f.extendedDynamicRangeAmount = p.hdr && p.hdrHeadroom > 0
                    ? Float(min(1.0, max(0.0, p.hdrHeadroom * 0.45)))
                    : 0
            }
            if f.isHighlightRecoverySupported { f.isHighlightRecoveryEnabled = true }
            f.neutralTemperature = Float(p.temperature)
            f.neutralTint = Float(p.tint)
            f.boostAmount = Float(p.boost)
            if f.isSharpnessSupported { f.sharpnessAmount = 0 }
            if f.isDetailSupported { f.detailAmount = 0.5 }
            if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = Float(p.luminanceNR) }
            if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = Float(p.colorNR) }
            if f.isMoireReductionSupported { f.moireReductionAmount = Float(p.moire) }
            if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = p.lensCorrection && lensProfile == nil }
            guard let rawOut = f.outputImage else { return nil }
            img = rawOut

        case .raster(let r):
            img = (p.hdr && r.hasNativeHDR) ? (r.hdr ?? r.sdr) : r.sdr
            if abs(p.exposure) > 1e-4 {
                img = img.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: p.exposure])
            }
            if abs(p.temperature - 6500) > 1.0 || abs(p.tint) > 0.1 {
                img = img.applyingFilter("CITemperatureAndTint", parameters: [
                    "inputNeutral": CIVector(x: p.temperature, y: p.tint),
                    "inputTargetNeutral": CIVector(x: 6500, y: 0),
                ])
            }
        }
        img = HDRPipeline.applyLensCorrection(img, lens: lensProfile, caRed: p.caRed, caBlue: p.caBlue, distortion: p.distortion)
        if p.cameraLook, p.cameraLookAmount > 0.001, let url,
           let lut = CameraLookMatcher.shared.lut(for: url, context: ctx) {
            img = CameraLookMatcher.apply(img, lut: lut, amount: p.cameraLookAmount)
        }
        if case .raw(_, let embeddedGM?) = src, p.hdr && p.hdrHeadroom > 0.001 {
            img = HDRPipeline.applyEmbeddedISOGainMap(img, gainMap: embeddedGM, headroomEV: p.hdrHeadroom)
        }
        if !p.customLUT.isEmpty, p.customLUTAmount > 0.001,
           let lut = CustomLUTStore.shared.lut(id: p.customLUT) {
            img = CameraLookMatcher.apply(img, lut: lut, amount: p.customLUTAmount)
        }

        // Unified GPU grading kernel in Display P3 so tone, saturation/vibrance,
        // curves/levels, and selective colour match identically between SDR and HDR.
        img = HDRPipeline.apply(img, params: p, expandHDR: false)
        if p.defringePurple > 0.001 || p.defringeGreen > 0.001 {
            img = HDRPipeline.defringe(
                img,
                purple: p.defringePurple,
                green: p.defringeGreen,
                radius: p.defringeRadius,
                purpleHue: (p.defringePurpleHueLo, p.defringePurpleHueHi),
                greenHue: (p.defringeGreenHueLo, p.defringeGreenHueHi)
            )
        }
        if abs(p.dehaze) > 0.001 {
            img = HDRPipeline.dehaze(img, amount: p.dehaze)
        }
        if abs(p.texture) > 0.001 || abs(p.clarity) > 0.001 {
            img = HDRPipeline.textureClarity(img, texture: p.texture, clarity: p.clarity)
        }
        if p.sharpness > 0.001 {
            img = HDRPipeline.sharpen(img, amount: p.sharpness, detail: p.detail)
        }
        if !src.skipLumaHDRBoost && p.hdr && p.hdrHeadroom > 0.001 {
            // Luminance-monotonic HDR boost (+0.35 EV base at default 2.0 EV headroom)
            // before Apple's ISO Gain Map encoder generates the smooth monochrome gain map.
            // When a conservatively exposed daylight RAW has little/no intrinsic optical
            // headroom above 1.0 (e.g. sunlit snow/clouds sitting at 0.6–0.9 linear),
            // smoothly blend in a highlight-selective lift so the Gain Map matches iPhone HDR;
            // high-headroom scenes (>= 1.0 EV, e.g. sunsets) have deficit == 0 (unchanged).
            let boostEV = Float(min(0.6, max(0.0, p.hdrHeadroom * 0.175)))
            let preHeadroomEV = Self.estimateHeadroomEV(img, ctx: ctx)
            let t = min(1.0, max(0.0, (preHeadroomEV - 0.05) / 0.95))
            let deficit = Float(1.0 - t * t * (3.0 - 2.0 * t))
            let extraHighlightEV = deficit * Float(min(1.6, max(0.0, p.hdrHeadroom * 0.52)))
            img = HDRPipeline.lumaHDRBoost(img, ev: boostEV, extraHighlightEV: extraHighlightEV, headroomEV: Float(p.hdrHeadroom))
        }

        // Geometry
        let turns = ((p.quarterTurns % 4) + 4) % 4
        if turns != 0 {
            img = img.oriented([.up, .right, .down, .left][turns])
        }
        if p.flipH { img = img.oriented(.upMirrored) }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        if !p.guides.isEmpty { img = Perspective.apply(img, guides: p.guides) }
        if !skip.contains(.straighten), p.straighten != 0 {
            let e = img.extent
            let a = p.straighten * .pi / 180
            let rotated = img.transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY)
                .concatenating(CGAffineTransform(rotationAngle: a)))
            let c = abs(cos(a)), s = abs(sin(a))
            let k = min(e.width / (e.width * c + e.height * s), e.height / (e.width * s + e.height * c))
            img = rotated.cropped(to: CGRect(x: -e.width * k / 2, y: -e.height * k / 2,
                                             width: e.width * k, height: e.height * k))
        }
        img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        let c = p.crop
        if !skip.contains(.crop), c != CGRect(x: 0, y: 0, width: 1, height: 1) {
            let e = img.extent
            let r = CGRect(x: e.width * c.minX, y: e.height * (1 - c.maxY), width: e.width * c.width, height: e.height * c.height)
            img = img.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        }
        img = img.cropped(to: img.extent.integral)
        if !p.healSpots.isEmpty { img = HDRPipeline.applyHealSpots(img, spots: p.healSpots) }
        if !p.masks.isEmpty { img = MaskPipeline.apply(img, masks: p.masks, cacheKeyPrefix: cacheKeyPrefix) }

        if p.vignette != 0 {
            let e = img.extent
            let v = CIFilter.vignetteEffect()
            v.inputImage = img
            v.center = CGPoint(x: e.midX, y: e.midY)
            v.radius = Float(max(e.width, e.height) * 0.55)
            v.intensity = Float(-p.vignette)
            v.falloff = 0.6
            img = v.outputImage?.cropped(to: e) ?? img
        }
        if p.grainAmount > 0 { img = Self.grain(img, p) }
        return img
    }

    /// Film grain: monochrome noise added mostly in the midtones. Size is
    /// relative to the image, so preview and full-size export look the same.
    private static func grain(_ img: CIImage, _ p: Params) -> CIImage {
        let e = img.extent
        let px = max(e.width, e.height) / 2400          // 1 at preview size
        let cell = px * (0.6 + 3 * p.grainSize)          // grain size in pixels
        guard let noise = CIFilter.randomGenerator().outputImage else { return img }
        var g = noise.transformed(by: CGAffineTransform(scaleX: cell, y: cell))
        // Smoother grain = more blur; rough grain keeps the hard edges.
        let blur = cell * 0.9 * (1 - p.grainRoughness)
        if blur > 0.3 { g = g.applyingGaussianBlur(sigma: blur) }
        // Grey noise centred on 0, alpha 0 so addition leaves alpha alone.
        let k = 0.22 * p.grainAmount * (1 + 0.6 * (1 - p.grainRoughness))
        let m = CIFilter.colorMatrix()
        m.inputImage = g
        let v = CIVector(x: k, y: 0, z: 0, w: 0)
        m.rVector = v; m.gVector = v; m.bVector = v
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
        m.biasVector = CIVector(x: -k / 2, y: -k / 2, z: -k / 2, w: 0)
        guard let delta = m.outputImage?.cropped(to: e) else { return img }
        // Less grain in deep shadows and bright highlights, as on film.
        let mid = CIFilter.toneCurve()
        mid.inputImage = img.applyingFilter("CIMaximumComponent")
        mid.point0 = CGPoint(x: 0, y: 0.35); mid.point1 = CGPoint(x: 0.25, y: 0.9)
        mid.point2 = CGPoint(x: 0.5, y: 1); mid.point3 = CGPoint(x: 0.75, y: 0.85)
        mid.point4 = CGPoint(x: 1, y: 0.4)
        let weighted = CIFilter.multiplyCompositing()
        weighted.inputImage = delta
        weighted.backgroundImage = mid.outputImage
        let add = CIFilter.additionCompositing()
        add.inputImage = (weighted.outputImage ?? delta).cropped(to: e)
        add.backgroundImage = img
        return add.outputImage?.cropped(to: e) ?? img
    }

    /// Average colour (extended sRGB by default, unclamped) of a small patch of the
    /// rendered image at a normalized point (top-left origin).
    private func sample(_ f: DecodeSource, _ p: Params, at pt: CGPoint,
                        space: CFString = CGColorSpace.extendedSRGB,
                        patchSize: CGFloat = 7) -> SIMD3<Double>? {
        guard let img = build(f, p) else { return nil }
        let e = img.extent
        let half = (patchSize - 1) / 2
        let r = CGRect(x: e.minX + pt.x * e.width - half, y: e.minY + (1 - pt.y) * e.height - half,
                       width: patchSize, height: patchSize)
        let avg = CIFilter.areaAverage()
        avg.inputImage = img
        avg.extent = r.intersection(e)
        guard let out = avg.outputImage else { return nil }
        var px = [Float](repeating: 0, count: 4)
        ctx.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBAf, colorSpace: CGColorSpace(name: space))
        return SIMD3(Double(px[0]), Double(px[1]), Double(px[2]))
    }

    /// sRGB colour at `pt` as the curve / selective colour stage receives it.
    /// `.curve(.rgb)`: after the per-channel curves, before the RGB curve.
    /// `.curve(ch)` and selective modes: before every curve and selective change.
    /// `.defringe`: tight 3×3 sample in extended linear Display P3 before defringe.
    func probe(url: URL, params: Params, at pt: CGPoint, mode: DropperMode) -> SIMD3<Double>? {
        guard let f = previewSource(url) else { return nil }
        var p = params
        if mode == .defringe {
            p.defringePurple = 0
            p.defringeGreen = 0
            return sample(f, p, at: pt, space: CGColorSpace.extendedLinearDisplayP3, patchSize: 3)
        }
        if case .tone = mode { return sample(f, p, at: pt, space: CGColorSpace.extendedSRGB) }
        p.grade.selective = Array(repeating: HSLAdjust(), count: 6)
        p.grade.curves[0] = CurvePoint.identity
        if mode != .curve(.rgb) {
            p.grade.curves = Array(repeating: CurvePoint.identity, count: 4)
        }
        return sample(f, p, at: pt, space: CGColorSpace.extendedSRGB)
    }

    /// White balance (temperature, tint) that makes the patch at `pt` grey.
    /// Newton steps with a finite-difference Jacobian through the real graph.
    func neutralize(url: URL, params: Params, at pt: CGPoint) -> (Double, Double)? {
        guard let f = previewSource(url) else { return nil }
        func err(_ t: Double, _ n: Double) -> SIMD2<Double>? {
            var p = params; p.temperature = t; p.tint = n
            guard let c = sample(f, p, at: pt) else { return nil }
            let r = max(1e-4, c.x), g = max(1e-4, c.y), b = max(1e-4, c.z)
            return SIMD2(log(r / b), log(g / sqrt(r * b)))
        }
        var t = params.temperature, n = params.tint
        for _ in 0..<5 {
            guard let e0 = err(t, n) else { return nil }
            if abs(e0.x) < 0.004 && abs(e0.y) < 0.004 { break }
            let dt = max(50, t * 0.03), dn = 4.0
            guard let et = err(t + dt, n), let en = err(t, n + dn) else { return nil }
            let a = (et.x - e0.x) / dt, c = (et.y - e0.y) / dt
            let b = (en.x - e0.x) / dn, d = (en.y - e0.y) / dn
            let det = a * d - b * c
            guard abs(det) > 1e-12 else { break }
            t = min(12000, max(2000, t - (d * e0.x - b * e0.y) / det))
            n = min(150, max(-150, n - (-c * e0.x + a * e0.y) / det))
        }
        return (t, n)
    }
}
