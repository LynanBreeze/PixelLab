import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Metal
import simd

/// Parses Sony ARW EXIF MakerNote (`CreativeStyle`, tag `0xB020`) to detect
/// in-camera Creative Looks such as `FL`, `FL2`, `FL3`, `IN`, `VV2`, `SH`, etc.
enum SonyCreativeLook {
    static func read(from url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        // Read first 512 KB — Sony MakerNote / ExifIFD lives near the start of ARW/TIFF.
        guard let data = try? fh.read(upToCount: 512 * 1024), data.count >= 16 else { return nil }
        return parseCreativeStyle(from: data)
    }

    /// Parses TIFF/EXIF/Sony MakerNote binary data and returns normalized Creative Look code.
    static func parseCreativeStyle(from data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count >= 16 else { return nil }
        let le: Bool
        if bytes[0] == 0x49 && bytes[1] == 0x49 { le = true }
        else if bytes[0] == 0x4D && bytes[1] == 0x4D { le = false }
        else { return nil }

        func u16(_ o: Int) -> Int {
            guard o >= 0 && o + 2 <= bytes.count else { return 0 }
            return le ? (Int(bytes[o]) | (Int(bytes[o + 1]) << 8))
                      : ((Int(bytes[o]) << 8) | Int(bytes[o + 1]))
        }
        func u32(_ o: Int) -> Int {
            guard o >= 0 && o + 4 <= bytes.count else { return 0 }
            return le ? (Int(bytes[o]) | (Int(bytes[o + 1]) << 8) | (Int(bytes[o + 2]) << 16) | (Int(bytes[o + 3]) << 24))
                      : ((Int(bytes[o]) << 24) | (Int(bytes[o + 1]) << 16) | (Int(bytes[o + 2]) << 8) | Int(bytes[o + 3]))
        }
        func readASCII(offset: Int, count: Int) -> String? {
            guard count > 0, offset >= 0, offset + count <= bytes.count else { return nil }
            let slice = bytes[offset..<(offset + count)].prefix { $0 != 0 }
            let s = String(bytes: slice, encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (s?.isEmpty == false) ? s : nil
        }

        guard u16(2) == 42 else { return nil }
        let ifd0 = u32(4)

        func findTag(_ target: Int, inIFD ifdOffset: Int) -> (type: Int, count: Int, valOff: Int)? {
            guard ifdOffset >= 0 && ifdOffset + 2 <= bytes.count else { return nil }
            let count = min(512, u16(ifdOffset))
            for idx in 0..<count {
                let entry = ifdOffset + 2 + idx * 12
                guard entry + 12 <= bytes.count else { break }
                if u16(entry) == target {
                    return (u16(entry + 2), u32(entry + 4), entry + 8)
                }
            }
            return nil
        }

        guard let exifPtr = findTag(0x8769, inIFD: ifd0) else { return nil }
        let exifIFD = u32(exifPtr.valOff)
        guard let makerPtr = findTag(0x927C, inIFD: exifIFD), makerPtr.count > 12 else { return nil }
        let makerBase = u32(makerPtr.valOff)
        guard makerBase > 0 && makerBase + 12 <= bytes.count else { return nil }

        // Sony MakerNote may start with "SONY DSC \0\0\0" (12-byte header) or directly with IFD count.
        let sonySig: [UInt8] = [0x53, 0x4F, 0x4E, 0x59, 0x20, 0x44, 0x53, 0x43] // "SONY DSC"
        let hasPrefix = makerBase + 12 <= bytes.count && Array(bytes[makerBase..<(makerBase + 8)]) == sonySig
        let mnIFD = hasPrefix ? makerBase + 12 : makerBase

        guard let csTag = findTag(0xB020, inIFD: mnIFD) else { return nil }
        let rawVal: String?
        if csTag.count <= 4 {
            rawVal = readASCII(offset: csTag.valOff, count: csTag.count)
        } else {
            let off = u32(csTag.valOff)
            rawVal = readASCII(offset: off, count: csTag.count)
                ?? readASCII(offset: makerBase + off, count: csTag.count)
        }
        return rawVal.map(normalize)
    }

    static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch trimmed.uppercased() {
        case "FL", "FL2", "FL3", "ST", "PT", "NT", "VV", "VV2", "IN", "SH", "BW", "SE":
            return trimmed.uppercased()
        default:
            return trimmed
        }
    }

