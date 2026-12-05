import SwiftUI
import Observation
import UniformTypeIdentifiers

struct ChatTarget: Identifiable, Hashable {
    let id: UUID
    let name: String
}

struct ChatMessage: Identifiable {
    let id = UUID()
    let role: String   // "user" | "assistant"
    var text: String
    var targets: [ChatTarget] = []
}

struct LibraryScrollRequest: Equatable {
    let id: UUID
    let nonce = UUID()
}

@Observable
@MainActor
final class AppModel {
    var images: [ImageItem] = []
    var selection: Set<UUID> = [] {
        didSet {
            guard selection != oldValue else { return }
            RenderService.shared.activeSelectionIDs = selection
            selectedHealSpotID = nil
            selectedMaskID = nil
            syncMaskOverlay(rerender: false)
            if tab == .heal {
                switchTab(.exposure)
            }
            if templatesExpanded && !libraryCollapsed, let item = primarySelection {
                RenderService.shared.scheduleTemplates(item)
            }
        }
    }
    var libraryView: LibraryView = .grid

    var tab: ToolTab = .exposure
    var tabForward = true
    var panelCollapsed = false
    var libraryCollapsed = UserDefaults.standard.bool(forKey: "libraryCollapsed") {
        didSet {
            UserDefaults.standard.set(libraryCollapsed, forKey: "libraryCollapsed")
            syncTemplatesEnabled()
        }
    }
    /// Looks / template strip under the library; collapsed by default so look previews don't render until opened.
    var templatesExpanded = false {
        didSet { syncTemplatesEnabled() }
    }

    private func syncTemplatesEnabled() {
        let on = templatesExpanded && !libraryCollapsed
        RenderService.shared.templatesEnabled = on
        if on, let item = primarySelection {
            RenderService.shared.scheduleTemplates(item)
        }
    }

    enum TransformTool { case crop, perspective, straightenLine }
    var transformTool: TransformTool = .crop
    var transformEditing: Bool { tab == .transform && !panelCollapsed && selection.count == 1 }
    /// Crop handles are shown on the photo while the transform panel is open.
    var cropEditing: Bool { transformEditing && transformTool == .crop }
    var perspectiveEditing: Bool { transformEditing && transformTool == .perspective }
    var straightenLineEditing: Bool { transformEditing && transformTool == .straightenLine }
    /// Heal/dust-removal brush overlay is active while the heal panel is open on a single photo.
    var healEditing: Bool { tab == .heal && !panelCollapsed && selection.count == 1 }
    var healMode: HealMode = .heal
    var healRadius: Double = 0.018
    var healFeather: Double = 0.45
    var healOpacity: Double = 1.0
    var showHealPins = true
    var visualizeSpots = false
    var visualizeSpotsSensitivity: Double = 0.70
    var selectedHealSpotID: UUID?
    /// Lightroom-style local masking state.
    var maskEditing: Bool { tab == .mask && !panelCollapsed && selection.count == 1 }
    var selectedMaskID: UUID?
    var showMaskOverlay = true
    var maskBrushRadius: Double = 0.045
    var maskBrushFeather: Double = 0.55
    var maskBrushFlow: Double = 0.85
    var maskBrushErase = false
    var selectedMask: MaskLayer? {
        guard let id = selectedMaskID else { return nil }
        return primarySelection?.params.masks.first { $0.id == id }
    }
    var renderSkip: RenderSkip {
        transformEditing ? [.crop, .straighten] : []
    }

    /// Eyedropper mode; nil = off.
    var dropper: DropperMode?
    /// What the last eyedropper press picked, shown in the dropper bar.
    var dropperNote = ""
    var dropperGroup: DropperGroup? { dropper?.group }
    var dropperActive: Bool { dropper != nil && selection.count == 1 && !transformEditing }
    /// Shared with the editors so the eyedropper can switch them.
    var curveChannel: Channel = .rgb
    var selectiveSlot = 0

    func toggleDropper(_ g: DropperGroup) {
        setDropper(dropperGroup == g ? nil : g.modes[0])
    }

    func setDropper(_ m: DropperMode?) {
        dropper = m
        dropperNote = ""
        if case .curve(let c) = m { curveChannel = c }
    }

    func clearTextFocus() {
        if NSApp?.keyWindow?.firstResponder is NSText {
            NSApp?.keyWindow?.makeFirstResponder(nil)
        }
    }

    func selectAll() {
        clearTextFocus()
        selection = Set(visibleImages.map(\.id))
    }

    /// Rotates the selected photos by quarter turns; resets the crop like the panel buttons.
    func rotate(_ q: Int) {
        mutate { $0.quarterTurns += q; $0.crop = CGRect(x: 0, y: 0, width: 1, height: 1) }
    }

    func revertSelected() {
        for t in selectedItems {
            if let d = t.defaults { paste(d, to: [t], transform: true, title: L("恢复为原始设置")) }
        }
    }

    var canResetToOriginal: Bool {
        selectedItems.contains { item in
            guard let defaults = item.defaults else { return false }
            return item.params != defaults
        }
    }

