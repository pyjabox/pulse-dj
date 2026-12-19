import Foundation
import PulseCore

/// The DJ session as it was: decks (track, position, tempo, channel strip), mixer, the played list and
/// skipped tracks. Saved in `<music>/.pulse/native/session.json` while playing and on quit, restored at
/// launch. The played list and skips only come back within 12 hours (a new evening starts fresh).
struct SessionState: Codable, Equatable {
    struct Deck: Codable, Equatable {
        var track: String
        var position: Double
        var tempoFader: Double
        var pitchRange: Double
        var keyLock: Bool
        var gainDb: Double
        var eq: [Double]
        var filter: Double
        var volume: Double
        var pfl: Bool
    }

    var savedAt: Date
    var decks: [Deck?]
    var crossfader: Double
    var masterVolume: Double
    var zoom: Double
    var fadeSeconds: Double
    var played: [String]
    var skipped: [String]
    /// Tracks the DJ placed in Up next, in order
    var picks: [String]?

    static let freshFor: TimeInterval = 12 * 3600
}

@MainActor
final class SessionStore {
    private unowned let app: AppModel
    private let url: URL
    private var last: SessionState?
    private var lastWrite = Date.distantPast

    init(app: AppModel) {
        self.app = app
        url = ProcessInfo.processInfo.environment["PULSE_SESSION_FILE"].map { URL(fileURLWithPath: $0) }
            ?? app.cache.nativeDir.appendingPathComponent("session.json")
    }

    func snapshot() -> SessionState {
        SessionState(
            savedAt: Date(),
            decks: app.decks.map { d in
                d.track.map { t in
                    SessionState.Deck(track: t.id, position: (d.clock().time * 10).rounded() / 10, tempoFader: d.tempoFader,
                                      pitchRange: d.pitchRange, keyLock: d.keyLock, gainDb: d.gainDb, eq: [d.eqLow, d.eqMid, d.eqHigh],
                                      filter: d.filter, volume: d.volume, pfl: d.pfl)
                }
            },
            crossfader: app.crossfaderShown, masterVolume: app.masterVolume, zoom: app.zoom, fadeSeconds: app.fadeSeconds,
            played: app.library.tracks.filter(\.played).map(\.id), skipped: Array(app.mix.vetoed).sorted(), picks: app.mix.picks)
    }

    /// Writes when something changed (at most every 5 s), or at once with `force` (quitting)
    func save(force: Bool = false) {
        guard force || Date().timeIntervalSince(lastWrite) > 5 else { return }
        var s = snapshot()
        if let last {
            var a = last, b = s
            a.savedAt = .distantPast
            b.savedAt = .distantPast
            if a == b && !force { return }
        }
        lastWrite = Date()
        last = s
        s.savedAt = Date()
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(s) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func load() -> SessionState? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url)).flatMap { try? dec.decode(SessionState.self, from: $0) }
    }

    /// Puts the last session back (decks paused where they were). Returns false when there was none.
    func restore() async -> Bool {
        guard let s = load() else { return false }
        last = s
        Activity.log("APP", "restoring the session saved \(s.savedAt.formatted(date: .abbreviated, time: .standard)) (the lines below until \"session restored\")")
        defer { Activity.log("APP", "session restored") }
        let fresh = Date().timeIntervalSince(s.savedAt) < SessionState.freshFor
        if fresh {
            for id in s.played { app.library.markPlayed(id) }
            app.mix.restoreSkips(s.skipped)
            app.mix.restorePicks(s.picks ?? [])
        }
        app.zoom = s.zoom
        app.fadeSeconds = s.fadeSeconds
        app.masterVolume = s.masterVolume
        app.crossfader = s.crossfader
        var any = false
        for (i, saved) in s.decks.enumerated() where i < app.decks.count {
            guard let saved, let t = app.library.track(saved.track) else { continue }
            let d = app.decks[i]
            d.load(t)
            any = true
            while d.loading { try? await Task.sleep(for: .milliseconds(50)) }
            d.pitchRange = saved.pitchRange
            d.tempoFader = saved.tempoFader
            d.keyLock = saved.keyLock
            d.gainDb = saved.gainDb
            if saved.eq.count == 3 {
                d.eqLow = saved.eq[0]
                d.eqMid = saved.eq[1]
                d.eqHigh = saved.eq[2]
            }
            d.filter = saved.filter
            d.volume = saved.volume
            d.pfl = saved.pfl
            if saved.position > 0, saved.position < t.duration - 1 || t.duration == 0 { d.seek(to: saved.position) }
        }
        return any
    }
}
