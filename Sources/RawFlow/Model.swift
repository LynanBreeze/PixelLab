import SwiftUI

/// Tool groups, ordered like the processing pipeline:
/// RAW decode → tone → color → detail → geometry → look → output.
enum ToolTab: Int, CaseIterable, Identifiable {
    case exposure, color, detail, transform, gainMap, mask, heal

    var id: Int { rawValue }
    var label: String { [L("曝光与曲线"), L("颜色"), L("细节"), L("变换"), L("增益图"), L("蒙版"), L("修补")][rawValue] }
    var icon: String { ["sun.max", "paintpalette", "circle.grid.3x3", "crop.rotate", "square.stack.3d.up", "circle.dashed", "bandage"][rawValue] }
}

enum ProcessState: Equatable {
    case idle
    case rendering(Double)
    case ready
    case failed(String)
}

enum LibraryView: String { case grid, list }

/// Groups that have an eyedropper, and what their eyedropper can change.
enum DropperGroup: Equatable {
    case exposure, curves, selective, whiteBalance, defringe
    var modes: [DropperMode] {
        switch self {
        case .exposure: ToneTarget.allCases.map { .tone($0) }
        case .curves: [.curve(.rgb), .curve(.red), .curve(.green), .curve(.blue)]
        case .selective: [.hue, .saturation, .luminance]
        case .whiteBalance: [.neutral]
        case .defringe: [.defringe]
        }
    }
}

/// Which exposure slider the exposure eyedropper moves. `auto` picks one
/// from the brightness of the spot pressed.
enum ToneTarget: CaseIterable, Hashable {
    case auto, exposure, highlights, shadows, whites, blacks
    var label: String { [L("自动"), L("曝光"), L("高光"), L("阴影"), L("白色"), L("黑色")][Self.allCases.firstIndex(of: self)!] }
    var key: WritableKeyPath<Params, Double>? {
        switch self {
        case .auto: nil
        case .exposure: \.exposure
        case .highlights: \.highlights
        case .shadows: \.shadows
        case .whites: \.whites
        case .blacks: \.blacks
        }
    }
    /// For `auto`: brightness 0…1 (sRGB encoded) → slider.
    static func pick(_ l: Double) -> ToneTarget {
        l < 0.08 ? .blacks : l < 0.35 ? .shadows : l < 0.68 ? .exposure : l < 0.93 ? .highlights : .whites
    }
}

enum DropperMode: Hashable {
    case tone(ToneTarget), curve(Channel), hue, saturation, luminance, neutral, defringe
    var group: DropperGroup {
        switch self {
        case .tone: .exposure
        case .curve: .curves
        case .hue, .saturation, .luminance: .selective
        case .neutral: .whiteBalance
        case .defringe: .defringe
        }
    }
    var label: String {
        switch self {
        case .tone(let t): t.label
        case .curve(let c): c == .rgb ? L("明度") : c.label
        case .hue: L("色相")
        case .saturation: L("饱和度")
        case .luminance: L("明度")
        case .neutral: L("中性灰")
        case .defringe: L("去边采样")
        }
    }
    var hint: String {
        switch self {
        case .tone(.auto): L("按住照片上的位置左右拖动，按这里的亮度自动选择曝光 / 高光 / 阴影 / 白色 / 黑色")
        case .tone: L("按住照片上的位置左右拖动，调整这个滑块")
        case .curve: L("按住照片上的位置左右拖动，调整这个亮度在曲线上的值")
        case .hue, .saturation, .luminance: L("按住照片上的颜色左右拖动，调整这类颜色")
        case .neutral: L("点一下照片里应当是灰色或白色的地方")
        case .defringe: L("点击照片上的紫边或绿边进行采样，左右拖动可微调去边强度")
        }
    }
}

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case jpeg = "JPEG", heif = "HEIF", png = "PNG", tiff = "TIFF 16-bit", exr = "OpenEXR"
    var id: String { rawValue }
    var lossy: Bool { self == .jpeg || self == .heif }
    var supportsPhotos: Bool { self != .exr }
}

enum ExportSize: Int, CaseIterable, Identifiable, Sendable {
    case original = 0, large = 4096, medium = 2048, small = 1080
    var id: Int { rawValue }
    var label: String { self == .original ? L("原始尺寸") : L("长边 %d px", rawValue) }
}

enum ExportColorSpace: String, CaseIterable, Identifiable, Sendable {
    case sRGB = "sRGB", p3 = "Display P3", rec2020 = "Rec.2020"
    var id: String { rawValue }
}

enum ExportHDRMode: String, CaseIterable, Identifiable, Sendable {
    case gainMap, directHDR, sdr
    var id: String { rawValue }
    var label: String {
        switch self {
        case .gainMap: L("HDR 增益图（iPhone / Ultra HDR · 推荐）")
        case .directHDR: L("纯 10-bit PQ / 浮点（仅专业后期）")
        case .sdr: L("色调映射为标准 SDR")
        }
    }
}

enum ExportGainMapScale: String, CaseIterable, Identifiable, Sendable, Codable {
    case full = "1x"
    case half = "0.5x"
    case quarter = "0.25x"
    var id: String { rawValue }
    var scale: CGFloat {
        switch self {
        case .full: 1.0
        case .half: 0.5
        case .quarter: 0.25
        }
    }
    var shortLabel: String {
        switch self {
        case .full: "1×"
        case .half: "0.5×"
        case .quarter: "0.25×"
        }
    }
    var label: String {
        switch self {
        case .full: L("1×（原图尺寸）")
        case .half: L("0.5×（长宽减半 · 默认）")
        case .quarter: L("0.25×（1/4 尺寸）")
        }
    }
}

enum ExportGainMapScaleOption: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case full = "1x"
    case half = "0.5x"
    case quarter = "0.25x"
    var id: String { rawValue }
    var overrideScale: ExportGainMapScale? {
        switch self {
        case .auto: nil
        case .full: .full
        case .half: .half
        case .quarter: .quarter
        }
    }
    var label: String {
        switch self {
        case .auto: L("跟随照片设置（默认 0.5×）")
        case .full: L("1×（原图尺寸）")
        case .half: L("0.5×（长宽减半）")
        case .quarter: L("0.25×（1/4 尺寸）")
        }
    }
}

struct ExportOptions: Sendable {
    var format: ExportFormat = .jpeg
    var quality = 0.92
    var size: ExportSize = .original
    var colorSpace: ExportColorSpace = .p3
    var hdrMode: ExportHDRMode = .gainMap
    /// When `nil`, uses each photo's `params.gainMap.scale` (defaults to `.half`).
    var gainMapScale: ExportGainMapScale? = nil
    var keepMetadata = true
}

/// Library filter: minimum stars plus any-of flags and colour labels.
/// An empty set means "don't filter on this".
struct LibraryFilter: Equatable {
    var minStars = 0
    var flags: Set<Int> = []    // Flag.rawValue
    var labels: Set<Int> = []   // ColorLabel.rawValue
    var isActive: Bool { minStars > 0 || !flags.isEmpty || !labels.isEmpty }

    @MainActor func matches(_ i: ImageItem) -> Bool {
        i.rating >= minStars
            && (flags.isEmpty || flags.contains(i.flag.rawValue))
            && (labels.isEmpty || labels.contains(i.label.rawValue))
    }
}
