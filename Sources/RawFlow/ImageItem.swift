import SwiftUI
import Observation

/// Adjustments applied on top of the generated HDR Gain Map layer.
/// Automatically reset when main-layer parameters change (since the base gain map regenerates).
struct GainMapParams: Equatable, Sendable, Codable {
    /// Gain strength multiplier (0…2, 1 = generated default).
    var strength = 1.0
    /// Midtone contrast / gamma on the normalized [0, 1] gain map (-1…1).
    var contrast = 0.0
    /// Lower threshold (0…1): normalized gains below this are clamped to 0.
    var threshold = 0.0
    /// Gaussian blur softness on the gain map (0…1).
    var softness = 0.0
    /// 1D curve shaping the normalized [0, 1] gain map.
    var curve: [CurvePoint] = CurvePoint.identity
    /// Resolution scale of the Gain Map relative to the primary image (default 0.5×).
    var scale: ExportGainMapScale = .half

    init(strength: Double = 1.0, contrast: Double = 0.0, threshold: Double = 0.0,
         softness: Double = 0.0, curve: [CurvePoint] = CurvePoint.identity,
         scale: ExportGainMapScale = .half) {
        self.strength = strength
        self.contrast = contrast
        self.threshold = threshold
        self.softness = softness
        self.curve = curve
        self.scale = scale
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        strength = try c.decodeIfPresent(Double.self, forKey: .strength) ?? 1.0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 0.0
        threshold = try c.decodeIfPresent(Double.self, forKey: .threshold) ?? 0.0
        softness = try c.decodeIfPresent(Double.self, forKey: .softness) ?? 0.0
        curve = try c.decodeIfPresent([CurvePoint].self, forKey: .curve) ?? CurvePoint.identity
        scale = try c.decodeIfPresent(ExportGainMapScale.self, forKey: .scale) ?? .half
    }

    var isIdentity: Bool {
        strength == 1.0 && contrast == 0.0 && threshold == 0.0 && softness == 0.0 && curve == CurvePoint.identity
    }
}

enum HealMode: String, CaseIterable, Identifiable, Equatable, Sendable, Codable {
    case heal, clone
    var id: String { rawValue }
    var label: String { self == .heal ? L("无缝修复") : L("仿制图章") }
}

/// Non-destructive circular dust/spot removal patch in normalized post-crop image coordinates
/// (top-left origin, y down; radius normalized to `max(width, height)`).
struct HealSpot: Identifiable, Equatable, Sendable, Codable {
    var id = UUID()
    var mode: HealMode = .heal
    var target: CGPoint
    var source: CGPoint
    var radius: Double = 0.018
    var feather: Double = 0.45
    var opacity: Double = 1.0
}

/// Every image owns one Params. Units follow Lightroom where possible:
/// exposure in EV (0 = as shot), temperature in K, tint absolute.
struct Params: Equatable, Sendable, Codable {
    // 曝光
    /// Preserve highlight headroom when the display or export format supports HDR.
    var hdr = false
    var hdrHeadroom = 2.0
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
    var aiDenoise = false
    var luminanceNR = 0.0
    var colorNR = 0.0
    var moire = 0.0
    var defringePurple = 0.0
    var defringePurpleHueLo = 225.0
    var defringePurpleHueHi = 350.0
    var defringeGreen = 0.0
    var defringeGreenHueLo = 75.0
    var defringeGreenHueHi = 175.0
    var defringeRadius = 0.4
    /// Manual lateral chromatic aberration radial alignment (-1…1).
    var caRed = 0.0
    var caBlue = 0.0
    var grainAmount = 0.0
    var grainSize = 0.3
    var grainRoughness = 0.5
    // 效果
    /// Micro-detail enhancement/smoothing (-1…1), Camera Raw Texture.
    var texture = 0.0
    /// Midtone local contrast (-1…1), Camera Raw Clarity.
    var clarity = 0.0
    /// Atmospheric dehaze (-1…1): positive removes haze, negative adds atmospheric haze.
    var dehaze = 0.0
    // 变换
    var lensCorrection = true
    /// Manual radial distortion adjustment (-1…1).
    var distortion = 0.0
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
    /// Match the camera's in-camera Creative Look (e.g. Sony FL / FL2 / FL3) via 3D LUT fitted from embedded JPEG.
    var cameraLook = false
    var cameraLookAmount = 1.0
    /// User-imported `.cube` 3D LUT filename in CustomLUTStore (empty = none).
    var customLUT = ""
    var customLUTAmount = 1.0
    // 曲线 / 色阶 / 可选颜色
    var grade = ColorGrade()
    // Gain Map 增益图层
    var gainMap = GainMapParams()
    // 修补 / 除尘污点列表
    var healSpots: [HealSpot] = []
    // 局部调节蒙版图层
    var masks: [MaskLayer] = []