    var canResetToLastSaved: Bool {
        selectedItems.contains { item in
            guard let opened = item.openedParams, let defaults = item.defaults else { return false }
            return opened != defaults && item.params != opened
        }
    }

    var canResetSelected: Bool {
        canResetToOriginal || canResetToLastSaved
    }

    func resetSelectedToOriginal() {
        let items = selectedItems.filter { item in
            guard let defaults = item.defaults else { return false }
            return item.params != defaults
        }
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        selectedHealSpotID = nil
        for item in items {
            if let defaults = item.defaults {
                item.params = defaults
                item.bypassedAdjustments.removeAll()
            }
        }
        commitHistory(items: items, before: before, coalesce: nil,
                      title: L("恢复为初始值"), icon: "arrow.counterclockwise")
        RenderService.shared.render(items)
    }

    func resetSelectedToLastSaved() {
        let items = selectedItems.filter { item in
            guard let opened = item.openedParams ?? item.defaults else { return false }
            return item.params != opened
        }
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        selectedHealSpotID = nil
        for item in items {
            if let opened = item.openedParams ?? item.defaults {
                item.params = opened
                item.bypassedAdjustments.removeAll()
            }
        }
        commitHistory(items: items, before: before, coalesce: nil,
                      title: L("恢复到上次修改"), icon: "arrow.counterclockwise")
        RenderService.shared.render(items)
    }

    /// Settings copied from the library context menu.
    var copiedParams: Params?

    var compareOn = false
    /// Non-destructive SDR tone-map soft-proofing for HDR photos.
    var sdrProof = false
    /// When true, the main viewer displays the grayscale Gain Map mask instead of composited HDR.
    var showGainMapMask = false
    var displayHeadroomEV: Double = 0
    var displayPotentialEV: Double = 0
    /// Incremented when returning from background so SwiftUI nudges EDR headroom.
    var edrRefreshTick = 0
    /// False while another app is frontmost; HDR previews switch to their SDR stand-in.
    var appActive = NSApp?.isActive ?? true
    var showInfo = UserDefaults.standard.bool(forKey: "overlay.info") {
        didSet { UserDefaults.standard.set(showInfo, forKey: "overlay.info") }
    }
    var showScopes = UserDefaults.standard.bool(forKey: "overlay.scopes") {
        didSet { UserDefaults.standard.set(showScopes, forKey: "overlay.scopes") }
    }
    var compareSplit = 0.5

    static let agentOpenByDefaultKey = "agent.openByDefault"
    static var agentOpenByDefault: Bool {
        get { UserDefaults.standard.object(forKey: agentOpenByDefaultKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: agentOpenByDefaultKey) }
    }

    var agentOpen = AppModel.agentOpenByDefault
    /// Whether an API is set up; refreshed when the settings change.
    var apiBound = Agent.loadSettings() != nil
    /// Active tab in the Settings window.
    var settingsTab: SettingsTab = .general
    /// Set by ChatBar / SideRail; SideRail opens the settings window and clears it.
    var settingsRequested = false
    func openSettings(_ tab: SettingsTab = .general) {
        settingsTab = tab
        settingsRequested = true
    }
    /// Opens the per-photo history popover on the side rail.
    var showHistory = false
    func refreshAPI() { apiBound = Agent.loadSettings() != nil }
    /// Set by the agent; SideRail opens the export window and clears it.
    var exportRequested = false
    var chatExpanded = false
    /// Temporary hint supplied by controls under the pointer.
    var templateHoverHint: String?
    private var templateHoverID: String?

    func setTemplateHover(_ id: String, hint: String) {
        templateHoverID = id
        templateHoverHint = hint
    }

    func clearTemplateHover(_ id: String) {
        guard templateHoverID == id else { return }
        templateHoverID = nil
        templateHoverHint = nil
    }
    var chat: [ChatMessage] = []
    var agentBusy = false
    var libraryScrollRequest: LibraryScrollRequest?
    var fullScreenPreview = false

    var exporting = false
    var exportProgress = 0.0
    var exportStatus = ""

    /// Photos the filter hides drop out of the selection, so edits never hit unseen images.
    var filter = LibraryFilter() {
        didSet {
            clearTextFocus()
            let visible = Set(visibleImages.map(\.id))
            selection = selection.intersection(visible)
            if selection.isEmpty, let first = visibleImages.first { selection = [first.id] }
            if visibleImages.isEmpty && fullScreenPreview { setFullScreenPreview(false) }
        }
    }
    /// The library after the filter; what the grid, ⌘A and ⇧-ranges use.
    var visibleImages: [ImageItem] { filter.isActive ? images.filter(filter.matches) : images }

    var selectedItems: [ImageItem] { images.filter { selection.contains($0.id) } }
    var primarySelection: ImageItem? { images.first { selection.contains($0.id) } }

    /// Folders imported in earlier sessions, reopened at launch.
    private var restored = false
    private var importedFolders: [URL] = []

