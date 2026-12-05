import SwiftUI

/// Identifies a single logical adjustment in `Params` for active-edit inspection and eye-toggle bypass.
enum AdjustmentKey: Hashable, Sendable {
    // Exposure / HDR
    case hdr, hdrHeadroom, exposure, contrast, boost, highlights, shadows, whites, blacks
    // Color
    case temperature, tint, saturation, vibrance
    // Effects & Detail
    case texture, clarity, dehaze
    case sharpness, detail, aiDenoise, luminanceNR, colorNR, moire
    case defringePurple, defringeGreen, defringeRadius, caRed, caBlue, grain
    // Transform
    case lensCorrection, distortion, quarterTurns, flipH, straighten, guides, crop, vignette
    // Style & LUT
    case style, cameraLook, customLUT
    // Grading & Gain Map
    case curves, levels, selective, gainMap
    // Heal & Masks
    case healSpots
    case mask(UUID)
}

/// Category grouping for the Active Adjustments panel in History.
enum AdjustmentCategory: Int, CaseIterable, Identifiable, Sendable {
    case exposure, color, detail, transform, look, grading, gainMap, local

    var id: Int { rawValue }
    var label: String {
        switch self {
        case .exposure: L("曝光")
        case .color: L("颜色")
        case .detail: L("细节与效果")
        case .transform: L("变换")
        case .look: L("风格")
        case .grading: L("调色")
        case .gainMap: L("增益图")
        case .local: L("局部与修补")
        }
    }
}

/// One adjustment that currently differs from the photo's unedited baseline (`defaults`).
struct ActiveAdjustmentItem: Identifiable, Sendable {
    let key: AdjustmentKey
    let category: AdjustmentCategory
    let title: String
    let detail: String?
    let icon: String
    var id: AdjustmentKey { key }
}

enum ActiveAdjustment {
    private static func diff(_ a: Double, _ b: Double) -> Bool { abs(a - b) > 1e-6 }
    private static func pct(_ v: Double) -> String { String(format: "%+.0f", v * 100) }
    private static func posPct(_ v: Double) -> String { String(format: "%.0f", v * 100) }
    private static func ev(_ v: Double) -> String { String(format: "%+.2f EV", v) }

