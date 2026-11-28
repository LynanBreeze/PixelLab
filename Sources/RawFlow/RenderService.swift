import AppKit

/// Main-actor scheduler. One render per image at a time; edits that arrive
/// during a render are coalesced into a single follow-up with the latest params.
@MainActor
final class RenderService {
    static let shared = RenderService()

    private var inFlight: Set<UUID> = []
    private var pending: Set<UUID> = []
    private var thumbs: Set<UUID> = []
    /// While an on-photo editor is open, previews leave out the steps it edits.
    var skip: RenderSkip = []

    func loadThumbnail(_ item: ImageItem) {
        guard item.thumbnail == nil, !thumbs.contains(item.id) else { return }
        thumbs.insert(item.id)
        let url = item.url
        Task {
            let r = await Task.detached(priority: .utility) { Renderer.thumbnail(url, maxEdge: 400) }.value
            if let cg = r?.image {
                item.thumbnail = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            thumbs.remove(item.id)
        }
    }

    func ensureDefaults(_ item: ImageItem) async {
        guard item.defaults == nil else { return }
        if let d = await Renderer.shared.defaults(for: item.url) {
            item.defaults = d
            item.params = d
        }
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
                if let r = await Renderer.shared.preview(url: item.url, params: item.params, skip: skip) {
                    item.preview = r.image
                    item.histogram = r.histogram
                } else {
                    ok = false
                }
            } while pending.contains(id)
            inFlight.remove(id)
            item.state = ok ? .ready : .failed("无法解码")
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
}