    static func displayName(_ code: String) -> String {
        switch code.uppercased() {
        case "FL":  L("Sony FL（胶片）")
        case "FL2": L("Sony FL2（胶片 2）")
        case "FL3": L("Sony FL3（胶片 3）")
        case "ST":  L("Sony ST（标准）")
        case "PT":  L("Sony PT（肖像）")
        case "NT":  L("Sony NT（中性）")
        case "VV":  L("Sony VV（鲜明）")
        case "VV2": L("Sony VV2（鲜明 2）")
        case "IN":  L("Sony IN（即时）")
        case "SH":  L("Sony SH（柔和明亮）")
        case "BW":  L("Sony BW（黑白）")
        case "SE":  L("Sony SE（棕褐色）")
        default:    "Sony \(code)"
        }
    }
}

/// A 17×17×17 Display P3 perceptual 3D LUT (stored as `17^3` `SIMD4<Float>` entries
/// for 16-byte Metal alignment, where `.xyz` is the mapped perceptual Display P3 RGB).
final class CameraLookLUT: @unchecked Sendable {
    static let defaultDim = 17
    let dim: Int
    let table: [SIMD4<Float>]
    let metalBuffer: MTLBuffer?

    init(dim: Int = defaultDim, table: [SIMD4<Float>]) {
        self.dim = dim
        self.table = table
        self.metalBuffer = table.withUnsafeBytes { buf in
            guard let ptr = buf.baseAddress, let dev = HDRPipeline.device else { return nil }
            return dev.makeBuffer(bytes: ptr, length: buf.count, options: .storageModeShared)
        }
    }

