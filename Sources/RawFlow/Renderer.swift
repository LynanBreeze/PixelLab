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

    private let ctx = CIContext(options: [.cacheIntermediates: true])
    private var filters: [URL: CIRAWFilter] = [:]
    private var order: [URL] = []
    private let maxCached = 10

    func defaults(for url: URL) -> Params? {
        guard let f = CIRAWFilter(imageURL: url) else { return nil }
        var p = Params()
        p.temperature = Double(f.neutralTemperature)
        p.tint = Double(f.neutralTint)
        p.contrast = Double(f.contrastAmount)
        p.boost = Double(f.boostAmount)
        p.sharpness = 0   // no sharpening unless the user asks for it
        p.detail = Double(f.detailAmount)
        p.luminanceNR = Double(f.luminanceNoiseReductionAmount)
        p.colorNR = Double(f.colorNoiseReductionAmount)
        p.moire = Double(f.moireReductionAmount)
        p.lensCorrection = f.isLensCorrectionEnabled
        return p
    }

    private func previewFilter(_ url: URL) -> CIRAWFilter? {
        if let f = filters[url] {
            order.removeAll { $0 == url }; order.append(url)
            return f
        }
        guard let f = CIRAWFilter(imageURL: url) else { return nil }
        let long = max(f.nativeSize.width, f.nativeSize.height, 1)
        f.scaleFactor = Float(min(1, Self.previewLongEdge / long))
        filters[url] = f
        order.append(url)
        if order.count > maxCached { filters[order.removeFirst()] = nil }
        return f
    }

    func preview(url: URL, params: Params, histogram: Bool = true, skip: RenderSkip = []) -> Rendered? {
        guard let f = previewFilter(url), let img = build(f, params, skip: skip),
              let cg = ctx.createCGImage(img, from: img.extent,
                                         format: params.hdr ? .RGBAh : .RGBA8,
                                         colorSpace: CGColorSpace(name: params.hdr ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.displayP3))
        else { return nil }
        return Rendered(image: cg, histogram: histogram && !params.hdr ? Self.histogram(cg) : nil)
    }

    /// Small previews of every look on this image: its own edits with the
    /// current look swapped for each template, rendered through the normal graph.
    func templates(url: URL, params: Params) -> Templates {
        guard let f = previewFilter(url) else { return Templates(images: [:]) }
        let cs = CGColorSpace(name: CGColorSpace.displayP3)
        var out: [String: CGImage] = [:]
        for s in Look.menu {
            var p = params
            Look.switchTo(s.id, &p)
            guard let img = build(f, p) else { continue }
            let k = 260 / max(img.extent.width, img.extent.height)
            let small = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
            if let cg = ctx.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: cs) {
                out[s.id] = cg
            }
        }
        return Templates(images: out)
    }

    static func histogram(_ cg: CGImage) -> Histogram {
        let w = 320, h = max(1, w * cg.height / max(1, cg.width))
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

    func export(url: URL, params: Params, folder: URL, options o: ExportOptions) -> URL? {
        guard let f = CIRAWFilter(imageURL: url), var img = build(f, params) else { return nil }
        let long = max(img.extent.width, img.extent.height)
        if o.size != .original, CGFloat(o.size.rawValue) < long {
            let l = CIFilter.lanczosScaleTransform()
            l.inputImage = img
            l.scale = Float(CGFloat(o.size.rawValue) / long)
            l.aspectRatio = 1
            if let r = l.outputImage { img = r.cropped(to: r.extent.integral) }
        }
        let ciFormat: CIFormat = params.hdr ? .RGBAh : (o.format == .tiff ? .RGBA16 : .RGBA8)
        let outputSpace = params.hdr ? CGColorSpace.extendedLinearDisplayP3 :
            (o.colorSpace == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3)
        guard let cs = CGColorSpace(name: outputSpace),
              let cg = ctx.createCGImage(img, from: img.extent, format: ciFormat, colorSpace: cs)
        else { return nil }

        let (ext, type): (String, UTType) = switch o.format {
        case .jpeg: ("jpg", .jpeg)
        case .heif: ("heic", .heic)
        case .png: ("png", .png)
        case .tiff: ("tif", .tiff)
        }
        let out = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(ext)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil)
        else { return nil }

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
        if o.format.lossy { props[kCGImageDestinationLossyCompressionQuality] = o.quality }
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out : nil
    }

    /// Edited thumbnail from a small decode, not kept in the preview cache.
    func thumbnail(url: URL, params: Params) -> CGImage? {
        guard let f = CIRAWFilter(imageURL: url) else { return nil }
        let long = max(f.nativeSize.width, f.nativeSize.height, 1)
        f.scaleFactor = Float(min(1, 600 / long))
        guard let img = build(f, params) else { return nil }
        let k = min(1, 400 / max(img.extent.width, img.extent.height, 1))
        let small = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        return ctx.createCGImage(small, from: small.extent.integral, format: .RGBA8,
                                 colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
    }

    static func downscale(_ cg: CGImage, maxEdge: Int) -> CGImage? {
        let k = min(1, Double(maxEdge) / Double(max(cg.width, cg.height)))
        let w = max(1, Int(Double(cg.width) * k)), h = max(1, Int(Double(cg.height) * k))
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.interpolationQuality = .high
        c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()
    }

    static func thumbnail(_ url: URL, maxEdge: Int) -> Rendered? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return Rendered(image: cg)
    }

    // MARK: processing graph

    private var lutCache: (ColorGrade, Data)?

    private func lut(_ g: ColorGrade) -> Data {
        if let c = lutCache, c.0 == g { return c.1 }
        let d = Grading.lut(g)
        lutCache = (g, d)
        return d
    }

    /// Angle in degrees to put into `straighten` so the horizon is level, or nil.
    func detectHorizon(url: URL, params: Params) -> Double? {
        var p = params
        p.straighten = 0
        guard let f = previewFilter(url), let img = build(f, p, skip: .crop) else { return nil }
        let k = 1024 / max(img.extent.width, img.extent.height)
        let small = img.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cg = ctx.createCGImage(small, from: small.extent.integral) else { return nil }
        let r = VNDetectHorizonRequest()
        try? VNImageRequestHandler(cgImage: cg).perform([r])
        guard let a = r.results?.first?.angle else { return nil }
        return min(15, max(-15, a * 180 / .pi))
    }

    func build(_ f: CIRAWFilter, _ p: Params, skip: RenderSkip = []) -> CIImage? {
        f.exposure = Float(p.exposure)
        f.extendedDynamicRangeAmount = p.hdr ? Float(min(2, max(0, p.hdrHeadroom))) : 0
        f.neutralTemperature = Float(p.temperature)
        f.neutralTint = Float(p.tint)
        f.boostAmount = Float(p.boost)
        if f.isContrastSupported { f.contrastAmount = Float(p.contrast) }
        if f.isSharpnessSupported { f.sharpnessAmount = Float(p.sharpness) }
        if f.isDetailSupported { f.detailAmount = Float(p.detail) }
        if f.isLuminanceNoiseReductionSupported { f.luminanceNoiseReductionAmount = Float(p.luminanceNR) }
        if f.isColorNoiseReductionSupported { f.colorNoiseReductionAmount = Float(p.colorNR) }
        if f.isMoireReductionSupported { f.moireReductionAmount = Float(p.moire) }
        if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = p.lensCorrection }
        guard var img = f.outputImage else { return nil }

        // Tone
        if p.highlights < 0 || p.shadows != 0 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = img
            hs.highlightAmount = Float(1 + min(0, p.highlights))
            hs.shadowAmount = Float(p.shadows)
            img = hs.outputImage ?? img
        }
        if p.highlights > 0 || p.whites != 0 || p.blacks != 0 {
            let h = max(0, p.highlights)
            img = Self.toneCurve(img, [0, max(0, 0.08 * p.blacks), 0.25 + 0.05 * p.blacks,
                                  0.5, 0.75 + 0.05 * p.whites + 0.05 * h, min(1, 1 + 0.08 * p.whites)])
        }

        // Color
        if p.saturation != 0 {
            let cc = CIFilter.colorControls()
            cc.inputImage = img
            cc.saturation = Float(1 + p.saturation)
            img = cc.outputImage ?? img
        }
        if p.vibrance != 0 {
            let v = CIFilter.vibrance()
            v.inputImage = img
            v.amount = Float(p.vibrance)
            img = v.outputImage ?? img
        }

        // Curves / levels / selective color, one LUT in sRGB-encoded space
        if !p.grade.isIdentity {
            let cube = CIFilter.colorCubeWithColorSpace()
            cube.inputImage = img
            cube.cubeDimension = Float(Grading.lutSize)
            cube.cubeData = lut(p.grade)
            cube.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            img = cube.outputImage ?? img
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

    /// Average colour (display P3, gamma encoded) of a small patch of the
    /// rendered image at a normalized point (top-left origin).
    private func sample(_ f: CIRAWFilter, _ p: Params, at pt: CGPoint,
                        space: CFString = CGColorSpace.displayP3) -> SIMD3<Double>? {
        guard let img = build(f, p) else { return nil }
        let e = img.extent
        let r = CGRect(x: e.minX + pt.x * e.width - 3, y: e.minY + (1 - pt.y) * e.height - 3, width: 7, height: 7)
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
    func probe(url: URL, params: Params, at pt: CGPoint, mode: DropperMode) -> SIMD3<Double>? {
        guard let f = previewFilter(url) else { return nil }
        var p = params
        if case .tone = mode { return sample(f, p, at: pt, space: CGColorSpace.sRGB) }
        p.grade.selective = Array(repeating: HSLAdjust(), count: 6)
        p.grade.curves[0] = CurvePoint.identity
        if mode != .curve(.rgb) {
            p.grade.curves = Array(repeating: CurvePoint.identity, count: 4)
        }
        return sample(f, p, at: pt, space: CGColorSpace.sRGB)
    }

    /// White balance (temperature, tint) that makes the patch at `pt` grey.
    /// Newton steps with a finite-difference Jacobian through the real graph.
    func neutralize(url: URL, params: Params, at pt: CGPoint) -> (Double, Double)? {
        guard let f = previewFilter(url) else { return nil }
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

    private static func toneCurve(_ img: CIImage, _ y: [Double]) -> CIImage {
        let t = CIFilter.toneCurve()
        t.inputImage = img
        t.point0 = CGPoint(x: 0, y: y[1])
        t.point1 = CGPoint(x: 0.25, y: y[2])
        t.point2 = CGPoint(x: 0.5, y: y[3])
        t.point3 = CGPoint(x: 0.75, y: y[4])
        t.point4 = CGPoint(x: 1, y: y[5])
        return t.outputImage ?? img
    }
}
