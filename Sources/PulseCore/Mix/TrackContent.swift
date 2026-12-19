import Foundation

/// Per-bar musical content of a track. Port of web/src/audio/stemFeatures.ts.
public struct BarContent: Sendable, Equatable {
    public enum Beat: String, Sendable { case none, straight, broken }
    /// 0...1 share of the bar with that stem clearly playing
    public var vocals: Double
    public var drums: Double
    public var bass: Double
    public var melody: Double
    /// 0...1 loudness relative to the track
    public var energy: Double
    public var beat: Beat
    /// 0...1 how exactly this bar repeats the one 4 or 8 bars earlier
    public var repetition: Double
}

public struct TrackContent: Sendable {
    public enum Source: String, Sendable { case stems, analysis }
    public var source: Source
    public var firstBar: Int
    public var bars: [BarContent]

    /// Bar index → content (nil outside the track)
    public func at(_ bar: Int) -> BarContent? {
        let i = bar - firstBar
        return i >= 0 && i < bars.count ? bars[i] : nil
    }

    /// From the stem loudness curves (vocals / drums / bass / other)
    public static func fromStems(_ track: MixTrack, _ st: StemCurves) -> TrackContent? {
        guard track.bpm != nil, let v = st.curves["vocals"], let d = st.curves["drums"], let b = st.curves["bass"],
              let o = st.curves["other"] else { return nil }
        let curves = [v, d, b, o] // vocals, drums, bass, melody
        let toDb = { (x: UInt8) in Double(x) / 3 - 80 }
        func percentile(_ a: [Double], _ q: Double) -> Double {
            let s = a.sorted()
            return s.isEmpty ? 0 : s[min(s.count - 1, Int((q * Double(s.count)).rounded(.down)))]
        }
        // each stem is "playing" when within 15 dB of its own loud passages (and above -55 dBFS)
        let gate = curves.map { max(-55, toDb(UInt8(percentile($0.map(Double.init), 0.95))) - 15) }
        let n = d.count
        // stored as 32-bit floats like the web app's Float32Array (then read back as doubles)
        var mixDb = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var p = 0.0
            for c in curves where i < c.count { p += pow(10, toDb(c[i]) / 10) }
            mixDb[i] = Float(10 * log10(p + 1e-12))
        }
        let mixRef = percentile(mixDb.map(Double.init), 0.95)
        let kick = st.drumsKick

        guard let fb = track.barAt(0), let lb = track.barAt(track.duration) else { return nil }
        let firstBar = Int(fb.rounded(.up)), lastBar = Int(lb.rounded(.down))
        var bars: [BarContent] = []
        var profiles: [[Float]] = []
        var bar = firstBar
        while bar < lastBar {
            guard let t0 = track.timeAtBar(Double(bar)), let t1 = track.timeAtBar(Double(bar + 1)) else { break }
            let f0 = max(0, Int((t0 * st.envRate).rounded(.down)))
            let f1 = min(n, max(f0 + 1, Int((t1 * st.envRate).rounded(.down))))
            func share(_ k: Int) -> Double {
                var on = 0
                var f = f0
                while f < f1 {
                    if f < curves[k].count, toDb(curves[k][f]) > gate[k] { on += 1 }
                    f += 1
                }
                return Double(on) / Double(max(1, f1 - f0))
            }
            var e = 0.0
            var f = f0
            while f < f1 {
                if f < n { e += Double(mixDb[f]) }
                f += 1
            }
            let energy = max(0, min(1, (e / Double(max(1, f1 - f0)) - (mixRef - 24)) / 24))
            // kick on the beats vs. between them
            func rise(_ tc: Double) -> Bool {
                let i = Int(jsRound(tc * st.drumRate))
                var lo = 255, hi = 0
                for k in (i - 6)...(i - 2) { lo = min(lo, k >= 0 && k < kick.count ? Int(kick[k]) : 255) }
                for k in (i - 2)...(i + 4) { hi = max(hi, k >= 0 && k < kick.count ? Int(kick[k]) : 0) }
                return Double(hi - lo) / 3 >= 6 && toDb(UInt8(clamping: hi)) > gate[1] - 6
            }
            var onBeat = 0, offBeat = 0
            for q in 0..<4 {
                let tb = t0 + (t1 - t0) * Double(q) / 4
                if rise(tb) { onBeat += 1 }
                if rise(tb + (t1 - t0) / 8) { offBeat += 1 }
            }
            let drums = share(1)
            let beat: BarContent.Beat = drums < 0.25 ? .none : onBeat >= 3 && offBeat <= 1 ? .straight : .broken
            bars.append(BarContent(vocals: share(0), drums: drums, bass: share(2), melody: share(3), energy: energy, beat: beat, repetition: 0))
            // coarse loudness profile (16 steps × 4 stems) to find repeating bars
            var prof = [Float](repeating: 0, count: 64)
            for (k, c) in [d, b, o, v].enumerated() {
                for j in 0..<16 {
                    let a = Int((Double(f0) + Double(f1 - f0) * Double(j) / 16).rounded(.down))
                    let z = max(a + 1, Int((Double(f0) + Double(f1 - f0) * Double(j + 1) / 16).rounded(.down)))
                    var s = 0.0
                    for ff in a..<z { s += ff >= 0 && ff < c.count ? Double(c[ff]) : 0 }
                    prof[k * 16 + j] = Float(s / Double(z - a))
                }
            }
            profiles.append(prof)
            bar += 1
        }
        func sim(_ a: [Float], _ b: [Float]) -> Double {
            var dsum = 0.0
            for i in 0..<a.count { dsum += abs(Double(a[i]) - Double(b[i])) }
            return max(0, 1 - dsum / Double(a.count) / 12) // 12 units = 4 dB mean difference → 0
        }
        for i in bars.indices {
            let r4 = i >= 4 ? sim(profiles[i], profiles[i - 4]) : 0
            let r8 = i >= 8 ? sim(profiles[i], profiles[i - 8]) : 0
            bars[i].repetition = max(r4, r8)
        }
        return TrackContent(source: .stems, firstBar: firstBar, bars: bars)
    }

    /// From the analysis' per-bar features (until the stems exist)
    public static func fromAnalysis(_ track: MixTrack, _ fb: BarFeatures) -> TrackContent? {
        guard track.bpm != nil, fb.count > 0, let f0 = track.barAt(0), let l0 = track.barAt(track.duration) else { return nil }
        let firstBar = Int(f0.rounded(.up)), lastBar = Int(l0.rounded(.down))
        var bars: [BarContent] = []
        var j = 0
        var b = firstBar
        while b < lastBar {
            guard let t = track.timeAtBar(Double(b) + 0.5) else { break }
            while j + 1 < fb.count && Double(fb.start[j + 1]) <= t { j += 1 }
            let vocals = Double(fb.vocal[j]) / 255
            let drums = Double(fb.drums[j]) / 255
            bars.append(BarContent(vocals: vocals > 0.6 ? vocals : 0, drums: drums, bass: drums, melody: 0.5,
                                   energy: Double(fb.energy[j]) / 255, beat: drums < 0.3 ? .none : .straight, repetition: 0))
            b += 1
        }
        return TrackContent(source: .analysis, firstBar: firstBar, bars: bars)
    }
}
