// Port of web/src/audio/dsp/gridFromBeats.ts: beat grid from the reference (Beat This!) beats, after Mixxx's BeatUtils

struct PreparedReference: Sendable {
    var beats: [Double]
    var downbeats: [Double]
    var period: Double
}

enum GridFromBeats {
    static let maxPhaseErr = 0.025
    static let maxPhaseErrSum = 0.1
    static let maxOutliers = 1
    static let minRegionBeats = 16.0

    struct Region {
        var first: Int
        var last: Int
        var start: Double
        var len: Double
    }

    /// Median local beat period over ±8 beats: the tempo level that dominates the track
    static func dominantPeriod(_ b: [Double]) -> Double {
        var per: [Double] = []
        var i = 8
        while i + 8 < b.count {
            per.append((b[i + 8] - b[i - 8]) / 16)
            i += 1
        }
        if per.isEmpty { return (b.js(b.count - 1) - b.js(0)) / Double(Swift.max(1, b.count - 1)) }
        per = per.jsSortedAscending()
        return per[per.count / 2]
    }

    /// Rebuild the beat list at the dominant level: drop extra beats, fill evenly spaced beats into gaps of 2-3 periods
    static func normalizeLevel(_ b: [Double], _ period: Double) -> [Double] {
        var out = [b[0]]
        for i in 1..<Swift.max(1, b.count) {
            let last = out[out.count - 1]
            let d = b[i] - last
            if d < 0.75 * period { continue }
            let k = JS.round(d / period)
            if k >= 2 && k <= 3 && abs(d / k - period) < 0.12 * period {
                var j = 1.0
                while j < k {
                    out.append(last + (j * d) / k)
                    j += 1
                }
            }
            out.append(b[i])
        }
        return out
    }

    /// Mixxx retrieveConstRegions(): split beats into runs with a steady beat length
    static func constRegions(_ b: [Double]) -> [Region] {
        var regions: [Region] = []
        var left = 0
        var right = b.count - 1
        while left < b.count - 1 {
            let mean = (b[right] - b[left]) / Double(right - left)
            var outliers = 0
            var ironed = b[left]
            var errSum = 0.0
            var i = left + 1
            while i <= right {
                ironed += mean
                let err = ironed - b[i]
                errSum += err
                if abs(err) > maxPhaseErr {
                    outliers += 1
                    if outliers > maxOutliers || i == left + 1 { break }
                }
                if abs(errSum) > maxPhaseErrSum { break }
                i += 1
            }
            if i > right {
                var border = 0.0
                if right > left + 2 { border = abs(b[left + 1] - b[left] + b[right] - b[right - 1] - 2 * mean) }
                if border < maxPhaseErr / 2 {
                    regions.append(Region(first: left, last: right, start: b[left], len: mean))
                    left = right
                    right = b.count - 1
                    continue
                }
            }
            right -= 1
        }
        return regions
    }

    static func trySnap(_ min: Double, _ center: Double, _ max: Double, _ fraction: Double) -> Double? {
        let s = JS.round(center * fraction) / fraction
        return s > min && s < max ? s : nil
    }

    /// Mixxx roundBpmWithinRange(): a whole BPM first, then musically common fractions
    static func roundBpmWithinRange(_ min: Double, _ center: Double, _ max: Double) -> Double {
        trySnap(min, center, max, 1)
            ?? (center < 85 ? trySnap(min, center, max, 2) : nil)
            ?? (center > 127 ? trySnap(min, center, max, 2.0 / 3) : nil)
            ?? trySnap(min, center, max, 3)
            ?? trySnap(min, center, max, 12)
            ?? center
    }

    struct Joined {
        var len: Double
        var lenMin: Double
        var lenMax: Double
        var spanStart: Double
        var spanEnd: Double
    }