    static var identity: CameraLookLUT {
        let n = defaultDim
        var out = [SIMD4<Float>](repeating: .zero, count: n * n * n)
        let inv = 1.0 / Float(n - 1)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    out[(b * n + g) * n + r] = SIMD4(Float(r) * inv, Float(g) * inv, Float(b) * inv, 1)
                }
            }
        }
        return CameraLookLUT(dim: n, table: out)
    }

    /// Parses a standard Adobe / DaVinci Resolve `.cube` 3D LUT file (`LUT_3D_SIZE` 2…65).
    static func parseCube(_ data: Data) -> CameraLookLUT? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else { return nil }
        var size = 0
        var domMin = SIMD3<Float>(0, 0, 0)
        var domMax = SIMD3<Float>(1, 1, 1)
        var entries: [SIMD4<Float>] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard !parts.isEmpty else { continue }
            let head = parts[0].uppercased()
            if head == "TITLE" || head == "LUT_1D_SIZE" || head == "LUT_1D_INPUT_RANGE" { continue }
            if head == "LUT_3D_SIZE", parts.count >= 2, let n = Int(parts[1]), (2...65).contains(n) {
                size = n
                entries.reserveCapacity(n * n * n)
                continue
            }
            if head == "DOMAIN_MIN", parts.count >= 4,
               let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                domMin = SIMD3(r, g, b); continue
            }
            if head == "DOMAIN_MAX", parts.count >= 4,
               let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                domMax = SIMD3(r, g, b); continue
            }
            if parts.count >= 3,
               let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) {
                entries.append(SIMD4(r, g, b, 1))
            }
        }

        let expected = size * size * size
        guard size >= 2, entries.count == expected else { return nil }
        let span = simd_max(domMax - domMin, SIMD3<Float>(repeating: 1e-5))
        if domMin != SIMD3<Float>(0, 0, 0) || domMax != SIMD3<Float>(1, 1, 1) {
            for i in 0..<entries.count {
                let v = (SIMD3(entries[i].x, entries[i].y, entries[i].z) - domMin) / span
                entries[i] = SIMD4(min(1, max(0, v.x)), min(1, max(0, v.y)), min(1, max(0, v.z)), 1)
            }
        }
        return CameraLookLUT(dim: size, table: entries)
    }

    /// Fits a smooth 17³ perceptual Display P3 LUT from matched RGBA8 `(raw, jpeg)` pixel buffers.
    static func fit(raw: [UInt8], jpeg: [UInt8], count pixelCount: Int) -> CameraLookLUT {
        let n = defaultDim
        let total = n * n * n
        let scale = Float(n - 1)
        var sumDelta = [SIMD3<Float>](repeating: .zero, count: total)
        var weight = [Float](repeating: 0, count: total)

        for p in 0..<pixelCount {
            let o = p * 4
            let sr = Float(raw[o]) / 255.0
            let sg = Float(raw[o + 1]) / 255.0
            let sb = Float(raw[o + 2]) / 255.0
            let dr = Float(jpeg[o]) / 255.0 - sr
            let dg = Float(jpeg[o + 1]) / 255.0 - sg
            let db = Float(jpeg[o + 2]) / 255.0 - sb
            // Reject extreme alignment outliers (e.g. lens-distortion edge mismatch)
            if abs(dr) > 0.45 || abs(dg) > 0.45 || abs(db) > 0.45 { continue }

            let fr = sr * scale, fg = sg * scale, fb = sb * scale
            let r0 = min(n - 2, max(0, Int(floor(fr))))
            let g0 = min(n - 2, max(0, Int(floor(fg))))
            let b0 = min(n - 2, max(0, Int(floor(fb))))
            let tr = fr - Float(r0), tg = fg - Float(g0), tb = fb - Float(b0)
            let delta = SIMD3(dr, dg, db)

            for dbIdx in 0...1 {
                let wb = dbIdx == 0 ? (1 - tb) : tb
                let bi = (b0 + dbIdx) * n
                for dgIdx in 0...1 {
                    let wbg = wb * (dgIdx == 0 ? (1 - tg) : tg)
                    let bgi = (bi + g0 + dgIdx) * n
                    let w0 = wbg * (1 - tr)
                    let w1 = wbg * tr
                    let i0 = bgi + r0
                    sumDelta[i0] += delta * w0
                    weight[i0] += w0
                    sumDelta[i0 + 1] += delta * w1
                    weight[i0 + 1] += w1
                }
            }
        }

        var delta = [SIMD3<Float>](repeating: .zero, count: total)
        var conf = [Float](repeating: 0, count: total)
        for i in 0..<total where weight[i] > 1e-4 {
            delta[i] = sumDelta[i] / weight[i]
            conf[i] = min(1.0, weight[i] / (weight[i] + 2.0))
        }

        // Confidence-weighted 6-neighbor Laplacian diffusion:
        // - Unobserved cells propagate from populated neighbors only (never diluted by empty zero cells).
        // - Observed cells stay tightly anchored to their measured delta (`origDelta`), preventing
        //   sky/shadow color shifts from shrinking back toward raw.
        let origDelta = delta
        let origConf = conf
        var fillW = conf
        var nextDelta = delta
        var nextW = fillW
        for _ in 0..<14 {
            for b in 0..<n {
                for g in 0..<n {
                    for r in 0..<n {
                        let idx = (b * n + g) * n + r
                        var acc = SIMD3<Float>.zero
                        var wSum: Float = 0
                        @inline(__always) func addNb(_ nb: Int) {
                            let w = fillW[nb]
                            if w > 1e-5 {
                                acc += delta[nb] * w
                                wSum += w
                            }
                        }
                        if r > 0     { addNb(idx - 1) }
                        if r < n - 1 { addNb(idx + 1) }
                        if g > 0     { addNb(idx - n) }
                        if g < n - 1 { addNb(idx + n) }
                        if b > 0     { addNb(idx - n * n) }
                        if b < n - 1 { addNb(idx + n * n) }

                        let oc = origConf[idx]
                        if oc > 0 {
                            if wSum > 1e-5 {
                                let avg = acc / wSum
                                let keep = 0.85 + 0.14 * oc
                                nextDelta[idx] = origDelta[idx] * keep + avg * (1.0 - keep)
                            } else {
                                nextDelta[idx] = origDelta[idx]
                            }
                            nextW[idx] = oc
                        } else if wSum > 1e-5 {
                            nextDelta[idx] = acc / wSum
                            nextW[idx] = min(0.85, wSum / 6.0)
                        } else {
                            nextDelta[idx] = .zero
                            nextW[idx] = 0
                        }
                    }
                }
            }
            swap(&delta, &nextDelta)
            swap(&fillW, &nextW)
        }

        let inv = 1.0 / Float(n - 1)
        var table = [SIMD4<Float>](repeating: .zero, count: total)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let idx = (b * n + g) * n + r
                    let base = SIMD3(Float(r) * inv, Float(g) * inv, Float(b) * inv)
                    let mapped = simd_clamp(base + delta[idx], .zero, SIMD3(repeating: 1))
                    table[idx] = SIMD4(mapped.x, mapped.y, mapped.z, 1)
                }
            }
        }
        return CameraLookLUT(table: table)
    }
}

