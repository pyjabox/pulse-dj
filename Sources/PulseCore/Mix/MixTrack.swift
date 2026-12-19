import Foundation

/// What the planners need to know about a track (library row or deck track).
public struct MixTrack: Sendable, Identifiable {
    public var id: String
    public var artist: String
    public var duration: Double
    /// Effective beat grid (manual fixes applied; per-beat map only for tracks on a deck)
    public var grid: BeatGrid
    public var key: String?
    public var keyDetected: Bool
    public var sections: [TrackSection]
    public var mix: MixPoints?
    public var style: StyleInfo?
    public var played: Bool
    public var loudnessDb: Double?
    public var styleFeatures: StyleFeatures?
    /// 0…1: how far the beat grid can be trusted for a long beat-matched blend (`GridTrust`)
    public var gridTrust: Double

    public init(id: String, artist: String, duration: Double, grid: BeatGrid, key: String?, keyDetected: Bool,
                sections: [TrackSection], mix: MixPoints?, style: StyleInfo?, played: Bool,
                loudnessDb: Double? = nil, styleFeatures: StyleFeatures? = nil, gridTrust: Double = 1) {
        self.gridTrust = gridTrust
        self.id = id
        self.artist = artist
        self.duration = duration
        self.grid = grid
        self.key = key
        self.keyDetected = keyDetected
        self.sections = sections
        self.mix = mix
        self.style = style
        self.played = played
        self.loudnessDb = loudnessDb
        self.styleFeatures = styleFeatures
    }

    public var bpm: Double? { grid.bpm }

    /// Bar number (fractional) at time t; bar 0 starts on the first downbeat
    public func barAt(_ t: Double) -> Double? {
        grid.beatPosition(at: t).map { ($0 - Double(grid.downbeatIndex)) / 4 }
    }

    public func timeAtBar(_ bar: Double) -> Double? {
        grid.time(atBeat: bar * 4 + Double(grid.downbeatIndex))
    }

    public func sectionLabel(at t: Double) -> SectionLabel? {
        sections.first { t >= $0.start && t < $0.end }?.label
    }
}

/// How far a track's beat grid can be trusted for a long beat-matched blend, from its analysis.
/// Fixed grids: `driftMs` is how far the real beats stray from the grid (live drummers on a fixed grid drift
/// tens of ms: a long blend goes out of phase). Per-beat maps follow the drummer (`driftMs`: how much the
/// tempo moves); they mix well, wild ones less so.
public enum GridTrust {
    public static func score(source: String?, driftMs: Double, bpmConfidence: Double) -> Double {
        var t: Double
        if source == "beatthis-map" {
            t = driftMs <= 150 ? 0.8 : driftMs <= 1000 ? 0.65 : 0.5
        } else {
            t = driftMs <= 10 ? 1 : driftMs <= 25 ? 0.8 : driftMs <= 60 ? 0.55 : 0.35
        }
        if bpmConfidence < 0.7 { t *= 0.8 }
        return t
    }
}

/// Library-relative energy (1...10) and a style vector for "sounds similar". Port of libraryStats.ts.
public struct TrackProfile: Sendable {
    public var energy: Int
    public var energyRaw: Double
    public var vec: [Double]
    public var vocalness: Double
}

public enum LibraryProfiles {
    public static func build(_ tracks: [MixTrack]) -> [String: TrackProfile] {
        let items = tracks.filter { $0.styleFeatures != nil && $0.bpm != nil }
        guard items.count >= 3 else { return [:] }
        func danceBpm(_ b: Double) -> Double {
            var x = b
            while x < 85 { x *= 2 }
            while x > 170 { x /= 2 }
            return min(140, x)
        }
        let energyCols = zscore(items.map { t in
            let s = t.styleFeatures!
            return [s.density, s.kick, s.brightness, danceBpm(t.bpm!), -s.loudnessRange, t.loudnessDb ?? -16]
        })
        let energyRaw = energyCols.map { 0.3 * $0[0] + 0.22 * $0[1] + 0.13 * $0[2] + 0.2 * $0[3] + 0.08 * $0[4] + 0.07 * $0[5] }
        let energyRank = rank01(energyRaw)
        let timbreZ = zscore(items.map { Array($0.styleFeatures!.timbre.prefix(24)) })
        let extraZ = zscore(items.map { t in
            let s = t.styleFeatures!
            return [s.groove.count > 0 ? s.groove[0] : 0, s.groove.count > 1 ? s.groove[1] : 0, s.vocalRaw, s.brightness, s.density]
        })
        let vocalRank = rank01(items.map { $0.styleFeatures!.vocalRaw })
        var out: [String: TrackProfile] = [:]
        let tw = 1 / Double(24).squareRoot()
        for (i, t) in items.enumerated() {
            let vec = timbreZ[i].map { $0 * tw * 1.6 } + [extraZ[i][0] * 0.7, extraZ[i][1] * 0.5, extraZ[i][2] * 0.45, extraZ[i][3] * 0.5, extraZ[i][4] * 0.4]
            out[t.id] = TrackProfile(energy: 1 + Int(jsRound(energyRank[i] * 9)), energyRaw: energyRaw[i], vec: vec, vocalness: vocalRank[i])
        }
        return out
    }

    /// 0...1 style similarity (cosine of the normalised style vectors)
    public static func similarity(_ a: TrackProfile?, _ b: TrackProfile?) -> Double? {
        guard let a, let b else { return nil }
        var dot = 0.0, na = 0.0, nb = 0.0
        for i in 0..<min(a.vec.count, b.vec.count) {
            dot += a.vec[i] * b.vec[i]
            na += a.vec[i] * a.vec[i]
            nb += b.vec[i] * b.vec[i]
        }
        let d = (na * nb).squareRoot()
        let cos = dot / (d == 0 ? 1 : d)
        return max(0, min(1, (cos + 1) / 2))
    }

    static func zscore(_ rows: [[Double]]) -> [[Double]] {
        guard let dims = rows.first?.count else { return rows }
        var means = [Double](repeating: 0, count: dims), sds = means
        for r in rows { for d in 0..<min(dims, r.count) { means[d] += r[d] } }
        for d in 0..<dims { means[d] /= Double(rows.count) }
        for r in rows { for d in 0..<min(dims, r.count) { sds[d] += (r[d] - means[d]) * (r[d] - means[d]) } }
        for d in 0..<dims {
            let s = (sds[d] / Double(rows.count)).squareRoot()
            sds[d] = s == 0 ? 1 : s
        }
        return rows.map { r in (0..<dims).map { d in d < r.count ? (r[d] - means[d]) / sds[d] : 0 } }
    }

    /// Rank in 0...1 (ties keep their order, like JavaScript's stable sort)
    static func rank01(_ v: [Double]) -> [Double] {
        let order = v.indices.sorted { v[$0] != v[$1] ? v[$0] < v[$1] : $0 < $1 }
        var out = [Double](repeating: 0.5, count: v.count)
        for (r, i) in order.enumerated() { out[i] = v.count > 1 ? Double(r) / Double(v.count - 1) : 0.5 }
        return out
    }
}