    func restoreLibrary() {
        guard !restored else { return }
        restored = true
        for d in UserDefaults.standard.array(forKey: "library.folders") as? [Data] ?? [] {
            var stale = false
            guard let u = try? URL(resolvingBookmarkData: d, options: [.withoutUI], bookmarkDataIsStale: &stale),
                  FileManager.default.fileExists(atPath: u.path) else { continue }
            importFolder(u, remember: stale)
        }
        // Nothing to preview: let thumbnails and metadata load right away.
        if selection.isEmpty { RenderService.shared.openLaunchGate() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { SettingsStore.flush(self.images) }
                ThumbnailStore.flush()
            }
        }
    }

    private func rememberFolder(_ folder: URL) {
        var list = UserDefaults.standard.array(forKey: "library.folders") as? [Data] ?? []
        let paths = list.compactMap { d -> String? in
            var s = false
            return (try? URL(resolvingBookmarkData: d, options: [.withoutUI], bookmarkDataIsStale: &s))?.standardizedFileURL.path
        }
        if let i = paths.firstIndex(of: folder.standardizedFileURL.path), i < list.count { list.remove(at: i) }
        guard let d = try? folder.bookmarkData() else { return }
        list.append(d)
        UserDefaults.standard.set(list, forKey: "library.folders")
    }

    nonisolated static let rawExtensions: Set<String> = ["arw", "raw", "cr2", "cr3", "nef", "dng", "raf", "orf", "rw2"]
    nonisolated static let rasterExtensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "avif", "tif", "tiff", "webp", "exr"]
    nonisolated static let supportedExtensions: Set<String> = rawExtensions.union(rasterExtensions)

    nonisolated static func isRAW(_ url: URL) -> Bool {
        rawExtensions.contains(url.pathExtension.lowercased())
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = true; p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.allowedContentTypes = [.folder, .image, .rawImage]
            + Self.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        p.prompt = L("导入")
        if p.runModal() == .OK { importURLs(p.urls) }
    }

    func importURLs(_ urls: [URL], remember: Bool = true) {
        var files: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                importFolder(u, remember: remember)
            } else if Self.supportedExtensions.contains(u.pathExtension.lowercased()) {
                files.append(u)
            }
        }
        guard !files.isEmpty else { return }
        addImageFiles(files.sorted { $0.lastPathComponent < $1.lastPathComponent })
    }

    func importFolder(_ folder: URL, remember: Bool = true) {
        if remember { rememberFolder(folder) }
        let stdPath = folder.standardizedFileURL.path
        if !importedFolders.contains(where: { $0.standardizedFileURL.path == stdPath }) {
            importedFolders.append(folder)
        }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ))?
            .filter { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        addImageFiles(files)
    }

    /// Re-scans all imported folders for newly added photos and drops files removed from disk.
    func rescanLibrary() {
        var folders: [URL] = []
        var seen: Set<String> = []
        func appendFolder(_ u: URL) {
            var isDir: ObjCBool = false
            let path = u.standardizedFileURL.path
            guard !seen.contains(path),
                  FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
                  isDir.boolValue else { return }
            seen.insert(path)
            folders.append(u)
        }
        for u in importedFolders { appendFolder(u) }
        for d in UserDefaults.standard.array(forKey: "library.folders") as? [Data] ?? [] {
            var stale = false
            if let u = try? URL(resolvingBookmarkData: d, options: [.withoutUI], bookmarkDataIsStale: &stale) {
                appendFolder(u)
            }
        }
        images.removeAll { !FileManager.default.fileExists(atPath: $0.url.path) }
        for folder in folders { importFolder(folder, remember: false) }
        let validIDs = Set(images.map(\.id))
        selection = selection.intersection(validIDs)
        if selection.isEmpty, let first = visibleImages.first ?? images.first {
            selection = [first.id]
        }
    }

    private func addImageFiles(_ files: [URL]) {
        var existing = Set(images.map(\.url))
        var added: [ImageItem] = []
        for f in files where existing.insert(f).inserted {
            let item = ImageItem(url: f)
            images.append(item)
            added.append(item)
        }
        if !added.isEmpty {
            let work: [(item: ImageItem, url: URL)] = added.map { ($0, $0.url) }
            Task.detached(priority: .utility) {
                await RenderService.shared.waitForLaunchPreview()
                struct LoadedMeta: @unchecked Sendable {
                    let item: ImageItem
                    let marks: RatingStore.Marks
                    let hdr: Bool
                    let info: PhotoInfo
                }
                let maxConcurrency = 4
                let batchSize = 20
                var batch: [LoadedMeta] = []
                batch.reserveCapacity(batchSize)
                await withTaskGroup(of: LoadedMeta.self) { group in
                    var nextIndex = 0
                    func enqueueNext() {
                        guard nextIndex < work.count else { return }
                        let entry = work[nextIndex]
                        nextIndex += 1
                        group.addTask(priority: .utility) {
                            let (marks, hdr) = RatingStore.readSidecarAndHDR(entry.url)
                            let info = PhotoInfo.read(entry.url)
                            return LoadedMeta(item: entry.item, marks: marks, hdr: hdr, info: info)
                        }
                    }
                    for _ in 0..<min(maxConcurrency, work.count) { enqueueNext() }
                    for await res in group {
                        batch.append(res)
                        enqueueNext()
                        if batch.count >= batchSize {
                            let flush = batch
                            batch.removeAll(keepingCapacity: true)
                            await MainActor.run {
                                for r in flush {
                                    r.item.rating = r.marks.rating
                                    r.item.flag = r.marks.flag
                                    r.item.label = r.marks.label
                                    r.item.info = r.info
                                    r.item.cachedHDR = r.hdr
                                }
                            }
                        }
                    }
                }
                if !batch.isEmpty {
                    let flush = batch
                    await MainActor.run {
                        for r in flush {
                            r.item.rating = r.marks.rating
                            r.item.flag = r.marks.flag
                            r.item.label = r.marks.label
                            r.item.info = r.info
                            r.item.cachedHDR = r.hdr
                        }
                    }
                }
            }
        }
        if selection.isEmpty, let first = images.first { selection = [first.id] }
    }

    /// Last plain or ⌘ click; ⇧ extends the range from here.
    private var anchor: UUID?

    /// Finder rules: click selects one, ⌘ toggles one, ⇧ selects the range from
    /// the anchor (⌘⇧ adds that range to the current selection).
    func select(_ item: ImageItem, modifiers: NSEvent.ModifierFlags) {
        clearTextFocus()
        let cmd = modifiers.contains(.command), shift = modifiers.contains(.shift)
        let list = visibleImages
        if shift, let a = anchor, let i = list.firstIndex(where: { $0.id == a }),
           let j = list.firstIndex(where: { $0.id == item.id }) {
            let range = Set(list[min(i, j)...max(i, j)].map(\.id))
            selection = cmd ? selection.union(range) : range
            return
        }
        if cmd {
            if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
        } else {
            selection = [item.id]
        }
        anchor = item.id
    }

    func jumpTo(_ id: UUID) {
        guard let item = images.first(where: { $0.id == id }) else { return }
        if filter.isActive && !filter.matches(item) { filter = LibraryFilter() }
        clearTextFocus()
        selection = [item.id]
        anchor = item.id
        libraryScrollRequest = LibraryScrollRequest(id: item.id)
    }

    func jumpToAll(_ ids: [UUID]) {
        let items = images.filter { ids.contains($0.id) }
        guard let first = items.first else { return }
        if filter.isActive && items.contains(where: { !filter.matches($0) }) { filter = LibraryFilter() }
        clearTextFocus()
        selection = Set(items.map(\.id))
        anchor = first.id
        libraryScrollRequest = LibraryScrollRequest(id: first.id)
    }

    /// Steps forward (`+1`) or backward (`-1`) through `visibleImages`, clamping at bounds.
    func stepSelection(_ delta: Int) {
        let list = visibleImages
        guard !list.isEmpty else { return }
        let target: ImageItem
        if let cur = primarySelection, let idx = list.firstIndex(where: { $0.id == cur.id }) {
            let nextIdx = min(list.count - 1, max(0, idx + delta))
            target = list[nextIdx]
        } else {
            target = delta >= 0 ? list[0] : list[list.count - 1]
        }
        clearTextFocus()
        selection = [target.id]
        anchor = target.id
        libraryScrollRequest = LibraryScrollRequest(id: target.id)
    }

    func setFullScreenPreview(_ on: Bool) {
        if on {
            guard !visibleImages.isEmpty else { return }
            if selection.isEmpty, let first = visibleImages.first {
                selection = [first.id]
                anchor = first.id
            }
            clearTextFocus()
            fullScreenPreview = true
            FullScreenPreviewController.shared.open(model: self)
        } else {
            guard fullScreenPreview else { return }
            fullScreenPreview = false
            FullScreenPreviewController.shared.close()
        }
    }

    func toggleFullScreenPreview() {
        setFullScreenPreview(!fullScreenPreview)
    }

    func switchTab(_ t: ToolTab) {
        clearTextFocus()
        guard t != tab else { return }
        // Set the direction first so the outgoing panel picks it up too.
        tabForward = t.rawValue > tab.rawValue
        dropper = nil
        transformTool = .crop
        if compareOn { compareOn = false }
        if t != .gainMap && showGainMapMask { setShowGainMapMask(false) }
        if t != .heal && visualizeSpots { setVisualizeSpots(false) }
        if t == .mask {
            if selectedMaskID == nil {
                selectedMaskID = primarySelection?.params.masks.last?.id
            }
        }
        Task { @MainActor in
            withAnimation(.smooth(duration: 0.35)) { self.tab = t }
            self.syncMaskOverlay(rerender: true)
        }
    }

    /// Writes only this one parameter into every selected image.
    func set(_ key: WritableKeyPath<Params, Double>, _ v: Double) {
        mutate(coalesce: key) { $0[keyPath: key] = v }
    }

    /// Resets one parameter, each image back to its own as-shot value.
    func reset(_ key: WritableKeyPath<Params, Double>) {
        resetGroup { p, d in p[keyPath: key] = d[keyPath: key] }
    }

    /// Resets several parameters at once (one undo step). `apply` copies the
    /// wanted fields from each image's as-shot defaults into its params.
    func resetGroup(_ apply: (inout Params, Params) -> Void) {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        for i in items {
            let oldParams = i.params
            apply(&i.params, i.defaults ?? Params())
            if !oldParams.gainMap.isIdentity && i.params.gainMap == oldParams.gainMap
                && i.params.affectsGainMap(comparedTo: oldParams) {
                i.params.gainMap = GainMapParams()
            }
        }
        commitHistory(items: items, before: before, coalesce: nil)
        RenderService.shared.render(items)
    }

    func resetGroup(_ keys: [WritableKeyPath<Params, Double>]) {
        resetGroup { p, d in for k in keys { p[keyPath: k] = d[keyPath: k] } }
    }

    /// `coalesce`: successive changes to the same control within a short pause
    /// merge into a single undo step, so one slider drag undoes in one go.
    func mutate(coalesce: AnyHashable? = nil, title: String? = nil, icon: String? = nil, _ f: (inout Params) -> Void) {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        for i in items {
            let oldParams = i.params
            f(&i.params)
            if !oldParams.gainMap.isIdentity && i.params.gainMap == oldParams.gainMap
                && i.params.affectsGainMap(comparedTo: oldParams) {
                i.params.gainMap = GainMapParams()
            }
        }
        commitHistory(items: items, before: before, coalesce: coalesce, title: title, icon: icon)
        RenderService.shared.render(items)
    }

    /// Like `mutate`, but the closure also sees which image it is changing.
    func mutateEach(coalesce: AnyHashable? = nil, title: String? = nil, icon: String? = nil, _ f: (ImageItem, inout Params) -> Void) {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        for i in items {
            let oldParams = i.params
            f(i, &i.params)
            if !oldParams.gainMap.isIdentity && i.params.gainMap == oldParams.gainMap
                && i.params.affectsGainMap(comparedTo: oldParams) {
                i.params.gainMap = GainMapParams()
            }
        }
        commitHistory(items: items, before: before, coalesce: coalesce, title: title, icon: icon)
        RenderService.shared.render(items)
    }

    /// Adjusts only the Gain Map layer without triggering the main-layer auto-reset.
    func mutateGainMap(coalesce: AnyHashable? = nil, title: String? = nil, icon: String? = nil, _ f: (inout GainMapParams) -> Void) {
        let items = selectedItems
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        for i in items { f(&i.params.gainMap) }
        commitHistory(items: items, before: before, coalesce: coalesce, title: title, icon: icon)
        RenderService.shared.render(items)
    }

    func resetGainMap() {
        mutateGainMap { $0 = GainMapParams() }
    }

    // MARK: stars and flags

    /// Applies to every selected photo and writes each one's XMP sidecar asynchronously.
    func setRating(_ r: Int, for items: [ImageItem]? = nil) {
        let list = items ?? selectedItems
        for i in list {
            i.rating = i.rating == r && list.count == 1 ? 0 : r
            RatingStore.writeAsync(i.url, rating: i.rating, flag: i.flag, label: i.label)
        }
    }

    func setFlag(_ f: Flag, for items: [ImageItem]? = nil) {
        for i in items ?? selectedItems {
            i.flag = f
            RatingStore.writeAsync(i.url, rating: i.rating, flag: i.flag, label: i.label)
        }
    }

    /// Same label again on a single photo clears it, like the stars.
    func setLabel(_ l: ColorLabel, for items: [ImageItem]? = nil) {
        let list = items ?? selectedItems
        for i in list {
            i.label = i.label == l && list.count == 1 ? .none : l
            RatingStore.writeAsync(i.url, rating: i.rating, flag: i.flag, label: i.label)
        }
    }

    func refreshDisplayEDR() {
        let edr = DisplayEDR.headroomEV()
        displayHeadroomEV = edr.current
        displayPotentialEV = edr.potential
    }

    func toggleSDRProof() {
        sdrProof.toggle()
        RenderService.shared.sdrProof = sdrProof
        RenderService.shared.render(selectedItems)
    }

    func setSDRProof(_ on: Bool) {
        guard sdrProof != on else { return }
        sdrProof = on
        RenderService.shared.sdrProof = on
        RenderService.shared.render(selectedItems)
    }

    func setShowGainMapMask(_ on: Bool) {
        guard showGainMapMask != on else { return }
        showGainMapMask = on
        RenderService.shared.showGainMapMask = on
        RenderService.shared.render(selectedItems)
    }

    func setVisualizeSpots(_ on: Bool) {
        guard visualizeSpots != on else { return }
        visualizeSpots = on
        RenderService.shared.visualizeSpots = on
        RenderService.shared.visualizeSpotsSensitivity = visualizeSpotsSensitivity
        RenderService.shared.render(selectedItems)
    }

    func setVisualizeSpotsSensitivity(_ value: Double) {
        let clamped = min(1.0, max(0.0, value))
        guard abs(visualizeSpotsSensitivity - clamped) > 1e-4 else { return }
        visualizeSpotsSensitivity = clamped
        RenderService.shared.visualizeSpotsSensitivity = clamped
        if visualizeSpots {
            RenderService.shared.render(selectedItems)
        }
    }

    func deleteSelectedHealSpot() {
        guard let id = selectedHealSpotID else { return }
        mutate { $0.healSpots.removeAll { $0.id == id } }
        selectedHealSpotID = primarySelection?.params.healSpots.last?.id
    }

    // MARK: - Masking

    func syncMaskOverlay(rerender: Bool = true) {
        let nextID: UUID? = (tab == .mask && showMaskOverlay) ? selectedMaskID : nil
        guard RenderService.shared.maskOverlayID != nextID else { return }
        RenderService.shared.maskOverlayID = nextID
        if rerender { RenderService.shared.render(selectedItems) }
    }

    func toggleMaskOverlay() {
        showMaskOverlay.toggle()
        syncMaskOverlay(rerender: true)
    }

    func selectMask(_ id: UUID?) {
        selectedMaskID = id
        syncMaskOverlay(rerender: true)
    }

    func addMask(_ kind: MaskKind) {
        guard let item = primarySelection else { return }
        let count = item.params.masks.filter { $0.kind == kind }.count + 1
        let layer = MaskLayer.make(kind, index: count)
        selectedMaskID = layer.id
        if tab == .mask && showMaskOverlay {
            RenderService.shared.maskOverlayID = layer.id
        }
        mutate { $0.masks.append(layer) }
    }

    func deleteMask(_ id: UUID) {
        mutate { $0.masks.removeAll { $0.id == id } }
        if selectedMaskID == id {
            selectedMaskID = primarySelection?.params.masks.last?.id
            syncMaskOverlay(rerender: true)
        }
    }

    func deleteSelectedMask() {
        guard let id = selectedMaskID else { return }
        deleteMask(id)
    }

    func mutateSelectedMask(record shouldRecord: Bool = true, coalesce: AnyHashable? = nil,
                            _ f: @escaping (inout MaskLayer) -> Void) {
        guard let id = selectedMaskID else { return }
        if shouldRecord {
            mutate(coalesce: coalesce) { p in
                if let idx = p.masks.firstIndex(where: { $0.id == id }) {
                    f(&p.masks[idx])
                }
            }
        } else {
            for item in selectedItems {
                if let idx = item.params.masks.firstIndex(where: { $0.id == id }) {
                    f(&item.params.masks[idx])
                }
            }
            RenderService.shared.render(selectedItems)
        }
    }

    /// Lightroom keys: 0–5 stars, 6–9 colour labels, P pick, X / Delete / ⌘⌫ reject,
    /// U unflag. Ignored while typing.
    private var keyMonitor: Any?
    private var screenObservers: [NSObjectProtocol] = []
    func installKeys() {
        refreshDisplayEDR()
        if screenObservers.isEmpty {
            let nc = NotificationCenter.default
            screenObservers = [
                nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshDisplayEDR() }
                },
                nc.addObserver(forName: NSWindow.didChangeScreenNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshDisplayEDR() }
                },
                nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.appActive = true
                        RenderService.shared.clearInactiveSDR(self.images)
                        self.refreshDisplayEDR()
                        if self.selectedItems.contains(where: \.params.hdr) {
                            self.edrRefreshTick &+= 1
                        }
                    }
                },
                nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.appActive = false
                        RenderService.shared.prepareInactiveSDR(self.selectedItems)
                    }
                },
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshDisplayEDR() }
                },
            ]
        }
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self,
                  let keyWin = NSApp?.keyWindow,
                  !(keyWin is NSPanel),
                  keyWin.identifier?.rawValue != "export",
                  keyWin.identifier?.rawValue != "settings",
                  !(keyWin.firstResponder is NSText)
            else { return e }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if mods.isEmpty {
                switch e.keyCode {
                case 53 where self.fullScreenPreview:   // Esc
                    self.setFullScreenPreview(false); return nil
                case 53 where self.straightenLineEditing: // Esc
                    self.transformTool = .crop; return nil
                case 49 where !self.visibleImages.isEmpty: // Space
                    self.toggleFullScreenPreview(); return nil
                case 126 where !self.visibleImages.isEmpty: // ↑
                    self.stepSelection(-1); return nil
                case 125 where !self.visibleImages.isEmpty: // ↓
                    self.stepSelection(1); return nil
                case 123 where self.fullScreenPreview:  // ←
                    self.stepSelection(-1); return nil
                case 124 where self.fullScreenPreview:  // →
                    self.stepSelection(1); return nil
                default: break
                }
            }
            guard !self.selection.isEmpty else { return e }
            // Backspace (51) or forward delete (117), alone or with ⌘.
            if (e.keyCode == 51 || e.keyCode == 117), mods.isEmpty || mods == .command {
                self.setFlag(.reject); return nil
            }
            guard !e.modifierFlags.contains(.command), !e.modifierFlags.contains(.control),
                  let c = e.charactersIgnoringModifiers?.lowercased() else { return e }
            if let n = Int(c), (0...5).contains(n) { self.setRating(n); return nil }
            if let n = Int(c), let l = ColorLabel.forDigit(n) { self.setLabel(l); return nil }
            switch c {
            case "p": self.setFlag(.pick)
            case "x": self.setFlag(.reject)
            case "u": self.setFlag(.none)
            default: return e
            }
            return nil
        }
    }

    // MARK: copy / paste / sync

    /// Right-clicking an image inside the selection acts on the selection;
    /// outside it, on that image alone (like Finder).
    func targets(for item: ImageItem) -> [ImageItem] {
        selection.contains(item.id) ? selectedItems : [item]
    }

    func copySettings(_ item: ImageItem) { copiedParams = item.params }

    /// Writes `src` into each image. Crop, rotation and perspective belong to
    /// one frame, so they are kept unless `transform` is set.
    func paste(_ src: Params, to items: [ImageItem], transform: Bool, title: String? = nil) {
        let items = items
        guard !items.isEmpty else { return }
        let before = snapshot(items)
        for i in items {
            var p = src
            if !transform {
                p.quarterTurns = i.params.quarterTurns
                p.flipH = i.params.flipH
                p.straighten = i.params.straighten
                p.guides = i.params.guides
                p.crop = i.params.crop
                p.aspect = i.params.aspect
            }
            i.params = p
        }
        commitHistory(items: items, before: before, coalesce: nil,
                      title: title ?? (transform ? L("粘贴全部设置") : L("粘贴设置")),
                      icon: "doc.on.clipboard")
        RenderService.shared.render(items)
    }

    func mutateItem(_ item: ImageItem, _ f: (inout Params) -> Void) {
        let saved = selection
        selection = [item.id]
        mutate(f)
        selection = saved
    }

    /// Largest crop of this aspect ratio, centered on the current crop.
    func applyAspect(_ id: String, imageSize: CGSize) {
        mutate { p in
            p.aspect = id
            guard let r = CropAspect.ratio(id, imageSize: imageSize) else { return }
            p.crop = Self.fit(ratio: r, around: p.crop, imageSize: imageSize)
        }
    }

    func flipAspect(imageSize: CGSize) {
        guard let a = primarySelection?.params.aspect, a != "free", a != "1:1" else { return }
        applyAspect(a.hasSuffix("|v") ? String(a.dropLast(2)) : a + "|v", imageSize: imageSize)
    }

    static func fit(ratio r: Double, around c: CGRect, imageSize s: CGSize) -> CGRect {
        let iw = max(1, s.width), ih = max(1, s.height)
        // Normalized width/height that give pixel aspect r, as large as fits.
        var w = 1.0, h = iw / (r * ih)
        if h > 1 { h = 1; w = r * ih / iw }
        let cx = min(1 - w / 2, max(w / 2, c.midX)), cy = min(1 - h / 2, max(h / 2, c.midY))
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    // MARK: history / undo / redo

    typealias Snapshot = [UUID: Params]
    private var lastCoalesceKey: AnyHashable?
    private var lastCoalesceTime = Date.distantPast
    private var lastCoalesceItems: Set<UUID> = []
    private var lastCoalesceExplicitTitle: String?
    private var lastCoalesceExplicitIcon: String?

    var canUndo: Bool { selectedItems.contains { $0.canUndo } }
    var canRedo: Bool { selectedItems.contains { $0.canRedo } }

    func snapshot(_ items: [ImageItem]) -> Snapshot {
        Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.params) })
    }

    /// Commits a batch of external mutations (e.g. from AI Agent) into each changed photo's history.
    func recordExternalEdit(items: [ImageItem], before: Snapshot, title: String, icon: String) {
        commitHistory(items: items, before: before, coalesce: nil, title: title, icon: icon)
    }

    private func commitHistory(
        items: [ImageItem],
        before: Snapshot,
        coalesce: AnyHashable?,
        title: String? = nil,
        icon: String? = nil
    ) {
        let now = Date()
        let itemIDs = Set(items.map(\.id))
        let shouldCoalesce = coalesce != nil
            && coalesce == lastCoalesceKey
            && itemIDs == lastCoalesceItems
            && now.timeIntervalSince(lastCoalesceTime) < 0.8

        var recordedAny = false
        for item in items {
            guard let oldParams = before[item.id] else { continue }
            if !shouldCoalesce && item.params == oldParams { continue }
            recordedAny = true

            if item.history.isEmpty {
                let hasSaved = item.openedParams != nil && item.defaults != nil && item.openedParams != item.defaults
                item.history = [HistoryEntry(
                    title: hasSaved ? L("打开时的状态") : L("初始状态"),
                    detail: nil,
                    icon: "photo",
                    timestamp: now,
                    params: oldParams,
                    isBaseline: true
                )]
                item.historyIndex = 0
            }

            if shouldCoalesce && item.historyIndex > 0 && item.historyIndex < item.history.count {
                let prevParams = item.history[item.historyIndex - 1].params
                let desc = HistoryDescriber.describe(from: prevParams, to: item.params)
                item.history[item.historyIndex].title = title ?? lastCoalesceExplicitTitle ?? desc.title
                item.history[item.historyIndex].detail = desc.detail
                item.history[item.historyIndex].icon = icon ?? lastCoalesceExplicitIcon ?? desc.icon
                item.history[item.historyIndex].timestamp = now
                item.history[item.historyIndex].params = item.params
            } else {
                if item.historyIndex < item.history.count - 1 {
                    item.history.removeSubrange((item.historyIndex + 1)..<item.history.count)
                }
                let desc = HistoryDescriber.describe(from: oldParams, to: item.params)
                let entry = HistoryEntry(
                    title: title ?? desc.title,
                    detail: desc.detail,
                    icon: icon ?? desc.icon,
                    timestamp: now,
                    params: item.params
                )
                item.history.append(entry)
                item.historyIndex = item.history.count - 1
                // Keep index 0 baseline + latest 200 steps.
                if item.history.count > 201 {
                    item.history.remove(at: 1)
                    item.historyIndex = max(0, item.historyIndex - 1)
                }
            }
        }

        if recordedAny {
            lastCoalesceKey = coalesce
            lastCoalesceTime = now
            lastCoalesceItems = itemIDs
            lastCoalesceExplicitTitle = title
            lastCoalesceExplicitIcon = icon
        }
    }

    private func syncOverlaySelectionAfterRestore() {
        if let healID = selectedHealSpotID,
           primarySelection?.params.healSpots.contains(where: { $0.id == healID }) != true {
            selectedHealSpotID = nil
        }
        if let maskID = selectedMaskID,
           primarySelection?.params.masks.contains(where: { $0.id == maskID }) != true {
            selectedMaskID = primarySelection?.params.masks.last?.id
            syncMaskOverlay(rerender: false)
        }
    }

    func undo() {
        var changed: [ImageItem] = []
        for item in selectedItems where item.canUndo {
            item.historyIndex -= 1
            item.params = item.history[item.historyIndex].params
            item.bypassedAdjustments.removeAll()
            changed.append(item)
        }
        guard !changed.isEmpty else { return }
        lastCoalesceKey = nil
        syncOverlaySelectionAfterRestore()
        RenderService.shared.render(changed)
    }

    func redo() {
        var changed: [ImageItem] = []
        for item in selectedItems where item.canRedo {
            item.historyIndex += 1
            item.params = item.history[item.historyIndex].params
            item.bypassedAdjustments.removeAll()
            changed.append(item)
        }
        guard !changed.isEmpty else { return }
        lastCoalesceKey = nil
        syncOverlaySelectionAfterRestore()
        RenderService.shared.render(changed)
    }

    func jumpToHistory(_ index: Int, for item: ImageItem) {
        guard item.history.indices.contains(index), index != item.historyIndex else { return }
        item.historyIndex = index
        item.params = item.history[index].params
        item.bypassedAdjustments.removeAll()
        lastCoalesceKey = nil
        syncOverlaySelectionAfterRestore()
        RenderService.shared.render([item])
    }

    func toggleAdjustmentBypass(_ key: AdjustmentKey, for item: ImageItem) {
        if item.bypassedAdjustments.contains(key) {
            item.bypassedAdjustments.remove(key)
        } else {
            item.bypassedAdjustments.insert(key)
        }
        RenderService.shared.render([item])
    }

    func setAllAdjustmentsBypassed(_ bypassed: Bool, for item: ImageItem) {
        if bypassed {
            item.bypassedAdjustments = Set(item.activeAdjustments.map(\.key))
        } else {
            item.bypassedAdjustments.removeAll()
        }
        RenderService.shared.render([item])
    }

    func resetSingleAdjustment(_ adjustment: ActiveAdjustmentItem, for item: ImageItem) {
        let before = snapshot([item])
        let base = item.defaults ?? Params()
        ActiveAdjustment.resetSingle(adjustment.key, in: &item.params, to: base)
        item.bypassedAdjustments.remove(adjustment.key)
        commitHistory(
            items: [item],
            before: before,
            coalesce: nil,
            title: L("还原 %@", adjustment.title),
            icon: adjustment.icon
        )
        syncOverlaySelectionAfterRestore()
        RenderService.shared.render([item])
    }

    func clearHistory(for item: ImageItem) {
        item.history = [HistoryEntry(
            title: L("当前状态"),
            detail: nil,
            icon: "photo",
            timestamp: Date(),
            params: item.params,
            isBaseline: true
        )]
        item.historyIndex = 0
        lastCoalesceKey = nil
    }

    /// Renders full-size files for the given images into `folder`.
    func renderExports(_ items: [ImageItem], options: ExportOptions, to folder: URL) async -> [URL] {
        exporting = true
        exportProgress = 0
        var out: [URL] = []
        for (n, item) in items.enumerated() {
            await RenderService.shared.ensureDefaults(item)
            let baseStatus = L("正在处理 %d/%d · %@", n + 1, items.count, item.name)
            exportStatus = baseStatus
            let onStage: @Sendable (String) -> Void = { [weak self] stage in
                Task { @MainActor in
                    guard let self, self.exporting else { return }
                    self.exportStatus = "\(baseStatus) · \(stage)"
                }
            }
            if let u = await Renderer.shared.export(url: item.url, params: item.params, folder: folder, options: options, onStage: onStage) {
                out.append(u)
            }
            exportProgress = Double(n + 1) / Double(items.count)
        }
        exporting = false
        exportStatus = out.count == items.count ? "" : L("%d 张处理失败", items.count - out.count)
        return out
    }
}