    /// Mixxx makeConstBpm(): the longest region joined with compatible regions before / after it
    static func joinRegions(_ regions: [Region], _ b: [Double]) -> Joined? {
        var mid = -1
        var longest = 0.0
        for (i, r) in regions.enumerated() {
            let span = b[r.last] - r.start
            if span > longest {
                longest = span
                mid = i
            }
        }
        if mid < 0 { return nil }
        var len = regions[mid].len
        var nBeats = JS.round(longest / len)
        var startIdx = mid
        var endIdx = mid
        func range(_ l: Double, _ n: Double) -> (Double, Double) { (l - maxPhaseErr / n, l + maxPhaseErr / n) }

        func tryJoin(_ i: Int, _ spanStart: Double, _ spanEnd: Double) -> Bool {
            let r = regions[i]
            let n = JS.round((b[r.last] - r.start) / r.len)
            if n < minRegionBeats { return false }
            let (tMin, tMax) = range(r.len, n)
            let (lMin, lMax) = range(len, nBeats)
            if !(len > tMin && len < tMax) { return false }
            let span = spanEnd - spanStart
            let maxN = JS.round(span / JS.max(lMin, tMin))
            let minN = JS.round(span / JS.min(lMax, tMax))
            if minN != maxN { return false }
            let newLen = span / minN
            if !(newLen > lMin && newLen < lMax) { return false }
            len = newLen
            nBeats = minN
            return true
        }
        for i in 0..<mid where tryJoin(i, regions[i].start, b[regions[mid].last]) {
            startIdx = i
            break
        }
        var i = regions.count - 1
        while i > mid {
            if tryJoin(i, regions[startIdx].start, b[regions[i].last]) {
                endIdx = i
                break
            }
            i -= 1
        }
        let (lenMin, lenMax) = range(len, nBeats)
        return Joined(len: len, lenMin: lenMin, lenMax: lenMax, spanStart: regions[startIdx].start, spanEnd: b[regions[endIdx].last])
    }

    /// Fold sharpness of the onset curve at a beat period: peak / mean of the folded profile
    static func foldSharpness(_ env: [Float], frameRate: Double, period: Double, from: Double, to: Double) -> Double {
        let bins = 96
        var prof = [Double](repeating: 0, count: bins)
        let f0 = Int(JS.max(0, (from * frameRate).rounded(.down)))
        let f1 = Int(JS.min(Double(env.count), (to * frameRate).rounded(.up)))
        let P = period * frameRate
        if f0 < f1 {
            for f in f0..<f1 {
                let x = ((Double(f - f0) / P).truncatingRemainder(dividingBy: 1) * Double(bins)).rounded(.down)
                if let k = JS.index(x), k >= 0 && k < bins { prof[k] += Double(env[f]) }
            }
        }
        var max = 0.0
        var sum = 0.0
        for i in 0..<bins {
            let v = prof[(i + bins - 1) % bins] + prof[i] + prof[(i + 1) % bins]
            if v > max { max = v }
            sum += v
        }
        return sum > 0 ? max / (sum / Double(bins)) : 0
    }

    /// Tempo for a constant grid: rounded, raw and clean values within ±0.06 % compete on the onset fold
    static func chooseTempo(_ env: [Float], frameRate: Double, center: Double, rounded: Double, from: Double, to: Double) -> Double {
        if to - from < 30 { return rounded }
        var cands: [(bpm: Double, rank: Double)] = [(center, 5), (rounded, rounded == center ? 5 : 0)]
        for (i, fr) in [1.0, 2, 3, 12].enumerated() {
            let v = JS.round(center * fr) / fr
            if abs(v / center - 1) <= 0.0006 { cands.append((v, Double(i))) }
        }
        let scored = cands.map { (bpm: $0.bpm, rank: $0.rank, s: foldSharpness(env, frameRate: frameRate, period: 60 / $0.bpm, from: from, to: to)) }
        let top = JS.max(scored.map(\.s))
        let near = scored.filter { $0.s >= top * 0.995 }.jsSorted { a, b in JS.or(a.rank - b.rank, b.s - a.s) }
        return near[0].bpm
    }

