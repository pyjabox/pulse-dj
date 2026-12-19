import Foundation

/// A track's beat grid: either constant (bpm + beatOffset) or a per-beat map for live-played tracks.
/// Port of web/src/audio/beatGrid.ts.
///
/// Beat k of a constant grid is at `beatOffset + k·60/bpm`. With a map, beat i is at `beatMap[i]` and the
/// edge tempo is extrapolated beyond both ends. Beat k is a bar downbeat when `(k − downbeatIndex) mod 4 == 0`.
public struct BeatGrid: Sendable, Hashable {
    public var bpm: Double?
    public var beatOffset: Double
    public var downbeatIndex: Int
    public var beatMap: [Float]?

    public init(bpm: Double?, beatOffset: Double, downbeatIndex: Int, beatMap: [Float]? = nil) {
        self.bpm = bpm
        self.beatOffset = beatOffset
        self.downbeatIndex = downbeatIndex
        self.beatMap = beatMap
    }

    private var map: [Float]? {
        guard let m = beatMap, m.count >= 8 else { return nil }
        return m
    }

    /// Continuous beat position at time t (12.25 = a quarter past beat 12)
    public func beatPosition(at t: Double) -> Double? {
        if let m = map {
            let n = m.count
            let m0 = Double(m[0]), m1 = Double(m[1])
            if t <= m0 { return (t - m0) / (m1 - m0) }
            let mLast = Double(m[n - 1]), mPrev = Double(m[n - 2])
            if t >= mLast { return Double(n - 1) + (t - mLast) / (mLast - mPrev) }
            var lo = 0
            var hi = n - 1
            while hi - lo > 1 {
                let mid = (lo + hi) >> 1
                if Double(m[mid]) <= t { lo = mid } else { hi = mid }
            }
            return Double(lo) + (t - Double(m[lo])) / (Double(m[hi]) - Double(m[lo]))
        }
        guard let bpm, bpm > 0 else { return nil }
        return (t - beatOffset) / (60 / bpm)
    }

    /// Time (s) of a continuous beat position
    public func time(atBeat pos: Double) -> Double? {
        if let m = map {
            let n = m.count
            if pos <= 0 { return Double(m[0]) + pos * Double(m[1] - m[0]) }
            if pos >= Double(n - 1) { return Double(m[n - 1]) + (pos - Double(n - 1)) * Double(m[n - 1] - m[n - 2]) }
            let i = Int(pos.rounded(.down))
            return Double(m[i]) + (pos - Double(i)) * Double(m[i + 1] - m[i])
        }
        guard let bpm, bpm > 0 else { return nil }
        return beatOffset + pos * (60 / bpm)
    }

    /// Local tempo at time t, averaged over ±halfWindow beats; intervals more than 25 % off the window's median
    /// are left out (a missed or an extra beat in a live map), like the engine's sync, so the tempo shown is
    /// the one the decks are matched on
    public func localBpm(at t: Double, halfWindow: Int = 8) -> Double? {
        if let m = map {
            let n = m.count
            let pos = beatPosition(at: t) ?? 0
            let center = max(0, min(n - 1, Int(jsRound(pos))))
            let lo = max(0, center - halfWindow)
            let hi = min(n - 1, center + halfWindow)
            if hi - lo < 2 { return bpm }
            let iv = (lo..<hi).map { Double(m[$0 + 1] - m[$0]) }
            let med = iv.sorted()[iv.count / 2]
            let kept = iv.filter { $0 > med * 0.75 && $0 < med * 1.25 }
            let mean = kept.isEmpty ? med : kept.reduce(0, +) / Double(kept.count)
            return mean > 0 ? 60 / mean : bpm
        }
        return bpm
    }

    public func isDownbeat(_ beatIndex: Int) -> Bool {
        (((beatIndex - downbeatIndex) % 4) + 4) % 4 == 0
    }

    /// Bar downbeat nearest to time t (never before minTime)
    public func nearestDownbeatTime(_ t: Double, minTime: Double = 0) -> Double? {
        guard let pos = beatPosition(at: t) else { return nil }
        var k = Int(jsRound((pos - Double(downbeatIndex)) / 4)) * 4 + downbeatIndex
        var time = self.time(atBeat: Double(k))
        while let tt = time, tt < minTime {
            k += 4
            time = self.time(atBeat: Double(k))
        }
        return time
    }

    /// First downbeat at or after minTime
    public func firstDownbeat(atOrAfter minTime: Double = 0) -> Double? {
        guard let pos = beatPosition(at: minTime) else { return nil }
        var k = Int(((pos - Double(downbeatIndex) - 1e-6) / 4).rounded(.up)) * 4 + downbeatIndex
        var time = self.time(atBeat: Double(k))
        while let tt = time, tt < minTime - 1e-6 {
            k += 4
            time = self.time(atBeat: Double(k))
        }
        return time
    }

    /// Every beat shifted by deltaSec (manual grid nudge)
    public func shifted(by deltaSec: Double) -> BeatGrid {
        let beatSec = (bpm ?? 0) > 0 ? 60 / bpm! : 0.5
        var nextOffset = (beatOffset + deltaSec).truncatingRemainder(dividingBy: beatSec)
        if nextOffset < 0 { nextOffset += beatSec }
        var g = self
        g.beatOffset = nextOffset
        g.beatMap = map?.map { $0 + Float(deltaSec) }
        return g
    }
}

/// JavaScript's Math.round (halves go toward +∞)
@inline(__always) func jsRound(_ x: Double) -> Double { (x + 0.5).rounded(.down) }
