import Foundation

/// Core Audio ↔ ffmpeg start offsets, persisted in `<music>/.pulse/native/decoder-offsets.json`.
///
/// Only MP3s differ (79 of the library's MP3s start 529 samples late with Core Audio; every M4A, Opus,
/// WAV, FLAC and AIFF measured 0). New MP3s are measured once with ffmpeg, the analysis' decoder.
public final class DecoderOffsetStore: @unchecked Sendable {
    private struct Entry: Codable {
        var offsetFrames: Int
        var sampleRate: Double
    }

    private let url: URL
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init(cache: PulseCache) {
        url = cache.nativeDir.appendingPathComponent("decoder-offsets.json")
        if let data = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = e
        }
    }

    public var count: Int { lock.withLock { entries.count } }

    public static func needsCalibration(_ file: LibraryFile) -> Bool { file.fileExtension == "mp3" }

    /// Offset in frames at the file's own sample rate (0 for formats that always match)
    public func offset(for file: LibraryFile) -> Int? {
        guard Self.needsCalibration(file) else { return 0 }
        return lock.withLock { entries[file.cacheKey]?.offsetFrames }
    }

    /// Stored offset, or measured now (≈ 0.3 s with ffmpeg) and stored
    public func offsetMeasuringIfNeeded(_ file: LibraryFile, root: URL) throws -> Int {
        if let o = offset(for: file) { return o }
        let m = try DecoderCalibration.measure(file, root: root)
        store([m])
        return m.offsetFrames
    }

    public func store(_ results: [DecoderOffset]) {
        lock.withLock {
            for r in results where r.isReliable { entries[r.cacheKey] = Entry(offsetFrames: r.offsetFrames, sampleRate: r.sampleRate) }
        }
        save()
    }

    private func save() {
        let data = lock.withLock { try? JSONEncoder().encode(entries) }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