    /// Sub-frame peak of the onset curve folded on a beat list, within ±maxShift seconds
    static func foldPeak(_ env: [Float], frameRate: Double, beats: [Double], maxShift: Double) -> (shift: Double, sharpness: Double) {
        let steps = Int(JS.round(maxShift * 2000))
        var best = -1.0
        var bestShift = 0.0
        var sum = 0.0
        env.withUnsafeBufferPointer { e in
            @inline(__always) func sample(_ x: Double) -> Double {
                let fl = x.rounded(.down)
                let f = x - fl
                guard let i = JS.index(fl) else { return 0 * (1 - f) + 0 * f }
                let a = i >= 0 && i < e.count ? Double(e[i]) : 0
                let b = i + 1 >= 0 && i + 1 < e.count ? Double(e[i + 1]) : 0
                return a * (1 - f) + b * f
            }
            for s in -steps...steps {
                let shift = Double(s) / 2000
                var acc = 0.0
                for t in beats { acc += sample((t + shift) * frameRate) }
                sum += acc
                if acc > best {
                    best = acc
                    bestShift = shift
                }
            }
        }
        let mean = sum / Double(2 * steps + 1)
        return (bestShift, mean > 0 ? best / mean : 0)
    }

    /// Bar phase (0..3) of a beat list from reference downbeats, or nil without a clear majority
    static func downbeatVote(_ beats: [Double], _ downbeats: [Double]) -> Int? {
        var votes = [0, 0, 0, 0]
        var j = 0
        for t in downbeats {
            while j + 1 < beats.count && beats[j + 1] <= t { j += 1 }
            let k = j + 1 < beats.count && abs(beats[j + 1] - t) < abs(beats.js(j) - t) ? j + 1 : j
            if abs(beats.js(k) - t) <= 0.07 { votes[k % 4] += 1 }
        }
        let total = votes.reduce(0, +)
        if total < 4 { return nil }
        var best = 0
        for i in 1..<4 where votes[i] > votes[best] { best = i }
        return Double(votes[best]) >= Double(total) * 0.5 ? best : nil
    }

    static func gridBeatTimes(_ grid: BeatGridResult, duration: Double) -> [Double] {
        gridBeatTimes(bpm: grid.bpm, beatOffset: grid.beatOffset, beatMap: grid.beatMap, duration: duration)
    }

    static func gridBeatTimes(bpm: Double, beatOffset: Double, beatMap: [Float]?, duration: Double) -> [Double] {
        if let beatMap { return beatMap.map(Double.init) }
        return Rhythm.gridTimes(offset: beatOffset, period: 60 / bpm, duration: duration)
    }

    static func prepareReference(_ ref: ReferenceBeats, duration: Double) -> PreparedReference? {
        let raw = ref.beats.filter { $0 >= 0 && $0 <= duration }
        if raw.count < 32 { return nil }
        let period = dominantPeriod(raw)
        if !(period > 0.25 && period < 1.25) { return nil }
        return PreparedReference(beats: normalizeLevel(raw, period), downbeats: ref.downbeats, period: period)
    }

    /// Signed distance from each reference beat to the nearest grid beat (s)
    static func offsetsToGrid(_ gridTimes: [Double], _ refBeats: [Double]) -> [Double] {
        var out: [Double] = []
        var j = 0
        let first = gridTimes.js(0), last = gridTimes.js(gridTimes.count - 1)
        for b in refBeats {
            if b < first - 0.5 || b > last + 0.5 { continue }
            while j + 1 < gridTimes.count && gridTimes[j + 1] <= b { j += 1 }
            let lo = b - gridTimes.js(j)
            let hi = (j + 1 < gridTimes.count ? gridTimes[j + 1] : .infinity) - b
            out.append(abs(lo) <= abs(hi) ? lo : -hi)
        }
        return out
    }

