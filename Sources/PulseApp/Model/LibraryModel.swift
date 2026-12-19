import Foundation
import Observation
import PulseCore

/// One row of the library
struct LibraryTrack: Identifiable, Sendable {
    let id: String // relPath
    let file: LibraryFile
    var title: String
    var artist: String
    var album: String?
    var genre: String?
    var light: LightAnalysis?
    /// Effective beat grid (analysis + manual fixes; constant: per-beat maps load with the deck)
    var grid: BeatGrid?
    /// Effective tempo (manual edit or analysis)
    var bpm: Double? { grid?.bpm }
    var hasStems: Bool
    var hasCover: Bool
    var coverURL: URL?
    var energy: Int?
    var style: StyleInfo?
    var played = false

    var duration: Double { light?.duration ?? 0 }
    var key: String? { light?.musicalKey }
    var keyDetected: Bool { light?.keyDetected ?? false }
    var folder: String { file.folder }

    // sort keys (Table needs Comparable values)
    var sortTitle: String { title.lowercased() }
    var sortArtist: String { artist.lowercased() }
    var sortBpm: Double { bpm ?? 9999 }
    var sortKey: String { key.map { k in let n = Int(k.dropLast()) ?? 99; return String(format: "%02d%@", n, String(k.suffix(1))) } ?? "zz" }
    var sortEnergy: Int { energy ?? 0 }
    var sortCrate: String { folder.lowercased() }
}

struct Crate: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let count: Int
    let color: RGBA
}

@MainActor
@Observable
final class LibraryModel {
    private(set) var tracks: [LibraryTrack] = []
    private(set) var crates: [Crate] = []
    private(set) var status = "Scanning library…"
    private(set) var loaded = false

    var search = ""
    var crate: String? = nil
    /// Only tracks whose tempo matches this BPM (±6.5 %, half / double included)
    var bpmMatch: Double? = nil
    var sortOrder: [KeyPathComparator<LibraryTrack>] = [KeyPathComparator(\.sortBpm)]

    @ObservationIgnored let cache: PulseCache
    @ObservationIgnored let metadata: MetadataIndex
    @ObservationIgnored private var index: [String: Int] = [:]

    init(cache: PulseCache) {
        self.cache = cache
        metadata = MetadataIndex(cache: cache)
    }

    func track(_ id: String?) -> LibraryTrack? {
        guard let id, let i = index[id] else { return nil }
        return tracks[i]
    }

    var visible: [LibraryTrack] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let words = q.split(separator: " ").map(String.init)
        let filtered = tracks.filter { t in
            if let c = crate, t.folder != c { return false }
            if let target = bpmMatch {
                guard let b = t.bpm, [b, b * 2, b / 2].contains(where: { abs($0 / target - 1) <= 0.065 }) else { return false }
            }
            if words.isEmpty { return true }
            let hay = "\(t.title) \(t.artist) \(t.folder) \(t.style?.label ?? "") \(t.file.fileName) \(t.bpm.map { String(Int($0.rounded())) } ?? "")".lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        return filtered.sorted(using: sortOrder)
    }

    @ObservationIgnored private var edits: EditsStore?

    /// A row from the cached analysis, stems and tags (any thread)
    nonisolated static func row(_ f: LibraryFile, cache: PulseCache, metadata: MetadataIndex) -> LibraryTrack {
        let light = cache.analysis(for: f, heavy: false)?.light
        let meta = metadata.meta(f)
        let name = MetadataIndex.fromFileName(f.fileName)
        return LibraryTrack(
            id: f.relPath, file: f,
            title: meta?.title ?? name.title, artist: meta?.artist ?? name.artist,
            album: meta?.album, genre: meta?.genre, light: light,
            grid: light.map { BeatGrid(bpm: $0.bpm, beatOffset: $0.beatOffset, downbeatIndex: $0.downbeatIndex) },
            hasStems: cache.stemAudioURLs(f.relPath) != nil && cache.stemCurves(for: f) != nil,
            hasCover: meta?.hasCover ?? false,
            coverURL: (meta?.hasCover ?? false) ? metadata.coverURL(f) : nil
        )
    }

    /// Manual grid fixes and the style, on rows read from the caches
    private func finish(_ row: LibraryTrack) -> LibraryTrack {
        var r = row
        if let e = edits?.edits(for: r.file), let g = r.grid {
            var fixed = e.apply(to: g)
            fixed.beatMap = nil
            r.grid = fixed
        }
        r.style = Styles.style(folder: r.folder, genre: r.genre)
        r.played = track(r.id)?.played ?? false
        return r
    }

    /// Scans the folder and reads the cached analyses off the main thread; metadata is filled in after
    func load(edits: EditsStore) async {
        self.edits = edits
        let cache = self.cache, metadata = self.metadata
        let root = cache.musicRoot
        let rows: [LibraryTrack] = await Task.detached(priority: .userInitiated) {
            LibraryScanner.scan(root: root).map { Self.row($0, cache: cache, metadata: metadata) }
        }.value
        tracks = rows.map(finish)
        reindex()
        computeEnergy()
        loaded = true
        status = ""
        await fillMetadata()
    }

    private func fillMetadata() async {
        let missing = tracks.filter { metadata.meta($0.file) == nil }
        guard !missing.isEmpty else { return }
        status = "Reading tags (\(missing.count))…"
        await metadata.fill(missing.map(\.file), root: cache.musicRoot) { [weak self] update in
            self?.applyMeta(update)
        }
        status = ""
    }

