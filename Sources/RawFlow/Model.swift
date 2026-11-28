import SwiftUI

/// Tool groups, ordered like the processing pipeline:
/// RAW decode → tone → color → detail → geometry → look → output.
enum ToolTab: Int, CaseIterable, Identifiable {
    case exposure, color, detail, transform

    var id: Int { rawValue }
    var label: String { ["曝光与曲线", "颜色", "细节", "变换"][rawValue] }
    var icon: String { ["sun.max", "paintpalette", "circle.grid.3x3", "crop.rotate"][rawValue] }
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
    case exposure, curves, selective, whiteBalance
    var modes: [DropperMode] {
        switch self {
        case .exposure: ToneTarget.allCases.map { .tone($0) }
        case .curves: [.curve(.rgb), .curve(.red), .curve(.green), .curve(.blue)]
        case .selective: [.hue, .saturation, .luminance]
        case .whiteBalance: [.neutral]
        }
    }
}

/// Which exposure slider the exposure eyedropper moves. `auto` picks one
/// from the brightness of the spot pressed.
enum ToneTarget: CaseIterable, Hashable {
    case auto, exposure, highlights, shadows, whites, blacks
    var label: String { ["自动", "曝光", "高光", "阴影", "白色", "黑色"][Self.allCases.firstIndex(of: self)!] }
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
    case tone(ToneTarget), curve(Channel), hue, saturation, luminance, neutral
    var group: DropperGroup {
        switch self {
        case .tone: .exposure
        case .curve: .curves
        case .hue, .saturation, .luminance: .selective
        case .neutral: .whiteBalance
        }
    }
    var label: String {
        switch self {
        case .tone(let t): t.label
        case .curve(let c): c == .rgb ? "明度" : c.label
        case .hue: "色相"
        case .saturation: "饱和度"
        case .luminance: "明度"
        case .neutral: "中性灰"
        }
    }
    var hint: String {
        switch self {
        case .tone(.auto): "按住照片上的位置左右拖动，按这里的亮度自动选择曝光 / 高光 / 阴影 / 白色 / 黑色"
        case .tone: "按住照片上的位置左右拖动，调整这个滑块"
        case .curve: "按住照片上的位置左右拖动，调整这个亮度在曲线上的值"
        case .hue, .saturation, .luminance: "按住照片上的颜色左右拖动，调整这类颜色"
        case .neutral: "点一下照片里应当是灰色或白色的地方"
        }
    }
}

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case jpeg = "JPEG", heif = "HEIF", png = "PNG", tiff = "TIFF 16 位"
    var id: String { rawValue }
    var lossy: Bool { self == .jpeg || self == .heif }
}

enum ExportSize: Int, CaseIterable, Identifiable, Sendable {
    case original = 0, large = 4096, medium = 2048, small = 1080
    var id: Int { rawValue }
    var label: String { self == .original ? "原始尺寸" : "长边 \(rawValue) px" }
}

enum ExportColorSpace: String, CaseIterable, Identifiable, Sendable {
    case sRGB = "sRGB", p3 = "Display P3"
    var id: String { rawValue }
}

struct ExportOptions: Sendable {
    var format: ExportFormat = .jpeg
    var quality = 0.92
    var size: ExportSize = .original
    var colorSpace: ExportColorSpace = .sRGB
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
