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
    private var previewLongEdgePx: CGFloat = Renderer.previewLongEdge
    private var viewportResizeTask: Task<Void, Never>?

    /// Adapts preview decode resolution to the viewport's physical Retina pixels
    /// (quantized to 256px buckets in [1024, 5120]) with a brief debounce on live resizes.
    func updateViewportSize(_ size: CGSize, backingScale: CGFloat, items: [ImageItem]) {
        let rawLong = max(size.width, size.height) * max(1, backingScale)
        guard rawLong > 100 else { return }
        let target = min(5120, max(2048, (rawLong / 256).rounded(.up) * 256))
        guard abs(target - previewLongEdgePx) >= 1 else { return }
        viewportResizeTask?.cancel()
        let immediate = items.allSatisfy { $0.preview == nil }
        viewportResizeTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(200))
                if Task.isCancelled { return }
            }
            previewLongEdgePx = target
            await Renderer.shared.setPreviewLongEdge(target)
            if !items.isEmpty { render(items) }
        }
    }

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

    // MARK: launch priority
    // At launch the main preview gets the decoder, disk and GPU to itself; library
    // thumbnails, metadata reads and Looks wait until it is on screen.
    private var launchGateOpen = false
    private var launchWaiters: [CheckedContinuation<Void, Never>] = []
    private var launchTimeout: Task<Void, Never>?

    /// Suspends until the first main preview has rendered (or a safety timeout passes).
    func waitForLaunchPreview() async {
        if launchGateOpen { return }
        if launchTimeout == nil {
            launchTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(4))
                self?.openLaunchGate()
            }
        }
        await withCheckedContinuation { launchWaiters.append($0) }
    }

    /// Lets deferred background work run. Called once the first preview is done,
    /// or right away when there is nothing to preview.
    func openLaunchGate() {
        guard !launchGateOpen else { return }
        launchGateOpen = true
        launchTimeout?.cancel()
        launchTimeout = nil
        let waiters = launchWaiters
        launchWaiters = []
        waiters.forEach { $0.resume() }
    }

    func loadThumbnail(_ item: ImageItem) {
        guard item.thumbnail == nil, !thumbs.contains(item.id) else { return }
        thumbs.insert(item.id)
        let url = item.url
        Task(priority: .utility) {
            // 1. Fast disk cache read (~1ms, off Renderer actor & GPU): show immediately if cached.
            let expectedTag = await Task.detached(priority: .utility) {
                SettingsStore.settingsTag(for: url)
            }.value
            if let cached = await Task.detached(priority: .utility, operation: {
                ThumbnailStore.read(for: url, expectedTag: expectedTag).map { Rendered(image: $0) }
            }).value {
                if item.thumbnail == nil { setThumbnail(item, cached.image) }
                thumbs.remove(item.id)
                return
            }

            // 2. Cache miss: yield decoder & GPU to the main launch preview first.
            await waitForLaunchPreview()
            if item.thumbnail != nil { thumbs.remove(item.id); return }

            let isRAW = AppModel.isRAW(url)
            let isEdited = expectedTag != SettingsStore.origTag
            if !isEdited {
                // Unedited photos: use parallel embedded/ImageIO thumbnail (matching orientation
                // & SDR tone) and cache as .plthumb without blocking the Renderer actor.
                var r: Rendered?
                if isRAW {
                    r = await Task.detached(priority: .utility) { Renderer.embeddedThumbnail(url, maxEdge: 400) }.value
                    if r == nil {
                        r = await Renderer.shared.fallbackThumbnail(url: url, maxEdge: 400)
                    }
                } else {
                    r = await Task.detached(priority: .utility) { Renderer.rasterThumbnail(url, maxEdge: 400) }.value
                }
                if let r {
                    if item.thumbnail == nil { setThumbnail(item, r.image) }
                    Task.detached(priority: .utility) {
                        ThumbnailStore.write(photoURL: url, image: r.image, tag: expectedTag)
                    }
                }
                thumbs.remove(item.id)
                return
            }

            // Edited photo: render the edited thumbnail directly (avoiding an unedited -> edited jump)
            // and cache it as .plthumb.
            await ensureDefaults(item)
            if let cg = await Renderer.shared.thumbnail(url: url, params: item.params) {
                setThumbnail(item, cg)
                let wrapped = Rendered(image: cg)
                Task.detached(priority: .utility) {
                    ThumbnailStore.write(photoURL: url, image: wrapped.image, tag: expectedTag)
                }
            } else {
                var fallback = await Task.detached(priority: .utility) { Renderer.embeddedThumbnail(url, maxEdge: 400) }.value
                if fallback == nil {
                    fallback = await Renderer.shared.fallbackThumbnail(url: url, maxEdge: 400)
                }
                if let cg = fallback?.image, item.thumbnail == nil { setThumbnail(item, cg) }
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
        item.supportsAIDenoise = await Renderer.shared.supportsAIDenoise(for: item.url)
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

    // MARK: background SDR fallback

    /// Tone-maps the current HDR previews to SDR with our own tone mapper, so the photo
    /// keeps its look while the app is inactive and EDR headroom is unavailable.
    func prepareInactiveSDR(_ items: [ImageItem]) {
        for item in items where item.params.hdr {
            let sources = [item.preview, item.fullResPreview].compactMap { $0 }
                .filter { s in !item.sdrFallback.contains { $0.source === s } }
            guard !sources.isEmpty else { continue }
            Task {
                for s in sources {
                    let src = Rendered(image: s)
                    let out = await Task.detached(priority: .userInitiated) {
                        Renderer.downscale(src.image, maxEdge: max(src.image.width, src.image.height))
                            .map { Rendered(image: $0) }
                    }.value
                    guard let out else { continue }
                    let live = [item.preview, item.fullResPreview].compactMap { $0 }
                    item.sdrFallback = item.sdrFallback.filter { f in live.contains { $0 === f.source } }
                        + [(source: s, sdr: out.image)]
                }
            }
        }
    }

    func clearInactiveSDR(_ items: [ImageItem]) {
        for item in items where !item.sdrFallback.isEmpty { item.sdrFallback = [] }
    }

    private var stageTokens: [UUID: Int] = [:]

    private func beginStage(_ item: ImageItem, _ text: String) -> Int {
        let token = (stageTokens[item.id] ?? 0) &+ 1
        stageTokens[item.id] = token
        item.renderStage = text
        return token
    }

    private func updateStage(_ item: ImageItem, token: Int, _ text: String) {
        guard stageTokens[item.id] == token else { return }
        item.renderStage = text
    }

    private func endStage(_ item: ImageItem, token: Int) {
        guard stageTokens[item.id] == token else { return }
        stageTokens[item.id] = token &+ 1
        item.renderStage = nil
    }

    func render(_ items: [ImageItem]) { items.forEach(request) }

    func request(_ item: ImageItem) {
        let id = item.id
        if inFlight.contains(id) { pending.insert(id); return }
        inFlight.insert(id)
        if item.preview == nil { item.state = .rendering(0.3) }
        Task {
            let token = beginStage(item, AppModel.isRAW(item.url) ? L("解析 RAW 参数…") : L("读取图片参数…"))
            await ensureDefaults(item)
            if item.preview == nil { item.state = .rendering(0.6) }
            var ok = true
            repeat {
                pending.remove(id)
                let sig = signature(for: item)
                if fullResSignatures[id] != sig {
                    item.fullResPreview = nil
                    fullResSignatures[id] = nil
                    if fullResOwner?.id == id { fullResTask?.cancel() }
                }
                let onStage: @Sendable (String) -> Void = { stage in
                    Task { @MainActor in self.updateStage(item, token: token, stage) }
                }
                if let r = await Renderer.shared.preview(url: item.url, params: sig.params, skip: sig.skip, sdrProof: sig.sdrProof, gainMapMask: sig.showGainMapMask, visualizeSpots: sig.visualizeSpots, maskOverlayID: sig.maskOverlayID, onStage: onStage) {
                    item.preview = r.image
                    item.previewSkip = sig.skip
                    item.histogram = r.histogram
                    if sig.skip.isEmpty && !sig.sdrProof && !sig.showGainMapMask && !sig.visualizeSpots && sig.maskOverlayID == nil,
                       let t = Renderer.downscale(r.image, maxEdge: 400) {
                        setThumbnail(item, t)
                        let tag = SettingsStore.hasPending(item)
                            ? SettingsStore.settingsTag(for: sig.params)
                            : SettingsStore.settingsTag(for: item.url)
                        ThumbnailStore.scheduleWrite(photoURL: item.url, image: t, tag: tag)
                    }
                } else {
                    ok = false
                }
            } while pending.contains(id)
            item.state = ok ? .ready : .failed(L("无法解码"))
            endStage(item, token: token)
            openLaunchGate()
            if ok, NSApp?.isActive == false { prepareInactiveSDR([item]) }
            // The unedited "before" image is only needed for compare, so it follows the preview.
            if ok, item.before == nil, let d = item.defaults {
                item.before = await Renderer.shared.preview(url: item.url, params: d, histogram: false)?.image
            }
            inFlight.remove(id)
            if pending.contains(id) { request(item); return }
            if isZoomed, fullResOwner?.id == id { scheduleFullRes(item, debounceMs: 250) }
            scheduleTemplates(item)
        }
    }

    // Style previews refresh after edits settle, so they never slow down a drag,
    // and only run while the Looks section is expanded.
    private var templateTasks: [UUID: Task<Void, Never>] = [:]
    private var templateParams: [UUID: Params] = [:]
    var templatesEnabled = false {
        didSet {
            guard templatesEnabled != oldValue else { return }
            if !templatesEnabled {
                templateTasks.values.forEach { $0.cancel() }
                templateTasks.removeAll()
            }
        }
    }

    func scheduleTemplates(_ item: ImageItem) {
        guard templatesEnabled else { return }
        if templateParams[item.id] == item.params, !item.templates.isEmpty { return }
        templateTasks[item.id]?.cancel()
        templateTasks[item.id] = Task(priority: .utility) {
            await waitForLaunchPreview()
            guard !Task.isCancelled, templatesEnabled else { return }
            await ensureDefaults(item)
            guard !Task.isCancelled, templatesEnabled else { return }
            try? await Task.sleep(for: .milliseconds(item.templates.isEmpty ? 0 : 400))
            guard !Task.isCancelled, templatesEnabled else { return }
            let params = item.params
            if templateParams[item.id] == params, !item.templates.isEmpty { return }
            let token = item.renderStage == nil ? beginStage(item, L("渲染调色模板…")) : nil
            defer { if let token { endStage(item, token: token) } }
            let t = await Renderer.shared.templates(url: item.url, params: params)
            guard !Task.isCancelled, templatesEnabled else { return }
            item.templates = t.images
            templateParams[item.id] = params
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
            let token = beginStage(item, L("加载全分辨率预览…"))
            defer {
                if fullResOwner?.id == item.id { item.fullResLoading = false }
                endStage(item, token: token)
            }
            let onStage: @Sendable (String) -> Void = { stage in
                Task { @MainActor in self.updateStage(item, token: token, stage) }
            }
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
                    maskOverlayID: latestSig.maskOverlayID, fullRes: true, onStage: onStage
                ), !Task.isCancelled, isZoomed, fullResOwner?.id == item.id, signature(for: item) == latestSig {
                    item.fullResPreview = r.image
                    fullResSignatures[item.id] = latestSig
                }
            }
        }
    }
}
