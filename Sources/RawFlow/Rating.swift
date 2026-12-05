import CryptoKit
import Foundation
import ImageIO
import SwiftUI

enum Flag: Int, Sendable {
    case none, pick, reject
    var icon: String { ["flag.slash", "flag.fill", "xmark.circle.fill"][rawValue] }
    var label: String { [L("无旗标"), L("留用"), L("弃用")][rawValue] }
}

/// Colour labels, keys 6–9 like Lightroom. Stored in xmp:Label with the
/// English names Lightroom and Bridge use.
enum ColorLabel: Int, CaseIterable, Identifiable, Sendable {
    case none, red, yellow, green, blue, purple
    var id: Int { rawValue }
    var xmp: String { ["", "Red", "Yellow", "Green", "Blue", "Purple"][rawValue] }
    var label: String { [L("无色标"), L("红色"), L("黄色"), L("绿色"), L("蓝色"), L("紫色")][rawValue] }
    var key: String { ["", "red", "yellow", "green", "blue", "purple"][rawValue] }
    var color: Color { [.clear, .red, .yellow, .green, .blue, .purple][rawValue] }
    /// Keys 6, 7, 8, 9.
    static func forDigit(_ n: Int) -> ColorLabel? { (6...9).contains(n) ? ColorLabel(rawValue: n - 5) : nil }
    static func fromXMP(_ s: String?) -> ColorLabel {
        guard let s = s?.lowercased() else { return .none }
        return allCases.first { $0.key == s || $0.label == s } ?? .none
    }
}

/// Stars and flags live in an XMP sidecar (`DSC0001.xmp`) beside the RAW, the
/// convention Lightroom, Bridge and Capture One read. Other tags already in an
/// existing sidecar are kept. Stars go to xmp:Rating (reject = -1, as Bridge
/// does); pick/reject also goes to pixellab:Flag so a reject keeps its stars.
enum RatingStore {
    static let ns = "http://ns.pixellab.app/1.0/"

    /// Serializes background XMP sidecar read-modify-writes off the main thread.
    fileprivate static let ioQueue = DispatchQueue(label: "app.pixellab.xmp-io", qos: .utility)

    static func sidecar(_ raw: URL) -> URL { raw.deletingPathExtension().appendingPathExtension("xmp") }

    struct Marks: Sendable { var rating = 0; var flag = Flag.none; var label = ColorLabel.none }

    static func read(_ raw: URL) -> Marks {
        readSidecarAndHDR(raw).marks
    }

    /// Reads the XMP sidecar once to extract both rating/flag/label marks and cached HDR flag.
    static func readSidecarAndHDR(_ raw: URL) -> (marks: Marks, hdr: Bool) {
        let side = sidecar(raw)
        if let d = try? Data(contentsOf: side), let m = CGImageMetadataCreateFromXMPData(d as CFData) {
            let marks = parse(m)
            var hdr = false
            if let json = CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Settings" as CFString) as String?,
               let saved = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
               let h = saved["hdr"] as? Bool {
                hdr = h
            }
            return (marks, hdr)
        }
        if let src = CGImageSourceCreateWithURL(raw as CFURL, nil),
           let m = CGImageSourceCopyMetadataAtIndex(src, 0, nil) {
            return (parse(m), false)
        }
        return (Marks(), false)
    }

    private static func parse(_ m: CGImageMetadata) -> Marks {
        let (r, f) = parseRating(m)
        let l = ColorLabel.fromXMP(CGImageMetadataCopyStringValueWithPath(m, nil, "xmp:Label" as CFString) as String?)
        return Marks(rating: r, flag: f, label: l)
    }