    /// A new scan of the folder: rows added, replaced (file changed) or removed. Returns the new or
    /// changed tracks.
    @discardableResult
    func apply(scan files: [LibraryFile]) async -> [String] {
        let known = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0.file.cacheKey) })
        let changed = files.filter { known[$0.relPath] != $0.cacheKey }
        let present = Set(files.map(\.relPath))
        let removed = tracks.filter { !present.contains($0.id) }.map(\.id)
        guard !changed.isEmpty || !removed.isEmpty else { return [] }
        let cache = self.cache, metadata = self.metadata
        let rows = await Task.detached(priority: .utility) { changed.map { Self.row($0, cache: cache, metadata: metadata) } }.value
        var list = tracks.filter { present.contains($0.id) }
        var at = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, $0) })
        for r in rows {
            let row = finish(r)
            if let i = at[row.id] {
                list[i] = row
            } else {
                at[row.id] = list.count
                list.append(row)
            }
        }
        tracks = list.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        reindex()
        scheduleProfiles()
        Task { await fillMetadata() }
        return changed.map(\.relPath)
    }

    /// Re-reads one track's analysis and stems (a background job just wrote them)
    func refresh(_ id: String) async {
        guard let old = track(id) else { return }
        let cache = self.cache, metadata = self.metadata, file = old.file
        let row = await Task.detached(priority: .utility) { Self.row(file, cache: cache, metadata: metadata) }.value
        guard let i = index[id], tracks[i].file == file else { return }
        var r = finish(row)
        r.energy = tracks[i].energy
        tracks[i] = r
        scheduleProfiles()
    }

    @ObservationIgnored private var profilesTask: Task<Void, Never>?

    /// Energy and similarity follow new analyses (once things settle)
    private func scheduleProfiles() {
        profilesTask?.cancel()
        profilesTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.computeEnergy()
        }
    }

    private func applyMeta(_ update: [String: TrackMeta]) {
        for (id, m) in update {
            guard let i = index[id] else { continue }
            tracks[i].title = m.title
            tracks[i].artist = m.artist
            tracks[i].album = m.album
            tracks[i].genre = m.genre
            tracks[i].hasCover = m.hasCover
            tracks[i].coverURL = m.hasCover ? metadata.coverURL(tracks[i].file) : nil
            tracks[i].style = Styles.style(folder: tracks[i].folder, genre: m.genre)
        }
        let missing = tracks.filter { metadata.meta($0.file) == nil }.count
        status = missing > 0 ? "Reading tags (\(missing))…" : ""
        reindex()
    }

    private func reindex() {
        index = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($1.id, $0) })
        var counts: [String: Int] = [:]
        var colors: [String: RGBA] = [:]
        for t in tracks {
            counts[t.folder, default: 0] += 1
            if colors[t.folder] == nil, let s = t.style { colors[t.folder] = s.color }
        }
        crates = counts.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Crate(name: $0, count: counts[$0]!, color: colors[$0] ?? Theme.faint) }
    }

    /// Library-relative energy and "sounds similar" vectors (port of the web app's libraryStats)
    @ObservationIgnored private(set) var profiles: [String: TrackProfile] = [:]

    private func computeEnergy() {
        profiles = LibraryProfiles.build(tracks.map(mixTrack))
        for i in tracks.indices { tracks[i].energy = profiles[tracks[i].id]?.energy }
    }

    /// The planners' view of a library row (constant grid)
    func mixTrack(_ t: LibraryTrack) -> MixTrack {
        MixTrack(id: t.id, artist: t.artist, duration: t.duration,
                 grid: t.grid ?? BeatGrid(bpm: nil, beatOffset: 0, downbeatIndex: 0),
                 key: t.key, keyDetected: t.keyDetected, sections: t.light?.sections ?? [], mix: t.light?.mix,
                 style: t.style, played: t.played, loudnessDb: t.light?.loudnessDb, styleFeatures: t.light?.style,
                 gridTrust: t.light.map { GridTrust.score(source: $0.gridSource, driftMs: $0.driftMs, bpmConfidence: $0.bpmConfidence) } ?? 0.5)
    }

    var mixTracks: [MixTrack] { tracks.map(mixTrack) }

    var playedCount: Int { tracks.reduce(0) { $0 + ($1.played ? 1 : 0) } }

    /// A manual tempo / grid fix (the library keeps the constant part of the grid)
    func setGrid(_ id: String, _ grid: BeatGrid) {
        guard let i = index[id] else { return }
        var g = grid
        g.beatMap = nil
        tracks[i].grid = g
    }

    func markPlayed(_ id: String) {
        guard let i = index[id], !tracks[i].played else { return }
        tracks[i].played = true
        Activity.log("LIBRARY", "played: \"\(tracks[i].title)\"")
    }

    /// Sets the played mark of `ids` (all tracks when nil); Edit ▸ Undo puts the previous marks back
    func setPlayed(_ played: Bool, _ ids: [String]? = nil, undo: UndoManager? = nil) {
        let targets = ids ?? tracks.map(\.id)
        Activity.log("LIBRARY", ids == nil ? "played marks reset" : "\(ids!.count) track(s) marked \(played ? "played" : "not played")")
        let before = Set(tracks.filter(\.played).map(\.id))
        for id in targets { if let i = index[id], tracks[i].played != played { tracks[i].played = played } }
        registerPlayedUndo(undo, before: before, name: played ? "Mark as Played" : (ids == nil ? "Reset Played Tracks" : "Mark as Not Played"))
    }

    private func registerPlayedUndo(_ undo: UndoManager?, before: Set<String>, name: String) {
        guard let undo else { return }
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                let now = Set(target.tracks.filter(\.played).map(\.id))
                for i in target.tracks.indices { target.tracks[i].played = before.contains(target.tracks[i].id) }
                target.registerPlayedUndo(undo, before: now, name: name)
            }
        }
        undo.setActionName(name)
    }
}
