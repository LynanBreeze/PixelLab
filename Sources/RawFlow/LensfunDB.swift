import Foundation
import ImageIO

struct LensCorrectionParams: Equatable, Sendable {
    enum DistortionModel: Int32, Sendable { case none = 0, poly3 = 1, poly5 = 2, ptlens = 3 }
    enum TCAModel: Int32, Sendable { case none = 0, linear = 1, poly3 = 2 }

    var lensName: String = ""
    var cropRatio: Double = 1.0  // lensCrop / cameraCrop

    var distModel: DistortionModel = .none
    var distA: Double = 0, distB: Double = 0, distC: Double = 0

    var tcaModel: TCAModel = .none
    var br: Double = 0, cr: Double = 0, vr: Double = 1
    var bb: Double = 0, cb: Double = 0, vb: Double = 1

    var hasVignetting = false
    var vk1: Double = 0, vk2: Double = 0, vk3: Double = 0
}

private struct LensfunCamera {
    let maker: String
    let model: String
    let normalizedModel: String
    let cropFactor: Double
}

private struct LensfunDistortion {
    let model: LensCorrectionParams.DistortionModel
    let focal: Double
    let a: Double, b: Double, c: Double
}

private struct LensfunTCA {
    let model: LensCorrectionParams.TCAModel
    let focal: Double
    let br: Double, cr: Double, vr: Double
    let bb: Double, cb: Double, vb: Double
}

private struct LensfunVignetting {
    let focal: Double, aperture: Double, distance: Double
    let k1: Double, k2: Double, k3: Double
}

private struct LensfunLens {
    let maker: String
    let model: String
    let normalizedModel: String
    let tokens: Set<String>
    let cropFactor: Double
    var distortions: [LensfunDistortion] = []
    var tcas: [LensfunTCA] = []
    var vignettings: [LensfunVignetting] = []
}

private final class LensfunXMLParser: NSObject, XMLParserDelegate {
    var cameras: [LensfunCamera] = []
    var lenses: [LensfunLens] = []

    private enum Scope { case none, camera, lens }
    private var scope: Scope = .none
    private var text = ""
    private var curMaker = ""
    private var curModel = ""
    private var curCrop = 1.0
    private var curDist: [LensfunDistortion] = []
    private var curTCA: [LensfunTCA] = []
    private var curVig: [LensfunVignetting] = []

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes a: [String: String] = [:]) {
        text = ""
        switch elementName {
        case "camera":
            scope = .camera; curMaker = ""; curModel = ""; curCrop = 1.0
        case "lens":
            scope = .lens; curMaker = ""; curModel = ""; curCrop = 1.0
            curDist = []; curTCA = []; curVig = []
        case "distortion" where scope == .lens:
            let mStr = a["model"] ?? ""
            let f = Double(a["focal"] ?? "") ?? 0
            if mStr == "ptlens" {
                curDist.append(.init(model: .ptlens, focal: f, a: Double(a["a"] ?? "") ?? 0,
                                     b: Double(a["b"] ?? "") ?? 0, c: Double(a["c"] ?? "") ?? 0))
            } else if mStr == "poly3" {
                curDist.append(.init(model: .poly3, focal: f, a: Double(a["k1"] ?? "") ?? 0, b: 0, c: 0))
            } else if mStr == "poly5" {
                curDist.append(.init(model: .poly5, focal: f, a: Double(a["k1"] ?? "") ?? 0,
                                     b: Double(a["k2"] ?? "") ?? 0, c: 0))
            }
        case "tca" where scope == .lens:
            let mStr = a["model"] ?? ""
            let f = Double(a["focal"] ?? "") ?? 0
            if mStr == "linear" {
                curTCA.append(.init(model: .linear, focal: f, br: 0, cr: 0, vr: Double(a["kr"] ?? "") ?? 1,
                                    bb: 0, cb: 0, vb: Double(a["kb"] ?? "") ?? 1))
            } else if mStr == "poly3" {
                curTCA.append(.init(model: .poly3, focal: f,
                                    br: Double(a["br"] ?? "") ?? 0, cr: Double(a["cr"] ?? "") ?? 0, vr: Double(a["vr"] ?? "") ?? 1,
                                    bb: Double(a["bb"] ?? "") ?? 0, cb: Double(a["cb"] ?? "") ?? 0, vb: Double(a["vb"] ?? "") ?? 1))
            }
        case "vignetting" where scope == .lens:
            guard (a["model"] ?? "pa") == "pa" else { break }
            curVig.append(.init(focal: Double(a["focal"] ?? "") ?? 0,
                                aperture: Double(a["aperture"] ?? "") ?? 0,
                                distance: Double(a["distance"] ?? "") ?? 1000,
                                k1: Double(a["k1"] ?? "") ?? 0,
                                k2: Double(a["k2"] ?? "") ?? 0,
                                k3: Double(a["k3"] ?? "") ?? 0))
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "maker": curMaker = trimmed
        case "model": curModel = trimmed
        case "cropfactor": curCrop = Double(trimmed) ?? 1.0
        case "camera" where scope == .camera:
            if !curModel.isEmpty {
                cameras.append(.init(
                    maker: curMaker, model: curModel,
                    normalizedModel: LensfunDB.normalize(curModel), cropFactor: curCrop
                ))
            }
            scope = .none
        case "lens" where scope == .lens:
            if !curModel.isEmpty {
                let norm = LensfunDB.normalize(curModel)
                lenses.append(.init(
                    maker: curMaker, model: curModel, normalizedModel: norm,
                    tokens: Set(norm.split(separator: " ").map(String.init)), cropFactor: curCrop,
                    distortions: curDist.sorted { $0.focal < $1.focal },
                    tcas: curTCA.sorted { $0.focal < $1.focal },
                    vignettings: curVig.sorted { ($0.focal, $0.aperture) < ($1.focal, $1.aperture) }
                ))
            }
            scope = .none
        default: break
        }
    }
}

