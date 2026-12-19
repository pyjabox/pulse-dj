import AppKit
import AVFoundation
import Foundation
import PulseCore

struct TrackMeta: Codable, Sendable, Hashable {
    var title: String
    var artist: String
    var album: String?
    var genre: String?
    var hasCover: Bool
}

/// Tags + cover thumbnails, read once with AVFoundation and cached in `<music>/.pulse/native/`
/// (metadata.json, covers/<hash>.jpg). Keyed by cache key: a changed file is read again.
final class MetadataIndex: @unchecked Sendable {
    private let url: URL
    let coversDir: URL
    private let lock = NSLock()
    private var entries: [String: TrackMeta] = [:]

    init(cache: PulseCache) {
        url = cache.nativeDir.appendingPathComponent("metadata.json")
        coversDir = cache.nativeDir.appendingPathComponent("covers", isDirectory: true)
        if let data = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: TrackMeta].self, from: data) {
            entries = e
        }
    }

    func meta(_ file: LibraryFile) -> TrackMeta? { lock.withLock { entries[file.cacheKey] } }

    func coverURL(_ file: LibraryFile) -> URL { coversDir.appendingPathComponent("\(file.hash).jpg") }

    func save() {
        let data = lock.withLock { try? JSONEncoder().encode(entries) }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// Reads missing entries (8 files at a time); `progress` is called on the main actor after each batch
    func fill(_ files: [LibraryFile], root: URL, progress: @escaping @MainActor ([String: TrackMeta]) -> Void) async {
        let missing = files.filter { meta($0) == nil }
        guard !missing.isEmpty else { return }
        try? FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        for batch in stride(from: 0, to: missing.count, by: 8).map({ Array(missing[$0..<min($0 + 8, missing.count)]) }) {
            let results = await withTaskGroup(of: (LibraryFile, TrackMeta).self) { group in
                for f in batch {
                    group.addTask { (f, await Self.read(f, root: root, cover: self.coverURL(f))) }
                }
                var out: [(LibraryFile, TrackMeta)] = []
                for await r in group { out.append(r) }
                return out
            }
            var update: [String: TrackMeta] = [:]
            lock.withLock {
                for (f, m) in results {
                    entries[f.cacheKey] = m
                    update[f.relPath] = m
                }
            }
            await progress(update)
        }
        save()
    }

    /// "Artist - Title" from the file name (leading track numbers dropped), like the web app
    static func fromFileName(_ name: String) -> (title: String, artist: String) { LibraryFile.names(fromFileName: name) }

    private static func read(_ file: LibraryFile, root: URL, cover: URL) async -> TrackMeta {
        let fallback = fromFileName(file.fileName)
        var meta = TrackMeta(title: fallback.title, artist: fallback.artist, album: nil, genre: nil, hasCover: false)
        let asset = AVURLAsset(url: root.appendingPathComponent(file.relPath))
        let common = (try? await asset.load(.commonMetadata)) ?? []
        func string(_ id: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> String? {
            for item in AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id) {
                if let s = try? await item.load(.stringValue), !s.trimmingCharacters(in: .whitespaces).isEmpty {
                    return s.trimmingCharacters(in: .whitespaces)
                }
            }
            return nil
        }
        if let t = await string(.commonIdentifierTitle, in: common) { meta.title = t }
        if let a = await string(.commonIdentifierArtist, in: common) { meta.artist = a }
        meta.album = await string(.commonIdentifierAlbumName, in: common)
        let all = (try? await asset.load(.metadata)) ?? []
        for id in [AVMetadataIdentifier.id3MetadataContentType, .iTunesMetadataUserGenre, .quickTimeMetadataGenre] {
            if let g = await string(id, in: all) {
                meta.genre = g
                break
            }
        }
        if let art = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork).first,
           let data = try? await art.load(.dataValue), let thumb = thumbnail(data, size: 160) {
            meta.hasCover = (try? thumb.write(to: cover, options: .atomic)) != nil
        }
        return meta
    }

    private static func thumbnail(_ data: Data, size: CGFloat) -> Data? {
        guard let src = NSImage(data: data), let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let scale = min(1, size / CGFloat(max(cg.width, cg.height)))
        let w = max(1, Int(CGFloat(cg.width) * scale)), h = max(1, Int(CGFloat(cg.height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let out = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: out).representation(using: .jpeg, properties: [.compressionFactor: 0.82])
    }
}

/// Small in-memory cache of cover thumbnails
@MainActor
final class CoverCache {
    static let shared = CoverCache()
    private var images: [URL: NSImage] = [:]
    private var missing: Set<URL> = []

    func image(_ url: URL?) -> NSImage? {
        guard let url else { return nil }
        if let i = images[url] { return i }
        if missing.contains(url) { return nil }
        guard let i = NSImage(contentsOf: url) else {
            missing.insert(url)
            return nil
        }
        images[url] = i
        return i
    }
}
