import Foundation

/// DJ edits that survive re-analysis: hot cues, cue point, manual tempo / grid fixes.
public struct TrackEdits: Codable, Sendable, Equatable {
    public var hotCues: [Double?] = [nil, nil, nil, nil]
    public var cuePoint: Double?
    public var bpm: Double?
    public var beatOffset: Double?
    public var downbeatIndex: Int?
    /// Manual per-beat map, or `beatMapCleared` when a manual constant grid replaced the analysed map
    public var beatMap: [Float]?
    public var beatMapCleared: Bool?
    public var updatedAt: Double = 0

    public init() {}

    /// The analysed grid with the manual fixes applied
    public func apply(to grid: BeatGrid) -> BeatGrid {
        var g = grid
        if let bpm { g.bpm = bpm }
        if let beatOffset { g.beatOffset = beatOffset }
        if let downbeatIndex { g.downbeatIndex = downbeatIndex }
        if beatMapCleared == true { g.beatMap = nil }
        if let beatMap { g.beatMap = beatMap }
        return g
    }

    /// Moves every time back by `shift` seconds (the file was trimmed at its start); drops what falls before 0.
    /// Same rules as the web app's shiftEdits.
    func shifted(by shift: Double) -> TrackEdits {
        guard shift != 0 else { return self }
        var e = self
        e.hotCues = hotCues.map { c in c.flatMap { $0 - shift >= 0 ? $0 - shift : nil } }
        e.cuePoint = cuePoint.flatMap { $0 - shift >= 0 ? $0 - shift : nil }
        var removed = 0
        if let map = beatMap {
            let moved = map.map { $0 - Float(shift) }
            removed = moved.firstIndex { $0 >= 0 } ?? moved.count
            e.beatMap = Array(moved[removed...])
        }
        if let o = beatOffset {
            var bo = o - shift
            if beatMap == nil, let bpm, bpm > 0 {
                while bo < 0 {
                    bo += 60 / bpm
                    removed += 1
                }
            }
            e.beatOffset = bo
        }
        if let d = downbeatIndex, removed != 0 { e.downbeatIndex = ((d - removed) % 4 + 4) % 4 }
        return e
    }
}

/// `<music>/.pulse/native/edits.json`, keyed by cache key (relPath::size::mtime)
@MainActor
public final class EditsStore {
    private let url: URL
    private let cache: PulseCache
    private var edits: [String: TrackEdits] = [:]
    private var saveTask: Task<Void, Never>?

    public init(cache: PulseCache) {
        self.cache = cache
        url = cache.nativeDir.appendingPathComponent("edits.json")
        if let data = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: TrackEdits].self, from: data) {
            edits = e
        }
    }

    public var count: Int { edits.count }

    public func edits(for file: LibraryFile) -> TrackEdits? { edits[file.cacheKey] }

    public func update(_ file: LibraryFile, _ change: (inout TrackEdits) -> Void) {
        var e = edits[file.cacheKey] ?? TrackEdits()
        change(&e)
        e.updatedAt = Date().timeIntervalSince1970
        edits[file.cacheKey] = e
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    public func saveNow() {
        guard let data = try? JSONEncoder().encode(edits) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    // MARK: web app import

    /// Imports `pulse-edits.json` (the web app's IndexedDB export) once. Returns the number of tracks updated.
    /// Web keys are `local::relPath::size::mtime`; renamed / trimmed files are followed through former-keys.json.
    @discardableResult
    public func importWebExport(_ exportURL: URL, files: [LibraryFile]) -> Int {
        guard let data = try? Data(contentsOf: exportURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return 0 }
        let byKey = Dictionary(files.map { ($0.cacheKey, $0) }, uniquingKeysWith: { a, _ in a })
        var byFormerKey: [String: (LibraryFile, Double)] = [:]
        for (rel, former) in cache.formerKeys() {
            if let f = files.first(where: { $0.relPath == rel || $0.relPath == rel.precomposedStringWithCanonicalMapping }) {
                byFormerKey[former.key] = (f, former.shiftSec)
            }
        }
        func target(_ webKey: String) -> (LibraryFile, Double)? {
            let key = webKey.hasPrefix("local::") ? String(webKey.dropFirst(7)) : webKey
            if let f = byKey[key] { return (f, 0) }
            return byFormerKey[key]
        }

        var updated = 0
        for rec in (root["edits"] as? [[String: Any]]) ?? [] {
            guard let key = rec["cacheKey"] as? String, let (file, shift) = target(key) else { continue }
            var e = TrackEdits()
            if let cues = rec["hotCues"] as? [Any] {
                e.hotCues = (0..<4).map { i in i < cues.count ? (cues[i] as? Double) : nil }
            }
            e.bpm = rec["bpm"] as? Double
            e.beatOffset = rec["beatOffset"] as? Double
            e.downbeatIndex = rec["downbeatIndex"] as? Int
            if rec.keys.contains("beatMap") {
                if let map = rec["beatMap"] as? [Double] { e.beatMap = map.map { Float($0) } } else { e.beatMapCleared = true }
            }
            e = e.shifted(by: shift)
            if merge(file, e) { updated += 1 }
        }
        for rec in (root["legacyHotCues"] as? [[String: Any]]) ?? [] {
            guard let key = rec["cacheKey"] as? String, let (file, shift) = target(key), let cues = rec["hotCues"] as? [Any] else { continue }
            var e = TrackEdits()
            e.hotCues = (0..<4).map { i in i < cues.count ? (cues[i] as? Double) : nil }
            if merge(file, e.shifted(by: shift)) { updated += 1 }
        }
        saveNow()
        return updated
    }

    /// Fills what the native edits don't set yet (edits made in the native app win)
    private func merge(_ file: LibraryFile, _ incoming: TrackEdits) -> Bool {
        var e = edits[file.cacheKey] ?? TrackEdits()
        let before = e
        for i in 0..<4 where e.hotCues[i] == nil { e.hotCues[i] = incoming.hotCues[i] }
        e.bpm = e.bpm ?? incoming.bpm
        e.beatOffset = e.beatOffset ?? incoming.beatOffset
        e.downbeatIndex = e.downbeatIndex ?? incoming.downbeatIndex
        if e.beatMap == nil && e.beatMapCleared == nil {
            e.beatMap = incoming.beatMap
            e.beatMapCleared = incoming.beatMapCleared
        }
        guard e != before else { return false }
        e.updatedAt = Date().timeIntervalSince1970
        edits[file.cacheKey] = e
        return true
    }
}
