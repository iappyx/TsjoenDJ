import AppKit
import SwiftUI
import TsjoenCore
import TsjoenDesign
import TsjoenRender

/// Cover images, read from the files on a background thread and kept in memory.
@MainActor
final class Artwork {
    static let shared = Artwork()
    private let cache = NSCache<NSString, NSImage>()
    private var drawn: Set<String> = []

    /// Whether the file has no picture of its own. Known once the image is loaded.
    func isDrawn(_ path: String) -> Bool { drawn.contains(path) }

    /// Already loaded image, for lists that scroll.
    func cached(_ path: String) -> NSImage? { cache.object(forKey: path as NSString) }

    func image(for path: String) async -> NSImage? {
        if let hit = cached(path) { return hit }
        let own = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let data = artwork(path: path), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }.value
        if own == nil { drawn.insert(path) } else { drawn.remove(path) }
        guard let cg = own ?? Cover.make(for: path) else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}
