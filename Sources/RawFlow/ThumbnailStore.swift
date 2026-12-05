import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Hidden per-photo SDR JPEG thumbnail cache (`".<filename>.plthumb"` beside the photo).
/// Binary layout: `"PLTH"` (4B) + version `1` (1B) + tag length (1B) + tag UTF-8 + JPEG bytes.
enum ThumbnailStore {
    private static let magic: [UInt8] = [0x50, 0x4C, 0x54, 0x48, 0x03] // "PLTH" + v3

    nonisolated static func url(for photo: URL) -> URL {
        photo.deletingLastPathComponent()
            .appendingPathComponent(".\(photo.lastPathComponent).plthumb")
    }

    /// Reads the cached SDR thumbnail if it exists, is at least as new as the photo,
    /// and matches `expectedTag`.
    nonisolated static func read(for photo: URL, expectedTag: String) -> CGImage? {
        let thumbURL = url(for: photo)
        guard FileManager.default.fileExists(atPath: thumbURL.path) else { return nil }
        if let photoDate = try? photo.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           let thumbDate = try? thumbURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           thumbDate < photoDate {
            return nil
        }
        guard let raw = try? Data(contentsOf: thumbURL),
              raw.count > magic.count + 1,
              raw.prefix(magic.count).elementsEqual(magic) else {
            return nil
        }
        let tagLen = Int(raw[magic.count])
        let jpegStart = magic.count + 1 + tagLen
        guard raw.count > jpegStart else { return nil }
        let tagData = raw[(magic.count + 1)..<jpegStart]
        guard String(data: tagData, encoding: .utf8) == expectedTag else { return nil }
        let jpeg = raw[jpegStart...]
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// Atomically writes an opaque 8-bit SDR JPEG thumbnail with the given edit tag.
    nonisolated static func write(photoURL: URL, image: CGImage, tag: String) {
        let sdr = opaqueSDR(Renderer.ensureSDR(image))
        let jpeg = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.85]
        CGImageDestinationAddImage(dest, sdr, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        let tagBytes = Data(tag.utf8).prefix(255)
        var out = Data(capacity: magic.count + 1 + tagBytes.count + jpeg.length)
        out.append(contentsOf: magic)
        out.append(UInt8(tagBytes.count))
        out.append(tagBytes)
        out.append(jpeg as Data)
        try? out.write(to: url(for: photoURL), options: .atomic)
    }

    /// Strips any alpha channel over a black background so JPEG encoding never composites
    /// semi-transparent Core Image / lens-warp edges onto white.
    private nonisolated static func opaqueSDR(_ cg: CGImage) -> CGImage {
        let a = cg.alphaInfo
        guard a != .none && a != .noneSkipFirst && a != .noneSkipLast else { return cg }
        let w = cg.width, h = cg.height
        let space = cg.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return cg }
        c.setFillColor(CGColor(gray: 0, alpha: 1))
        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
        c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage() ?? cg
    }

    // MARK: debounced writes for interactive editing

    @MainActor private static var pending: [URL: (task: Task<Void, Never>, image: CGImage, tag: String)] = [:]

    /// Writes about 0.8s after the last render so slider drags hit disk once.
    @MainActor static func scheduleWrite(photoURL: URL, image: CGImage, tag: String) {
        pending[photoURL]?.task.cancel()
        let wrapped = Rendered(image: image)
        let task = Task {
            try? await Task.sleep(for: .milliseconds(800))
            if Task.isCancelled { return }
            pending[photoURL] = nil
            await Task.detached(priority: .utility) {
                write(photoURL: photoURL, image: wrapped.image, tag: tag)
            }.value
        }
        pending[photoURL] = (task, image, tag)
    }

    /// Synchronously writes all pending thumbnails (e.g. on app termination).
    @MainActor static func flush() {
        let items = pending
        pending.removeAll()
        for (photoURL, entry) in items {
            entry.task.cancel()
            write(photoURL: photoURL, image: entry.image, tag: entry.tag)
        }
    }
}