    private static func parseRating(_ m: CGImageMetadata) -> (Int, Flag) {
        let r = (CGImageMetadataCopyStringValueWithPath(m, nil, "xmp:Rating" as CFString) as String?).flatMap(Int.init) ?? 0
        let f = (CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Flag" as CFString) as String?).flatMap(Int.init)
        let stars = (CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Stars" as CFString) as String?).flatMap(Int.init)
        if let f, let flag = Flag(rawValue: f) { return (stars ?? max(0, r), flag) }
        return r < 0 ? (0, .reject) : (min(5, r), .none)
    }

    static func write(_ raw: URL, rating: Int, flag: Flag, label: ColorLabel) {
        ioQueue.sync {
            writeUnlocked(raw, rating: rating, flag: flag, label: label)
        }
    }

    static func writeAsync(_ raw: URL, rating: Int, flag: Flag, label: ColorLabel) {
        ioQueue.async {
            writeUnlocked(raw, rating: rating, flag: flag, label: label)
        }
    }

    private static func writeUnlocked(_ raw: URL, rating: Int, flag: Flag, label: ColorLabel) {
        let r = flag == .reject ? -1 : rating
        updateUnlocked(raw) { m in
            if label == .none {
                CGImageMetadataRemoveTagWithPath(m, nil, "xmp:Label" as CFString)
            } else {
                CGImageMetadataSetValueWithPath(m, nil, "xmp:Label" as CFString, label.xmp as CFString)
            }
            CGImageMetadataSetValueWithPath(m, nil, "xmp:Rating" as CFString, "\(r)" as CFString)
            CGImageMetadataSetValueWithPath(m, nil, "pixellab:Stars" as CFString, "\(rating)" as CFString)
            CGImageMetadataSetValueWithPath(m, nil, "pixellab:Flag" as CFString, "\(flag.rawValue)" as CFString)
        }
    }

    /// Read-modify-write of the sidecar, keeping every tag the edit doesn't touch.
    static func update(_ raw: URL, _ edit: (CGMutableImageMetadata) -> Void) {
        ioQueue.sync { updateUnlocked(raw, edit) }
    }

    static func updateAsync(_ raw: URL, _ edit: @escaping @Sendable (CGMutableImageMetadata) -> Void) {
        ioQueue.async { updateUnlocked(raw, edit) }
    }

    private static func updateUnlocked(_ raw: URL, _ edit: (CGMutableImageMetadata) -> Void) {
        let side = sidecar(raw)
        let m: CGMutableImageMetadata
        if let d = try? Data(contentsOf: side), let old = CGImageMetadataCreateFromXMPData(d as CFData),
           let c = CGImageMetadataCreateMutableCopy(old) {
            m = c
        } else {
            m = CGImageMetadataCreateMutable()
        }
        CGImageMetadataRegisterNamespaceForPrefix(m, ns as CFString, "pixellab" as CFString, nil)
        edit(m)
        if let out = CGImageMetadataCreateXMPData(m, nil) as Data? {
            try? out.write(to: side, options: .atomic)
        }
    }
}

/// Shooting data shown in the image info overlay.
struct PhotoInfo: Sendable {
    var camera = "", lens = ""
    var focal = "", aperture = "", shutter = "", iso = "", bias = ""
    var date = "", size = "", file = ""
    var pixelWidth = 0, pixelHeight = 0
    /// Detected in-camera Creative Look code (e.g. Sony "FL", "FL2", "FL3"), if present.
    var creativeLook = ""
    /// True if the RAW file carries an embedded in-camera JPEG preview for 3D LUT color matching.
    var hasEmbeddedPreview = false

    static func read(_ url: URL) -> PhotoInfo {
        var i = PhotoInfo()
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return i }
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let aux = p[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let make = (tiff[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let model = (tiff[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespaces)
        i.camera = model.lowercased().hasPrefix(make.lowercased()) ? model : [make, model].filter { !$0.isEmpty }.joined(separator: " ")
        i.lens = exif[kCGImagePropertyExifLensModel] as? String ?? aux[kCGImagePropertyExifAuxLensModel] as? String ?? ""
        if let f = exif[kCGImagePropertyExifFocalLength] as? Double {
            i.focal = "\(fmt(f)) mm"
            if let e = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int, e != Int(f) { i.focal += L("（等效 %d mm）", e) }
        }
        if let a = exif[kCGImagePropertyExifFNumber] as? Double { i.aperture = "ƒ/\(fmt(a))" }
        if let t = exif[kCGImagePropertyExifExposureTime] as? Double {
            i.shutter = t >= 1 ? "\(fmt(t)) s" : "1/\(Int((1 / t).rounded())) s"
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { i.iso = "ISO \(iso)" }
        if let b = exif[kCGImagePropertyExifExposureBiasValue] as? Double { i.bias = String(format: "%+.1f EV", b) }
        if let d = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let parts = d.split(separator: " ")
            i.date = parts.first.map { $0.replacingOccurrences(of: ":", with: "-") + (parts.count > 1 ? " " + parts[1] : "") } ?? d
        }
        if let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int {
            let orient = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let swapped = (5...8).contains(orient)
            i.pixelWidth = swapped ? h : w
            i.pixelHeight = swapped ? w : h
            i.size = "\(w) × \(h) · \(String(format: "%.1f", Double(w * h) / 1e6)) MP"
        }
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        i.file = "\(url.pathExtension.uppercased()) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        if make.lowercased().contains("sony") || url.pathExtension.lowercased() == "arw" {
            i.creativeLook = SonyCreativeLook.read(from: url) ?? ""
        }
        i.hasEmbeddedPreview = CameraLookMatcher.hasEmbeddedPreview(source: src, url: url)
        return i
    }

    private static func fmt(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }
}

/// Each photo's adjustments, kept as JSON in pixellab:Settings inside the same
/// XMP sidecar as the stars and flags. The RAW itself is never written.
@MainActor
enum SettingsStore {
    nonisolated static let version = 1
    nonisolated static let origTag = "orig"
    private static var pending: [UUID: Task<Void, Never>] = [:]

    static func hasPending(_ item: ImageItem) -> Bool { pending[item.id] != nil }

    nonisolated static func settingsTag(for raw: URL) -> String {
        guard let d = try? Data(contentsOf: RatingStore.sidecar(raw)),
              let m = CGImageMetadataCreateFromXMPData(d as CFData),
              let json = CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Settings" as CFString) as String?
        else { return origTag }
        return hashString(json)
    }

    nonisolated static func settingsTag(for params: Params) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(params),
              let json = String(data: data, encoding: .utf8) else { return origTag }
        return hashString(json)
    }

    private nonisolated static func hashString(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Saved params merged over `base`, so fields added in later versions
    /// fall back to the as-shot values.
    nonisolated static func read(_ raw: URL, base: Params) -> Params? {
        guard let d = try? Data(contentsOf: RatingStore.sidecar(raw)),
              let m = CGImageMetadataCreateFromXMPData(d as CFData),
              let json = CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Settings" as CFString) as String?,
              let saved = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let baseData = try? JSONEncoder().encode(base),
              var merged = try? JSONSerialization.jsonObject(with: baseData) as? [String: Any]
        else { return nil }
        merged.merge(saved) { _, new in new }
        guard let data = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
        return try? JSONDecoder().decode(Params.self, from: data)
    }

    nonisolated static func hasSettings(_ raw: URL) -> Bool {
        guard let d = try? Data(contentsOf: RatingStore.sidecar(raw)),
              let m = CGImageMetadataCreateFromXMPData(d as CFData) else { return false }
        return CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Settings" as CFString) != nil
    }

    nonisolated static func readHDR(_ raw: URL) -> Bool {
        guard let d = try? Data(contentsOf: RatingStore.sidecar(raw)),
              let m = CGImageMetadataCreateFromXMPData(d as CFData),
              let json = CGImageMetadataCopyStringValueWithPath(m, nil, "pixellab:Settings" as CFString) as String?,
              let saved = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let hdr = saved["hdr"] as? Bool
        else { return false }
        return hdr
    }

    /// Writes about a second after the last change, so a slider drag saves once.
    static func schedule(_ item: ImageItem) {
        pending[item.id]?.cancel()
        pending[item.id] = Task {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { return }
            pending[item.id] = nil
            writeAsync(url: item.url, params: item.params)
        }
    }

    /// Saves everything still waiting, e.g. when the app quits.
    static func flush(_ items: [ImageItem]) {
        for i in items where pending[i.id] != nil {
            pending[i.id]?.cancel(); pending[i.id] = nil
            writeSync(url: i.url, params: i.params)
        }
        // Drain any in-flight async XMP writes before termination.
        RatingStore.ioQueue.sync {}
    }

    private static func writeAsync(url: URL, params: Params) {
        RatingStore.ioQueue.async {
            writeNow(url: url, params: params)
        }
    }

    private static func writeSync(url: URL, params: Params) {
        RatingStore.ioQueue.sync {
            writeNow(url: url, params: params)
        }
    }

    private nonisolated static func writeNow(url: URL, params: Params) {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(params),
              let json = String(data: data, encoding: .utf8) else { return }
        let ver = "\(version)"
        let side = RatingStore.sidecar(url)
        let m: CGMutableImageMetadata
        if let d = try? Data(contentsOf: side), let old = CGImageMetadataCreateFromXMPData(d as CFData),
           let c = CGImageMetadataCreateMutableCopy(old) {
            m = c
        } else {
            m = CGImageMetadataCreateMutable()
        }
        CGImageMetadataRegisterNamespaceForPrefix(m, RatingStore.ns as CFString, "pixellab" as CFString, nil)
        CGImageMetadataSetValueWithPath(m, nil, "pixellab:Settings" as CFString, json as CFString)
        CGImageMetadataSetValueWithPath(m, nil, "pixellab:SettingsVersion" as CFString, ver as CFString)
        if let out = CGImageMetadataCreateXMPData(m, nil) as Data? {
            try? out.write(to: side, options: .atomic)
        }
    }
}
