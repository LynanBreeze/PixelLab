import AppKit
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Testing
@testable import RawFlow

@Suite("HDR Pipeline & Export Tests")
struct HDRPipelineTests {
    private static let sampleDir: URL = {
        if let env = ProcessInfo.processInfo.environment["PIXELLAB_TEST_RAW_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("10961122")
    }()
    private static let sampleARW1 = sampleDir.appendingPathComponent("DSC09628.ARW")
    private static let sampleARW2 = sampleDir.appendingPathComponent("DSC09631.ARW")

    private func maxRGB(_ cg: CGImage) -> SIMD3<Float> {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let img = CIImage(cgImage: cg)
        let m = img.applyingFilter("CIAreaMaximum", parameters: [kCIInputExtentKey: CIVector(cgRect: img.extent)])
        var px = [Float](repeating: 0, count: 4)
        ctx.render(m, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        return SIMD3(px[0], px[1], px[2])
    }

    private func maxRGB(_ url: URL) -> SIMD3<Float> {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let img = CIImage(contentsOf: url, options: [.expandToHDR: true]) ?? CIImage(contentsOf: url)!
        let m = img.applyingFilter("CIAreaMaximum", parameters: [kCIInputExtentKey: CIVector(cgRect: img.extent)])
        var px = [Float](repeating: 0, count: 4)
        ctx.render(m, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        return SIMD3(px[0], px[1], px[2])
    }

    private func avgLuma(_ cg: CGImage) -> Double {
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let ci = CIImage(cgImage: cg)
        let avg = ci.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: ci.extent)])
        var px = [UInt8](repeating: 0, count: 4)
        ctx.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBA8, colorSpace: cs)
        return (0.2126 * Double(px[0]) + 0.7152 * Double(px[1]) + 0.0722 * Double(px[2])) / 255.0
    }

    @Test("Grading.table1D evaluates curves/levels and extrapolates HDR slopes")
    func gradingTable1D() {
        // C1 continuity and round-trip of linearToCurve / curveToLinear at SDR=1.0 and +4 EV
        let eps = 1e-5
        let slopeMinus = (HDRPipeline.linearToCurve(1.0) - HDRPipeline.linearToCurve(1.0 - eps)) / eps
        let slopePlus = (HDRPipeline.linearToCurve(1.0 + eps) - HDRPipeline.linearToCurve(1.0)) / eps
        #expect(abs(slopeMinus - slopePlus) < 1e-4)
        #expect(abs(HDRPipeline.linearToCurve(16.0) - Grading.hdrMaxCurve) < 1e-5)
        #expect(abs(HDRPipeline.curveToLinear(HDRPipeline.linearToCurve(5.5)) - 5.5) < 1e-5)

        var grade = ColorGrade()
        grade.curves[0] = [
            CurvePoint(x: 0.0, y: 0.04),
            CurvePoint(x: 0.5, y: 0.55),
            CurvePoint(x: 1.0, y: 0.96),
        ]
        let t = Grading.table1D(grade)
        #expect(t.lut.count == 192)
        #expect(abs(t.y0.x - 0.04) < 0.001)
        #expect(t.y1.x > 1.0)
        #expect(t.s0.x >= 0.0 && t.s0.x <= 2.0)
        #expect(t.s1.x >= 0.15 && t.s1.x <= 2.5)
        let midIdx = Int((0.5 / Grading.hdrMaxCurve * 191.0).rounded())
        #expect(abs(t.lut[midIdx].x - 0.55) < 0.02)

        // Explicit HDR control point in (1.0, 1.5]
        var hdrGrade = ColorGrade()
        hdrGrade.curves[0] = [
            CurvePoint(x: 0.0, y: 0.0),
            CurvePoint(x: 1.0, y: 1.0),
            CurvePoint(x: 1.3, y: 1.2),
            CurvePoint(x: 1.5, y: 1.4),
        ]
        let th = Grading.table1D(hdrGrade)
        let ptIdx = Int((1.3 / Grading.hdrMaxCurve * 191.0).rounded())
        #expect(abs(th.lut[ptIdx].x - 1.2) < 0.02)
    }

    @Test("HDR grading preserves headroom while SDR stays 8-bit 128-bin")
    func hdrVsSdrGrading() async throws {
        guard FileManager.default.fileExists(atPath: Self.sampleARW1.path) else { return }
        let r = Renderer.shared
        let base = try #require(await r.defaults(for: Self.sampleARW1))

        // SDR regression
        var sdr = base
        sdr.hdr = false
        sdr.exposure = 1.0
        Look.switchTo("autumn_film", &sdr)
        let sdrPrev = try #require(await r.preview(url: Self.sampleARW1, params: sdr))
        #expect(sdrPrev.image.bitsPerComponent == 8)
        #expect(sdrPrev.histogram?.l.count == 128)
        #expect(sdrPrev.histogram?.sdrSplit == 1.0)

        // HDR unclamped
        var hdr = base
        hdr.hdr = true
        hdr.hdrHeadroom = 2.5
        hdr.exposure = 1.0
        Look.switchTo("autumn_film", &hdr)
        hdr.highlights = -0.3
        hdr.whites = 0.2
        let hdrPrev = try #require(await r.preview(url: Self.sampleARW1, params: hdr))
        let cg = hdrPrev.image
        let peak = maxRGB(cg)
        let peakVal = max(peak.x, max(peak.y, peak.z))
        let ceiling = Float(exp2(2.5)) + 0.2
        #expect(cg.bitsPerComponent == 16)
        #expect(cg.contentHeadroom > 1.2)
        #expect(peakVal > 1.5 && peakVal <= ceiling)
    }

    @Test("HDR histogram, scopes, downscale, templates, and SDR soft-proof")
    func scopesHistogramAndSoftProof() async throws {
        guard FileManager.default.fileExists(atPath: Self.sampleARW1.path) else { return }
        let r = Renderer.shared
        var p = try #require(await r.defaults(for: Self.sampleARW1))
        p.hdr = true
        p.hdrHeadroom = 2.0
        p.exposure = 1.0

        let hdrPrev = try #require(await r.preview(url: Self.sampleARW1, params: p))
        let hist = try #require(hdrPrev.histogram)
        #expect(hist.l.count == 180)
        #expect(abs(hist.sdrSplit - 2.0 / 3.0) < 0.001)
        #expect(hist.sdrOnly.l.count == 120)

        let scopes = try #require(Scopes.compute(hdrPrev.image, hdr: true))
        let scopeHist = try #require(scopes.histogram)
        #expect(scopeHist.l.count == 180)

        let down = try #require(Renderer.downscale(hdrPrev.image, maxEdge: 400))
        #expect(down.bitsPerComponent == 8)
        #expect(max(down.width, down.height) <= 400)

        let embThumb = try #require(Renderer.embeddedThumbnail(Self.sampleARW1, maxEdge: 400))
        #expect(max(embThumb.image.width, embThumb.image.height) <= 400)
        let fbThumb = try #require(await r.fallbackThumbnail(url: Self.sampleARW1, maxEdge: 400))
        #expect(max(fbThumb.image.width, fbThumb.image.height) <= 400)

        let tmpl = await r.templates(url: Self.sampleARW1, params: p)
        #expect(tmpl.images.count == Look.menu.count)

        let proof = try #require(await r.preview(url: Self.sampleARW1, params: p, sdrProof: true))
        #expect(proof.image.bitsPerComponent == 8)
        let proofHist = try #require(proof.histogram)
        #expect(abs(proofHist.sdrSplit - 2.0 / 3.0) < 0.001)
        #expect(proofHist.l.dropFirst(120).reduce(0, +) == 0)
    }

    @MainActor
    @Test("AgentRunner supports hdr, hdrHeadroom, sdrProof, HDR curves > 1, and target jump tracking")
    func agentRunnerHDR() async throws {
        let model = AppModel()
        let item1 = ImageItem(url: Self.sampleARW1)
        let item2 = ImageItem(url: Self.sampleARW2)
        var d = Params()
        d.temperature = 5600
        item1.defaults = d; item1.params = d
        item2.defaults = d; item2.params = d
        item1.histogram = Histogram(r: [1], g: [1], b: [1], l: [1], sdrSplit: 0.8, peakHeadroomEV: 1.8, hdrPixelRatio: 0.1)
        model.images = [item1, item2]
        model.selection = [item1.id]

        let setRes = await AgentRunner.applyWithTargets([
            ["op": "set", "image": "*", "hdr": true, "hdrHeadroom": 3.0],
            ["op": "curve", "image": "*", "channel": "rgb", "points": [
                [0.0, 0.0], [0.5, 0.52], [1.0, 1.05], [1.25, 1.32], [1.5, 1.44],
            ]],
            ["op": "view", "sdrProof": true],
        ], model: model)
        #expect(setRes.notes.isEmpty)
        #expect(setRes.targets == [ChatTarget(id: item1.id, name: item1.name)])
        #expect(item1.params.hdr == true)
        #expect(item1.params.hdrHeadroom == 3.0)
        #expect(model.sdrProof == true)
        #expect(item1.params.grade.curves[0].count == 5)
        #expect(abs(item1.params.grade.curves[0][3].x - 1.25) < 1e-6)
        #expect(abs(item1.params.grade.curves[0][3].y - 1.32) < 1e-6)
        #expect(abs(item1.params.grade.curves[0][4].x - 1.5) < 1e-6)
        #expect(abs(item1.params.grade.curves[0][4].y - 1.44) < 1e-6)

        // When targeting a specific file by name, target tracking records that file and jumpTo selects & scrolls to it.
        let namedRes = await AgentRunner.applyWithTargets([
            ["op": "set", "image": item2.name, "hdr": false],
            ["op": "curve", "image": item2.name, "channel": "rgb", "points": [
                [0.0, 0.0], [1.3, 1.4],
            ]],
        ], model: model)
        #expect(namedRes.notes.isEmpty)
        #expect(namedRes.targets == [ChatTarget(id: item2.id, name: item2.name)])
        #expect(item2.params.grade.curves[0].last?.x == 1.0)
        #expect(item2.params.grade.curves[0].last?.y == 1.0)

        model.filter.minStars = 5
        model.jumpTo(item2.id)
        #expect(!model.filter.isActive)
        #expect(model.selection == [item2.id])
        #expect(model.libraryScrollRequest?.id == item2.id)

        let desc = AgentRunner.describe(item1)
        #expect(desc.contains("hdr=true"))
        #expect(desc.contains("hdrHeadroom=3.00"))
        #expect(desc.contains("hdr_peak_ev=+1.8"))

        model.selection = [item1.id]
        let resetNotes = await AgentRunner.apply([
            ["op": "reset", "image": "*", "what": "tone"],
        ], model: model)
        #expect(resetNotes.isEmpty)
        #expect(item1.params.hdr == d.hdr)
        #expect(item1.params.hdrHeadroom == d.hdrHeadroom)
    }

    @Test("End-to-end HDR exports across Gain Map, PQ, Float TIFF, OpenEXR, and SDR")
    func hdrExports() async throws {
        guard FileManager.default.fileExists(atPath: Self.sampleARW1.path),
              FileManager.default.fileExists(atPath: Self.sampleARW2.path) else { return }
        let r = Renderer.shared
        var hdr = try #require(await r.defaults(for: Self.sampleARW1))
        hdr.hdr = true
        hdr.hdrHeadroom = 2.5
        hdr.exposure = 1.0
        Look.switchTo("autumn_film", &hdr)
        hdr.highlights = -0.3
        hdr.whites = 0.2

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PixelLabTests-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let cases: [(String, ExportOptions, Bool)] = [
            ("jpeg_gainmap", ExportOptions(format: .jpeg, quality: 0.9, size: .medium, colorSpace: .p3, hdrMode: .gainMap, keepMetadata: true), true),
            ("heif_gainmap", ExportOptions(format: .heif, quality: 0.9, size: .medium, colorSpace: .p3, hdrMode: .gainMap, keepMetadata: true), true),
            ("heif_direct",  ExportOptions(format: .heif, quality: 0.9, size: .medium, colorSpace: .p3, hdrMode: .directHDR, keepMetadata: true), false),
            ("png_direct",   ExportOptions(format: .png, quality: 0.9, size: .medium, colorSpace: .rec2020, hdrMode: .directHDR, keepMetadata: true), false),
            ("tiff_direct",  ExportOptions(format: .tiff, quality: 0.9, size: .medium, colorSpace: .p3, hdrMode: .directHDR, keepMetadata: true), false),
            ("exr_direct",   ExportOptions(format: .exr, quality: 0.9, size: .medium, colorSpace: .p3, hdrMode: .directHDR, keepMetadata: true), false),
            ("jpeg_sdr",     ExportOptions(format: .jpeg, quality: 0.9, size: .medium, colorSpace: .sRGB, hdrMode: .sdr, keepMetadata: true), false),
        ]

        var expectedSDRLuma: Double?
        var gainMapBaseLumas: [(String, Double)] = []

        for (tag, opts, expectGainMap) in cases {
            let sub = root.appendingPathComponent(tag)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let outURL = try #require(await r.export(url: Self.sampleARW1, params: hdr, folder: sub, options: opts))
            let src = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let hasISOGain = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
            let hasAppleGain = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
            let hasThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageIfAbsent: false] as CFDictionary) != nil
            let fileData = try Data(contentsOf: outURL)
            let hasHdrgm = fileData.range(of: Data("hdrgm".utf8)) != nil
            let ci = CIImage(contentsOf: outURL, options: [.expandToHDR: true]) ?? CIImage(contentsOf: outURL)!
            let outMax = maxRGB(outURL)
            let outPeak = max(outMax.x, max(outMax.y, outMax.z))

            if expectGainMap {
                #expect(hasISOGain, "\(tag) missing ISOGainMap")
                #expect(hasAppleGain, "\(tag) missing HDRGainMap")
                #expect(hasThumb, "\(tag) missing embedded thumbnail")
                #expect(hasHdrgm, "\(tag) missing hdrgm")
                #expect(ci.contentHeadroom > 1.1, "\(tag) headroom=\(ci.contentHeadroom)")

                let baseCG = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
                gainMapBaseLumas.append((tag, avgLuma(baseCG)))

                if tag == "jpeg_gainmap" {
                    let bytes = [UInt8](fileData)
                    let primaryEnd = try #require(Renderer.findJPEGBoundary(bytes, from: 0))
                    #expect(primaryEnd > 0 && primaryEnd < bytes.count)
                    #expect(bytes[primaryEnd] == 0xFF && bytes[primaryEnd + 1] == 0xD8)
                    let secondaryEnd = try #require(Renderer.findJPEGBoundary(bytes, from: primaryEnd))
                    #expect(secondaryEnd == bytes.count)

                    let primaryData = Data(bytes[0..<primaryEnd])
                    let secondaryData = Data(bytes[primaryEnd..<secondaryEnd])
                    let expectedLen = secondaryEnd - primaryEnd
                    #expect(primaryData.range(of: Data("http://ns.google.com/photos/1.0/container/".utf8)) != nil)
                    #expect(primaryData.range(of: Data("Item:Semantic=\"GainMap\"".utf8)) != nil)
                    #expect(primaryData.range(of: Data("Item:Length=\"\(expectedLen)\"".utf8)) != nil)
                    #expect(primaryData.range(of: Data("hdrgm:Version=\"1.0\"".utf8)) != nil)
                    #expect(secondaryData.range(of: Data("hdrgm:GainMapMax=\"".utf8)) != nil)
                    #expect(secondaryData.range(of: Data("HDRGainMap:HDRGainMapHeadroom".utf8)) != nil)
                }
            } else if tag == "heif_direct" || tag == "png_direct" {
                #expect(ci.contentHeadroom > 1.1)
            } else if tag == "tiff_direct" || tag == "exr_direct" {
                #expect(outPeak > 1.5)
            } else if tag == "jpeg_sdr" {
                let cg = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
                #expect(cg.bitsPerComponent == 8)
                #expect(!hasISOGain)
                #expect(ci.contentHeadroom <= 1.01)
                #expect(outPeak <= 1.35)
                expectedSDRLuma = avgLuma(cg)
            }
        }

        let targetLuma = try #require(expectedSDRLuma)
        #expect(gainMapBaseLumas.count == 2)
        for (_, luma) in gainMapBaseLumas {
            #expect(abs(luma - targetLuma) < 0.025)
        }
    }

    @MainActor
    @Test("ViewerState maps viewport compare split accurately for portrait and zoomed photos")
    func compareSplitMapping() {
        let v = ViewerState()
        v.frame = CGRect(x: 260, y: 36, width: 900, height: 600)

        // Landscape matching 3:2 viewport at 100%: photo split equals viewport split.
        v.imageSize = CGSize(width: 2400, height: 1600)
        v.scale = 1.0
        v.offset = .zero
        #expect(abs(v.compareSplitInPhoto(viewportSplit: 0.35) - 0.35) < 1e-9)

        // Portrait 2:3 at 100% (width = 400 inside 900 viewport, centered at midX = 710 -> [510, 910]).
        v.imageSize = CGSize(width: 1600, height: 2400)
        v.scale = 1.0
        v.offset = .zero
        let splitPortrait = v.compareSplitInPhoto(viewportSplit: 0.35) // handleX = 260 + 315 = 575
        let photoW = v.fitted.width * v.scale
        let photoMinX = v.frame.midX + v.offset.width - photoW / 2
        let handleX = v.frame.minX + v.frame.width * 0.35
        #expect(abs((photoMinX + photoW * splitPortrait) - handleX) < 1e-9)
        #expect(v.compareSplitInPhoto(viewportSplit: 0.1) == 0.0)
        #expect(v.compareSplitInPhoto(viewportSplit: 0.9) == 1.0)

        // Zoomed & panned portrait (517%): photo seam stays aligned with viewport handleX.
        v.scale = 5.17
        v.offset = CGSize(width: 120, height: -40)
        v.clamp()
        let splitZoomed = v.compareSplitInPhoto(viewportSplit: 0.42)
        let zoomedW = v.fitted.width * v.scale
        let zoomedMinX = v.frame.midX + v.offset.width - zoomedW / 2
        let zoomedHandleX = v.frame.minX + v.frame.width * 0.42
        #expect(abs((zoomedMinX + zoomedW * splitZoomed) - zoomedHandleX) < 1e-9)
    }

    @MainActor
    @Test("AppModel supports up/down arrow stepping and fullscreen preview toggle")
    func arrowSteppingAndFullScreen() {
        let model = AppModel()
        let item1 = ImageItem(url: Self.sampleARW1)
        let item2 = ImageItem(url: Self.sampleARW2)
        item1.rating = 1
        item2.rating = 5
        model.images = [item1, item2]

        // Starts with empty selection: step down picks first photo, step up clamps at start.
        model.stepSelection(1)
        #expect(model.selection == [item1.id])
        #expect(model.libraryScrollRequest?.id == item1.id)
        model.stepSelection(-1)
        #expect(model.selection == [item1.id])

        // Step down advances to second photo and clamps at end.
        model.stepSelection(1)
        #expect(model.selection == [item2.id])
        #expect(model.libraryScrollRequest?.id == item2.id)
        model.stepSelection(1)
        #expect(model.selection == [item2.id])

        // Filtered library skips hidden items.
        model.filter.minStars = 4
        model.stepSelection(-1)
        #expect(model.selection == [item2.id])
        model.filter = LibraryFilter()

        // Fullscreen preview toggles cleanly.
        model.toggleFullScreenPreview()
        #expect(model.fullScreenPreview == true)
        model.setFullScreenPreview(false)
        #expect(model.fullScreenPreview == false)
    }

    @Test("HDRPipeline.defringe removes purple edge fringe while preserving flat purple regions")
    func defringeEdgeAndFlatProtection() {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let w = 32, h = 16
        let bright = CIImage(color: CIColor(red: 4.0, green: 4.0, blue: 4.0, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 12, height: h))
        let fringe = CIImage(color: CIColor(red: 1.6, green: 0.3, blue: 1.8, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 12, y: 0, width: 2, height: h))
        let dark = CIImage(color: CIColor(red: 0.05, green: 0.05, blue: 0.05, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 14, y: 0, width: 18, height: h))
        let edgeScene = bright.composited(over: fringe.composited(over: dark)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))

        let cleaned = HDRPipeline.defringe(edgeScene, purple: 1.0, green: 0.0, radius: 0.5, purpleHue: (265, 325))
        var px = [Float](repeating: 0, count: 4)
        ctx.render(cleaned, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 12, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let fringeSpread = max(px[0], max(px[1], px[2])) - min(px[0], min(px[1], px[2]))
        #expect(fringeSpread < 0.35)

        // Custom purple hue range excluding ~292° must preserve the purple edge.
        let excludedPurple = HDRPipeline.defringe(edgeScene, purple: 1.0, green: 0.0, radius: 0.5, purpleHue: (205, 235))
        var exPx = [Float](repeating: 0, count: 4)
        ctx.render(excludedPurple, toBitmap: &exPx, rowBytes: 16, bounds: CGRect(x: 12, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let excludedSpread = max(exPx[0], max(exPx[1], exPx[2])) - min(exPx[0], min(exPx[1], exPx[2]))
        #expect(excludedSpread > 1.2)

        // Green edge fringe (~124°): removed when inside greenHue, preserved when outside.
        let greenFringe = CIImage(color: CIColor(red: 0.2, green: 1.8, blue: 0.3, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 12, y: 0, width: 2, height: h))
        let greenScene = bright.composited(over: greenFringe.composited(over: dark)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let greenCleaned = HDRPipeline.defringe(greenScene, purple: 0.0, green: 1.0, radius: 0.5, greenHue: (95, 155))
        var gPx = [Float](repeating: 0, count: 4)
        ctx.render(greenCleaned, toBitmap: &gPx, rowBytes: 16, bounds: CGRect(x: 12, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let greenSpread = max(gPx[0], max(gPx[1], gPx[2])) - min(gPx[0], min(gPx[1], gPx[2]))
        #expect(greenSpread < 0.35)

        let greenExcluded = HDRPipeline.defringe(greenScene, purple: 0.0, green: 1.0, radius: 0.5, greenHue: (45, 75))
        var gxPx = [Float](repeating: 0, count: 4)
        ctx.render(greenExcluded, toBitmap: &gxPx, rowBytes: 16, bounds: CGRect(x: 12, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let greenExcludedSpread = max(gxPx[0], max(gxPx[1], gxPx[2])) - min(gxPx[0], min(gxPx[1], gxPx[2]))
        #expect(greenExcludedSpread > 1.2)

        // Flat purple patch (no high-contrast luminance edge) must remain saturated.
        let flatPurple = CIImage(color: CIColor(red: 0.7, green: 0.2, blue: 0.8, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        let flatOut = HDRPipeline.defringe(flatPurple, purple: 1.0, green: 0.0, radius: 0.5)
        var fpx = [Float](repeating: 0, count: 4)
        ctx.render(flatOut, toBitmap: &fpx, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(abs(fpx[0] - 0.7) < 0.02 && abs(fpx[1] - 0.2) < 0.02 && abs(fpx[2] - 0.8) < 0.02)

        // Wide backlit blue-violet twig fringe (veiling glare lifted darks + 6px wide lavender-blue fringe)
        let sky = CIImage(color: CIColor(red: 0.85, green: 0.88, blue: 0.92, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let wideFringe = CIImage(color: CIColor(red: 0.36, green: 0.30, blue: 0.68, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 18, y: 0, width: 6, height: 24))
        let twig = CIImage(color: CIColor(red: 0.14, green: 0.15, blue: 0.14, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 24, y: 0, width: 4, height: 24))
        let backlitScene = twig.composited(over: wideFringe.composited(over: sky)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let backlitCleaned = HDRPipeline.defringe(backlitScene, purple: 1.0, green: 0.0, radius: 0.4)
        var bpx = [Float](repeating: 0, count: 4)
        ctx.render(backlitCleaned, toBitmap: &bpx, rowBytes: 16, bounds: CGRect(x: 20, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let backlitSpread = max(bpx[0], max(bpx[1], bpx[2])) - min(bpx[0], min(bpx[1], bpx[2]))
        #expect(backlitSpread < 0.08)

        // SDR blue-lavender sky (~234°) next to purple fringe (~248°) must NOT re-tint the fringe blue-violet
        let blueSky = CIImage(color: CIColor(red: 0.45, green: 0.47, blue: 0.78, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let sdrFringe = CIImage(color: CIColor(red: 0.26, green: 0.22, blue: 0.52, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 18, y: 0, width: 4, height: 24))
        let sdrTwig = CIImage(color: CIColor(red: 0.08, green: 0.09, blue: 0.08, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 22, y: 0, width: 4, height: 24))
        let sdrScene = sdrTwig.composited(over: sdrFringe.composited(over: blueSky)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let sdrCleaned = HDRPipeline.defringe(sdrScene, purple: 1.0, green: 0.0, radius: 0.4, purpleHue: (240, 350))
        var spx = [Float](repeating: 0, count: 4)
        ctx.render(sdrCleaned, toBitmap: &spx, rowBytes: 16, bounds: CGRect(x: 19, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let sdrSpread = max(spx[0], max(spx[1], spx[2])) - min(spx[0], min(spx[1], spx[2]))
        #expect(sdrSpread < 0.05)
        // Open sky right next to the fringe must remain untouched (no halo border)
        var skyPx = [Float](repeating: 0, count: 4)
        ctx.render(sdrCleaned, toBitmap: &skyPx, rowBytes: 16, bounds: CGRect(x: 16, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(abs(skyPx[0] - 0.45) < 0.01 && abs(skyPx[1] - 0.47) < 0.01 && abs(skyPx[2] - 0.78) < 0.01)

        // Bright white cloud next to violet-blue sky (bright-to-bright, no dark subject) must remain 100% untouched
        let cloud = CIImage(color: CIColor(red: 0.96, green: 0.96, blue: 0.96, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 24, height: 24))
        let violetSky = CIImage(color: CIColor(red: 0.35, green: 0.39, blue: 0.96, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 24, y: 0, width: 24, height: 24))
        let cloudScene = cloud.composited(over: violetSky).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let cloudCleaned = HDRPipeline.defringe(cloudScene, purple: 1.0, green: 0.0, radius: 0.6, purpleHue: (200, 350))
        var cpx = [Float](repeating: 0, count: 4)
        ctx.render(cloudCleaned, toBitmap: &cpx, rowBytes: 16, bounds: CGRect(x: 26, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(abs(cpx[0] - 0.35) < 0.01 && abs(cpx[1] - 0.39) < 0.01 && abs(cpx[2] - 0.96) < 0.01)

        // Lavender-tinted open sky (H ~ 252°) right outside a dark branch must NOT get a watermark ring
        let lavSky = CIImage(color: CIColor(red: 0.72, green: 0.68, blue: 0.85, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let greenLeaf = CIImage(color: CIColor(red: 0.08, green: 0.22, blue: 0.06, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 24, y: 0, width: 24, height: 24))
        let leafFringe = CIImage(color: CIColor(red: 0.32, green: 0.16, blue: 0.42, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 21, y: 0, width: 3, height: 24))
        let leafScene = greenLeaf.composited(over: leafFringe.composited(over: lavSky)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let leafCleaned = HDRPipeline.defringe(leafScene, purple: 1.0, green: 0.0, radius: 0.5, purpleHue: (200, 350))
        // Open lavender sky 3px outside the fringe stays completely untouched (no outer watermark)
        var lavPx = [Float](repeating: 0, count: 4)
        ctx.render(leafCleaned, toBitmap: &lavPx, rowBytes: 16, bounds: CGRect(x: 18, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(abs(lavPx[0] - 0.72) < 0.015 && abs(lavPx[1] - 0.68) < 0.015 && abs(lavPx[2] - 0.85) < 0.015)
        // Fringe pixel on the green leaf recovers greenish interior hue (G > R and G > B) instead of purple
        var lfPx = [Float](repeating: 0, count: 4)
        ctx.render(leafCleaned, toBitmap: &lfPx, rowBytes: 16, bounds: CGRect(x: 22, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(lfPx[1] > lfPx[0] && lfPx[1] > lfPx[2])

        // Thin 2px purple-fringed twig surrounded on ALL sides by bright HDR sky (3.5) must be cleanly defringed
        let hdrSky = CIImage(color: CIColor(red: 3.5, green: 3.5, blue: 3.5, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let thinTwig = CIImage(color: CIColor(red: 0.05, green: 0.02, blue: 0.12, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 23, y: 0, width: 2, height: 24))
        let thinScene = thinTwig.composited(over: hdrSky).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let thinCleaned = HDRPipeline.defringe(thinScene, purple: 1.0, green: 0.0, radius: 0.5, purpleHue: (225, 350))
        var tpx = [Float](repeating: 0, count: 4)
        ctx.render(thinCleaned, toBitmap: &tpx, rowBytes: 16, bounds: CGRect(x: 23, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let thinSpread = max(tpx[0], max(tpx[1], tpx[2])) - min(tpx[0], min(tpx[1], tpx[2]))
        #expect(thinSpread < 0.02)

        // At high resolution (e.g. 6000px full-res), morphRadius scales proportionally up to 18px
        // so the center of a ~22px backlit purple ridge surrounded by bright sky is also cleanly defringed.
        let hiSky = CIImage(color: CIColor(red: 2.2, green: 2.2, blue: 2.2, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 6000, height: 24))
        let hiRidge = CIImage(color: CIColor(red: 0.34, green: 0.33, blue: 0.62, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 300, y: 0, width: 22, height: 24))
        let hiScene = hiRidge.composited(over: hiSky).cropped(to: CGRect(x: 0, y: 0, width: 6000, height: 24))
        let hiOut = HDRPipeline.defringe(hiScene, purple: 1.0, green: 0.0, radius: 0.5, purpleHue: (225, 350))
        var mpx = [Float](repeating: 0, count: 4)
        ctx.render(hiOut, toBitmap: &mpx, rowBytes: 16, bounds: CGRect(x: 311, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let hiSpread = max(mpx[0], max(mpx[1], mpx[2])) - min(mpx[0], min(mpx[1], mpx[2]))
        #expect(hiSpread < 0.05)

        // Low-saturation purple bokeh trapped between dark pine needles with bright sky nearby
        // (cL > lAvg from surrounding dark needles, while lMax > cL from nearby bright sky) must also be defringed.
        let needles = CIImage(color: CIColor(red: 0.03, green: 0.06, blue: 0.03, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let bokeh = CIImage(color: CIColor(red: 0.48, green: 0.45, blue: 0.68, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 16, y: 8, width: 10, height: 8))
        let skyPatch = CIImage(color: CIColor(red: 1.8, green: 1.8, blue: 1.8, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 26, y: 0, width: 22, height: 24))
        let bokehScene = skyPatch.composited(over: bokeh.composited(over: needles)).cropped(to: CGRect(x: 0, y: 0, width: 48, height: 24))
        let bokehOut = HDRPipeline.defringe(bokehScene, purple: 1.0, green: 0.0, radius: 0.5, purpleHue: (225, 350))
        var bkPx = [Float](repeating: 0, count: 4)
        ctx.render(bokehOut, toBitmap: &bkPx, rowBytes: 16, bounds: CGRect(x: 23, y: 12, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        let bkSpread = max(bkPx[0], max(bkPx[1], bkPx[2])) - min(bkPx[0], min(bkPx[1], bkPx[2]))
        #expect(bkSpread < 0.06)
    }

    @MainActor
    @Test("ViewerState remembers per-photo zoom scale and pan offset across photo switches")
    func viewerPerPhotoZoomMemory() {
        let v = ViewerState()
        v.frame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let idA = UUID(), idB = UUID()
        let landscape = CGSize(width: 3000, height: 2000)
        let portrait = CGSize(width: 2000, height: 3000)

        // Photo A: zoom to 200% and pan.
        v.switchPhoto(to: idA, imageSize: landscape)
        #expect(v.scale == 1)
        v.zoom(by: 2.0, at: .zero)
        v.pan(120, -80)
        let savedScaleA = v.scale
        let savedOffsetA = v.offset
        #expect(abs(savedScaleA - 2.0) < 1e-6)
        #expect(savedOffsetA.width != 0 || savedOffsetA.height != 0)

        // Switch to unvisited Photo B: resets to default 100% fit.
        v.switchPhoto(to: idB, imageSize: portrait)
        #expect(v.scale == 1)
        #expect(v.offset == .zero)

        // Switch back to Photo A: restores 200% and pan offset.
        v.switchPhoto(to: idA, imageSize: landscape)
        #expect(abs(v.scale - savedScaleA) < 1e-6)
        #expect(abs(v.offset.width - savedOffsetA.width) < 1e-6)
        #expect(abs(v.offset.height - savedOffsetA.height) < 1e-6)

        // Resetting A clears its saved state.
        v.reset()
        v.switchPhoto(to: idB, imageSize: portrait)
        v.switchPhoto(to: idA, imageSize: landscape)
        #expect(v.scale == 1)
        #expect(v.offset == .zero)
    }

    @Test("SDR preview matches HDR SDR-proof identically across saturation, vibrance, and tone")
    func sdrMatchesHdrSoftProofAcrossSaturationAndVibrance() async throws {
        // Create a temporary 32x32 colourful Display P3 JPEG to exercise CIRAWFilter + unified grading.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pixellab-sdr-hdr-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let w = 32, h = 32
        var srcPx = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                srcPx[i] = UInt8(x * 8)
                srcPx[i + 1] = UInt8(min(255, 60 + y * 6))
                srcPx[i + 2] = UInt8(40 + ((x + y) * 3) % 160)
                srcPx[i + 3] = 255
            }
        }
        let srcCG = try #require(srcPx.withUnsafeMutableBytes { buf -> CGImage? in
            guard let c = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                    bytesPerRow: w * 4, space: p3,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            return c.makeImage()
        })
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, srcCG, nil)
        #expect(CGImageDestinationFinalize(dest))

        let r = Renderer.shared
        var base = try #require(await r.defaults(for: url))
        base.saturation = 0.35
        base.vibrance = 0.45
        base.highlights = -0.25
        base.shadows = 0.25

        var sdrParams = base
        sdrParams.hdr = false

        var hdrParams = base
        hdrParams.hdr = true
        hdrParams.hdrHeadroom = 2.0

        let sdrPrev = try #require(await r.preview(url: url, params: sdrParams, histogram: true))
        let hdrProof = try #require(await r.preview(url: url, params: hdrParams, histogram: true, sdrProof: true))

        #expect(sdrPrev.image.bitsPerComponent == 8)
        #expect(sdrPrev.histogram?.l.count == 128)
        #expect(sdrPrev.image.width == hdrProof.image.width)
        #expect(sdrPrev.image.height == hdrProof.image.height)

        func readRGBA(_ cg: CGImage) -> [UInt8] {
            var out = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            out.withUnsafeMutableBytes { buf in
                if let c = CGContext(data: buf.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                     bytesPerRow: cg.width * 4, space: p3,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    c.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                }
            }
            return out
        }

        let a = readRGBA(sdrPrev.image)
        let b = readRGBA(hdrProof.image)
        let maxDiff = zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 255
        #expect(maxDiff <= 1)
    }

    @Test("Gain Map shaping modulates HDR peaks, renders grayscale mask, and auto-resets on main-layer edits")
    @MainActor
    func gainMapPipelineAndAutoReset() async throws {
        // 1. Auto-reset behaviour in AppModel
        let model = AppModel()
        let item = ImageItem(url: URL(fileURLWithPath: "/tmp/nonexistent-gainmap-test.dng"))
        item.params.hdr = true
        model.images = [item]
        model.selection = [item.id]

        model.mutateGainMap {
            $0.strength = 1.5
            $0.threshold = 0.2
            $0.softness = 0.3
        }
        #expect(!item.params.gainMap.isIdentity)
        #expect(abs(item.params.gainMap.strength - 1.5) < 1e-6)

        // Geometry, detail, and dust-healing edits do not alter the Gain Map and must preserve GainMapParams
        model.mutate {
            $0.crop = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
            $0.straighten = 3.5
            $0.quarterTurns = 1
            $0.flipH = true
            $0.distortion = -0.2
            $0.sharpness = 0.4
            $0.luminanceNR = 0.25
            $0.defringePurple = 0.3
            $0.grainAmount = 0.2
            $0.healSpots = [HealSpot(target: CGPoint(x: 0.5, y: 0.5), source: CGPoint(x: 0.4, y: 0.4))]
        }
        #expect(!item.params.gainMap.isIdentity)
        #expect(abs(item.params.gainMap.strength - 1.5) < 1e-6)

        // Tonal/color main-layer edit must automatically reset GainMapParams
        model.set(\.exposure, 0.5)
        #expect(item.params.gainMap.isIdentity)

        // 2. GPU Gain Map kernel shaping & grayscale mask
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        let hdrColor = CIColor(red: 3.0, green: 3.0, blue: 3.0, colorSpace: HDRPipeline.workingSpace)!
        let sdrColor = CIColor(red: 0.9, green: 0.9, blue: 0.9, colorSpace: HDRPipeline.workingSpace)!
        let hdrCI = CIImage(color: hdrColor).cropped(to: rect)
        let sdrCI = CIImage(color: sdrColor).cropped(to: rect)

        func sampleLin(_ img: CIImage) -> Float {
            var px = [Float](repeating: 0, count: 4)
            ctx.render(img, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return px[0]
        }

        var flatGM = GainMapParams(); flatGM.strength = 0.0
        let flatOut = HDRPipeline.applyGainMap(hdr: hdrCI, sdr: sdrCI, params: flatGM, headroomEV: 2.0, showMask: false)
        #expect(abs(sampleLin(flatOut) - 0.9) < 0.02)

        var halfGM = GainMapParams(); halfGM.strength = 0.5
        let halfOut = HDRPipeline.applyGainMap(hdr: hdrCI, sdr: sdrCI, params: halfGM, headroomEV: 2.0, showMask: false)
        var boostGM = GainMapParams(); boostGM.strength = 1.4
        let boostOut = HDRPipeline.applyGainMap(hdr: hdrCI, sdr: sdrCI, params: boostGM, headroomEV: 2.0, showMask: false)
        #expect(sampleLin(halfOut) > 1.2)
        #expect(sampleLin(boostOut) > sampleLin(halfOut))

        // Grayscale mask output stays in [0, 1] and is non-zero where HDR > SDR
        let maskCI = HDRPipeline.applyGainMap(hdr: hdrCI, sdr: sdrCI, params: GainMapParams(), headroomEV: 2.0, showMask: true)
        let maskVal = sampleLin(maskCI)
        #expect(maskVal > 0.1 && maskVal <= 1.0)

        // Positive Gain Map contrast darkens low gain values and brightens high gain values (S-curve).
        let lowGainHDR = CIImage(color: CIColor(red: 1.25, green: 1.25, blue: 1.25, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let baseLowMask = sampleLin(HDRPipeline.applyGainMap(hdr: lowGainHDR, sdr: sdrCI, params: GainMapParams(), headroomEV: 2.0, showMask: true))
        var posContrast = GainMapParams(); posContrast.contrast = 0.5
        let posLowMask = sampleLin(HDRPipeline.applyGainMap(hdr: lowGainHDR, sdr: sdrCI, params: posContrast, headroomEV: 2.0, showMask: true))
        let posHighMask = sampleLin(HDRPipeline.applyGainMap(hdr: hdrCI, sdr: sdrCI, params: posContrast, headroomEV: 2.0, showMask: true))
        #expect(posLowMask < baseLowMask)
        #expect(posHighMask > maskVal)

        // Negative Gain Map contrast reveals SDR luminance detail in midtones while keeping deep shadows dark.
        let darkSDR = CIImage(color: CIColor(red: 0.01, green: 0.01, blue: 0.01, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let midSDR = CIImage(color: CIColor(red: 0.45, green: 0.45, blue: 0.45, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        var negContrast = GainMapParams(); negContrast.contrast = -0.6
        let negDarkMask = sampleLin(HDRPipeline.applyGainMap(hdr: darkSDR, sdr: darkSDR, params: negContrast, headroomEV: 2.0, showMask: true))
        let negMidMask = sampleLin(HDRPipeline.applyGainMap(hdr: midSDR, sdr: midSDR, params: negContrast, headroomEV: 2.0, showMask: true))
        #expect(negDarkMask < 0.01)
        #expect(negMidMask > negDarkMask + 0.03)

        // 3. HDR-safe global contrast increases shadow/highlight separation for contrast > 0 and reduces it for contrast < 0.
        let shCI = CIImage(color: CIColor(red: 0.05, green: 0.05, blue: 0.05, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let brightCI = CIImage(color: CIColor(red: 0.60, green: 0.60, blue: 0.60, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        var hiCon = Params(); hiCon.contrast = 0.6
        var loCon = Params(); loCon.contrast = -0.6
        #expect(sampleLin(HDRPipeline.apply(shCI, params: hiCon)) < 0.035)
        #expect(sampleLin(HDRPipeline.apply(brightCI, params: hiCon)) > 0.75)
        #expect(sampleLin(HDRPipeline.apply(shCI, params: loCon)) > 0.065)
        #expect(sampleLin(HDRPipeline.apply(brightCI, params: loCon)) < 0.50)

        // 4. HDR highlight expansion leaves all [0, 1] SDR midtones/sky untouched while monotonically
        //    scaling true optical highlights (> 1.0) toward hdrHeadroom without halo inversion.
        var expParams = Params()
        expParams.hdr = true
        expParams.hdrHeadroom = 2.0
        let midCI = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let sdrHiCI = CIImage(color: CIColor(red: 0.75, green: 0.75, blue: 0.75, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let hdrLoCI = CIImage(color: CIColor(red: 1.8, green: 1.8, blue: 1.8, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let hdrPeakCI = CIImage(color: CIColor(red: 2.7, green: 2.7, blue: 2.7, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let midExpanded = HDRPipeline.apply(midCI, params: expParams, expandHDR: true)
        let sdrHiExpanded = HDRPipeline.apply(sdrHiCI, params: expParams, expandHDR: true)
        let hdrLoExpanded = HDRPipeline.apply(hdrLoCI, params: expParams, expandHDR: true)
        let hdrPeakExpanded = HDRPipeline.apply(hdrPeakCI, params: expParams, expandHDR: true)
        #expect(abs(sampleLin(midExpanded) - 0.25) < 0.01)
        #expect(abs(sampleLin(sdrHiExpanded) - 0.75) < 0.01)
        #expect(sampleLin(hdrLoExpanded) > 1.9 && sampleLin(hdrLoExpanded) < sampleLin(hdrPeakExpanded))
        #expect(sampleLin(hdrPeakExpanded) > 3.2 && sampleLin(hdrPeakExpanded) <= 4.0)

        // Colored highlight (high R, low G/B) still produces non-zero luminance Gain Map mask.
        let redHDR = CIImage(color: CIColor(red: 2.2, green: 0.2, blue: 0.1, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let redSDR = CIImage(color: CIColor(red: 0.95, green: 0.2, blue: 0.1, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let redMask = HDRPipeline.applyGainMap(hdr: redHDR, sdr: redSDR, params: GainMapParams(), headroomEV: 2.0, showMask: true)
        #expect(sampleLin(redMask) > 0.1)

        // Optional real-RAW end-to-end verification when PIXELLAB_TEST_ARW is provided.
        if let rawPath = ProcessInfo.processInfo.environment["PIXELLAB_TEST_ARW"],
           FileManager.default.fileExists(atPath: rawPath) {
            let rawURL = URL(fileURLWithPath: rawPath)
            let r = Renderer.shared
            var p = try #require(await r.defaults(for: rawURL))
            p.hdr = true
            p.hdrHeadroom = 2.0

            let hdrPrev = try #require(await r.preview(url: rawURL, params: p))
            let maskPrev = try #require(await r.preview(url: rawURL, params: p, gainMapMask: true))
            let hist = try #require(hdrPrev.histogram)
            let mMax = maxRGB(maskPrev.image)
            let maskAvg = avgLuma(maskPrev.image)
            #expect(hist.peakHeadroomEV > 1.2)
            #expect(hist.hdrPixelRatio > 0.01)
            #expect(max(mMax.x, max(mMax.y, mMax.z)) > 0.7)
            #expect(maskAvg > 0.05 && maskAvg < 0.35)

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("PixelLabARWVerify-\(UUID().uuidString.prefix(6))")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let outURL = try #require(await r.export(
                url: rawURL, params: p, folder: tmp,
                options: ExportOptions(format: .jpeg, quality: 0.9, size: .medium, colorSpace: .p3, hdrMode: .gainMap, keepMetadata: true)
            ))
            let expCI = CIImage(contentsOf: outURL, options: [.expandToHDR: true]) ?? CIImage(contentsOf: outURL)!
            #expect(expCI.contentHeadroom > 1.2)

            // Verify Lanczos downscale produces no dark 1px top border line.
            let expSrc = try #require(CGImageSourceCreateWithURL(outURL as CFURL, nil))
            let expCG = try #require(CGImageSourceCreateImageAtIndex(expSrc, 0, nil))
            let ew = expCG.width, eh = expCG.height
            var epx = [UInt8](repeating: 0, count: ew * eh * 4)
            epx.withUnsafeMutableBytes { buf in
                if let c = CGContext(data: buf.baseAddress, width: ew, height: eh, bitsPerComponent: 8,
                                     bytesPerRow: ew * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    c.draw(expCG, in: CGRect(x: 0, y: 0, width: ew, height: eh))
                }
            }
            let row0Avg = (0..<ew).reduce(0) { $0 + Int(epx[$1 * 4]) } / max(1, ew)
            let row4Avg = (0..<ew).reduce(0) { $0 + Int(epx[(4 * ew + $1) * 4]) } / max(1, ew)
            #expect(abs(row0Avg - row4Avg) < 10)
        }
    }

    @Test("Poisson disk Heal removes dust spots seamlessly across luminance gradients and Visualize Spots highlights dust")
    func healSpotsAndVisualizeSpots() throws {
        let w = 64, h = 64
        var px = [Float](repeating: 0, count: w * h * 4)
        // Horizontal brightness gradient (0.2 on left -> 0.8 on right) with a dark dust spot at (48, 32)
        for y in 0..<h {
            for x in 0..<w {
                let bg = Float(0.2 + 0.6 * Double(x) / Double(w - 1))
                let dist = hypot(Double(x - 48), Double(y - 32))
                let v: Float = dist < 3.5 ? 0.05 : bg
                let i = (y * w + x) * 4
                px[i] = v; px[i + 1] = v; px[i + 2] = v; px[i + 3] = 1.0
            }
        }
        let data = px.withUnsafeBytes { Data($0) }
        let img = CIImage(bitmapData: data, bytesPerRow: w * 16, size: CGSize(width: w, height: h),
                          format: .RGBAf, colorSpace: HDRPipeline.workingSpace)

        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        func sampleAt(_ ci: CIImage, x: Int, yTopDown: Int) -> Float {
            // Core Image y is bottom-up
            let ciY = h - 1 - yTopDown
            var out = [Float](repeating: 0, count: 4)
            ctx.render(ci, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: x, y: ciY, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return out[0]
        }

        // Before healing: dust spot at (48, 32) is very dark (0.05), while surrounding gradient is ~0.657
        #expect(sampleAt(img, x: 48, yTopDown: 32) < 0.1)

        // Heal spot sampling from a darker region on the left (x = 16 -> ~0.35):
        // Poisson seamless healing should adapt the source luminance to match the target surround (~0.657)!
        let healSpot = HealSpot(
            mode: .heal,
            target: CGPoint(x: 48.0 / 64.0, y: 32.0 / 64.0),
            source: CGPoint(x: 16.0 / 64.0, y: 32.0 / 64.0),
            radius: 7.0 / 64.0,
            feather: 0.3,
            opacity: 1.0
        )
        let healed = HDRPipeline.applyHealSpots(img, spots: [healSpot])
        let healedCenter = sampleAt(healed, x: 48, yTopDown: 32)
        #expect(healedCenter > 0.55 && healedCenter < 0.75)

        // Clone mode sampling from the same darker left region should copy ~0.35 directly
        var cloneSpot = healSpot
        cloneSpot.mode = .clone
        let cloned = HDRPipeline.applyHealSpots(img, spots: [cloneSpot])
        let clonedCenter = sampleAt(cloned, x: 48, yTopDown: 32)
        #expect(clonedCenter > 0.25 && clonedCenter < 0.45)

        // Visualize Spots highlights the dust spot strongly compared to clean gradient areas
        let viz = HDRPipeline.visualizeSpots(img)
        let dustSignal = sampleAt(viz, x: 48, yTopDown: 32)
        let cleanSignal = sampleAt(viz, x: 16, yTopDown: 32)
        #expect(dustSignal > cleanSignal + 0.2)

        // Subtle, large soft dust blob on a bright blue sky (only ~2% darker, radius ~14px on 256×256)
        // must also stand out clearly in multi-scale Visualize Spots and scale with sensitivity.
        let sw = 256, sh = 256
        var skyPx = [Float](repeating: 0, count: sw * sh * 4)
        for y in 0..<sh {
            for x in 0..<sw {
                let grad = Float(y) / Float(sh - 1) * 0.08
                let d = hypot(Double(x - 160), Double(y - 128))
                let blob = Float(exp(-(d * d) / (2.0 * 9.0 * 9.0))) * 0.045
                let r = max(0, 0.14 + grad * 0.5 - blob * 0.5)
                let g = max(0, 0.42 + grad * 0.8 - blob * 0.9)
                let b = max(0, 0.86 + grad * 0.6 - blob * 1.4)
                let i = (y * sw + x) * 4
                skyPx[i] = r; skyPx[i + 1] = g; skyPx[i + 2] = b; skyPx[i + 3] = 1.0
            }
        }
        let skyImg = CIImage(bitmapData: skyPx.withUnsafeBytes { Data($0) }, bytesPerRow: sw * 16,
                             size: CGSize(width: sw, height: sh), format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        func sampleSky(_ ci: CIImage, x: Int, yTopDown: Int) -> Float {
            let ciY = sh - 1 - yTopDown
            var out = [Float](repeating: 0, count: 4)
            ctx.render(ci, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: x, y: ciY, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return out[0]
        }
        let skyVizDefault = HDRPipeline.visualizeSpots(skyImg, sensitivity: 0.70)
        let skyVizLow = HDRPipeline.visualizeSpots(skyImg, sensitivity: 0.15)
        let blobDefault = sampleSky(skyVizDefault, x: 160, yTopDown: 128)
        let cleanSky = sampleSky(skyVizDefault, x: 64, yTopDown: 128)
        let blobLow = sampleSky(skyVizLow, x: 160, yTopDown: 128)
        #expect(blobDefault > cleanSky + 0.15)
        #expect(blobDefault > blobLow + 0.05)
    }

    @Test("Lightroom-style MaskPipeline applies linear, radial, brush, luminance, color, invert, and rubylith overlay")
    func maskingPipelineTests() throws {
        let w = 64, h = 64
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])

        func sampleRGB(_ ci: CIImage, x: Int, yTopDown: Int) -> SIMD3<Float> {
            let ciY = h - 1 - yTopDown
            var out = [Float](repeating: 0, count: 4)
            ctx.render(ci, toBitmap: &out, rowBytes: 16, bounds: CGRect(x: x, y: ciY, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return SIMD3(out[0], out[1], out[2])
        }

        let flatMid = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)

        // 1. Linear gradient (start at top y=0.1 -> end at bottom y=0.9) + +2 EV local exposure
        var linMask = MaskLayer.make(.linear, index: 1)
        linMask.start = CGPoint(x: 0.5, y: 0.1)
        linMask.end = CGPoint(x: 0.5, y: 0.9)
        linMask.adjust.exposure = 2.0
        let linOut = MaskPipeline.apply(flatMid, masks: [linMask])
        #expect(sampleRGB(linOut, x: 32, yTopDown: 4).x > 0.9)   // top brightened ~4x -> ~1.0
        #expect(abs(sampleRGB(linOut, x: 32, yTopDown: 60).x - 0.25) < 0.02) // bottom untouched

        // Inverted linear gradient flips top and bottom
        var invMask = linMask
        invMask.inverted = true
        let invOut = MaskPipeline.apply(flatMid, masks: [invMask])
        #expect(abs(sampleRGB(invOut, x: 32, yTopDown: 4).x - 0.25) < 0.02)
        #expect(sampleRGB(invOut, x: 32, yTopDown: 60).x > 0.9)

        // 2. Radial gradient centered at (0.5, 0.5)
        var radMask = MaskLayer.make(.radial, index: 1)
        radMask.center = CGPoint(x: 0.5, y: 0.5)
        radMask.radiusX = 0.25
        radMask.radiusY = 0.25
        radMask.feather = 0.2
        radMask.adjust.exposure = 1.5
        let radOut = MaskPipeline.apply(flatMid, masks: [radMask])
        #expect(sampleRGB(radOut, x: 32, yTopDown: 32).x > 0.6)
        #expect(abs(sampleRGB(radOut, x: 2, yTopDown: 2).x - 0.25) < 0.02)

        // 3. Brush stroke adds mask at (0.25, 0.5) and leaves (0.75, 0.5) untouched
        var brushMask = MaskLayer.make(.brush, index: 1)
        brushMask.strokes = [MaskStroke(points: [CGPoint(x: 0.25, y: 0.5)], radius: 0.15, feather: 0.2, flow: 1.0, erase: false)]
        brushMask.adjust.exposure = 1.5
        let brushOut = MaskPipeline.apply(flatMid, masks: [brushMask])
        #expect(sampleRGB(brushOut, x: 16, yTopDown: 32).x > 0.55)
        #expect(abs(sampleRGB(brushOut, x: 48, yTopDown: 32).x - 0.25) < 0.02)

        // 4. Luminance range mask: left half dark (0.04), right half bright (0.70)
        let leftDark = CIImage(color: CIColor(red: 0.04, green: 0.04, blue: 0.04, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: h))
        let rightBright = CIImage(color: CIColor(red: 0.70, green: 0.70, blue: 0.70, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 32, y: 0, width: 32, height: h))
        let splitLuma = rightBright.composited(over: leftDark).cropped(to: rect)
        var lumaMask = MaskLayer.make(.luminance, index: 1)
        lumaMask.lumaMin = 0.6
        lumaMask.lumaMax = 1.0
        lumaMask.feather = 0.2
        lumaMask.adjust.exposure = -1.0
        let lumaOut = MaskPipeline.apply(splitLuma, masks: [lumaMask])
        #expect(abs(sampleRGB(lumaOut, x: 12, yTopDown: 32).x - 0.04) < 0.01) // dark half untouched
        #expect(sampleRGB(lumaOut, x: 48, yTopDown: 32).x < 0.42)             // bright half darkened

        // 5. Color range mask: left blue, right red -> target blue (hue 240°)
        let leftBlue = CIImage(color: CIColor(red: 0.05, green: 0.10, blue: 0.80, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: h))
        let rightRed = CIImage(color: CIColor(red: 0.80, green: 0.08, blue: 0.05, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 32, y: 0, width: 32, height: h))
        let splitColor = rightRed.composited(over: leftBlue).cropped(to: rect)
        var colMask = MaskLayer.make(.color, index: 1)
        colMask.targetHue = 232.0
        colMask.targetSat = 0.85
        colMask.targetLuma = 0.55
        colMask.colorTolerance = 0.35
        colMask.adjust.exposure = -1.0
        let colOut = MaskPipeline.apply(splitColor, masks: [colMask])
        #expect(sampleRGB(colOut, x: 12, yTopDown: 32).z < 0.55)             // blue darkened
        #expect(abs(sampleRGB(colOut, x: 48, yTopDown: 32).x - 0.80) < 0.03) // red untouched

        // 6. Red rubylith overlay tints masked region red
        let ovOut = MaskPipeline.applyOverlay(flatMid, mask: linMask)
        let topOv = sampleRGB(ovOut, x: 32, yTopDown: 4)
        #expect(topOv.x > topOv.y + 0.25 && topOv.x > topOv.z + 0.25)

        // 7. Params Codable round-trip preserves masks
        var p = Params()
        p.masks = [linMask, radMask, brushMask]
        let encoded = try JSONEncoder().encode(p)
        let decoded = try JSONDecoder().decode(Params.self, from: encoded)
        #expect(decoded.masks == p.masks)
    }

    @MainActor
    @Test("Per-photo history records edits, coalesces drags, jumps to arbitrary nodes, and isolates photos")
    func perPhotoHistoryFlow() {
        let model = AppModel()
        let a = ImageItem(url: URL(fileURLWithPath: "/tmp/history_a.dng"))
        let b = ImageItem(url: URL(fileURLWithPath: "/tmp/history_b.dng"))
        model.images = [a, b]
        model.selection = [a.id]

        // 1. Slider coalescing on exposure produces 1 step (+ baseline) with updated value
        model.set(\.exposure, 0.25)
        model.set(\.exposure, 0.75)
        #expect(a.history.count == 2)
        #expect(a.historyIndex == 1)
        #expect(abs(a.history[1].params.exposure - 0.75) < 1e-6)
        #expect(a.history[1].detail == "+0.75 EV")
        #expect(b.history.isEmpty)

        // 2. Different control creates a new step
        model.set(\.contrast, 0.3)
        model.set(\.saturation, -0.2)
        #expect(a.history.count == 4)
        #expect(a.historyIndex == 3)

        // 3. Jump directly back to step 1 (exposure) while keeping future steps visible
        model.jumpToHistory(1, for: a)
        #expect(a.historyIndex == 1)
        #expect(a.history.count == 4)
        #expect(abs(a.params.exposure - 0.75) < 1e-6)
        #expect(abs(a.params.contrast) < 1e-6)
        #expect(model.canUndo)
        #expect(model.canRedo)

        // 4. Undo / redo move the per-photo pointer
        model.undo()
        #expect(a.historyIndex == 0)
        #expect(abs(a.params.exposure) < 1e-6)
        #expect(!model.canUndo)
        model.redo()
        #expect(a.historyIndex == 1)
        #expect(abs(a.params.exposure - 0.75) < 1e-6)

        // 5. Editing from an earlier node truncates the future branch
        model.set(\.temperature, 6400)
        #expect(a.history.count == 3)
        #expect(a.historyIndex == 2)
        #expect(a.history[2].detail == "6400 K")

        // 6. Switching to photo B isolates history and undo/redo state
        model.selection = [b.id]
        #expect(!model.canUndo)
        model.set(\.vibrance, 0.4)
        #expect(b.history.count == 2)
        #expect(a.history.count == 3)

        // 7. Clearing history keeps current params as baseline
        model.clearHistory(for: a)
        #expect(a.history.count == 1)
        #expect(a.historyIndex == 0)
        #expect(abs(a.history[0].params.temperature - 6400) < 1e-6)
    }

    @Test("HDRPipeline.dehaze removes haze, adds haze when negative, and preserves HDR highlights")
    func dehazePipeline() throws {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace])
        func sampleRGB(_ img: CIImage, x: Int, yTopDown: Int) -> SIMD3<Float> {
            let yCI = Int(img.extent.height) - 1 - yTopDown
            var px = [Float](repeating: 0, count: 4)
            ctx.render(img, toBitmap: &px, rowBytes: 16,
                       bounds: CGRect(x: x, y: yCI, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return SIMD3<Float>(px[0], px[1], px[2])
        }

        // Synthetic hazy scene: dark hazy foreground (left) + bright hazy sky (right) + HDR sun spot
        let w = 64.0, h = 64.0
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let hazyFg = CIImage(color: CIColor(red: 0.20, green: 0.24, blue: 0.22, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: h))
        let hazySky = CIImage(color: CIColor(red: 0.72, green: 0.76, blue: 0.80, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 32, y: 0, width: 32, height: h))
        let hdrSun = CIImage(color: CIColor(red: 2.5, green: 2.3, blue: 2.0, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 44, y: 44, width: 12, height: 12))
        let scene = hdrSun.composited(over: hazySky.composited(over: hazyFg)).cropped(to: rect)

        let origFg = sampleRGB(scene, x: 10, yTopDown: 32)
        let origSky = sampleRGB(scene, x: 50, yTopDown: 48)
        let origSun = sampleRGB(scene, x: 50, yTopDown: 14)

        // 1. Positive dehaze deepens lifted hazy foreground and increases foreground-to-sky contrast
        let dehazed = HDRPipeline.dehaze(scene, amount: 0.75)
        let dhFg = sampleRGB(dehazed, x: 10, yTopDown: 32)
        let dhSky = sampleRGB(dehazed, x: 50, yTopDown: 48)
        let dhSun = sampleRGB(dehazed, x: 50, yTopDown: 14)
        #expect(dhFg.x < origFg.x - 0.05)
        #expect((dhSky.x - dhFg.x) > (origSky.x - origFg.x))
        // HDR specular peak (> 1.0) is preserved without clipping to SDR
        #expect(dhSun.x > 2.0 && origSun.x > 2.0)

        // 2. Negative dehaze adds atmospheric haze (lifts foreground brightness)
        let hazed = HDRPipeline.dehaze(scene, amount: -0.75)
        let hzFg = sampleRGB(hazed, x: 10, yTopDown: 32)
        #expect(hzFg.x > origFg.x + 0.05)

        // 3. Params Codable round-trip & HistoryDescriber
        var p = Params()
        p.dehaze = 0.45
        let decoded = try JSONDecoder().decode(Params.self, from: JSONEncoder().encode(p))
        #expect(abs(decoded.dehaze - 0.45) < 1e-6)
        let desc = HistoryDescriber.describe(from: Params(), to: p)
        #expect(desc.detail == "+45")
    }

    @Test("HDRPipeline.textureClarity enhances/smooths micro-detail and midtone contrast while preserving HDR")
    func textureClarityPipeline() throws {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace])
        func sampleRGB(_ img: CIImage, x: Int, yTopDown: Int) -> SIMD3<Float> {
            let yCI = Int(img.extent.height) - 1 - yTopDown
            var px = [Float](repeating: 0, count: 4)
            ctx.render(img, toBitmap: &px, rowBytes: 16,
                       bounds: CGRect(x: x, y: yCI, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return SIMD3<Float>(px[0], px[1], px[2])
        }

        // 128x128 midtone background with a 4x4 fine texture dot, a 28x28 medium patch, and an HDR highlight
        let rect = CGRect(x: 0, y: 0, width: 128, height: 128)
        let bg = CIImage(color: CIColor(red: 0.22, green: 0.22, blue: 0.22, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: rect)
        let fineDot = CIImage(color: CIColor(red: 0.34, green: 0.34, blue: 0.34, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 24, y: 96, width: 4, height: 4)) // yTopDown ~ 30
        let medPatch = CIImage(color: CIColor(red: 0.36, green: 0.36, blue: 0.36, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 68, y: 48, width: 28, height: 28)) // yTopDown ~ 66
        let hdrSpot = CIImage(color: CIColor(red: 2.6, green: 2.4, blue: 2.2, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 100, y: 100, width: 14, height: 14)) // yTopDown ~ 20
        let scene = hdrSpot
            .composited(over: medPatch.composited(over: fineDot.composited(over: bg)))
            .cropped(to: rect)

        let origDot = sampleRGB(scene, x: 26, yTopDown: 30)
        let origPatch = sampleRGB(scene, x: 82, yTopDown: 66)
        let origFlat = sampleRGB(scene, x: 10, yTopDown: 110)

        // Positive texture boosts the fine dot, leaves flat region unchanged, preserves HDR
        let texPos = HDRPipeline.textureClarity(scene, texture: 0.9, clarity: 0.0)
        #expect(sampleRGB(texPos, x: 26, yTopDown: 30).x > origDot.x + 0.01)
        #expect(abs(sampleRGB(texPos, x: 10, yTopDown: 110).x - origFlat.x) < 0.005)
        #expect(sampleRGB(texPos, x: 106, yTopDown: 20).x > 2.0)

        // Negative texture smooths the fine dot toward background
        let texNeg = HDRPipeline.textureClarity(scene, texture: -0.9, clarity: 0.0)
        #expect(sampleRGB(texNeg, x: 26, yTopDown: 30).x < origDot.x - 0.01)

        // Positive clarity boosts midtone local contrast of the medium patch
        let clarPos = HDRPipeline.textureClarity(scene, texture: 0.0, clarity: 0.9)
        #expect(sampleRGB(clarPos, x: 82, yTopDown: 66).x > origPatch.x + 0.02)
        #expect(sampleRGB(clarPos, x: 106, yTopDown: 20).x > 2.0)

        // Negative clarity softens the medium patch
        let clarNeg = HDRPipeline.textureClarity(scene, texture: 0.0, clarity: -0.9)
        #expect(sampleRGB(clarNeg, x: 82, yTopDown: 66).x < origPatch.x - 0.02)

        // Params Codable round-trip
        var p = Params()
        p.texture = 0.35
        p.clarity = -0.25
        let decoded = try JSONDecoder().decode(Params.self, from: JSONEncoder().encode(p))
        #expect(abs(decoded.texture - 0.35) < 1e-6)
        #expect(abs(decoded.clarity - (-0.25)) < 1e-6)
    }

    @MainActor
    @Test("Zoomed preview loads full-resolution after/before images and releases previous photo cache")
    func zoomedFullResPreviewLoading() async throws {
        func makeTempJPEG(width: Int, height: Int) throws -> URL {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("pixellab-fullres-\(UUID().uuidString).jpg")
            let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
            let ctx = try #require(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: p3,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(red: 0.35, green: 0.55, blue: 0.75, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let cg = try #require(ctx.makeImage())
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, cg, nil)
            #expect(CGImageDestinationFinalize(dest))
            return url
        }

        let hiURL = try makeTempJPEG(width: 2800, height: 1600)
        let loURL = try makeTempJPEG(width: 1200, height: 800)
        defer {
            try? FileManager.default.removeItem(at: hiURL)
            try? FileManager.default.removeItem(at: loURL)
        }

        let r = Renderer.shared
        #expect(await r.hasHigherNativeResolution(url: hiURL) == true)
        #expect(await r.hasHigherNativeResolution(url: loURL) == false)

        let defaults = try #require(await r.defaults(for: hiURL))
        let std = try #require(await r.preview(url: hiURL, params: defaults, histogram: false, fullRes: false))
        let full = try #require(await r.preview(url: hiURL, params: defaults, histogram: false, fullRes: true))
        #expect(std.image.width == Int(Renderer.previewLongEdge))
        #expect(full.image.width == 2800)
        #expect(full.image.height == 1600)

        let itemA = ImageItem(url: hiURL)
        let itemB = ImageItem(url: loURL)
        RenderService.shared.setZoomed(itemA, zoomed: true, compareOn: true)
        for _ in 0..<40 where itemA.fullResPreview == nil || itemA.fullResBefore == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(itemA.fullResPreview?.width == 2800)
        #expect(itemA.fullResBefore?.width == 2800)

        // Zooming back out to 100% and editing must invalidate fullResPreview and NOT re-trigger full-res rendering
        RenderService.shared.setZoomed(itemA, zoomed: false, compareOn: true)
        itemA.params.exposure = 0.5
        RenderService.shared.request(itemA)
        try await Task.sleep(for: .milliseconds(500))
        #expect(itemA.fullResPreview == nil)

        RenderService.shared.setZoomed(itemB, zoomed: true, compareOn: false)
        #expect(itemA.fullResPreview == nil)
        #expect(itemA.fullResBefore == nil)
        RenderService.shared.setZoomed(nil, zoomed: false, compareOn: false)
    }

    @Test("LensfunDB matches EXIF lens profile and HDRPipeline.applyLensCorrection aligns radial R/B channels")
    func lensfunAndRadialChromaticAberration() throws {
        let matched = try #require(LensfunDB.shared.match(
            cameraMake: "SONY",
            cameraModel: "ILCE-7CM2",
            lensModel: "FE 20-70mm F4 G",
            focalLength: 20.0,
            aperture: 6.3
        ))
        #expect(matched.lensName.contains("20-70mm"))
        #expect(matched.distModel == .ptlens)
        #expect(matched.tcaModel == .poly3)
        #expect(abs(matched.vr - 1.0001485) < 1e-5)
        #expect(matched.hasVignetting == true)

        // Create a 200x200 image with a white vertical line at x = 180 whose red channel is shifted +1px outward (x = 181).
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let rect = CGRect(x: 0, y: 0, width: 200, height: 200)
        let bg = CIImage(color: CIColor(red: 0, green: 0, blue: 0, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let greenBlueLine = CIImage(color: CIColor(red: 0, green: 1, blue: 1, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 180, y: 0, width: 1, height: 200))
        let redShiftedLine = CIImage(color: CIColor(red: 1, green: 0, blue: 0, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 181, y: 0, width: 1, height: 200))
        let scene = bg
            .composited(over: greenBlueLine)
            .composited(over: redShiftedLine)
        // Use additionCompositing so R + GB = white where overlapping, and separate at x=180 / x=181
        let additive = redShiftedLine.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: greenBlueLine.composited(over: bg)]).cropped(to: rect)
        _ = scene

        // Radial distance at x=180 (center=100, dx=80): +1px outward corresponds to kr ≈ 81/80 = 1.0125 => caRed = +2.5?
        // With caRed = 1.0 (+0.5% = 0.005 * 80 = +0.4px), red at x=180 increases significantly.
        var tca = LensCorrectionParams()
        tca.tcaModel = .linear
        tca.vr = 1.0125
        tca.vb = 1.0
        let corrected = HDRPipeline.applyLensCorrection(additive, lens: tca, caRed: 0, caBlue: 0)
        var px = [Float](repeating: 0, count: 4)
        ctx.render(corrected, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 180, y: 100, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(px[0] > 0.7 && px[1] > 0.7 && px[2] > 0.7)

        // Vignetting on a 3:2 frame must brighten smoothly all the way to the corner (half-diagonal r=1)
        let flat = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 300, height: 200))
        let vigOut = HDRPipeline.applyLensCorrection(flat, lens: matched, caRed: 0, caBlue: 0)
        var cpx = [Float](repeating: 0, count: 4), kpx = [Float](repeating: 0, count: 4)
        ctx.render(vigOut, toBitmap: &cpx, rowBytes: 16, bounds: CGRect(x: 150, y: 100, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        ctx.render(vigOut, toBitmap: &kpx, rowBytes: 16, bounds: CGRect(x: 2, y: 2, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(abs(cpx[0] - 0.4) < 0.01)
        #expect(kpx[0] > cpx[0] && kpx[0] < 1.0)

        // Strong pincushion distortion (like Tamron 28-200mm at 58mm on portrait 3:2) must auto-scale
        // so the bottom border is never clamped/smeared across dozens of rows.
        var pincushion = LensCorrectionParams()
        pincushion.distModel = .ptlens
        pincushion.distA = 0.004; pincushion.distB = 0.005; pincushion.distC = 0.010
        let portraitRect = CGRect(x: 0, y: 0, width: 300, height: 450)
        let darkBody = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: portraitRect)
        let brightBottomEdge = CIImage(color: CIColor(red: 0.9, green: 0.9, blue: 0.9, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 300, height: 2))
        let portrait = brightBottomEdge.composited(over: darkBody).cropped(to: portraitRect)
        let correctedPortrait = HDRPipeline.applyLensCorrection(portrait, lens: pincushion, caRed: 0, caBlue: 0)
        var edgePx = [Float](repeating: 0, count: 4)
        ctx.render(correctedPortrait, toBitmap: &edgePx, rowBytes: 16, bounds: CGRect(x: 150, y: 1, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        // Without autoScale, row y=1 would clamp to y=0 (0.9) and smear 0.9 across the bottom 10+ rows.
        #expect(edgePx[0] < 0.35)
    }

    @Test("HDRPipeline.sharpen enhances edge contrast with detail control while preserving flat regions and HDR")
    func sharpenAndDetail() {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let bg = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let bright = CIImage(color: CIColor(red: 0.65, green: 0.65, blue: 0.65, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 32, y: 0, width: 32, height: 64))
        let hdrPatch = CIImage(color: CIColor(red: 2.5, green: 2.5, blue: 2.5, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 48, y: 48, width: 12, height: 12))
        let scene = hdrPatch.composited(over: bright.composited(over: bg)).cropped(to: rect)

        func sample(_ img: CIImage, x: Int, y: Int) -> Float {
            var px = [Float](repeating: 0, count: 4)
            ctx.render(img, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: x, y: y, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return px[0]
        }

        let sharpLow = HDRPipeline.sharpen(scene, amount: 0.8, detail: 0.1)
        let sharpHigh = HDRPipeline.sharpen(scene, amount: 0.8, detail: 0.9)
        // Edge contrast at x=32 increases over original 0.65, and higher detail produces a stronger crisp edge boost
        let edgeLow = sample(sharpLow, x: 32, y: 20)
        let edgeHigh = sample(sharpHigh, x: 32, y: 20)
        #expect(edgeLow > 0.68)
        #expect(edgeHigh > edgeLow)
        // Flat region stays untouched and HDR patch > 2.0 is preserved
        #expect(abs(sample(sharpHigh, x: 10, y: 10) - 0.25) < 0.005)
        #expect(sample(sharpHigh, x: 54, y: 54) > 2.0)
    }

    @Test("Gain map export defaults to 0.5x for <1500px images and respects custom gainMapScale")
    func gainMapScaleExport() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PixelLabGMScale-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Create a synthetic 1200x800 (long side < 1500px) HDR 16-bit PQ PNG
        let w = 1200, h = 800
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let bg = CIImage(color: CIColor(red: 0.3, green: 0.35, blue: 0.4, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let hi = CIImage(color: CIColor(red: 3.5, green: 3.2, blue: 2.8, colorSpace: HDRPipeline.workingSpace)!)
            .cropped(to: CGRect(x: 300, y: 200, width: 600, height: 400))
        let hdrScene = hi.composited(over: bg).cropped(to: rect)
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let pqCS = try #require(CGColorSpace(name: CGColorSpace.displayP3_PQ))
        let cg = try #require(ctx.createCGImage(hdrScene, from: rect, format: .RGBA16, colorSpace: pqCS, deferred: false, calculateHDRStats: true))
        let inputURL = root.appendingPathComponent("small_hdr.png")
        let dest = try #require(CGImageDestinationCreateWithURL(inputURL as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))

        let r = Renderer.shared
        var params = try #require(await r.defaults(for: inputURL))
        params.hdr = true
        params.hdrHeadroom = 2.0

        func gainMapDims(of url: URL, type: CFString) -> (Int, Int)? {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let aux = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, type) as? [CFString: Any],
                  let desc = aux[kCGImageAuxiliaryDataInfoDataDescription] as? [String: Any],
                  let gw = (desc["Width"] as? NSNumber)?.intValue,
                  let gh = (desc["Height"] as? NSNumber)?.intValue
            else { return nil }
            return (gw, gh)
        }

        let cases: [(String, ExportFormat, ExportGainMapScale, Int, Int)] = [
            ("heif_half",    .heif, .half,    600, 400),
            ("jpeg_half",    .jpeg, .half,    600, 400),
            ("heif_quarter", .heif, .quarter, 300, 200),
            ("jpeg_quarter", .jpeg, .quarter, 300, 200),
            ("heif_full",    .heif, .full,    1200, 800),
            ("jpeg_full",    .jpeg, .full,    1200, 800),
        ]

        for (tag, fmt, scale, expW, expH) in cases {
            let outDir = root.appendingPathComponent(tag)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let opts = ExportOptions(format: fmt, quality: 0.9, size: .original, colorSpace: .p3,
                                     hdrMode: .gainMap, gainMapScale: scale, keepMetadata: false)
            let outURL = try #require(await r.export(url: inputURL, params: params, folder: outDir, options: opts))
            let isoDims = try #require(gainMapDims(of: outURL, type: kCGImageAuxiliaryDataTypeISOGainMap))
            let appleDims = try #require(gainMapDims(of: outURL, type: kCGImageAuxiliaryDataTypeHDRGainMap))
            #expect(isoDims.0 == expW && isoDims.1 == expH, "[\(tag)] ISO expected \(expW)x\(expH), got \(isoDims)")
            #expect(appleDims.0 == expW && appleDims.1 == expH, "[\(tag)] Apple expected \(expW)x\(expH), got \(appleDims)")
        }

        // Verify live Gain Map grayscale preview & per-photo export (ExportOptions.gainMapScale == nil)
        for (scale, expW, expH) in [(ExportGainMapScale.half, 600, 400), (.quarter, 300, 200), (.full, 1200, 800)] {
            var p = params
            p.gainMap.scale = scale
            let maskPrev = try #require(await r.preview(url: inputURL, params: p, histogram: false, gainMapMask: true))
            #expect(maskPrev.image.width == expW && maskPrev.image.height == expH)

            let outDir = root.appendingPathComponent("perphoto_\(scale.rawValue)")
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let opts = ExportOptions(format: .jpeg, quality: 0.9, size: .original, colorSpace: .p3,
                                     hdrMode: .gainMap, gainMapScale: nil, keepMetadata: false)
            let outURL = try #require(await r.export(url: inputURL, params: p, folder: outDir, options: opts))
            let isoDims = try #require(gainMapDims(of: outURL, type: kCGImageAuxiliaryDataTypeISOGainMap))
            #expect(isoDims.0 == expW && isoDims.1 == expH)
        }
    }

    @Test("SonyCreativeLook parses ARW MakerNote tags and CameraLookLUT preserves HDR headroom")
    func sonyCreativeLookAndLUT() async throws {
        // 1. Build a minimal valid little-endian TIFF -> ExifIFD -> Sony MakerNote (tag 0xB020)
        func buildFakeSonyTIFF(style: String, withHeader: Bool) -> Data {
            var b = [UInt8]()
            func appendU16(_ v: UInt16) { b.append(UInt8(v & 0xFF)); b.append(UInt8(v >> 8)) }
            func appendU32(_ v: UInt32) {
                b.append(UInt8(v & 0xFF)); b.append(UInt8((v >> 8) & 0xFF))
                b.append(UInt8((v >> 16) & 0xFF)); b.append(UInt8((v >> 24) & 0xFF))
            }
            // TIFF header (8 bytes): II, 42, IFD0 at offset 8
            b.append(contentsOf: [0x49, 0x49]); appendU16(42); appendU32(8)
            // IFD0 at 8 (1 entry = 18 bytes -> ends at 26): ExifIFD (0x8769) at offset 26
            appendU16(1); appendU16(0x8769); appendU16(4); appendU32(1); appendU32(26); appendU32(0)
            // ExifIFD at 26 (1 entry = 18 bytes -> ends at 44): MakerNote (0x927C) at offset 44
            appendU16(1); appendU16(0x927C); appendU16(7); appendU32(64); appendU32(44); appendU32(0)
            // MakerNote at 44
            if withHeader { b.append(contentsOf: Array("SONY DSC \0\0\0".utf8)) }
            let styleBytes = Array(style.utf8) + [0]
            appendU16(1); appendU16(0xB020); appendU16(2); appendU32(UInt32(styleBytes.count))
            if styleBytes.count <= 4 {
                for i in 0..<4 { b.append(i < styleBytes.count ? styleBytes[i] : 0) }
                appendU32(0)
            } else {
                let strOff = UInt32(b.count + 8)
                appendU32(strOff); appendU32(0)
                b.append(contentsOf: styleBytes)
            }
            return Data(b)
        }

        #expect(SonyCreativeLook.parseCreativeStyle(from: buildFakeSonyTIFF(style: "FL", withHeader: true)) == "FL")
        #expect(SonyCreativeLook.parseCreativeStyle(from: buildFakeSonyTIFF(style: "FL2", withHeader: false)) == "FL2")
        #expect(SonyCreativeLook.parseCreativeStyle(from: buildFakeSonyTIFF(style: "FL3", withHeader: true)) == "FL3")
        #expect(SonyCreativeLook.parseCreativeStyle(from: buildFakeSonyTIFF(style: "Standard", withHeader: true)) == "Standard")
        #expect(Look.find("sony_fl") != nil && Look.find("sony_fl2") != nil && Look.find("sony_fl3") != nil)

        // 2. Fit a 17^3 LUT to a warm film shift (+0.12 R, -0.10 B) and verify SDR accuracy + HDR headroom preservation
        let count = 64 * 64
        var raw = [UInt8](repeating: 0, count: count * 4)
        var jpg = [UInt8](repeating: 0, count: count * 4)
        for i in 0..<count {
            let r = UInt8((i * 7) & 0xFF)
            let g = UInt8(((i / 64) * 4) & 0xFF)
            let bl = UInt8(((i * 3) / 2) & 0xFF)
            raw[i * 4] = r; raw[i * 4 + 1] = g; raw[i * 4 + 2] = bl; raw[i * 4 + 3] = 255
            jpg[i * 4] = UInt8(min(255, Int(r) + 30))
            jpg[i * 4 + 1] = g
            jpg[i * 4 + 2] = UInt8(max(0, Int(bl) - 25))
            jpg[i * 4 + 3] = 255
        }
        let lut = CameraLookLUT.fit(raw: raw, jpeg: jpg, count: count)

        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        let sdrIn = CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let sdrOut = CameraLookMatcher.apply(sdrIn, lut: lut, amount: 1.0)
        var px = [Float](repeating: 0, count: 4)
        ctx.render(sdrOut, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(px[0] > px[1] && px[1] > px[2])

        // HDR highlight (> 3.0) must remain > 2.5 after applying the LUT (no SDR 1.0 clipping)
        let hdrIn = CIImage(color: CIColor(red: 3.2, green: 3.0, blue: 2.8, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let hdrOut = CameraLookMatcher.apply(hdrIn, lut: lut, amount: 1.0)
        ctx.render(hdrOut, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(max(px[0], max(px[1], px[2])) > 2.5)

        // 3. Parse a .cube 3D LUT (2x2x2 swapping R and B channels) and verify both SDR swap & HDR preservation
        let cubeText = """
        # Test R/B swap LUT
        TITLE "SwapRB"
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        0.0 0.0 1.0
        0.0 1.0 0.0
        0.0 1.0 1.0
        1.0 0.0 0.0
        1.0 0.0 1.0
        1.0 1.0 0.0
        1.0 1.0 1.0
        """
        let cubeLUT = try #require(CameraLookLUT.parseCube(Data(cubeText.utf8)))
        #expect(cubeLUT.dim == 2)
        let redIn = CIImage(color: CIColor(red: 0.8, green: 0.1, blue: 0.05, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
        let swapped = CameraLookMatcher.apply(redIn, lut: cubeLUT, amount: 1.0)
        ctx.render(swapped, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                   format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
        #expect(px[2] > 0.7 && px[0] < 0.1)
        #expect(Look.cameraMenu.count == 13) // "none" + 12 Sony Creative Looks
        #expect(Look.customMenu.count >= 7)

        // 4. Real Sony ARW + OOC JPEG check (when local DSC07149 sample is present):
        //    fitted CameraLook should closely match Sony OOC FL sky & shadow RGB (no Laplacian shrinkage).
        let arwURL = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/DSC07149.ARW")
        let jpgURL = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/DSC07149.JPG")
        if FileManager.default.fileExists(atPath: arwURL.path),
           FileManager.default.fileExists(atPath: jpgURL.path),
           let oocSrc = CGImageSourceCreateWithURL(jpgURL as CFURL, nil),
           let oocCG = CGImageSourceCreateThumbnailAtIndex(oocSrc, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 256,
           ] as CFDictionary) {
            let r = Renderer.shared
            var p = try #require(await r.defaults(for: arwURL))
            p.hdr = false
            p.cameraLook = true
            p.cameraLookAmount = 1.0
            let prev = try #require(await r.preview(url: arwURL, params: p, histogram: false))
            func regionAvg(_ cg: CGImage, y0: Double, y1: Double) -> SIMD3<Double> {
                let w = 171, h = 256
                var buf = [UInt8](repeating: 0, count: w * h * 4)
                let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
                buf.withUnsafeMutableBytes { ptr in
                    if let c = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                         bytesPerRow: w * 4, space: p3,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                        c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                    }
                }
                let r0 = Int(Double(h) * y0), r1 = Int(Double(h) * y1)
                var sum = SIMD3<Double>.zero; var n = 0.0
                for y in r0..<r1 {
                    for x in 0..<w {
                        let o = (y * w + x) * 4
                        sum += SIMD3(Double(buf[o]), Double(buf[o + 1]), Double(buf[o + 2]))
                        n += 1
                    }
                }
                return sum / max(1, n)
            }
            let skyOOC = regionAvg(oocCG, y0: 0.0, y1: 0.20)
            let skyOut = regionAvg(prev.image, y0: 0.0, y1: 0.20)
            let shOOC = regionAvg(oocCG, y0: 0.85, y1: 1.0)
            let shOut = regionAvg(prev.image, y0: 0.85, y1: 1.0)
            #expect(abs(skyOut.z - skyOOC.z) < 4.0, "Sky blue diff too large: out=\(skyOut) ooc=\(skyOOC)")
            #expect(abs(shOut.y - shOOC.y) < 3.0, "Shadow luma diff too large: out=\(shOut) ooc=\(shOOC)")
        }
    }

    @Test("Scene-adaptive lumaHDRBoost lifts conservative daylight ARWs while preserving high-headroom sunset ARW")
    func sceneAdaptiveLumaHDRBoost() async throws {
        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let rect = CGRect(x: 0, y: 0, width: 16, height: 16)
        func evalLuma(_ v: CGFloat, ev: Float, extra: Float, headroom: Float) -> Float {
            let img = CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: HDRPipeline.workingSpace)!).cropped(to: rect)
            let out = HDRPipeline.lumaHDRBoost(img, ev: ev, extraHighlightEV: extra, headroomEV: headroom)
            var px = [Float](repeating: 0, count: 4)
            ctx.render(out, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: 8, y: 8, width: 1, height: 1),
                       format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
            return px[0]
        }

        // 1. extraHighlightEV == 0 matches the baseline curve; extraHighlightEV > 0 strongly lifts diffuse white (0.70)
        //    into HDR headroom while keeping shadows (0.05) unchanged and capping peaks below exp2(headroom).
        let shBase = evalLuma(0.05, ev: 0.35, extra: 0.0, headroom: 2.0)
        let shLift = evalLuma(0.05, ev: 0.35, extra: 1.04, headroom: 2.0)
        #expect(abs(shBase - shLift) < 1e-4)

        let hiBase = evalLuma(0.70, ev: 0.35, extra: 0.0, headroom: 2.0)
        let hiLift = evalLuma(0.70, ev: 0.35, extra: 1.04, headroom: 2.0)
        let midCloud = evalLuma(0.50, ev: 0.35, extra: 1.04, headroom: 2.0)
        #expect(hiBase < 1.0)
        #expect(hiLift > 1.5 && hiLift < 3.0)
        // Cloud tonal transition (0.50 -> 0.70, ratio 1.4x) must stay soft (< 1.9x output ratio, no harsh step)
        #expect(hiLift / max(1e-4, midCloud) < 1.9)

        let capOut = evalLuma(1.50, ev: 0.35, extra: 1.04, headroom: 2.0)
        #expect(capOut <= 4.01)

        // 2. Real Sony ARW verification (when local RAW samples are present)
        let r = Renderer.shared
        let rawDir = URL(fileURLWithPath: "/Users/lynan/Documents/RAW")
        let daylight = rawDir.appendingPathComponent("DSC08415.ARW")
        if FileManager.default.fileExists(atPath: daylight.path) {
            var p = try #require(await r.defaults(for: daylight))
            p.hdr = true
            p.hdrHeadroom = 2.0
            let prev = try #require(await r.preview(url: daylight, params: p))
            #expect(prev.image.contentHeadroom > 1.8, "Daylight snow/clouds ARW should lift into HDR, got \(prev.image.contentHeadroom)")
        }
        let sunset = rawDir.appendingPathComponent("DSC06781.ARW")
        if FileManager.default.fileExists(atPath: sunset.path) {
            var p = try #require(await r.defaults(for: sunset))
            p.hdr = true
            p.hdrHeadroom = 2.0
            let prev = try #require(await r.preview(url: sunset, params: p))
            #expect(prev.image.contentHeadroom > 3.2 && prev.image.contentHeadroom < 4.0,
                    "Sunset ARW headroom should stay unchanged (~3.6x), got \(prev.image.contentHeadroom)")
        }
        // Tiled HealKernel ROI must handle large high-res images cleanly without requesting full extent per tile
        let bigRect = CGRect(x: 0, y: 0, width: 4000, height: 3000)
        let bigImg = CIImage(color: CIColor(red: 0.4, green: 0.5, blue: 0.6, colorSpace: HDRPipeline.workingSpace)!).cropped(to: bigRect)
        let healed = HDRPipeline.applyHealSpots(bigImg, spots: [
            HealSpot(target: CGPoint(x: 0.8, y: 0.55), source: CGPoint(x: 0.84, y: 0.55), radius: 0.018),
        ])
        let healedCG = ctx.createCGImage(healed, from: bigRect, format: .RGBAh, colorSpace: HDRPipeline.workingSpace)
        #expect(healedCG?.width == 4000 && healedCG?.height == 3000)
    }

    @MainActor
    @Test("Non-RAW formats (JPG, PNG, HEIC, AVIF) import, decode, grade, preview, and export cleanly")
    func nonRawFormatSupport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PixelLabRaster-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let w = 256, h = 192
        guard let cgCtx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { Issue.record("CGContext failed"); return }
        cgCtx.setFillColor(CGColor(colorSpace: p3, components: [0.45, 0.45, 0.45, 1.0])!)
        cgCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        cgCtx.setFillColor(CGColor(colorSpace: p3, components: [0.85, 0.85, 0.85, 1.0])!)
        cgCtx.fill(CGRect(x: 64, y: 48, width: 128, height: 96))
        let baseCG = try #require(cgCtx.makeImage())

        let formats: [(ext: String, uti: String)] = [
            ("jpg", "public.jpeg"),
            ("png", "public.png"),
            ("heic", "public.heic"),
            ("avif", "public.avif"),
        ]
        var urls: [URL] = []
        for fmt in formats {
            let u = root.appendingPathComponent("sample.\(fmt.ext)")
            if let dest = CGImageDestinationCreateWithURL(u as CFURL, fmt.uti as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, baseCG, nil)
                if CGImageDestinationFinalize(dest) {
                    urls.append(u)
                }
            }
        }
        #expect(urls.count >= 3) // jpg, png, heic always writable; avif if encoder present

        let model = AppModel()
        model.importFolder(root, remember: false)
        #expect(model.images.count == urls.count)

        let r = Renderer.shared
        for u in urls {
            #expect(AppModel.isRAW(u) == false)
            #expect(CameraLookMatcher.hasEmbeddedPreview(u) == false)
            var p = try #require(await r.defaults(for: u))
            let basePrev = try #require(await r.preview(url: u, params: p, histogram: true))
            #expect(basePrev.image.width == w && basePrev.image.height == h)
            let baseLuma = avgLuma(basePrev.image)

            p.exposure = 1.0
            let brightPrev = try #require(await r.preview(url: u, params: p, histogram: false))
            #expect(avgLuma(brightPrev.image) > baseLuma + 0.12)

            p.exposure = 0.0
            p.temperature = 8500
            let warmPrev = try #require(await r.preview(url: u, params: p, histogram: false))
            #expect(warmPrev.image.width == w)

            let thumb = await r.thumbnail(url: u, params: p)
            #expect(thumb != nil)
        }

        let exportDir = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        let firstURL = try #require(urls.first)
        var expParams = try #require(await r.defaults(for: firstURL))
        expParams.exposure = 0.4
        expParams.hdr = true
        let exported = await r.export(
            url: firstURL, params: expParams, folder: exportDir,
            options: ExportOptions(format: .jpeg, quality: 0.9, size: .original, colorSpace: .p3, hdrMode: .gainMap, keepMetadata: false)
        )
        #expect(exported != nil)
    }

    @Test("Apple ProRAW DNG uses embedded ISO Gain Map matching Preview.app HDR brightness")
    func proRAWEmbeddedGainMapMatchesPreview() async throws {
        let dng = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/IMG_2606.DNG")
        guard FileManager.default.fileExists(atPath: dng.path) else { return }

        let embedded = try #require(Renderer.loadEmbeddedGainMap(for: dng))
        #expect(embedded.alternateHeadroom > 2.0)

        let r = Renderer.shared
        var p = try #require(await r.defaults(for: dng))
        #expect(p.hdrHeadroom >= 2.2)

        p.hdr = false
        let sdrPrev = try #require(await r.preview(url: dng, params: p, histogram: false))
        let sdrLuma = avgLuma(sdrPrev.image)

        p.hdr = true
        let hdrPrev = try #require(await r.preview(url: dng, params: p, histogram: true))
        let peak = maxRGB(hdrPrev.image)
        let peakMax = max(peak.x, max(peak.y, peak.z))
        #expect(hdrPrev.image.contentHeadroom > 3.0)
        #expect(peakMax > 3.0)
        #expect((hdrPrev.histogram?.hdrPixelRatio ?? 0) > 0.20)
        #expect(avgLuma(hdrPrev.image) > sdrLuma)

        let gmMask = try #require(await r.preview(url: dng, params: p, histogram: false, gainMapMask: true))
        #expect(avgLuma(gmMask.image) > 0.15)

        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("PixelLab-ProRAW-Test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }
        let outURL = try #require(await r.export(
            url: dng, params: p, folder: outDir,
            options: ExportOptions(format: .jpeg, quality: 0.9, size: .small, colorSpace: .p3, hdrMode: .gainMap, keepMetadata: false)
        ))
        let expPeak = maxRGB(outURL)
        #expect(max(expPeak.x, max(expPeak.y, expPeak.z)) > 3.0)

        // Verify styled ProRAW DNG (IMG_2340.DNG) matches Preview.app color saturation & highlight brightness
        let dng2 = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/IMG_2340.DNG")
        if FileManager.default.fileExists(atPath: dng2.path),
           let src2 = CGImageSourceCreateWithURL(dng2 as CFURL, nil),
           let prevCG = CGImageSourceCreateThumbnailAtIndex(src2, 0, [
               kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 1200,
               kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR,
           ] as CFDictionary) {
            var p2 = try #require(await r.defaults(for: dng2))
            #expect(p2.cameraLook == true)
            p2.hdr = true
            let hdr2 = try #require(await r.preview(url: dng2, params: p2, histogram: true))
            let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
            func measure(_ cg: CGImage) -> (meanY: Double, p95Y: Double, meanSat: Double) {
                let ci = CIImage(cgImage: cg)
                let s = min(1.0, 320.0 / max(ci.extent.width, ci.extent.height))
                let sm = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
                let w = Int(sm.extent.width.rounded()), h = Int(sm.extent.height.rounded())
                var px = [Float](repeating: 0, count: w * h * 4)
                ctx.render(sm, toBitmap: &px, rowBytes: w * 16, bounds: sm.extent, format: .RGBAf, colorSpace: HDRPipeline.workingSpace)
                var ys = [Double](), sats = [Double]()
                for i in stride(from: 0, to: px.count, by: 4) {
                    let R = Double(max(0, px[i])), G = Double(max(0, px[i + 1])), B = Double(max(0, px[i + 2]))
                    ys.append(0.2289746 * R + 0.6917385 * G + 0.0792869 * B)
                    let mx = max(R, max(G, B)), mn = min(R, min(G, B))
                    if mx > 0.02 { sats.append((mx - mn) / mx) }
                }
                ys.sort()
                let meanY = ys.reduce(0, +) / Double(max(1, ys.count))
                let p95Y = ys[min(ys.count - 1, Int(Double(ys.count - 1) * 0.95))]
                let meanSat = sats.reduce(0, +) / Double(max(1, sats.count))
                return (meanY, p95Y, meanSat)
            }
            let ref = measure(prevCG)
            let got = measure(hdr2.image)
            print(String(format: "IMG_2340 Preview HDR: meanY=%.3f p95Y=%.3f sat=%.3f | PixelLab HDR: meanY=%.3f p95Y=%.3f sat=%.3f",
                         ref.meanY, ref.p95Y, ref.meanSat, got.meanY, got.p95Y, got.meanSat))
            #expect(abs(got.meanY - ref.meanY) < 0.06)
            #expect(abs(got.p95Y - ref.p95Y) < 0.15)
            #expect(abs(got.meanSat - ref.meanSat) < 0.04)
        }
    }

    @Test("StraightenLine computes horizontal and vertical straighten angles with clamping")
    func straightenLineAngleComputation() throws {
        // Horizontal line sloping down-right (+10°): requires +10° CCW CoreImage rotation
        let dxH = 100.0 * cos(10.0 * .pi / 180.0)
        let dyH = 100.0 * sin(10.0 * .pi / 180.0)
        let h1 = try #require(StraightenLine.compute(from: CGPoint(x: 0, y: 0), to: CGPoint(x: dxH, y: dyH)))
        #expect(h1.result.axis == .horizontal)
        #expect(abs(h1.result.deltaDegrees - 10.0) < 1e-6)
        #expect(abs(h1.newAngle - 10.0) < 1e-6)

        // Same line drawn right-to-left gives identical result
        let h1Rev = try #require(StraightenLine.compute(from: CGPoint(x: dxH, y: dyH), to: CGPoint(x: 0, y: 0)))
        #expect(h1Rev.result.axis == .horizontal)
        #expect(abs(h1Rev.result.deltaDegrees - 10.0) < 1e-6)

        // Horizontal line sloping up-right (-5°): requires -5° CW rotation
        let h2 = try #require(StraightenLine.compute(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: 100.0 * cos(5.0 * .pi / 180.0), y: -100.0 * sin(5.0 * .pi / 180.0)),
            currentAngle: 2.0
        ))
        #expect(h2.result.axis == .horizontal)
        #expect(abs(h2.result.deltaDegrees + 5.0) < 1e-6)
        #expect(abs(h2.newAngle - (-3.0)) < 1e-6)

        // Vertical line leaning right at bottom (+7°): requires -7° CW rotation
        let dxV = 100.0 * sin(7.0 * .pi / 180.0)
        let dyV = 100.0 * cos(7.0 * .pi / 180.0)
        let v1 = try #require(StraightenLine.compute(from: CGPoint(x: 0, y: 0), to: CGPoint(x: dxV, y: dyV)))
        #expect(v1.result.axis == .vertical)
        #expect(abs(v1.result.deltaDegrees + 7.0) < 1e-6)
        #expect(abs(v1.newAngle + 7.0) < 1e-6)

        // Same vertical line drawn bottom-to-top gives identical result
        let v1Rev = try #require(StraightenLine.compute(from: CGPoint(x: dxV, y: dyV), to: CGPoint(x: 0, y: 0)))
        #expect(v1Rev.result.axis == .vertical)
        #expect(abs(v1Rev.result.deltaDegrees + 7.0) < 1e-6)

        // Vertical line leaning left at bottom (-4°) with cumulative clamping
        let v2 = try #require(StraightenLine.compute(
            from: CGPoint(x: 0, y: 0),
            to: CGPoint(x: -100.0 * sin(4.0 * .pi / 180.0), y: 100.0 * cos(4.0 * .pi / 180.0)),
            currentAngle: 13.0
        ))
        #expect(v2.result.axis == .vertical)
        #expect(abs(v2.result.deltaDegrees - 4.0) < 1e-6)
        #expect(abs(v2.newAngle - 15.0) < 1e-6)

        // Tiny drag rejected
        #expect(StraightenLine.compute(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 12, y: 11)) == nil)
    }

    @Test("CropRotate converts outer-corner drags to CCW CoreImage straighten degrees")
    func cropOuterCornerRotation() {
        let center = CGPoint(x: 500, y: 400)
        // Top-right corner at -45° in screen space (y down)
        let r = 200.0
        func pt(_ deg: Double) -> CGPoint {
            CGPoint(x: center.x + r * cos(deg * .pi / 180), y: center.y + r * sin(deg * .pi / 180))
        }
        // Dragging top-right corner clockwise (+10° in y-down) -> -10° CoreImage rotation
        let cw = CropRotate.angle(center: center, start: pt(-45), current: pt(-35), startAngle: 0)
        #expect(abs(cw - (-10.0)) < 1e-6)

        // Dragging top-right corner counter-clockwise (-6° in y-down) -> +6° CoreImage rotation
        let ccw = CropRotate.angle(center: center, start: pt(-45), current: pt(-51), startAngle: 2.0)
        #expect(abs(ccw - 8.0) < 1e-6)

        // Wrap-around across +/-180° (left side) and clamping to [-15, 15]
        let wrap = CropRotate.angle(center: center, start: pt(175), current: pt(-175), startAngle: 0)
        #expect(abs(wrap - (-10.0)) < 1e-6)
        let clamped = CropRotate.angle(center: center, start: pt(-45), current: pt(-65), startAngle: 5.0)
        #expect(abs(clamped - 15.0) < 1e-6)
    }

    @Test("Renderer computes horizon angle from Apple AccelerationVector across orientations")
    func appleAccelerometerHorizonAngle() throws {
        let rad5 = 5.0 * .pi / 180.0
        // Landscape-left (orient=1): phone tilted CW 5° -> ay = -sin(5°), ax = -cos(5°) -> CW straighten (-5°)
        let o1 = try #require(Renderer.accelerometerHorizonAngle(ax: -cos(rad5), ay: -sin(rad5), az: 0, exifOrientation: 1))
        #expect(abs(o1 - (-5.0)) < 1e-5)

        // flipH negates the straighten angle
        let o1Flip = try #require(Renderer.accelerometerHorizonAngle(ax: -cos(rad5), ay: -sin(rad5), az: 0, exifOrientation: 1, flipH: true))
        #expect(abs(o1Flip - 5.0) < 1e-5)

        // Portrait upright (orient=6): phone tilted CW 5° -> ax = +sin(5°), ay = -cos(5°) -> CW straighten (-5°)
        let o6 = try #require(Renderer.accelerometerHorizonAngle(ax: sin(rad5), ay: -cos(rad5), az: 0, exifOrientation: 6))
        #expect(abs(o6 - (-5.0)) < 1e-5)

        // Landscape-right (orient=3): phone tilted CW 5° -> ay = +sin(5°), ax = +cos(5°) -> CW straighten (-5°)
        let o3 = try #require(Renderer.accelerometerHorizonAngle(ax: cos(rad5), ay: sin(rad5), az: 0, exifOrientation: 3))
        #expect(abs(o3 - (-5.0)) < 1e-5)

        // Portrait upside-down (orient=8): phone tilted CW 5° -> ax = -sin(5°), ay = +cos(5°) -> CW straighten (-5°)
        let o8 = try #require(Renderer.accelerometerHorizonAngle(ax: -sin(rad5), ay: cos(rad5), az: 0, exifOrientation: 8))
        #expect(abs(o8 - (-5.0)) < 1e-5)

        // Overhead / flat-lay shot rejected (falls back to Vision)
        #expect(Renderer.accelerometerHorizonAngle(ax: 0.05, ay: 0.05, az: -0.99, exifOrientation: 1) == nil)

        // Real iPhone DNG returns gyro angle; real Sony ARW returns nil
        let dng = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/IMG_2606.DNG")
        if FileManager.default.fileExists(atPath: dng.path) {
            let angle = try #require(Renderer.metadataHorizonAngle(for: dng))
            #expect(abs(angle - 0.467) < 0.05)
        }
        let arw = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/DSC05540.ARW")
        if FileManager.default.fileExists(atPath: arw.path) {
            #expect(Renderer.metadataHorizonAngle(for: arw) == nil)
        }
    }

    @Test("ProRAW baselineExposure calibration fixes blown-out DNG while leaving normal ProRAWs untouched")
    func proRAWBaselineExposureCalibration() async throws {
        let broken = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/IMG_3558.DNG")
        guard FileManager.default.fileExists(atPath: broken.path) else { return }

        let ctx = CIContext(options: [.workingColorSpace: HDRPipeline.workingSpace, .workingFormat: CIFormat.RGBAh])
        let calBE = try #require(CameraLookMatcher.shared.calibratedBaselineExposure(for: broken, context: ctx))
        #expect(abs(calBE) < 0.5)

        let normal = URL(fileURLWithPath: "/Users/lynan/Documents/RAW/IMG_2606.DNG")
        if FileManager.default.fileExists(atPath: normal.path) {
            #expect(CameraLookMatcher.shared.calibratedBaselineExposure(for: normal, context: ctx) == nil)
        }

        // Rendered SDR preview (with default ProRAW cameraLook = true) should closely match embedded preview.
        let p = try #require(await Renderer.shared.defaults(for: broken))
        let rendered = try #require(await Renderer.shared.preview(url: broken, params: p, histogram: false))
        let src = try #require(CGImageSourceCreateWithURL(broken as CFURL, nil))
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
        ]
        let thumb = try #require(CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary))

        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let w = 128, h = 96
        func sample(_ cg: CGImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            buf.withUnsafeMutableBytes { ptr in
                if let c = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w * 4, space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                    c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            return buf
        }
        let a = sample(rendered.image), b = sample(thumb)
        var diffSum = 0.0
        for i in stride(from: 0, to: a.count, by: 4) {
            diffSum += abs(Double(a[i]) - Double(b[i]))
            diffSum += abs(Double(a[i + 1]) - Double(b[i + 1]))
            diffSum += abs(Double(a[i + 2]) - Double(b[i + 2]))
        }
        let mae = diffSum / Double(w * h * 3 * 255)
        #expect(mae < 0.04)
    }

    @Test("Histogram.exposureAssessment detects underexposed, balanced, and overexposed scenes")
    func exposureAssessment() {
        func makeSDRHist(lumaBin: Int, clipBinCount: Float = 0) -> Histogram {
            var bins = [Float](repeating: 0, count: 128)
            bins[lumaBin] = 1000 - clipBinCount
            if clipBinCount > 0 { bins[127] = clipBinCount }
            return Histogram(r: bins, g: bins, b: bins, l: bins)
        }

        let under = makeSDRHist(lumaBin: 22).exposureAssessment(hdr: false, headroomEV: 0)
        #expect(under.status == .underexposed)
        #expect(under.suggestedDeltaEV > 0.25)

        let balanced = makeSDRHist(lumaBin: 58).exposureAssessment(hdr: false, headroomEV: 0)
        #expect(balanced.status == .balanced)
        #expect(balanced.suggestedDeltaEV == 0)

        let over = makeSDRHist(lumaBin: 85, clipBinCount: 250).exposureAssessment(hdr: false, headroomEV: 0)
        #expect(over.status == .overexposed)
        #expect(over.suggestedDeltaEV < -0.25)
    }

    @Test("ActiveAdjustment collects changed params, applies non-destructive bypasses, and reconciles edits")
    func activeAdjustmentsAndBypass() {
        var base = Params()
        base.temperature = 5200

        var edited = base
        edited.exposure = 0.75
        edited.contrast = 0.2
        edited.shadows = 0.15
        let mask = MaskLayer(name: "Sky", kind: .linear)
        edited.masks = [mask]

        let items = ActiveAdjustment.collect(params: edited, base: base)
        #expect(items.map(\.key) == [.exposure, .contrast, .shadows, .mask(mask.id)])

        let bypassed: Set<AdjustmentKey> = [.exposure, .mask(mask.id)]
        let effective = ActiveAdjustment.applyingBypasses(bypassed, to: edited, base: base)
        #expect(effective.exposure == base.exposure)
        #expect(effective.contrast == edited.contrast)
        #expect(effective.shadows == edited.shadows)
        #expect(effective.masks.first?.enabled == false)
        // Original edited params remain intact
        #expect(edited.exposure == 0.75)
        #expect(edited.masks.first?.enabled == true)

        // Editing exposure un-bypasses exposure while keeping mask bypassed
        var next = edited
        next.exposure = 1.1
        var mutableBypassed = bypassed
        ActiveAdjustment.reconcileBypasses(from: edited, to: next, bypassed: &mutableBypassed)
        #expect(mutableBypassed == [.mask(mask.id)])
    }
}