/// Fits and caches per-file in-camera Look 3D LUTs by comparing the neutral RAW decode
/// against the camera's embedded JPEG preview (which already carries Sony FL/FL2/FL3 etc.).
final class CameraLookMatcher: @unchecked Sendable {
    static let shared = CameraLookMatcher()
    private let lock = NSLock()
    private var cache: [URL: CameraLookLUT] = [:]
    private var unavailable: Set<URL> = []
    private var baselineExposureCache: [URL: Float?] = [:]

    /// Detects severe `CIRAWFilter` `baselineExposure` mismatches on Apple ProRAW DNGs
    /// (e.g. iOS 26.0.1 ProRAWs where applying DNG `BaselineExposure` alongside `ProfileGainTableMap`
    /// overexposes the RAW decode by 3+ EV relative to the camera's embedded SDR preview).
    /// Returns a calibrated `baselineExposure` only when the default decode diverges sharply
    /// from the embedded preview and calibration cuts the error by more than half; otherwise `nil`.
    func calibratedBaselineExposure(for url: URL, context ctx: CIContext) -> Float? {
        lock.lock()
        if let hit = baselineExposureCache[url] { lock.unlock(); return hit }
        lock.unlock()

        let result = computeCalibratedBaselineExposure(for: url, context: ctx)
        lock.lock()
        if baselineExposureCache.count >= 64 { baselineExposureCache.removeAll() }
        baselineExposureCache[url] = result
        lock.unlock()
        return result
    }