    /// Collects all adjustments in `params` that differ from `base` (`defaults ?? Params()`).
    static func collect(params p: Params, base b: Params) -> [ActiveAdjustmentItem] {
        var out: [ActiveAdjustmentItem] = []
        func add(_ key: AdjustmentKey, _ cat: AdjustmentCategory, _ title: String, _ detail: String?, _ icon: String) {
            out.append(ActiveAdjustmentItem(key: key, category: cat, title: title, detail: detail, icon: icon))
        }

        // Exposure / HDR
        if p.hdr != b.hdr { add(.hdr, .exposure, L("HDR"), p.hdr ? L("开启") : L("关闭"), "sparkles.rectangle.stack") }
        if p.hdr && diff(p.hdrHeadroom, b.hdrHeadroom) {
            add(.hdrHeadroom, .exposure, L("HDR 峰值亮度"), String(format: "+%.1f EV", p.hdrHeadroom), "sun.max")
        }
        if diff(p.exposure, b.exposure) { add(.exposure, .exposure, L("曝光"), ev(p.exposure), "sun.max") }
        if diff(p.contrast, b.contrast) { add(.contrast, .exposure, L("对比度"), pct(p.contrast), "circle.lefthalf.filled") }
        if diff(p.boost, b.boost) { add(.exposure, .exposure, L("增强"), String(format: "%.0f%%", p.boost * 100), "sun.max") }
        if diff(p.highlights, b.highlights) { add(.highlights, .exposure, L("高光"), pct(p.highlights), "sun.max") }
        if diff(p.shadows, b.shadows) { add(.shadows, .exposure, L("阴影"), pct(p.shadows), "sun.max") }
        if diff(p.whites, b.whites) { add(.whites, .exposure, L("白色色阶"), pct(p.whites), "sun.max") }
        if diff(p.blacks, b.blacks) { add(.blacks, .exposure, L("黑色色阶"), pct(p.blacks), "sun.max") }

        // Color
        if diff(p.temperature, b.temperature) {
            add(.temperature, .color, L("色温"), String(format: "%.0f K", p.temperature), "thermometer.medium")
        }
        if diff(p.tint, b.tint) {
            add(.tint, .color, L("色调"), String(format: "%+.0f", p.tint), "drop.halffull")
        }
        if diff(p.saturation, b.saturation) { add(.saturation, .color, L("饱和度"), pct(p.saturation), "paintpalette") }
        if diff(p.vibrance, b.vibrance) { add(.vibrance, .color, L("自然饱和度"), pct(p.vibrance), "paintpalette") }

        // Look / Style
        if p.style != b.style || (p.style != "none" && diff(p.styleAmount, b.styleAmount)) {
            let name = p.style == "none" ? L("无风格") : (Look.find(p.style)?.name ?? p.style)
            let detail = p.style == "none" ? name : "\(name) · \(String(format: "%.0f%%", p.styleAmount * 100))"
            add(.style, .look, L("风格"), detail, "paintpalette")
        }
        if p.cameraLook != b.cameraLook || (p.cameraLook && diff(p.cameraLookAmount, b.cameraLookAmount)) {
            let detail = p.cameraLook ? String(format: "%.0f%%", p.cameraLookAmount * 100) : L("关闭")
            add(.cameraLook, .look, L("机内创意外观"), detail, "camera.filters")
        }
        if p.customLUT != b.customLUT || (!p.customLUT.isEmpty && diff(p.customLUTAmount, b.customLUTAmount)) {
            let name = p.customLUT.isEmpty ? L("关闭") : (p.customLUT as NSString).deletingPathExtension
            let detail = p.customLUT.isEmpty ? name : "\(name) · \(String(format: "%.0f%%", p.customLUTAmount * 100))"
            add(.customLUT, .look, L("自选 LUT"), detail, "cube")
        }

        // Detail & Effects
        if diff(p.texture, b.texture) { add(.texture, .detail, L("纹理"), pct(p.texture), "aqi.medium") }
        if diff(p.clarity, b.clarity) { add(.clarity, .detail, L("清晰度"), pct(p.clarity), "circle.lefthalf.filled") }
        if diff(p.dehaze, b.dehaze) { add(.dehaze, .detail, L("去雾"), pct(p.dehaze), "cloud.fog") }
        if diff(p.sharpness, b.sharpness) { add(.sharpness, .detail, L("锐度"), posPct(p.sharpness), "triangle") }
        if diff(p.detail, b.detail) { add(.detail, .detail, L("细节"), posPct(p.detail), "triangle") }
        if p.aiDenoise != b.aiDenoise { add(.aiDenoise, .detail, L("AI 降噪"), p.aiDenoise ? L("开启") : L("关闭"), "sparkles") }
        if diff(p.luminanceNR, b.luminanceNR) { add(.luminanceNR, .detail, L("明度降噪"), posPct(p.luminanceNR), "sparkle") }
        if diff(p.colorNR, b.colorNR) { add(.colorNR, .detail, L("杂色降噪"), posPct(p.colorNR), "sparkle") }
        if diff(p.moire, b.moire) { add(.moire, .detail, L("去摩尔纹"), posPct(p.moire), "sparkle") }
        if diff(p.defringePurple, b.defringePurple) || diff(p.defringePurpleHueLo, b.defringePurpleHueLo) || diff(p.defringePurpleHueHi, b.defringePurpleHueHi) {
            add(.defringePurple, .detail, L("去紫边"), posPct(p.defringePurple), "sparkle")
        }
        if diff(p.defringeGreen, b.defringeGreen) || diff(p.defringeGreenHueLo, b.defringeGreenHueLo) || diff(p.defringeGreenHueHi, b.defringeGreenHueHi) {
            add(.defringeGreen, .detail, L("去绿边"), posPct(p.defringeGreen), "sparkle")
        }
        if (p.defringePurple > 1e-6 || p.defringeGreen > 1e-6) && diff(p.defringeRadius, b.defringeRadius) {
            add(.defringeRadius, .detail, L("去边半径"), posPct(p.defringeRadius), "sparkle")
        }
        if diff(p.caRed, b.caRed) { add(.caRed, .detail, L("红/青色差"), pct(p.caRed), "camera.filters") }
        if diff(p.caBlue, b.caBlue) { add(.caBlue, .detail, L("蓝/黄色差"), pct(p.caBlue), "camera.filters") }
        if diff(p.grainAmount, b.grainAmount) || (p.grainAmount > 1e-6 && (diff(p.grainSize, b.grainSize) || diff(p.grainRoughness, b.grainRoughness))) {
            add(.grain, .detail, L("颗粒"), posPct(p.grainAmount), "circle.grid.3x3")
        }

        // Transform
        if p.lensCorrection != b.lensCorrection {
            add(.lensCorrection, .transform, L("镜头校正"), p.lensCorrection ? L("开启") : L("关闭"), "camera.aperture")
        }
        if diff(p.distortion, b.distortion) { add(.distortion, .transform, L("畸变"), pct(p.distortion), "camera.aperture") }
        if p.quarterTurns != b.quarterTurns {
            let deg = ((p.quarterTurns % 4) + 4) % 4 * 90
            add(.quarterTurns, .transform, L("旋转"), "\(deg)°", "rotate.right")
        }
        if p.flipH != b.flipH {
            add(.flipH, .transform, L("水平翻转"), p.flipH ? L("已翻转") : L("还原"), "arrow.left.and.right.righttriangle.left.righttriangle.right")
        }
        if diff(p.straighten, b.straighten) {
            add(.straighten, .transform, L("拉直"), String(format: "%+.1f°", p.straighten), "angle")
        }
        if p.guides != b.guides {
            add(.guides, .transform, L("透视引导线"), L("%d 条", p.guides.count), "trapezoid.and.line.vertical")
        }
        if p.crop != b.crop || p.aspect != b.aspect {
            let aspectText = p.aspect == "free" ? L("自由") : p.aspect.replacingOccurrences(of: "|v", with: "")
            add(.crop, .transform, L("裁切"), aspectText, "crop")
        }
        if diff(p.vignette, b.vignette) { add(.vignette, .transform, L("暗角"), pct(p.vignette), "circle.dashed") }

        // Grading
        if p.grade.curves != b.grade.curves {
            add(.curves, .grading, L("色调曲线"), L("已调整"), "point.topleft.down.to.point.bottomright.curvepath")
        }
        if p.grade.levels != b.grade.levels {
            add(.levels, .grading, L("色阶"), L("已调整"), "chart.bar.fill")
        }
        if p.grade.selective != b.grade.selective {
            add(.selective, .grading, L("可选颜色"), L("已调整"), "paintpalette")
        }

        // Gain Map
        if p.gainMap != b.gainMap && !p.gainMap.isIdentity {
            add(.gainMap, .gainMap, L("增益图"), String(format: "%.0f%%", p.gainMap.strength * 100), "sun.max.trianglebadge.exclamationmark")
        }

        // Heal & Masks
        if p.healSpots != b.healSpots {
            add(.healSpots, .local, L("修复污点"), L("共 %d 处", p.healSpots.count), "bandage")
        }
        for mask in p.masks where mask.enabled {
            add(.mask(mask.id), .local, mask.name, String(format: "%.0f%%", mask.opacity * 100), mask.kind.icon)
        }
        return out
    }

