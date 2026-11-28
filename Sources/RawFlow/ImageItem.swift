import SwiftUI
import Observation

/// Every image owns one Params. Units follow Lightroom where possible:
/// exposure in EV (0 = as shot), temperature in K, tint absolute.
struct Params: Equatable, Sendable, Codable {
    // 曝光
    var exposure = 0.0
    var contrast = 0.0
    var boost = 1.0
    var highlights = 0.0
    var shadows = 0.0
    var whites = 0.0
    var blacks = 0.0
    // 颜色
    var temperature = 5500.0
    var tint = 0.0
    var saturation = 0.0
    var vibrance = 0.0
    // 细节
    var sharpness = 0.0
    var detail = 0.0
    var luminanceNR = 0.0
    var colorNR = 0.0
    var moire = 0.0
    var grainAmount = 0.0
    var grainSize = 0.3
    var grainRoughness = 0.5
    // 变换
    var lensCorrection = true
    var quarterTurns = 0
    var flipH = false
    var straighten = 0.0
    /// Up to four guides for guided perspective correction.
    var guides: [GuideLine] = []
    /// Normalized to the rotated/straightened image, top-left origin, y down.
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var aspect = "free"
    var vignette = 0.0
    // 风格
    var style = "none"
    var styleAmount = 1.0
    // 曲线 / 色阶 / 可选颜色
    var grade = ColorGrade()
}

@MainActor
@Observable
final class ImageItem: Identifiable {
    let id = UUID()
    let url: URL
    var name: String { url.deletingPathExtension().lastPathComponent }

    var params = Params() {
        didSet { if settingsLoaded, params != oldValue { SettingsStore.schedule(self) } }
    }
    /// True once saved settings (or the as-shot defaults) are in `params`;
    /// changes after that are written to the sidecar.
    var settingsLoaded = false
    /// As-shot values read from the RAW; nil until the file is decoded.
    var defaults: Params?
    var thumbnail: NSImage?
    var preview: CGImage?
    var before: CGImage?
    var state: ProcessState = .idle
    var histogram: Histogram?
    var templates: [String: CGImage] = [:]
    /// 0…5 stars and pick/reject flag, mirrored to an XMP sidecar next to the RAW.
    var rating = 0
    var flag: Flag = .none
    var info: PhotoInfo?
    /// One-line grading direction the AI suggested from the preview.
    var suggestion: String? {
        didSet { suggestionDismissed = false }
    }
    /// The user deleted the suggestion from the field; hidden until a new one arrives.
    var suggestionDismissed = false

    init(url: URL) { self.url = url }
}