final class LensfunDB: @unchecked Sendable {
    static let shared = LensfunDB()

    private let lock = NSLock()
    private var loaded = false
    private var cameras: [LensfunCamera] = []
    private var cameraCropByNorm: [String: Double] = [:]
    private var lenses: [LensfunLens] = []
    private var lensByNorm: [String: LensfunLens] = [:]
    private var urlCache: [URL: LensCorrectionParams?] = [:]

    static func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "f/", with: "f")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func dbDirectory() -> URL? {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("lensfun"),
           FileManager.default.fileExists(atPath: res.path) {
            return res
        }
        let dev = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/lensfun")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let dir = dbDirectory(),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        let xmls = files.filter { $0.pathExtension.lowercased() == "xml" }
        var allCams: [LensfunCamera] = []
        var allLenses: [LensfunLens] = []
        for url in xmls {
            guard let parser = XMLParser(contentsOf: url) else { continue }
            let delegate = LensfunXMLParser()
            parser.delegate = delegate
            if parser.parse() {
                allCams.append(contentsOf: delegate.cameras)
                allLenses.append(contentsOf: delegate.lenses)
            }
        }
        var camMap: [String: Double] = Dictionary(minimumCapacity: allCams.count)
        for cam in allCams where !cam.normalizedModel.isEmpty {
            if camMap[cam.normalizedModel] == nil { camMap[cam.normalizedModel] = cam.cropFactor }
        }
        var lensMap: [String: LensfunLens] = Dictionary(minimumCapacity: allLenses.count)
        for lens in allLenses where !lens.normalizedModel.isEmpty {
            if lensMap[lens.normalizedModel] == nil { lensMap[lens.normalizedModel] = lens }
        }
        cameras = allCams
        cameraCropByNorm = camMap
        lenses = allLenses
        lensByNorm = lensMap
    }

    func match(url: URL) -> LensCorrectionParams? {
        lock.lock()
        if let cached = urlCache[url] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        var res: LensCorrectionParams? = nil
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] {
            let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
            let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let make = tiff?[kCGImagePropertyTIFFMake as String] as? String ?? ""
            let model = tiff?[kCGImagePropertyTIFFModel as String] as? String ?? ""
            let lensModel = exif?[kCGImagePropertyExifLensModel as String] as? String ?? ""
            let focal = (exif?[kCGImagePropertyExifFocalLength as String] as? NSNumber)?.doubleValue ?? 0
            let aperture = (exif?[kCGImagePropertyExifFNumber as String] as? NSNumber)?.doubleValue ?? 0
            if !lensModel.isEmpty {
                res = match(cameraMake: make, cameraModel: model, lensModel: lensModel,
                            focalLength: focal, aperture: aperture)
            }
        }
        lock.lock()
        urlCache[url] = res
        lock.unlock()
        return res
    }

    func match(cameraMake: String, cameraModel: String, lensModel: String,
               focalLength: Double, aperture: Double) -> LensCorrectionParams? {
        lock.lock()
        ensureLoaded()
        let cams = cameras
        let camMap = cameraCropByNorm
        let allLenses = lenses
        let lensMap = lensByNorm
        lock.unlock()

        let normLens = Self.normalize(lensModel)
        guard !normLens.isEmpty else { return nil }
        let normCam = Self.normalize(cameraModel)
        let camCrop: Double
        if normCam.isEmpty {
            camCrop = 1.0
        } else if let exact = camMap[normCam] {
            camCrop = exact
        } else {
            camCrop = cams.first {
                let m = $0.normalizedModel
                return !m.isEmpty && (normCam.contains(m) || m.contains(normCam))
            }?.cropFactor ?? 1.0
        }

        let matched: LensfunLens?
        if let exact = lensMap[normLens] {
            matched = exact
        } else {
            let lensTokens = Set(normLens.split(separator: " ").map(String.init))
            var bestLens: LensfunLens?
            var bestScore = Int.min
            var bestOverlap = 0
            for candidate in allLenses {
                var overlap = 0
                for tok in lensTokens where candidate.tokens.contains(tok) { overlap += 1 }
                guard overlap > 0 else { continue }
                let score = overlap * 10 - abs(candidate.tokens.count - lensTokens.count)
                if score > bestScore {
                    bestScore = score
                    bestLens = candidate
                    bestOverlap = overlap
                }
            }
            if let best = bestLens, bestOverlap >= max(2, min(best.tokens.count, lensTokens.count) - 1) {
                matched = best
            } else {
                matched = nil
            }
        }
        guard let lens = matched else { return nil }
        return buildParams(lens: lens, cameraCrop: camCrop, focal: focalLength, aperture: aperture)
    }

    private func buildParams(lens: LensfunLens, cameraCrop: Double, focal: Double, aperture: Double) -> LensCorrectionParams {
        var out = LensCorrectionParams()
        out.lensName = "\(lens.maker) \(lens.model)".trimmingCharacters(in: .whitespaces)
        out.cropRatio = (lens.cropFactor > 0 && cameraCrop > 0) ? (lens.cropFactor / cameraCrop) : 1.0

        if let (d0, d1, t) = bracket(lens.distortions, focal: focal, getFocal: { $0.focal }), d0.model == d1.model {
            out.distModel = d0.model
            out.distA = d0.a + (d1.a - d0.a) * t
            out.distB = d0.b + (d1.b - d0.b) * t
            out.distC = d0.c + (d1.c - d0.c) * t
        } else if let d0 = lens.distortions.min(by: { abs($0.focal - focal) < abs($1.focal - focal) }) {
            out.distModel = d0.model
            out.distA = d0.a; out.distB = d0.b; out.distC = d0.c
        }

        if let (c0, c1, t) = bracket(lens.tcas, focal: focal, getFocal: { $0.focal }), c0.model == c1.model {
            out.tcaModel = c0.model
            out.br = c0.br + (c1.br - c0.br) * t
            out.cr = c0.cr + (c1.cr - c0.cr) * t
            out.vr = c0.vr + (c1.vr - c0.vr) * t
            out.bb = c0.bb + (c1.bb - c0.bb) * t
            out.cb = c0.cb + (c1.cb - c0.cb) * t
            out.vb = c0.vb + (c1.vb - c0.vb) * t
        } else if let c0 = lens.tcas.min(by: { abs($0.focal - focal) < abs($1.focal - focal) }) {
            out.tcaModel = c0.model
            out.br = c0.br; out.cr = c0.cr; out.vr = c0.vr
            out.bb = c0.bb; out.cb = c0.cb; out.vb = c0.vb
        }

        let farVigs = lens.vignettings.filter { $0.distance >= 100 }
        let vigPool = farVigs.isEmpty ? lens.vignettings : farVigs
        if let best = vigPool.min(by: {
            (abs($0.focal - focal) * 10 + abs($0.aperture - aperture)) < (abs($1.focal - focal) * 10 + abs($1.aperture - aperture))
        }) {
            out.hasVignetting = true
            out.vk1 = best.k1; out.vk2 = best.k2; out.vk3 = best.k3
        }
        return out
    }

    private func bracket<T>(_ items: [T], focal: Double, getFocal: (T) -> Double) -> (T, T, Double)? {
        guard !items.isEmpty else { return nil }
        if focal <= 0 || items.count == 1 { return (items[0], items[0], 0) }
        if focal <= getFocal(items[0]) { return (items[0], items[0], 0) }
        if focal >= getFocal(items[items.count - 1]) { let last = items[items.count - 1]; return (last, last, 0) }
        for i in 0..<(items.count - 1) {
            let f0 = getFocal(items[i]), f1 = getFocal(items[i + 1])
            if focal >= f0 && focal <= f1 {
                let t = (f1 > f0) ? (focal - f0) / (f1 - f0) : 0
                return (items[i], items[i + 1], t)
            }
        }
        return nil
    }
}