    /// Same tempo level, same beat and no drift: ≥ 90 % of the reference beats within 40 ms (constant offset removed)
    static func agreesWithReference(_ gridTimes: [Double], gridBpm: Double, _ ref: PreparedReference) -> Bool {
        if gridTimes.count < 8 { return false }
        let ratio = gridBpm / (60 / ref.period)
        if abs(ratio - 1) > 0.015 { return false }
        let offs = offsetsToGrid(gridTimes, ref.beats)
        if offs.count < 8 { return false }
        let sorted = offs.jsSortedAscending()
        let median = sorted[sorted.count / 2]
        if abs(median) > JS.min(0.06, ref.period * 0.15) { return false }
        let hit = offs.filter { abs($0 - median) <= 0.04 }.count
        return Double(hit) / Double(offs.count) >= 0.9
    }

    /// Repair a beat map where it leaves the reference's pulse (local offset departs by more than 35 ms)
    static func patchMapWithReference(_ map: [Float], _ ref: PreparedReference) -> (map: [Float], patched: Int) {
        let n = map.count
        let rb = ref.beats
        var nearest = [Double](repeating: 0, count: n)
        var dev = [Double](repeating: 0, count: n)
        var j = 0
        for i in 0..<n {
            let m = Double(map[i])
            while j + 1 < rb.count && rb[j + 1] <= m { j += 1 }
            let a = rb.js(j)
            let b = j + 1 < rb.count ? rb[j + 1] : .infinity
            let r = abs(a - m) <= abs(b - m) ? a : b
            nearest[i] = r
            dev[i] = r - m
        }
        let valid = dev.filter { abs($0) < ref.period / 2 }.jsSortedAscending()
        if valid.count < 16 { return (map, 0) }
        let med = valid[valid.count / 2]
        var out = map
        var patched = 0
        var local: [Double] = []
        for i in 0..<n {
            local.removeAll(keepingCapacity: true)
            for k in Swift.max(0, i - 4)...Swift.min(n - 1, i + 4) { local.append(dev[k]) }
            local = local.jsSortedAscending()
            let lm = local[local.count / 2]
            if abs(lm - med) > 0.035 && abs(dev[i]) < ref.period / 2 {
                out[i] = Float(nearest[i] - med)
                patched += 1
            }
        }
        if n > 1 {
            for i in 1..<n where Double(out[i]) <= Double(out[i - 1]) + ref.period * 0.5 {
                out[i] = Float(Double(out[i - 1]) + ref.period)
            }
        }
        return (out, patched)
    }

    /// Same tempo level (±1.5 %) and on the same beat as the reference
    static func sameBeatAsReference(_ gridTimes: [Double], gridBpm: Double, _ ref: PreparedReference) -> Bool {
        if gridTimes.count < 8 { return false }
        if abs(gridBpm / (60 / ref.period) - 1) > 0.015 { return false }
        let offs = offsetsToGrid(gridTimes, ref.beats)
        if offs.count < 8 { return false }
        let near = offs.filter { abs($0) <= ref.period * 0.125 }.count
        return Double(near) / Double(offs.count) >= 0.75
    }

    /// Put a grid on the reference's tempo level when it sits exactly one octave away
    static func matchReferenceLevel(_ grid: BeatGridResult, duration: Double, _ ref: PreparedReference) -> (bpm: Double, beatOffset: Double, beatMap: [Float]?)? {
        let ratio = grid.bpm / (60 / ref.period)
        let times = gridBeatTimes(grid, duration: duration)
        if times.count < 16 { return nil }
        if abs(ratio - 0.5) < 0.0075 {
            if grid.beatMap != nil {
                var m: [Double] = []
                for i in 0..<times.count {
                    m.append(times[i])
                    if i + 1 < times.count { m.append((times[i] + times[i + 1]) / 2) }
                }
                return (grid.bpm * 2, grid.beatOffset, m.map { Float($0) })
            }
            let period = 30 / grid.bpm
            return (grid.bpm * 2, grid.beatOffset.truncatingRemainder(dividingBy: period), nil)
        }
        if abs(ratio - 2) < 0.03 {
            let evens = times.enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
            let odds = times.enumerated().filter { $0.offset % 2 == 1 }.map(\.element)
            func score(_ t: [Double]) -> Int { offsetsToGrid(t, ref.beats).filter { abs($0) <= 0.06 }.count }
            let pick = score(evens) >= score(odds) ? evens : odds
            if grid.beatMap != nil { return (grid.bpm / 2, pick[0], pick.map { Float($0) }) }
            let period = 120 / grid.bpm
            return (grid.bpm / 2, (pick[0].truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period), nil)
        }
        return nil
    }