    /// True when changing from `other` to `self` alters tonal, color, HDR headroom,
    /// LUT/style, or mask adjustments that affect the underlying HDR/SDR Gain Map.
    /// Pure geometry (crop, aspect, rotate, flip, straighten, perspective, distortion, CA),
    /// detail (sharpen, NR, moire, defringe, grain), and dust healing preserve Gain Map edits.
    func affectsGainMap(comparedTo other: Params) -> Bool {
        hdr != other.hdr
            || hdrHeadroom != other.hdrHeadroom
            || exposure != other.exposure
            || contrast != other.contrast
            || boost != other.boost
            || highlights != other.highlights
            || shadows != other.shadows
            || whites != other.whites
            || blacks != other.blacks
            || temperature != other.temperature
            || tint != other.tint
            || saturation != other.saturation
            || vibrance != other.vibrance
            || texture != other.texture
            || clarity != other.clarity
            || dehaze != other.dehaze
            || vignette != other.vignette
            || lensCorrection != other.lensCorrection
            || style != other.style
            || styleAmount != other.styleAmount
            || cameraLook != other.cameraLook
            || cameraLookAmount != other.cameraLookAmount
            || customLUT != other.customLUT
            || customLUTAmount != other.customLUTAmount
            || grade != other.grade
            || masks != other.masks
    }
}

@MainActor
@Observable
final class ImageItem: Identifiable {
    let id = UUID()
    let url: URL
    var name: String { url.deletingPathExtension().lastPathComponent }
    /// Sony RAW (ARW/SRF/SR2): the only files the In-Camera looks are built for.
    var isSonyRAW: Bool { ["arw", "srf", "sr2"].contains(url.pathExtension.lowercased()) }

    var params = Params() {
        didSet {
            if settingsLoaded, params != oldValue { SettingsStore.schedule(self) }
            if !bypassedAdjustments.isEmpty, params != oldValue {
                ActiveAdjustment.reconcileBypasses(from: oldValue, to: params, bypassed: &bypassedAdjustments)
            }
        }
    }
    /// True once saved settings (or the as-shot defaults) are in `params`;
    /// changes after that are written to the sidecar.
    var settingsLoaded = false
    /// As-shot values read from the RAW; nil until the file is decoded.
    var defaults: Params?
    /// Parameters when the photo was opened in this session (saved sidecar if any, else `defaults`).
    var openedParams: Params?
    var thumbnail: NSImage?
    var preview: CGImage?
    /// The `RenderSkip` flags used to render the current `preview` image.
    var previewSkip: RenderSkip = []
    var before: CGImage?
    var fullResPreview: CGImage?
    var fullResBefore: CGImage?
    var fullResLoading = false
    /// Human-readable current processing step shown in the viewer bottom bar (nil when idle).
    var renderStage: String? = nil
    /// SDR stand-ins for HDR preview images, shown while the app is in the background
    /// (macOS withdraws EDR headroom from inactive apps and its fallback washes colors out).
    var sdrFallback: [(source: CGImage, sdr: CGImage)] = []
    var lensProfileName: String?
    var supportsAIDenoise = false
    /// Preloaded HDR flag from XMP sidecar before full settings are loaded.
    var cachedHDR = false
    var isHDR: Bool { settingsLoaded ? params.hdr : cachedHDR }
    var state: ProcessState = .idle
    var histogram: Histogram?
    var templates: [String: CGImage] = [:]
    /// 0…5 stars and pick/reject flag, mirrored to an XMP sidecar next to the RAW.
    var rating = 0
    var flag: Flag = .none
    var label: ColorLabel = .none
    var info: PhotoInfo?
    /// One-line grading direction the AI suggested from the preview.
    var suggestion: String?
    /// Per-photo linear edit history (index 0 is the baseline when opened).
    var history: [HistoryEntry] = []
    /// Index of the currently active state in `history`.
    var historyIndex: Int = -1
    /// Transient per-adjustment bypass flags for before/after comparison in History.
    var bypassedAdjustments: Set<AdjustmentKey> = []

    /// Active adjustments relative to `defaults` (or `Params()` before decode finishes).
    var activeAdjustments: [ActiveAdjustmentItem] {
        ActiveAdjustment.collect(params: params, base: defaults ?? Params())
    }

    /// Parameters with any bypassed adjustments reverted to `defaults` for preview rendering.
    var effectiveParams: Params {
        guard !bypassedAdjustments.isEmpty else { return params }
        return ActiveAdjustment.applyingBypasses(bypassedAdjustments, to: params, base: defaults ?? Params())
    }

    var canUndo: Bool { historyIndex > 0 }
    var canRedo: Bool { historyIndex >= 0 && historyIndex < history.count - 1 }

    /// Ensures the photo has a baseline entry at index 0.
    func ensureHistoryBaseline(isSaved: Bool? = nil) {
        let hasSaved = isSaved ?? (openedParams != nil && defaults != nil && openedParams != defaults)
        let baseParams = openedParams ?? defaults ?? params
        let title = hasSaved ? L("打开时的状态") : L("初始状态")
        if history.isEmpty {
            history = [HistoryEntry(title: title, detail: nil, icon: "photo", timestamp: Date(), params: baseParams, isBaseline: true)]
            historyIndex = 0
        }
    }

    init(url: URL) { self.url = url }
}
