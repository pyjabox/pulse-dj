import Foundation

// Port of web/src/audio/dsp/structure.ts (bars, sections, mix points, style fingerprint) and the
// web/src/audio/beatGrid.ts helpers it uses

/// web/src/audio/beatGrid.ts BeatGridSource (constant grid or per-beat map)
struct AnalysisGrid {
    var bpm: Double
    var beatOffset: Double
    var downbeatIndex: Int
    var beatMap: [Float]?
    var downbeatLocked: Bool

    private var map: [Float]? { (beatMap?.count ?? 0) >= 8 ? beatMap : nil }
    /// `!track.bpm`
    private var noTempo: Bool { bpm == 0 || bpm.isNaN }

    /// Continuous beat position at time t
    func beatPosition(at t: Double) -> Double? {
        if let m = map {
            let n = m.count
            let m0 = Double(m[0]), m1 = Double(m[1]), last = Double(m[n - 1]), prev = Double(m[n - 2])
            if t <= m0 { return (t - m0) / (m1 - m0) }
            if t >= last { return Double(n - 1) + (t - last) / (last - prev) }
            var lo = 0
            var hi = n - 1
            while hi - lo > 1 {
                let mid = (lo + hi) >> 1
                if Double(m[mid]) <= t { lo = mid } else { hi = mid }
            }
            return Double(lo) + (t - Double(m[lo])) / (Double(m[hi]) - Double(m[lo]))
        }
        if noTempo { return nil }
        return (t - beatOffset) / (60 / bpm)
    }

    /// Time (seconds) of a continuous beat position
    func time(at pos: Double) -> Double? {
        if let m = map {
            let n = m.count
            if pos <= 0 { return Double(m[0]) + pos * (Double(m[1]) - Double(m[0])) }
            if pos >= Double(n - 1) { return Double(m[n - 1]) + (pos - Double(n - 1)) * (Double(m[n - 1]) - Double(m[n - 2])) }
            let i = Int(pos.rounded(.down))
            return Double(m[i]) + (pos - Double(i)) * (Double(m[i + 1]) - Double(m[i]))
        }
        if noTempo { return nil }
        return beatOffset + pos * (60 / bpm)
    }
}

struct StructureResult {
    var downbeatIndex: Int
    var bars: BarFeatures
    var sections: [TrackSection]
    var mix: MixPoints
    var style: StyleFeatures
}

/// Short-time spectra (2048-point frames, no overlap)
struct SpectralFrames: Sendable {
    var frames: Int
    var hopSec: Double
    /// frames × 24 bands
    var bandPow: [Float]
    var totalPow: [Float]
    /// 250...3500 Hz
    var midPow: [Float]
    /// 1 − spectral flatness in the mid band
    var midTonal: [Float]
    var centroid: [Float]
    var sideMidPow: [Float]?
}

enum Structure {
    static let nBands = 24
    static let fftSize = 2048
    static let drumsOn = 0.42