    private func computeCalibratedBaselineExposure(for url: URL, context ctx: CIContext) -> Float? {
        guard AppModel.isRAW(url),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let f = CIRAWFilter(imageURL: url),
              f.isLocalToneMapSupported else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ]
        guard let jpegCG = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        let targetW = max(16, jpegCG.width), targetH = max(16, jpegCG.height)
        let nativeLong = max(f.nativeSize.width, f.nativeSize.height, 1)
        f.scaleFactor = Float(min(1.0, CGFloat(max(targetW, targetH)) / nativeLong))
        f.extendedDynamicRangeAmount = 0
        if f.isHighlightRecoverySupported { f.isHighlightRecoveryEnabled = true }
        if f.isSharpnessSupported { f.sharpnessAmount = 0 }

        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let count = targetW * targetH
        var jpgBuf = [UInt8](repeating: 0, count: count * 4)
        let drawn: Bool = jpgBuf.withUnsafeMutableBytes { ptr in
            guard let cgCtx = CGContext(
                data: ptr.baseAddress, width: targetW, height: targetH,
                bitsPerComponent: 8, bytesPerRow: targetW * 4, space: p3,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            cgCtx.interpolationQuality = .low
            cgCtx.draw(jpegCG, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return true
        }
        guard drawn else { return nil }

        var rawBuf = [UInt8](repeating: 0, count: count * 4)
        func meanAbsError(at be: Float) -> Float {
            f.baselineExposure = be
            guard let rawOut = f.outputImage else { return 1.0 }
            let e = rawOut.extent
            let scaled = rawOut
                .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
                .transformed(by: CGAffineTransform(scaleX: CGFloat(targetW) / max(1, e.width),
                                                   y: CGFloat(targetH) / max(1, e.height)))
                .cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            ctx.render(scaled, toBitmap: &rawBuf, rowBytes: targetW * 4,
                       bounds: CGRect(x: 0, y: 0, width: targetW, height: targetH),
                       format: .RGBA8, colorSpace: p3)
            var sum: Float = 0
            for p in 0..<count {
                let o = p * 4
                sum += abs(Float(jpgBuf[o]) - Float(rawBuf[o]))
                sum += abs(Float(jpgBuf[o + 1]) - Float(rawBuf[o + 1]))
                sum += abs(Float(jpgBuf[o + 2]) - Float(rawBuf[o + 2]))
            }
            return sum / Float(count * 3 * 255)
        }

        let origBE = f.baselineExposure
        let defErr = meanAbsError(at: origBE)
        guard defErr >= 0.14 else { return nil }

        let lo = min(0, origBE) - 1.5
        let hi = max(0, origBE) + 1.5
        var bestBE = origBE, bestErr = defErr
        var probe = lo
        while probe <= hi + 1e-4 {
            let err = meanAbsError(at: probe)
            if err < bestErr { bestErr = err; bestBE = probe }
            probe += 0.5
        }
        let fineLo = max(lo, bestBE - 0.5), fineHi = min(hi, bestBE + 0.5)
        probe = fineLo
        while probe <= fineHi + 1e-4 {
            let err = meanAbsError(at: probe)
            if err < bestErr { bestErr = err; bestBE = probe }
            probe += 0.1
        }
        guard abs(bestBE - origBE) >= 0.6, bestErr < defErr * 0.5 else { return nil }
        return bestBE
    }

    /// True if the RAW file contains an embedded JPEG preview distinct from decoding the full image.
    static func hasEmbeddedPreview(_ url: URL) -> Bool {
        guard AppModel.isRAW(url),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return hasEmbeddedPreview(source: src, url: url)
    }

    static func hasEmbeddedPreview(source src: CGImageSource, url: URL) -> Bool {
        guard AppModel.isRAW(url) else { return false }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) != nil
    }

    func lut(for url: URL, context ctx: CIContext) -> CameraLookLUT? {
        lock.lock()
        if let hit = cache[url] { lock.unlock(); return hit }
        if unavailable.contains(url) { lock.unlock(); return nil }
        lock.unlock()

        guard let fitted = computeLUT(for: url, context: ctx) else {
            lock.lock(); unavailable.insert(url); lock.unlock()
            return nil
        }
        lock.lock()
        if cache.count >= 24 { cache.removeAll() }
        cache[url] = fitted
        lock.unlock()
        return fitted
    }

