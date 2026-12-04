import AppKit

/// Main-actor scheduler. One render per image at a time; edits that arrive
/// during a render are coalesced into a single follow-up with the latest params.
@MainActor
final class RenderService {
    static let shared = RenderService()

    private var inFlight: Set<UUID> = []
    private var pending: Set<UUID> = []
    private var thumbs: Set<UUID> = []
    private weak var fullResOwner: ImageItem?
    private var isZoomed = false
    private var zoomedCompareOn = false
    private var fullResSignatures: [UUID: RenderSignature] = [:]
    private var fullResTask: Task<Void, Never>?

    private struct RenderSignature: Equatable {
        let params: Params
        let skip: RenderSkip
        let sdrProof: Bool
        let showGainMapMask: Bool
        let visualizeSpots: Bool
        let maskOverlayID: UUID?
    }

    private func signature(for item: ImageItem) -> RenderSignature {
        RenderSignature(
            params: item.params,
            skip: skip,
            sdrProof: sdrProof,
            showGainMapMask: showGainMapMask,
            visualizeSpots: visualizeSpots,
            maskOverlayID: maskOverlayID
        )
    }
    /// While an on-photo editor is open, previews leave out the steps it edits.
    var skip: RenderSkip = []
    /// Non-destructive SDR soft-proofing for HDR photos.
    var sdrProof = false
    /// When true, previews render the grayscale Gain Map mask for HDR photos.
    var showGainMapMask = false
    /// When true, previews render a high-contrast dust/spot visualization view.
    var visualizeSpots = false
    /// When non-nil, previews composite a red rubylith overlay for the given mask layer.
    var maskOverlayID: UUID? = nil

    func loadThumbnail(_ item: ImageItem) {
        guard item.thumbnail == nil, !thumbs.contains(item.id) else { return }
        thumbs.insert(item.id)
        let url = item.url
        Task {
            var r = await Task.detached(priority: .utility) { Renderer.embeddedThumbnail(url, maxEdge: 400) }.value
            if r == nil {
                r = await Renderer.shared.fallbackThumbnail(url: url, maxEdge: 400)
            }
            if let cg = r?.image, item.thumbnail == nil { setThumbnail(item, cg) }
            // Photos edited in an earlier session get a thumbnail with their edits.
            if await Task.detached(priority: .utility, operation: { SettingsStore.hasSettings(url) }).value {
                await ensureDefaults(item)
                if let cg = await Renderer.shared.thumbnail(url: url, params: item.params) { setThumbnail(item, cg) }
            }
            thumbs.remove(item.id)
        }
    }

