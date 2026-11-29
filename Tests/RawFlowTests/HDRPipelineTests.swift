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
        #expect(scopes.histogram.l.count == 180)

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
}