    private func computeLUT(for url: URL, context ctx: CIContext) -> CameraLookLUT? {
        guard AppModel.isRAW(url),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
        ]
        guard let jpegCG = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary),
              let f = CIRAWFilter(imageURL: url) else { return nil }
        if f.isLocalToneMapSupported,
           let calBE = calibratedBaselineExposure(for: url, context: ctx) {
            f.baselineExposure = calBE
        }

        let targetW = max(32, jpegCG.width)
        let targetH = max(32, jpegCG.height)
        let nativeLong = max(f.nativeSize.width, f.nativeSize.height, 1)
        f.scaleFactor = Float(min(1.0, CGFloat(max(targetW, targetH)) / nativeLong))
        f.extendedDynamicRangeAmount = 0
        if f.isHighlightRecoverySupported { f.isHighlightRecoveryEnabled = true }
        if f.isSharpnessSupported { f.sharpnessAmount = 0 }
        let lensProfile = LensfunDB.shared.match(url: url)
        if f.isLensCorrectionSupported { f.isLensCorrectionEnabled = (lensProfile == nil) }
        guard var rawOut = f.outputImage else { return nil }
        if let lensProfile {
            rawOut = HDRPipeline.applyLensCorrection(rawOut, lens: lensProfile, caRed: 0, caBlue: 0, distortion: 0)
        }

        let e = rawOut.extent
        let scaled = rawOut
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(targetW) / max(1, e.width),
                                               y: CGFloat(targetH) / max(1, e.height)))
            .cropped(to: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let count = targetW * targetH
        var rawBuf = [UInt8](repeating: 0, count: count * 4)
        var jpgBuf = [UInt8](repeating: 0, count: count * 4)

        ctx.render(scaled, toBitmap: &rawBuf, rowBytes: targetW * 4,
                   bounds: CGRect(x: 0, y: 0, width: targetW, height: targetH),
                   format: .RGBA8, colorSpace: p3)

        let drawn: Bool = jpgBuf.withUnsafeMutableBytes { ptr in
            guard let cgCtx = CGContext(
                data: ptr.baseAddress, width: targetW, height: targetH,
                bitsPerComponent: 8, bytesPerRow: targetW * 4, space: p3,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            cgCtx.interpolationQuality = .medium
            cgCtx.draw(jpegCG, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return true
        }
        guard drawn else { return nil }
        return CameraLookLUT.fit(raw: rawBuf, jpeg: jpgBuf, count: count)
    }

    static func apply(_ img: CIImage, lut: CameraLookLUT, amount: Double) -> CIImage {
        let amt = Float(min(1.0, max(0.0, amount)))
        guard amt > 0.001 else { return img }
        if let res = try? CameraLookLUTKernel.apply(
            withExtent: img.extent,
            inputs: [img],
            arguments: ["lut": lut, "amount": amt]
        ) {
            return res
        }
        return img
    }
}

private struct CameraLookUniforms {
    var amount: Float
    var dim: Int32
    var dx: Int32
    var dy: Int32
}

private final class CameraLookLUTKernel: CIImageProcessorKernel {
    private static let pipelineState: MTLComputePipelineState? = {
        guard let dev = HDRPipeline.device,
              let lib = try? dev.makeLibrary(source: mslSource, options: nil),
              let fn = lib.makeFunction(name: "applyCameraLookLUT") else { return nil }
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
              let lut = arguments?["lut"] as? CameraLookLUT,
              let lutBuf = lut.metalBuffer,
              let amt = arguments?["amount"] as? Float else { return }

        var u = CameraLookUniforms(
            amount: amt,
            dim: Int32(lut.dim),
            dx: Int32((output.region.minX - inp.region.minX).rounded()),
            dy: Int32((inp.region.maxY - output.region.maxY).rounded())
        )
        enc.setComputePipelineState(pso)
        enc.setTexture(inTex, index: 0)
        enc.setTexture(outTex, index: 1)
        enc.setBytes(&u, length: MemoryLayout<CameraLookUniforms>.stride, index: 0)
        enc.setBuffer(lutBuf, offset: 0, index: 1)
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: ((outTex.width + 15) / 16) * 16,
                           height: ((outTex.height + 15) / 16) * 16, depth: 1)
        enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
        enc.endEncoding()
    }

    private static let mslSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct CameraLookUniforms {
        float amount;
        int dim;
        int dx;
        int dy;
    };

    inline float linToPerc1(float x) {
        float ax = max(0.0f, x);
        return ax <= 0.0031308f ? 12.92f * ax : 1.055f * pow(ax, 1.0f / 2.4f) - 0.055f;
    }

    inline float percToLin1(float y) {
        float ay = clamp(y, 0.0f, 1.0f);
        return ay <= 0.04045f ? ay / 12.92f : pow((ay + 0.055f) / 1.055f, 2.4f);
    }

    inline float3 sampleLUT(float3 p, constant float4 *lut, int n) {
        float3 c = clamp(p, 0.0f, 1.0f) * float(n - 1);
        int3 i0 = min(int3(floor(c)), int3(n - 2));
        int3 i1 = i0 + 1;
        float3 f = c - float3(i0);
        int n2 = n * n;
        float3 c000 = lut[i0.z * n2 + i0.y * n + i0.x].rgb;
        float3 c100 = lut[i0.z * n2 + i0.y * n + i1.x].rgb;
        float3 c010 = lut[i0.z * n2 + i1.y * n + i0.x].rgb;
        float3 c110 = lut[i0.z * n2 + i1.y * n + i1.x].rgb;
        float3 c001 = lut[i1.z * n2 + i0.y * n + i0.x].rgb;
        float3 c101 = lut[i1.z * n2 + i0.y * n + i1.x].rgb;
        float3 c011 = lut[i1.z * n2 + i1.y * n + i0.x].rgb;
        float3 c111 = lut[i1.z * n2 + i1.y * n + i1.x].rgb;
        float3 c00 = mix(c000, c100, f.x);
        float3 c10 = mix(c010, c110, f.x);
        float3 c01 = mix(c001, c101, f.x);
        float3 c11 = mix(c011, c111, f.x);
        return mix(mix(c00, c10, f.y), mix(c01, c11, f.y), f.z);
    }

    kernel void applyCameraLookLUT(texture2d<float, access::read> inTex [[texture(0)]],
                                   texture2d<float, access::write> outTex [[texture(1)]],
                                   constant CameraLookUniforms &u [[buffer(0)]],
                                   constant float4 *lut [[buffer(1)]],
                                   uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
        int sx = clamp(int(gid.x) + u.dx, 0, int(inTex.get_width()) - 1);
        int sy = clamp(int(gid.y) + u.dy, 0, int(inTex.get_height()) - 1);
        float4 px = inTex.read(uint2(sx, sy));
        float3 rgb = px.rgb;
        float M = max(max(rgb.r, max(rgb.g, rgb.b)), 1.0f);
        float3 base = max(rgb / M, 0.0f);
        float3 perc = float3(linToPerc1(base.r), linToPerc1(base.g), linToPerc1(base.b));
        float3 mappedPerc = sampleLUT(perc, lut, u.dim);
        float3 mappedLin = float3(percToLin1(mappedPerc.r), percToLin1(mappedPerc.g), percToLin1(mappedPerc.b)) * M;
        float3 outRGB = mix(rgb, mappedLin, u.amount);
        outTex.write(float4(outRGB, px.a), gid);
    }
    """
}

struct CustomLUTItem: Identifiable, Hashable, Sendable {
    let id: String      // filename in LUTs directory, e.g. "Kodak_2383.cube"
    let name: String    // display name without extension
    let url: URL
}

/// Manages user-imported `.cube` 3D LUTs under Application Support/PixelLab/LUTs.
final class CustomLUTStore: @unchecked Sendable {
    static let shared = CustomLUTStore()
    private let lock = NSLock()
    private var cache: [String: CameraLookLUT] = [:]

    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PixelLab/LUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func list() -> [CustomLUTItem] {
        let dir = Self.directory
        let urls = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension.lowercased() == "cube" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { CustomLUTItem(id: $0.lastPathComponent, name: $0.deletingPathExtension().lastPathComponent, url: $0) }
    }

    @discardableResult
    func importFiles(_ urls: [URL]) -> [CustomLUTItem] {
        let dir = Self.directory
        var added: [CustomLUTItem] = []
        for src in urls {
            guard src.pathExtension.lowercased() == "cube",
                  let data = try? Data(contentsOf: src),
                  let parsed = CameraLookLUT.parseCube(data) else { continue }
            let base = src.deletingPathExtension().lastPathComponent
            var destName = "\(base).cube"
            var n = 2
            while FileManager.default.fileExists(atPath: dir.appendingPathComponent(destName).path) {
                destName = "\(base) \(n).cube"
                n += 1
            }
            let dest = dir.appendingPathComponent(destName)
            if (try? data.write(to: dest, options: .atomic)) != nil {
                lock.lock(); cache[destName] = parsed; lock.unlock()
                added.append(CustomLUTItem(id: destName, name: dest.deletingPathExtension().lastPathComponent, url: dest))
            }
        }
        return added
    }

    func delete(id: String) {
        let url = Self.directory.appendingPathComponent(id)
        try? FileManager.default.removeItem(at: url)
        lock.lock(); cache[id] = nil; lock.unlock()
    }

    func lut(id: String) -> CameraLookLUT? {
        guard !id.isEmpty else { return nil }
        lock.lock()
        if let hit = cache[id] { lock.unlock(); return hit }
        lock.unlock()
        let url = Self.directory.appendingPathComponent(id)
        guard let data = try? Data(contentsOf: url),
              let parsed = CameraLookLUT.parseCube(data) else { return nil }
        lock.lock()
        if cache.count >= 24 { cache.removeAll() }
        cache[id] = parsed
        lock.unlock()
        return parsed
    }
}