    /// Finite values only, sorted, value at p
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let arr = values.filter(\.isFinite).jsSortedAscending()
        if arr.isEmpty { return 0 }
        return arr[Swift.min(arr.count - 1, Swift.max(0, Int((p * Double(arr.count)).rounded(.down))))]
    }

    static func mean<C: Collection>(_ values: C) -> Double where C.Element == Double {
        var s = 0.0
        var n = 0
        for v in values where v.isFinite {
            s += v
            n += 1
        }
        return n != 0 ? s / Double(n) : 0
    }

    static func zscore(_ values: [Double]) -> [Double] {
        let m = mean(values)
        var v = 0.0
        for x in values { v += (x - m) * (x - m) }
        let sd = JS.or((v / Double(Swift.max(1, values.count))).squareRoot(), 1)
        return values.map { ($0 - m) / sd }
    }

    /// Percentile rank of each value in [0, 1]
    static func rankNormalize(_ values: [Double]) -> [Double] {
        let idx = values.enumerated().map { (v: $0.element, i: $0.offset) }.jsSorted { a, b in a.v - b.v }
        var out = [Double](repeating: 0, count: values.count)
        for (r, e) in idx.enumerated() { out[e.i] = values.count > 1 ? Double(r) / Double(values.count - 1) : 0.5 }
        return out
    }

    static func computeSpectralFrames(mono: [Float], side: [Float]?, sampleRate: Double) -> SpectralFrames {
        let N = fftSize
        let win = (0..<N).map { 0.5 - 0.5 * JS.cos((2 * Double.pi * Double($0)) / Double(N - 1)) }
        let hop = N
        let frames = Swift.max(0, Int((Double(mono.count - N) / Double(hop)).rounded(.down)) + 1)
        let binHz = sampleRate / Double(N)
        let fMin = 40.0
        let fMax = JS.min(10000, sampleRate / 2 - binHz)
        let edges = (0...nBands).map { fMin * JS.pow(fMax / fMin, Double($0) / Double(nBands)) }
        var binBand = [Int](repeating: -1, count: N / 2)
        for k in 1..<(N / 2) {
            let f = Double(k) * binHz
            for b in 0..<nBands where f >= edges[b] && f < edges[b + 1] {
                binBand[k] = b
                break
            }
        }
        let midLo = Int((250 / binHz).rounded(.up))
        let midHi = Int((3500 / binHz).rounded(.down))

        var bandPow = [Float](repeating: 0, count: frames * nBands)
        var totalPow = [Float](repeating: 0, count: frames)
        var midPow = totalPow, midTonal = totalPow, centroid = totalPow
        let fft = Radix2FFT(size: N)

        // Frames are independent: computed in parallel, each exactly as the sequential loop would
        let chunks = Swift.max(1, Swift.min(16, frames / 64))
        let bands = binBand
        let outputs = [bandPow, totalPow, midPow, midTonal, centroid].map { arr -> UnsafeMutableBufferPointer<Float> in
            let buf = UnsafeMutableBufferPointer<Float>.allocate(capacity: Swift.max(1, arr.count))
            buf.initialize(repeating: 0)
            return buf
        }
        defer { outputs.forEach { $0.deallocate() } }
        let bp = SharedPointer(outputs[0].baseAddress!), tp = SharedPointer(outputs[1].baseAddress!), mp = SharedPointer(outputs[2].baseAddress!)
        let mt = SharedPointer(outputs[3].baseAddress!), cp = SharedPointer(outputs[4].baseAddress!)
        if frames > 0 { mono.withUnsafeBufferPointer { mono in
            let x = SharedPointer(mono.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                let re = UnsafeMutablePointer<Double>.allocate(capacity: N)
                let im = UnsafeMutablePointer<Double>.allocate(capacity: N)
                defer {
                    re.deallocate()
                    im.deallocate()
                }
                var fr = chunk * frames / chunks
                let frEnd = (chunk + 1) * frames / chunks
                while fr < frEnd {
                    let off = fr * hop
                    for i in 0..<N {
                        re[i] = Double(x[off + i]) * win[i]
                        im[i] = 0
                    }
                    fft.transform(re, im)
                    var tot = 0.0, cNum = 0.0, mid = 0.0, logSum = 0.0, linSum = 0.0
                    var midCount = 0
                    for k in 1..<(N / 2) {
                        let p = re[k] * re[k] + im[k] * im[k]
                        let b = bands[k]
                        if b >= 0 { bp[fr * nBands + b] = Float(Double(bp[fr * nBands + b]) + p) }
                        tot += p
                        cNum += p * Double(k) * binHz
                        if k >= midLo && k <= midHi {
                            mid += p
                            logSum += JS.log(p + 1e-12)
                            linSum += p
                            midCount += 1
                        }
                    }
                    tp[fr] = Float(tot)
                    mp[fr] = Float(mid)
                    cp[fr] = Float(tot > 0 ? cNum / tot : 0)
                    if midCount > 0 && linSum > 1e-9 {
                        let flatness = JS.exp(logSum / Double(midCount)) / (linSum / Double(midCount))
                        mt[fr] = Float(1 - JS.min(1, flatness))
                    }
                    fr += 1
                }
            }
        } }
        bandPow = Array(outputs[0].prefix(bandPow.count))
        totalPow = Array(outputs[1].prefix(frames))
        midPow = Array(outputs[2].prefix(frames))
        midTonal = Array(outputs[3].prefix(frames))
        centroid = Array(outputs[4].prefix(frames))

        // Side channel mid-band energy (time-domain band-pass)
        var sideMidPow: [Float]?
        if let side {
            var sidePeak = 0.0
            var i = 0
            while i < side.count {
                sidePeak = JS.max(sidePeak, abs(Double(side[i])))
                i += 7
            }
            if sidePeak > 1e-3 {
                var out = [Float](repeating: 0, count: frames)
                let hpA = JS.exp((-2 * Double.pi * 250) / sampleRate)
                let lpA = 1 - JS.exp((-2 * Double.pi * 3500) / sampleRate)
                var px = 0.0, py = 0.0, lp = 0.0
                side.withUnsafeBufferPointer { s in
                    for fr in 0..<frames {
                        let off = fr * hop
                        var acc = 0.0
                        for i in off..<(off + hop) {
                            let x = Double(s[i])
                            let y = hpA * (py + x - px)
                            px = x
                            py = y
                            lp += lpA * (y - lp)
                            acc += lp * lp
                        }
                        out[fr] = Float((acc / Double(hop)) * Double(N) * Double(N) * 0.375 * 0.5)
                    }
                }
                sideMidPow = out
            }
        }
        return SpectralFrames(frames: frames, hopSec: Double(hop) / sampleRate, bandPow: bandPow, totalPow: totalPow,
                              midPow: midPow, midTonal: midTonal, centroid: centroid, sideMidPow: sideMidPow)
    }

    /// Downbeat phase (0..3) from bar-level spectral change + "tracks start on bar 1" prior
    static func detectDownbeatPhase(_ spec: SpectralFrames, _ grid: AnalysisGrid, _ onset: OnsetData, duration: Double) -> Int {
        let lastPos = grid.beatPosition(at: duration) ?? 0
        let nBeats = lastPos.rounded(.down)
        if nBeats < 16 { return grid.downbeatIndex }

        var beatVec: [[Double]] = []
        var beatKick: [Double] = []
        var beatIdx: [Int] = []
        var k = 0.0
        while k < nBeats {
            defer { k += 1 }
            guard let t0 = grid.time(at: k), let t1 = grid.time(at: k + 1), !(t0 < 0) else { continue }
            let f0 = (t0 / spec.hopSec).rounded(.down)
            let f1 = JS.max(f0 + 1, (t1 / spec.hopSec).rounded(.down))
            var v = [Double](repeating: 0, count: nBands)
            var n = 0
            var f = f0
            while f < f1 && f < Double(spec.frames) {
                let fi = Int(f)
                for b in 0..<nBands { v[b] += Double(spec.bandPow[fi * nBands + b]) }
                n += 1
                f += 1
            }
            if n == 0 { continue }
            for b in 0..<nBands { v[b] = JS.log10(v[b] / Double(n) + 1e-9) }
            beatVec.append(v)
            beatIdx.append(Int(k))
            let kf = jsRoundIndex(t0 * onset.frameRate)
            var kick = 0.0
            for d in -2...2 { kick += onset.kickEnv.or0(kf.map { $0 + d }) }
            beatKick.append(kick)
        }
        if beatVec.count < 16 { return grid.downbeatIndex }

        var scores = [0.0, 0.0, 0.0, 0.0]
        var counts = [0, 0, 0, 0]
        for i in 2..<(beatVec.count - 2) {
            var d = 0.0
            for b in 0..<nBands {
                let before = (beatVec[i - 1][b] + beatVec[i - 2][b]) / 2
                let after = (beatVec[i][b] + beatVec[i + 1][b]) / 2
                d += abs(after - before)
            }
            let phase = ((beatIdx[i] % 4) + 4) % 4
            scores[phase] += d + 0.15 * beatKick[i]
            counts[phase] += 1
        }
        for p in 0..<4 { scores[p] /= Double(Swift.max(1, counts[p])) }

        let strong = percentile(beatKick, 0.6)
        if let firstStrong = beatKick.firstIndex(where: { $0 >= strong }) {
            let p = ((beatIdx[firstStrong] % 4) + 4) % 4
            let range = JS.max(scores) - JS.min(scores)
            scores[p] += range * 0.35
        }
        var best = 0
        for p in 1..<4 where scores[p] > scores[best] { best = p }
        return best
    }

    static func analyze(mono: [Float], spec: SpectralFrames, sampleRate: Double, duration: Double, grid gridIn: AnalysisGrid, onset: OnsetData) -> StructureResult {
        let downbeatIndex = gridIn.bpm != 0 && !gridIn.bpm.isNaN && !gridIn.downbeatLocked
            ? detectDownbeatPhase(spec, gridIn, onset, duration: duration) : gridIn.downbeatIndex
        var grid = gridIn
        grid.downbeatIndex = downbeatIndex

        // ---- Bars (downbeat to downbeat) ----
        var barStarts: [Double] = []
        var barEnds: [Double] = []
        let startPos = grid.beatPosition(at: 0) ?? 0
        let dbi = Double(downbeatIndex)
        var k = ((startPos - dbi - 1e-6) / 4).rounded(.up) * 4 + dbi
        for _ in 0..<4000 {
            guard let t0 = grid.time(at: k), let t1 = grid.time(at: k + 4), !(t0 >= duration) else { break }
            if t0 >= 0 && duration - t0 > (t1 - t0) * 0.5 {
                barStarts.append(t0)
                barEnds.append(JS.min(t1, duration))
            }
            k += 4
        }
        let nBars = barStarts.count

        if nBars < 8 || spec.frames < 16 {
            return StructureResult(
                downbeatIndex: downbeatIndex,
                bars: BarFeatures(count: 0, start: [], energy: [], vocal: [], drums: []),
                sections: [TrackSection(start: 0, end: duration, startBar: 0, bars: 0, label: .main, energy: 0.5, vocal: 0.5, drums: 0.5)],
                mix: MixPoints(mixIn: 0, introEnd: JS.min(duration, 30), introBars: 0, outroStart: JS.max(0, duration - 30), mixOutEnd: duration,
                               outroBars: 0, beatlessIntroBars: 0, beatlessOutroBars: 0, introQuality: 0.3, outroQuality: 0.3),
                style: StyleFeatures(timbre: [Double](repeating: 0, count: nBands), groove: [0, 0], density: 0, brightness: 0, kick: 0,
                                     loudnessRange: 0, vocalRaw: 0)
            )
        }

        // ---- Per-bar raw features ----
        var loudDb: [Double] = [], midShare: [Double] = [], tonal: [Double] = [], centerness: [Double] = []
        var drumsRaw: [Double] = [], percRaw: [Double] = [], centroidBar: [Double] = []
        var bandDb: [[Double]] = []
        let hasSide = spec.sideMidPow != nil
        let env = onset.env, kickEnv = onset.kickEnv, frameRate = onset.frameRate

        for b in 0..<nBars {
            let f0 = Int(JS.max(0, (barStarts[b] / spec.hopSec).rounded(.down)))
            let f1 = Int(JS.min(Double(spec.frames), JS.max(Double(f0 + 1), (barEnds[b] / spec.hopSec).rounded(.down))))
            var tot = 0.0, mid = 0.0, ton = 0.0, sideMid = 0.0, cen = 0.0
            var bands = [Double](repeating: 0, count: nBands)
            var n = 0
            if f0 < f1 {
                for f in f0..<f1 {
                    tot += Double(spec.totalPow[f])
                    mid += Double(spec.midPow[f])
                    ton += Double(spec.midTonal[f])
                    cen += Double(spec.centroid[f])
                    if let s = spec.sideMidPow { sideMid += Double(s[f]) }
                    for q in 0..<nBands { bands[q] += Double(spec.bandPow[f * nBands + q]) }
                    n += 1
                }
            }
            let nd = Double(Swift.max(1, n))
            loudDb.append(10 * JS.log10(tot / nd + 1e-9))
            midShare.append(10 * JS.log10((mid + 1e-9) / (tot + 1e-9)))
            tonal.append(ton / nd)
            centroidBar.append(cen / nd)
            centerness.append(hasSide ? 10 * JS.log10((mid + 1e-9) / (sideMid + 1e-9)) : 0)
            bandDb.append(bands.map { 10 * JS.log10($0 / nd + 1e-9) })

            // Drum presence = kick onsets on the 4 beats of the bar
            let pos0 = grid.beatPosition(at: barStarts[b]) ?? 0
            var kick = 0.0
            for j in 0..<4 {
                guard let tb = grid.time(at: JS.round(pos0) + Double(j)) else { continue }
                let fb = jsRoundIndex(tb * frameRate)
                var m = 0.0
                for d in -2...2 { m = JS.max(m, kickEnv.or0(fb.map { $0 + d })) }
                kick += m
            }
            drumsRaw.append(kick / 4)
            let e0 = Int((barStarts[b] * frameRate).rounded(.down))
            let e1 = Int((barEnds[b] * frameRate).rounded(.down))
            var perc = 0.0
            var i = e0
            while i < e1 && i < env.count {
                perc += env.or0(i)
                i += 1
            }
            percRaw.append(perc / Double(Swift.max(1, e1 - e0)))
        }

        // ---- Normalized bar features ----
        let loudRef = percentile(loudDb, 0.95)
        let energyN = loudDb.map { JS.max(0, JS.min(1, 1 + ($0 - loudRef) / 14)) }
        let drumRef = JS.or(percentile(drumsRaw, 0.85), 1e-6)
        let drumsN = drumsRaw.enumerated().map { energyN[$0.offset] < 0.15 ? 0 : JS.max(0, JS.min(1, $0.element / drumRef)) }
        let midShareZ = zscore(midShare)
        let tonalZ = zscore(tonal)
        let centerZ = hasSide ? zscore(centerness) : nil
        let vocalZ = midShareZ.indices.map { i in midShareZ[i] + tonalZ[i] + (centerZ.map { 0.7 * $0[i] } ?? 0) }
        let vocalN = rankNormalize(vocalZ).enumerated().map { energyN[$0.offset] < 0.15 ? 0 : $0.element }

        // ---- Novelty-based segmentation on phrase boundaries ----
        var bandZ = [[Double]](repeating: [Double](repeating: 0, count: nBands), count: nBars)
        for q in 0..<nBands {
            let col = zscore(bandDb.map { $0[q] })
            for (b, v) in col.enumerated() { bandZ[b][q] = v * 0.45 }
        }
        let eZ = zscore(energyN)
        let dZ = zscore(drumsN)
        let vZ = zscore(vocalN)
        let feat = bandZ.enumerated().map { $0.element + [eZ[$0.offset] * 1.6, dZ[$0.offset] * 2.0, vZ[$0.offset] * 1.4] }
        func dist(_ a: [Double], _ c: [Double]) -> Double {
            var s = 0.0
            for i in 0..<a.count { s += (a[i] - c[i]) * (a[i] - c[i]) }
            return s.squareRoot()
        }

        let W = 4
        var novelty = [Double](repeating: 0, count: nBars)
        if nBars - 1 > 2 {
            for i in 2..<(nBars - 1) {
                let L0 = Swift.max(0, i - W)
                let R1 = Swift.min(nBars, i + W)
                var cross = 0.0, within = 0.0
                var nc = 0, nw = 0
                for a in L0..<i {
                    for c in i..<R1 {
                        cross += dist(feat[a], feat[c])
                        nc += 1
                    }
                }
                for a in L0..<i {
                    for c in (a + 1)..<Swift.max(a + 1, i) {
                        within += dist(feat[a], feat[c])
                        nw += 1
                    }
                }
                for a in i..<R1 {
                    for c in (a + 1)..<Swift.max(a + 1, R1) {
                        within += dist(feat[a], feat[c])
                        nw += 1
                    }
                }
                novelty[i] = cross / Double(Swift.max(1, nc)) - within / Double(Swift.max(1, nw))
            }
        }

        func phraseWeight(_ i: Int) -> Double { i % 8 == 0 ? 1 : i % 4 == 0 ? 0.8 : 0.35 }
        var scored = novelty.enumerated().map { (i: $0.offset, s: JS.max(0, $0.element) * phraseWeight($0.offset)) }

        // Drum on/off switches are always strong boundaries
        if nBars - 1 > 2 {
            for i in 2..<(nBars - 1) {
                let before = (drumsN[i - 1] + drumsN[i - 2]) / 2
                let after = (drumsN[i] + (i + 1 < nBars ? drumsN[i + 1] : drumsN[i])) / 2
                if (before < drumsOn) != (after < drumsOn) && abs(after - before) > 0.3 {
                    scored[i].s += 2.5 * phraseWeight(i) + 0.5
                }
            }
        }

        let sMean = mean(scored.map(\.s))
        let sStd = JS.or(mean(scored.map { ($0.s - sMean) * ($0.s - sMean) }).squareRoot(), 1)
        let candidates = scored
            .filter { $0.i >= 2 && $0.i <= nBars - 2 && $0.s > sMean + 0.35 * sStd }
            .filter { x in
                for d in -2...2 where d != 0 {
                    let j = x.i + d
                    if (j >= 0 && j < scored.count ? scored[j].s : -1) > x.s { return false }
                }
                return true
            }
            .jsSorted { a, b in b.s - a.s }

        var boundaries = [0]
        for c in candidates {
            let minLen = c.i < 16 || nBars - c.i < 16 ? 4 : 8
            if boundaries.allSatisfy({ abs($0 - c.i) >= minLen }) && nBars - c.i >= 4 { boundaries.append(c.i) }
        }
        boundaries.sort()
        boundaries.append(nBars)

        // ---- Sections + labels ----
        let mainLevel = percentile(energyN, 0.7)
        let peakLevel = percentile(energyN, 0.9)
        var sections: [TrackSection] = []
        for s in 0..<(boundaries.count - 1) {
            let a = boundaries[s], c = boundaries[s + 1]
            if c <= a { continue }
            sections.append(TrackSection(start: barStarts[a], end: barEnds[c - 1], startBar: a, bars: c - a, label: .main,
                                         energy: mean(energyN[a..<c]), vocal: mean(vocalN[a..<c]), drums: mean(drumsN[a..<c])))
        }

        var firstDrumBar = drumsN.indices.first { drumsN[$0] >= drumsOn && ($0 + 1 < nBars ? drumsN[$0 + 1] : drumsN[$0]) >= drumsOn } ?? -1
        if firstDrumBar < 0 { firstDrumBar = 0 }
        var lastDrumBar = nBars - 1
        var bb = nBars - 1
        while bb > firstDrumBar {
            if drumsN[bb] >= drumsOn && (bb - 1 >= 0 ? drumsN[bb - 1] : 0) >= drumsOn {
                lastDrumBar = bb
                break
            }
            bb -= 1
        }

        func isFullForIntro(_ s: TrackSection) -> Bool { s.drums >= drumsOn && s.energy >= mainLevel - 0.06 && s.vocal >= 0.3 }
        func isFullForOutro(_ s: TrackSection) -> Bool { s.drums >= drumsOn && s.energy >= mainLevel - 0.06 }
        let maxIntroBars = 32
        for s in 0..<Swift.max(0, sections.count - 1) {
            if isFullForIntro(sections[s]) || sections[s].startBar > firstDrumBar + maxIntroBars - 4 { break }
            sections[s].label = .intro
        }
        var si = sections.count - 1
        while si > 0 {
            if sections[si].label == .intro || isFullForOutro(sections[si]) { break }
            sections[si].label = .outro
            si -= 1
        }
        for s in 0..<sections.count where sections[s].label == .main {
            let sec = sections[s]
            if sec.drums < drumsOn * 0.85 {
                sections[s].label = .breakdown
            } else if sec.energy >= peakLevel - 0.04 {
                sections[s].label = .peak
            } else if s + 1 < sections.count && sections[s + 1].energy > sec.energy + 0.08 && sec.bars <= 16 {
                sections[s].label = .build
            }
        }

        // ---- Mix points ----
        func vocalAt(_ b: Int) -> Double { vocalN.js(b) }
        func consecutiveVocal(_ b: Int) -> Bool { vocalAt(b) > 0.62 && vocalN.or0(b + 1) > 0.62 }
        func slice(_ arr: [Double], _ from: Int, _ to: Int) -> ArraySlice<Double> {
            let lo = Swift.min(Swift.max(0, from), arr.count), hi = Swift.min(Swift.max(0, to), arr.count)
            return lo < hi ? arr[lo..<hi] : []
        }

        var introEndBar = firstDrumBar
        if let firstFull = sections.first(where: { $0.startBar > firstDrumBar && $0.label != .intro }),
           firstFull.startBar <= firstDrumBar + maxIntroBars {
            introEndBar = firstFull.startBar
        } else {
            introEndBar = firstDrumBar + 16
        }
        let drumOnlyVocal = mean(slice(vocalN, firstDrumBar, Swift.min(nBars, firstDrumBar + 4)))
        var b = firstDrumBar + 4
        while b < introEndBar {
            if consecutiveVocal(b) && vocalAt(b) > drumOnlyVocal + 0.2 {
                introEndBar = b
                break
            }
            b += 1
        }
        introEndBar = Swift.min(nBars - 1, firstDrumBar + Int((Double(Swift.max(0, introEndBar - firstDrumBar)) / 4).rounded(.down)) * 4)
        let introBars = Swift.max(0, introEndBar - firstDrumBar)

        var lastVocalBar = firstDrumBar
        b = lastDrumBar - 1
        while b > firstDrumBar {
            if consecutiveVocal(b) {
                lastVocalBar = b + 1
                break
            }
            b -= 1
        }
        func phraseCeil(_ b: Int) -> Int { firstDrumBar + Int((Double(b - firstDrumBar) / 8).rounded(.up)) * 8 }
        var outroStartBar = phraseCeil(lastVocalBar + 1)
        if lastDrumBar + 1 - outroStartBar < 8 {
            outroStartBar = firstDrumBar + Int((Double(lastDrumBar + 1 - 16 - firstDrumBar) / 4).rounded(.down)) * 4
        }
        if lastDrumBar + 1 - outroStartBar > 32 {
            outroStartBar = firstDrumBar + Int((Double(lastDrumBar + 1 - 32 - firstDrumBar) / 8).rounded(.up)) * 8
        }
        outroStartBar = Swift.max(firstDrumBar + Swift.max(4, introBars), Swift.min(nBars - 1, outroStartBar))
        let outroBars = Swift.max(0, lastDrumBar + 1 - outroStartBar)

        let introVocal = introBars > 0 ? mean(slice(vocalN, firstDrumBar, introEndBar)) : 1
        let outroVocal = outroBars > 0 ? mean(slice(vocalN, outroStartBar, lastDrumBar + 1)) : 1
        let introQuality = JS.max(0, JS.min(1, (Double(Swift.min(introBars, 32)) / 32) * 0.6 + (1 - introVocal) * 0.4))
        let outroQuality = JS.max(0, JS.min(1, (Double(Swift.min(outroBars, 32)) / 32) * 0.6 + (1 - outroVocal) * 0.4))

        let mix = MixPoints(
            mixIn: barStarts[firstDrumBar],
            introEnd: introEndBar < nBars ? barStarts[introEndBar] : barEnds[nBars - 1],
            introBars: introBars,
            outroStart: barStarts[Swift.min(nBars - 1, outroStartBar)],
            mixOutEnd: barEnds[lastDrumBar],
            outroBars: outroBars,
            beatlessIntroBars: firstDrumBar,
            beatlessOutroBars: nBars - 1 - lastDrumBar,
            introQuality: introQuality,
            outroQuality: outroQuality
        )

        // ---- Style fingerprint ----
        let groovyBars = drumsN.indices.filter { drumsN[$0] >= drumsOn }
        let styleBars = groovyBars.count >= 8 ? groovyBars : Array(0..<nBars)
        var timbre = [Double](repeating: 0, count: nBands)
        for sb in styleBars { for q in 0..<nBands { timbre[q] += bandDb[sb][q] } }
        for q in 0..<nBands { timbre[q] /= Double(styleBars.count) }
        let tMean = mean(timbre)
        for q in 0..<nBands { timbre[q] = JS.round((timbre[q] - tMean) * 10) / 10 }

        // Groove: onset strength on the beat vs 8th and 16th off-beats
        var gOn = 0.0, g8 = 0.0, g16 = 0.0
        let lastPos = (grid.beatPosition(at: duration) ?? 0).rounded(.down)
        func sample(_ pos: Double) -> Double {
            guard let t = grid.time(at: pos), !(t < 0) else { return 0 }
            let f = jsRoundIndex(t * frameRate)
            var m = 0.0
            for d in -2...2 { m = JS.max(m, env.or0(f.map { $0 + d })) }
            return m
        }
        var kb = 0.0
        while kb < lastPos - 1 {
            gOn += sample(kb)
            g8 += sample(kb + 0.5)
            g16 += (sample(kb + 0.25) + sample(kb + 0.75)) / 2
            kb += 1
        }
        let groove = gOn > 0 ? [JS.round((g8 / gOn) * 100) / 100, JS.round((g16 / gOn) * 100) / 100] : [0.0, 0.0]

        let styleLoud = styleBars.map { loudDb[$0] }
        let style = StyleFeatures(
            timbre: timbre,
            groove: groove,
            density: JS.round(mean(styleBars.map { percRaw[$0] }) * 1000) / 1000,
            brightness: JS.round(mean(styleBars.map { centroidBar[$0] })),
            kick: JS.round(mean(styleBars.map { drumsRaw[$0] }) * 1000) / 1000,
            loudnessRange: JS.round((percentile(styleLoud, 0.95) - percentile(styleLoud, 0.1)) * 10) / 10,
            vocalRaw: JS.round((mean(styleBars.map { tonal[$0] }) * 10 + mean(styleBars.map { midShare[$0] }) * 0.2
                + (hasSide ? mean(styleBars.map { centerness[$0] }) * 0.15 : 0)) * 100) / 100
        )

        func toU8(_ arr: [Double]) -> [UInt8] { arr.map { AnalysisCodec.uint8(JS.round(JS.max(0, JS.min(1, $0)) * 255)) } }
        return StructureResult(
            downbeatIndex: downbeatIndex,
            bars: BarFeatures(count: nBars, start: barStarts.map { Float($0) }, energy: toU8(energyN), vocal: toU8(vocalN), drums: toU8(drumsN)),
            sections: sections,
            mix: mix,
            style: style
        )
    }
}

