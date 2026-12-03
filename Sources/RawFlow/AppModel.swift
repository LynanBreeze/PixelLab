import SwiftUI
import Observation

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
            selectedHealSpotID = nil
            selectedMaskID = nil
            syncMaskOverlay(rerender: false)
            if tab == .heal {
                switchTab(.exposure)
            }
        }
    }
    var libraryView: LibraryView = .grid

    var tab: ToolTab = .exposure
    var tabForward = true
    var panelCollapsed = false
    var libraryCollapsed = UserDefaults.standard.bool(forKey: "libraryCollapsed") {
        didSet { UserDefaults.standard.set(libraryCollapsed, forKey: "libraryCollapsed") }
    }

    enum TransformTool { case crop, perspective }
    var transformTool: TransformTool = .crop
    var transformEditing: Bool { tab == .transform && !panelCollapsed && selection.count == 1 }
    /// Crop handles are shown on the photo while the transform panel is open.
    var cropEditing: Bool { transformEditing && transformTool == .crop }
    var perspectiveEditing: Bool { transformEditing && transformTool == .perspective }
    /// Heal/dust-removal brush overlay is active while the heal panel is open on a single photo.
    var healEditing: Bool { tab == .heal && !panelCollapsed && selection.count == 1 }
    var healMode: HealMode = .heal
    var healRadius: Double = 0.018
    var healFeather: Double = 0.45
    var healOpacity: Double = 1.0
    var showHealPins = true
    var visualizeSpots = false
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
        perspectiveEditing ? [.crop, .straighten] : cropEditing ? [.crop] : []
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
            if let d = t.defaults { paste(d, to: [t], transform: true) }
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
        record(nil, items: items)
        selectedHealSpotID = nil
        for item in items {
            if let defaults = item.defaults {
                item.params = defaults
            }
        }
        RenderService.shared.render(items)
    }

    func resetSelectedToLastSaved() {
        let items = selectedItems.filter { item in
            guard let opened = item.openedParams ?? item.defaults else { return false }
            return item.params != opened
        }
        guard !items.isEmpty else { return }
        record(nil, items: items)
        selectedHealSpotID = nil
        for item in items {
            if let opened = item.openedParams ?? item.defaults {
                item.params = opened
            }
        }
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
    var showInfo = UserDefaults.standard.bool(forKey: "overlay.info") {
        didSet { UserDefaults.standard.set(showInfo, forKey: "overlay.info") }
    }
    var showScopes = UserDefaults.standard.bool(forKey: "overlay.scopes") {
        didSet { UserDefaults.standard.set(showScopes, forKey: "overlay.scopes") }
    }
    var compareSplit = 0.5

    var agentOpen = true
    /// Whether an API is set up; refreshed when the settings change.
    var apiBound = Agent.loadSettings() != nil
    /// Opens the API settings popover on the side rail.
    var showAPISettings = false {
        didSet { if !showAPISettings { refreshAPI() } }
    }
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

    func restoreLibrary() {
        guard !restored else { return }
        restored = true
        for d in UserDefaults.standard.array(forKey: "library.folders") as? [Data] ?? [] {
            var stale = false
            guard let u = try? URL(resolvingBookmarkData: d, options: [.withoutUI], bookmarkDataIsStale: &stale),
                  FileManager.default.fileExists(atPath: u.path) else { continue }
            importFolder(u, remember: stale)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { SettingsStore.flush(self.images) } }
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

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true
        p.allowsMultipleSelection = true
        p.prompt = L("导入")
        if p.runModal() == .OK { p.urls.forEach { importFolder($0) } }
    }

    func importFolder(_ folder: URL, remember: Bool = true) {
        if remember { rememberFolder(folder) }
        let exts: Set<String> = ["arw", "raw", "cr2", "cr3", "nef", "dng", "raf", "orf", "rw2"]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .filter { exts.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []
        var added: [ImageItem] = []
        for f in files where !images.contains(where: { $0.url == f }) {
            let item = ImageItem(url: f)
            images.append(item)
            added.append(item)
        }
        Task.detached(priority: .utility) {
            for item in added {
                let m = RatingStore.read(item.url)
                let info = PhotoInfo.read(item.url)
                await MainActor.run { item.rating = m.rating; item.flag = m.flag; item.label = m.label; item.info = info }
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
        record(nil)
        for i in selectedItems {
            let oldGain = i.params.gainMap
            apply(&i.params, i.defaults ?? Params())
            if !oldGain.isIdentity && i.params.gainMap == oldGain {
                i.params.gainMap = GainMapParams()
            }
        }
        RenderService.shared.render(selectedItems)
    }

    func resetGroup(_ keys: [WritableKeyPath<Params, Double>]) {
        resetGroup { p, d in for k in keys { p[keyPath: k] = d[keyPath: k] } }
    }

    /// `coalesce`: successive changes to the same control within a short pause
    /// merge into a single undo step, so one slider drag undoes in one go.
    func mutate(coalesce: AnyHashable? = nil, _ f: (inout Params) -> Void) {
        record(coalesce)
        for i in selectedItems {
            let oldGain = i.params.gainMap
            f(&i.params)
            if !oldGain.isIdentity && i.params.gainMap == oldGain {
                i.params.gainMap = GainMapParams()
            }
        }
        RenderService.shared.render(selectedItems)
    }

    /// Like `mutate`, but the closure also sees which image it is changing.
    func mutateEach(coalesce: AnyHashable? = nil, _ f: (ImageItem, inout Params) -> Void) {
        record(coalesce)
        for i in selectedItems {
            let oldGain = i.params.gainMap
            f(i, &i.params)
            if !oldGain.isIdentity && i.params.gainMap == oldGain {
                i.params.gainMap = GainMapParams()
            }
        }
        RenderService.shared.render(selectedItems)
    }

    /// Adjusts only the Gain Map layer without triggering the main-layer auto-reset.
    func mutateGainMap(coalesce: AnyHashable? = nil, _ f: (inout GainMapParams) -> Void) {
        record(coalesce)
        for i in selectedItems { f(&i.params.gainMap) }
        RenderService.shared.render(selectedItems)
    }

    func resetGainMap() {
        mutateGainMap { $0 = GainMapParams() }
    }

    // MARK: stars and flags

    /// Applies to every selected photo and writes each one's XMP sidecar.
    func setRating(_ r: Int, for items: [ImageItem]? = nil) {
        for i in items ?? selectedItems {
            i.rating = i.rating == r && (items ?? selectedItems).count == 1 ? 0 : r
            RatingStore.write(i.url, rating: i.rating, flag: i.flag, label: i.label)
        }
    }

    func setFlag(_ f: Flag, for items: [ImageItem]? = nil) {
        for i in items ?? selectedItems {
            i.flag = f
            RatingStore.write(i.url, rating: i.rating, flag: i.flag, label: i.label)
        }
    }

    /// Same label again on a single photo clears it, like the stars.
    func setLabel(_ l: ColorLabel, for items: [ImageItem]? = nil) {
        let list = items ?? selectedItems
        for i in list {
            i.label = i.label == l && list.count == 1 ? .none : l
            RatingStore.write(i.url, rating: i.rating, flag: i.flag, label: i.label)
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
        RenderService.shared.render(selectedItems)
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
                        self.refreshDisplayEDR()
                        if self.selectedItems.contains(where: \.params.hdr) {
                            self.edrRefreshTick &+= 1
                        }
                    }
                },
                nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refreshDisplayEDR() }
                },
            ]
        }
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, !self.showAPISettings,
                  let keyWin = NSApp?.keyWindow,
                  !(keyWin is NSPanel),
                  keyWin.identifier?.rawValue != "export",
                  !(keyWin.firstResponder is NSText)
            else { return e }
            let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
            if mods.isEmpty {
                switch e.keyCode {
                case 53 where self.fullScreenPreview:   // Esc
                    self.setFullScreenPreview(false); return nil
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
    func paste(_ src: Params, to items: [ImageItem], transform: Bool) {
        let items = items
        guard !items.isEmpty else { return }
        record(nil, items: items)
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

    // MARK: undo / redo

    private typealias Snapshot = [UUID: Params]
    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var lastKey: AnyHashable?
    private var lastTime = Date.distantPast
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// One undo step covering every photo, for multi-step agent replies.
    func checkpoint() { record(nil, items: images) }

    private func snapshot(_ items: [ImageItem]) -> Snapshot {
        Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.params) })
    }

    private func record(_ key: AnyHashable?, items: [ImageItem]? = nil) {
        let now = Date()
        defer { lastKey = key; lastTime = now }
        if let key, key == lastKey, now.timeIntervalSince(lastTime) < 0.8 { return }
        undoStack.append(snapshot(items ?? selectedItems))
        if undoStack.count > 200 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    private func restore(_ s: Snapshot) -> Snapshot {
        let items = images.filter { s[$0.id] != nil }
        let current = snapshot(items)
        for i in items { i.params = s[i.id]! }
        RenderService.shared.render(items)
        lastKey = nil
        return current
    }

    func undo() {
        guard let s = undoStack.popLast() else { return }
        redoStack.append(restore(s))
    }

    func redo() {
        guard let s = redoStack.popLast() else { return }
        undoStack.append(restore(s))
    }

    /// Renders full-size files for the given images into `folder`.
    func renderExports(_ items: [ImageItem], options: ExportOptions, to folder: URL) async -> [URL] {
        exporting = true
        exportProgress = 0
        var out: [URL] = []
        for (n, item) in items.enumerated() {
            await RenderService.shared.ensureDefaults(item)
            exportStatus = L("正在处理 %d/%d · %@", n + 1, items.count, item.name)
            if let u = await Renderer.shared.export(url: item.url, params: item.params, folder: folder, options: options) {
                out.append(u)
            }
            exportProgress = Double(n + 1) / Double(items.count)
        }
        exporting = false
        exportStatus = out.count == items.count ? "" : L("%d 张处理失败", items.count - out.count)
        return out
    }
}