    private func setThumbnail(_ item: ImageItem, _ cg: CGImage) {
        item.thumbnail = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private var loading: [UUID: Task<Void, Never>] = [:]

    /// Reads the as-shot values and any saved settings, once per photo.
    func ensureDefaults(_ item: ImageItem) async {
        guard item.defaults == nil else { return }
        if let t = loading[item.id] { await t.value; return }
        let t = Task { await load(item) }
        loading[item.id] = t
        await t.value
        loading[item.id] = nil
    }

    private func load(_ item: ImageItem) async {
        guard let d = await Renderer.shared.defaults(for: item.url) else { return }
        item.lensProfileName = await Renderer.shared.lensProfileName(for: item.url)
        let url = item.url
        let saved = await Task.detached(priority: .userInitiated) { SettingsStore.read(url, base: d) }.value
        item.defaults = d
        item.openedParams = saved ?? d
        // An edit (paste, sync, agent) that landed before loading finished wins.
        let edited = item.params != Params()
        if !edited { item.params = saved ?? d }
        item.settingsLoaded = true
        if item.history.isEmpty {
            item.ensureHistoryBaseline(isSaved: saved != nil)
        } else if !edited && item.history.count == 1 && item.history[0].isBaseline {
            item.history[0].params = saved ?? d
            item.history[0].title = saved != nil ? L("打开时的状态") : L("初始状态")
        }
        if edited { SettingsStore.schedule(item) }
    }

    func render(_ items: [ImageItem]) { items.forEach(request) }

    func request(_ item: ImageItem) {
        let id = item.id
        if inFlight.contains(id) { pending.insert(id); return }
        inFlight.insert(id)
        if item.preview == nil { item.state = .rendering(0.3) }
        Task {
            await ensureDefaults(item)
            if item.before == nil, let d = item.defaults {
                item.before = await Renderer.shared.preview(url: item.url, params: d)?.image
                if item.preview == nil { item.state = .rendering(0.7) }
            }
            var ok = true
            repeat {
                pending.remove(id)
                let sig = signature(for: item)
                if fullResSignatures[id] != sig {
                    item.fullResPreview = nil
                    fullResSignatures[id] = nil
                    if fullResOwner?.id == id { fullResTask?.cancel() }
                }
                if let r = await Renderer.shared.preview(url: item.url, params: sig.params, skip: sig.skip, sdrProof: sig.sdrProof, gainMapMask: sig.showGainMapMask, visualizeSpots: sig.visualizeSpots, maskOverlayID: sig.maskOverlayID) {
                    item.preview = r.image
                    item.previewSkip = sig.skip
                    item.histogram = r.histogram
                    if sig.skip.isEmpty && !sig.sdrProof && !sig.showGainMapMask && !sig.visualizeSpots && sig.maskOverlayID == nil, let t = Renderer.downscale(r.image, maxEdge: 400) { setThumbnail(item, t) }
                } else {
                    ok = false
                }
            } while pending.contains(id)
            inFlight.remove(id)
            item.state = ok ? .ready : .failed(L("无法解码"))
            if isZoomed, fullResOwner?.id == id { scheduleFullRes(item, debounceMs: 250) }
            scheduleTemplates(item)
        }
    }

    // Style previews refresh after edits settle, so they never slow down a drag.
    private var templateTasks: [UUID: Task<Void, Never>] = [:]

    func scheduleTemplates(_ item: ImageItem) {
        templateTasks[item.id]?.cancel()
        templateTasks[item.id] = Task {
            try? await Task.sleep(for: .milliseconds(item.templates.isEmpty ? 0 : 400))
            if Task.isCancelled { return }
            let t = await Renderer.shared.templates(url: item.url, params: item.params)
            if Task.isCancelled { return }
            item.templates = t.images
        }
    }

    func setZoomed(_ item: ImageItem?, zoomed: Bool, compareOn: Bool) {
        guard zoomed, let item else {
            isZoomed = false
            fullResTask?.cancel()
            fullResTask = nil
            fullResOwner?.fullResLoading = false
            if let prev = fullResOwner, prev.id != item?.id {
                prev.fullResPreview = nil
                prev.fullResBefore = nil
                fullResSignatures[prev.id] = nil
                fullResOwner = nil
            } else if item == nil {
                fullResOwner?.fullResPreview = nil
                fullResOwner?.fullResBefore = nil
                fullResOwner = nil
            }
            return
        }
        if let prev = fullResOwner, prev.id != item.id {
            fullResTask?.cancel()
            prev.fullResLoading = false
            prev.fullResPreview = nil
            prev.fullResBefore = nil
            fullResSignatures[prev.id] = nil
        }
        fullResOwner = item
        isZoomed = true
        zoomedCompareOn = compareOn
        scheduleFullRes(item, debounceMs: 120)
    }

    private func scheduleFullRes(_ item: ImageItem, debounceMs: Int) {
        guard isZoomed else { return }
        let sig = signature(for: item)
        let needsAfter = item.fullResPreview == nil || fullResSignatures[item.id] != sig
        let needsBefore = zoomedCompareOn && item.fullResBefore == nil
        guard needsAfter || needsBefore else { return }
        fullResTask?.cancel()
        fullResTask = Task {
            if debounceMs > 0 { try? await Task.sleep(for: .milliseconds(debounceMs)) }
            guard !Task.isCancelled, isZoomed, fullResOwner?.id == item.id else { return }
            await ensureDefaults(item)
            guard !Task.isCancelled, isZoomed, fullResOwner?.id == item.id else { return }
            guard await Renderer.shared.hasHigherNativeResolution(url: item.url) else { return }
            item.fullResLoading = true
            defer { if fullResOwner?.id == item.id { item.fullResLoading = false } }
            if zoomedCompareOn && item.fullResBefore == nil, let d = item.defaults {
                if let b = await Renderer.shared.preview(url: item.url, params: d, histogram: false, fullRes: true)?.image,
                   !Task.isCancelled, isZoomed, fullResOwner?.id == item.id {
                    item.fullResBefore = b
                }
            }
            let latestSig = signature(for: item)
            if item.fullResPreview == nil || fullResSignatures[item.id] != latestSig {
                if let r = await Renderer.shared.preview(
                    url: item.url, params: latestSig.params, histogram: false,
                    skip: latestSig.skip, sdrProof: latestSig.sdrProof,
                    gainMapMask: latestSig.showGainMapMask, visualizeSpots: latestSig.visualizeSpots,
                    maskOverlayID: latestSig.maskOverlayID, fullRes: true
                ), !Task.isCancelled, isZoomed, fullResOwner?.id == item.id, signature(for: item) == latestSig {
                    item.fullResPreview = r.image
                    fullResSignatures[item.id] = latestSig
                }
            }
        }
    }
}