    /// Returns a copy of `params` with each bypassed adjustment reverted to its `base` value.
    static func applyingBypasses(_ bypassed: Set<AdjustmentKey>, to params: Params, base: Params) -> Params {
        var out = params
        for key in bypassed {
            resetSingle(key, in: &out, to: base)
        }
        return out
    }

    /// Resets a single adjustment key in `params` back to `base`.
    static func resetSingle(_ key: AdjustmentKey, in p: inout Params, to b: Params) {
        switch key {
        case .hdr: p.hdr = b.hdr
        case .hdrHeadroom: p.hdrHeadroom = b.hdrHeadroom
        case .exposure: p.exposure = b.exposure
        case .contrast: p.contrast = b.contrast
        case .boost: p.boost = b.boost
        case .highlights: p.highlights = b.highlights
        case .shadows: p.shadows = b.shadows
        case .whites: p.whites = b.whites
        case .blacks: p.blacks = b.blacks
        case .temperature: p.temperature = b.temperature
        case .tint: p.tint = b.tint
        case .saturation: p.saturation = b.saturation
        case .vibrance: p.vibrance = b.vibrance
        case .texture: p.texture = b.texture
        case .clarity: p.clarity = b.clarity
        case .dehaze: p.dehaze = b.dehaze
        case .sharpness: p.sharpness = b.sharpness
        case .detail: p.detail = b.detail
        case .aiDenoise: p.aiDenoise = b.aiDenoise
        case .luminanceNR: p.luminanceNR = b.luminanceNR
        case .colorNR: p.colorNR = b.colorNR
        case .moire: p.moire = b.moire
        case .defringePurple:
            p.defringePurple = b.defringePurple
            p.defringePurpleHueLo = b.defringePurpleHueLo
            p.defringePurpleHueHi = b.defringePurpleHueHi
        case .defringeGreen:
            p.defringeGreen = b.defringeGreen
            p.defringeGreenHueLo = b.defringeGreenHueLo
            p.defringeGreenHueHi = b.defringeGreenHueHi
        case .defringeRadius: p.defringeRadius = b.defringeRadius
        case .caRed: p.caRed = b.caRed
        case .caBlue: p.caBlue = b.caBlue
        case .grain:
            p.grainAmount = b.grainAmount
            p.grainSize = b.grainSize
            p.grainRoughness = b.grainRoughness
        case .lensCorrection: p.lensCorrection = b.lensCorrection
        case .distortion: p.distortion = b.distortion
        case .quarterTurns: p.quarterTurns = b.quarterTurns
        case .flipH: p.flipH = b.flipH
        case .straighten: p.straighten = b.straighten
        case .guides: p.guides = b.guides
        case .crop:
            p.crop = b.crop
            p.aspect = b.aspect
        case .vignette: p.vignette = b.vignette
        case .style:
            p.style = b.style
            p.styleAmount = b.styleAmount
        case .cameraLook:
            p.cameraLook = b.cameraLook
            p.cameraLookAmount = b.cameraLookAmount
        case .customLUT:
            p.customLUT = b.customLUT
            p.customLUTAmount = b.customLUTAmount
        case .curves: p.grade.curves = b.grade.curves
        case .levels: p.grade.levels = b.grade.levels
        case .selective: p.grade.selective = b.grade.selective
        case .gainMap: p.gainMap = b.gainMap
        case .healSpots: p.healSpots = b.healSpots
        case .mask(let id):
            if let idx = p.masks.firstIndex(where: { $0.id == id }) {
                p.masks[idx].enabled = false
            }
        }
    }

    /// Removes any bypassed key whose underlying value in `params` was edited.
    static func reconcileBypasses(from old: Params, to new: Params, bypassed: inout Set<AdjustmentKey>) {
        bypassed = bypassed.filter { key in
            if case .mask(let id) = key {
                return old.masks.first(where: { $0.id == id }) == new.masks.first(where: { $0.id == id })
            }
            var probe = old
            resetSingle(key, in: &probe, to: new)
            return probe == old
        }
    }
}