    static func gridFromReferenceBeats(_ onset: OnsetData, duration: Double, _ ref: PreparedReference) -> BeatGridResult? {
        let b = ref.beats
        if b.count < 32 { return nil }
        let regions = constRegions(b)
        let joined = regions.isEmpty ? nil : joinRegions(regions, b)
        let trackSpan = b[b.count - 1] - b[0]
        let env = onset.env, frameRate = onset.frameRate

        if let joined, (joined.spanEnd - joined.spanStart) / trackSpan >= 0.75 {
            // --- constant grid
            let centerBpm = 60 / joined.len
            let bpm = chooseTempo(env, frameRate: frameRate, center: centerBpm,
                                  rounded: roundBpmWithinRange(60 / joined.lenMax, centerBpm, 60 / joined.lenMin),
                                  from: b[0], to: b[b.count - 1])
            let period = 60 / bpm
            var anchor = joined.spanStart
            var adj = 0.0
            var adjN = 0.0
            for t in b {
                var off = (t - anchor).truncatingRemainder(dividingBy: period)
                if off < 0 { off += period }
                if off > period / 2 { off -= period }
                if abs(off) < maxPhaseErr {
                    adj += off
                    adjN += 1
                }
            }
            if adjN != 0 { anchor += adj / adjN }
            var offset = (anchor.truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period)
            let fp = foldPeak(env, frameRate: frameRate, beats: gridBeatTimes(bpm: bpm, beatOffset: offset, beatMap: nil, duration: duration), maxShift: 0.06)
            if fp.sharpness > 1.15 {
                offset = ((offset + fp.shift).truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period)
            }
            let gridTimes = gridBeatTimes(bpm: bpm, beatOffset: offset, beatMap: nil, duration: duration)
            let devs = b.map { t -> Double in
                let k = JS.round((t - offset) / period)
                return abs(t - (offset + k * period))
            }.jsSortedAscending()
            let db = downbeatVote(gridTimes, ref.downbeats)
            return BeatGridResult(bpm: JS.round(bpm * 1000) / 1000, beatOffset: offset, beatMap: nil, downbeatIndex: db ?? 0,
                                  confidence: 0.95, driftMs: JS.round(devs[devs.count / 2] * 10000) / 10, downbeatLocked: db != nil,
                                  source: bpm != centerBpm ? "beatthis-const-rounded" : "beatthis-const")
        }

        // --- variable tempo: ironed beat map (each steady region evened out)
        var ironed: [Double] = []
        for r in regions {
            var k = r.first
            while k < r.last {
                ironed.append(r.start + Double(k - r.first) * r.len)
                k += 1
            }
        }
        ironed.append(b[b.count - 1])
        let fp = foldPeak(env, frameRate: frameRate, beats: ironed, maxShift: 0.06)
        let shift = fp.sharpness > 1.15 ? fp.shift : 0
        let map = ironed.map { Float($0 + shift) }
        let mapTimes = map.map(Double.init)
        let period = dominantPeriod(mapTimes)
        var dev = 0.0
        if map.count > 1 {
            for i in 1..<map.count { dev = JS.max(dev, abs(mapTimes[i] - mapTimes[i - 1] - period)) }
        }
        let db = downbeatVote(mapTimes, ref.downbeats)
        return BeatGridResult(bpm: JS.round((60 / period) * 100) / 100,
                              beatOffset: (mapTimes[0].truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period),
                              beatMap: map, downbeatIndex: db ?? 0, confidence: 0.9, driftMs: JS.round(dev * 1000),
                              downbeatLocked: db != nil, source: "beatthis-map")
    }
}
