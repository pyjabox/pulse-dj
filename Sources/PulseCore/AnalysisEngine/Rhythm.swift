// Port of web/src/audio/dsp/rhythm.ts (onset envelope, rough tempo, DSP beat tracking)

/// Onset curves at ≈200 frames/s
struct OnsetData: Sendable {
    /// Combined kick-weighted onset strength
    var env: [Float]
    /// Low-frequency (kick) onset strength
    var kickEnv: [Float]
    var frameRate: Double
}

/// Beats / downbeats (seconds) of the neural reference tracker (Beat This!)
public struct ReferenceBeats: Sendable, Equatable {
    public var beats: [Double]
    public var downbeats: [Double]

    public init(beats: [Double], downbeats: [Double]) {
        self.beats = beats
        self.downbeats = downbeats
    }
}

struct BeatGridResult: Sendable {
    var bpm: Double
    var beatOffset: Double
    var beatMap: [Float]?
    var downbeatIndex: Int
    var confidence: Double
    var driftMs: Double
    var downbeatLocked = false
    var source: String?
}

extension Array where Element == Float {
    /// `arr[i]` in JavaScript arithmetic: undefined (→ NaN) outside the array
    @inline(__always) func js(_ i: Int) -> Double { i >= 0 && i < count ? Double(self[i]) : .nan }
    /// `arr[i] ?? 0`
    @inline(__always) func or0(_ i: Int) -> Double { i >= 0 && i < count ? Double(self[i]) : 0 }
    @inline(__always) func js(_ i: Int?) -> Double { i.map { js($0) } ?? .nan }
    @inline(__always) func or0(_ i: Int?) -> Double { i.map { or0($0) } ?? 0 }
}

extension Array where Element == Double {
    @inline(__always) func js(_ i: Int) -> Double { i >= 0 && i < count ? self[i] : .nan }
    @inline(__always) func or0(_ i: Int) -> Double { i >= 0 && i < count ? self[i] : 0 }
}

/// Index of `Math.round(x)` (nil when x is not finite)
@inline(__always) func jsRoundIndex(_ x: Double) -> Int? { JS.index(JS.round(x)) }

enum Rhythm {
    static let onsetFrameRate = 200.0

    // MARK: onset envelope

    /// Kick-weighted + full-band onset envelope at ~200 Hz (strided to ~11kHz for speed)
    static func onsetEnvelope(mono: [Float], sampleRate: Double) -> OnsetData {
        let hopD = JS.max(1, JS.round(sampleRate / onsetFrameRate))
        let hop = Int(hopD)
        let frameRate = sampleRate / hopD
        let numFrames = mono.count / hop

        let strideD = JS.max(1, JS.round(sampleRate / 11025))
        let stride = Int(strideD)
        let effRate = sampleRate / strideD

        var kickEnergy = [Float](repeating: 0, count: numFrames)
        var midEnergy = [Float](repeating: 0, count: numFrames)
        let alpha = 1 - JS.exp((-2 * Double.pi * 150) / effRate)
        let alphaMid = 1 - JS.exp((-2 * Double.pi * 1500) / effRate)
        var lp1 = 0.0, lp2 = 0.0, m1 = 0.0, m2 = 0.0

        mono.withUnsafeBufferPointer { x in
            for f in 0..<numFrames {
                let start = f * hop
                let end = Swift.min(mono.count, start + hop)
                var kSum = 0.0, mSum = 0.0
                var cnt = 0
                var i = start
                while i < end {
                    let s = Double(x[i])
                    lp1 += alpha * (s - lp1)
                    lp2 += alpha * (lp1 - lp2)
                    m1 += alphaMid * (s - m1)
                    m2 += alphaMid * (m1 - m2)
                    let mid = m2 - lp2
                    kSum += lp2 * lp2
                    mSum += mid * mid
                    cnt += 1
                    i += stride
                }
                if cnt > 0 {
                    kickEnergy[f] = Float(JS.log1p(120 * (kSum / Double(cnt)).squareRoot()))
                    midEnergy[f] = Float(JS.log1p(200 * (mSum / Double(cnt)).squareRoot()))
                }
            }
        }

        var rawEnv = [Float](repeating: 0, count: numFrames)
        var rawKick = rawEnv, rawMid = rawEnv
        if numFrames > 1 {
            for f in 1..<numFrames {
                rawKick[f] = Float(JS.max(0, Double(kickEnergy[f]) - Double(kickEnergy[f - 1])))
                rawMid[f] = Float(JS.max(0, Double(midEnergy[f]) - Double(midEnergy[f - 1])))
            }
            for f in 1..<numFrames {
                let midNear = JS.max(JS.max(Double(rawMid[f - 1]), Double(rawMid[f])), rawMid.or0(f + 1))
                rawEnv[f] = Float((Double(rawKick[f]) * midNear).squareRoot())
            }
        }

        // Adaptive local-mean subtraction (±75ms)
        var env = [Float](repeating: 0, count: numFrames)
        var kickEnv = env
        let win = 15
        var sumE = 0.0, sumK = 0.0
        for i in 0..<Swift.min(win, numFrames) {
            sumE += Double(rawEnv[i])
            sumK += Double(rawKick[i])
        }
        for f in 0..<numFrames {
            let addIdx = f + win
            let subIdx = f - win - 1
            if addIdx < numFrames {
                sumE += Double(rawEnv[addIdx])
                sumK += Double(rawKick[addIdx])
            }
            if subIdx >= 0 {
                sumE -= Double(rawEnv[subIdx])
                sumK -= Double(rawKick[subIdx])
            }
            let span = Double(Swift.min(numFrames - 1, f + win) - Swift.max(0, f - win) + 1)
            env[f] = Float(JS.max(0, Double(rawEnv[f]) - (sumE / span) * 0.9))
            kickEnv[f] = Float(JS.max(0, Double(rawKick[f]) - (sumK / span) * 0.85))
        }
        return OnsetData(env: env, kickEnv: kickEnv, frameRate: frameRate)
    }

    // MARK: rough tempo

    private static func selectActiveSlice(_ env: [Float], frameRate: Double, maxSeconds: Double) -> (start: Int, end: Int) {
        let winLen = Swift.min(env.count, Int((maxSeconds * frameRate).rounded(.down)))
        if env.count <= winLen { return (0, env.count) }
        var sum = 0.0
        for i in 0..<winLen { sum += Double(env[i]) }
        var bestSum = sum
        var bestStart = 0
        let step = Int((frameRate * 3).rounded(.down))
        var s = step
        while s + winLen <= env.count {
            var cur = 0.0
            for i in s..<(s + winLen) { cur += Double(env[i]) }
            if cur > bestSum {
                bestSum = cur
                bestStart = s
            }
            s += step
        }
        return (bestStart, bestStart + winLen)
    }

    static func scoreBpmWithBestPhase(_ env: [Float], start: Int, end: Int, frameRate: Double, bpm: Double) -> Double {
        let period = (60 * frameRate) / bpm
        let phaseSteps = JS.max(16, JS.round(period))
        var bestScore = -1.0
        let limit = Double(end) - 1
        env.withUnsafeBufferPointer { e in
            let n = e.count
            var p = 0.0
            while p < phaseSteps {
                let phase = (p / phaseSteps) * period
                var acc = 0.0
                var beats = 0.0
                var pos = Double(start) + phase
                while pos < limit {
                    let r = JS.round(pos)
                    let idx = Int(r)
                    let center = idx >= 0 && idx < n ? Double(e[idx]) : .nan
                    let before = idx - 1 >= 0 && idx - 1 < n ? Double(e[idx - 1]) : 0
                    let after = idx + 1 >= 0 && idx + 1 < n ? Double(e[idx + 1]) : 0
                    acc += center + 0.5 * before + 0.5 * after
                    beats += 1
                    pos += period
                }
                let avg = beats > 0 ? acc / beats : 0
                if avg > bestScore { bestScore = avg }
                p += 1
            }
        }
        return bestScore
    }

    /// Rough global tempo (±0.1 BPM) with octave-error handling
    static func estimateGlobalTempo(_ onset: OnsetData, embeddedBpm: Double?) -> (bpm: Double, confidence: Double) {
        let env = onset.env
        let frameRate = onset.frameRate
        if let e = embeddedBpm, e != 0, !e.isNaN, e >= 55, e <= 210 { return (e, 0.95) }
        if Double(env.count) < frameRate * 4 { return (120, 0.2) }

        let (start, end) = selectActiveSlice(env, frameRate: frameRate, maxSeconds: 55)
        let sliceLen = end - start
        let minLag = Swift.max(10, Int(((60 * frameRate) / 185).rounded(.down)))
        let maxLag = Swift.min(sliceLen / 3, Int(((60 * frameRate) / 68).rounded(.up)))
        guard maxLag >= 0 else { return (120, 0.2) }
        var ac = [Float](repeating: 0, count: maxLag + 1)

        env.withUnsafeBufferPointer { e in
            var lag = minLag
            while lag <= maxLag {
                var sum1 = 0.0
                let n1 = sliceLen - lag
                if n1 > 0 { for i in 0..<n1 { sum1 += Double(e[start + i]) * Double(e[start + i + lag]) } }
                var val = sum1 / Double(Swift.max(1, n1))
                let lag2 = lag * 2
                if Double(lag2) < Double(sliceLen) * 0.7 {
                    var sum2 = 0.0
                    let n2 = sliceLen - lag2
                    if n2 > 0 { for i in 0..<n2 { sum2 += Double(e[start + i]) * Double(e[start + i + lag2]) } }
                    val += 0.55 * (sum2 / Double(Swift.max(1, n2)))
                }
                let bpmAtLag = (60 * frameRate) / Double(lag)
                let logDist = JS.log2(bpmAtLag / 124)
                let prior = JS.exp(-0.5 * (logDist / 0.55) * (logDist / 0.55))
                ac[lag] = Float(val * (0.65 + 0.35 * prior))
                lag += 1
            }
        }

        var candidates: [Double] = []
        if minLag + 1 < maxLag {
            for lag in (minLag + 1)..<maxLag where ac[lag] >= ac[lag - 1] && ac[lag] >= ac[lag + 1] {
                let y0 = Double(ac[lag - 1]), y1 = Double(ac[lag]), y2 = Double(ac[lag + 1])
                let denom = 2 * (y0 - 2 * y1 + y2)
                let delta = abs(denom) > 1e-9 ? (y0 - y2) / denom : 0
                let bpm = (60 * frameRate) / (Double(lag) + JS.max(-0.5, JS.min(0.5, delta)))
                if bpm >= 70 && bpm <= 180 { candidates.append(bpm) }
            }
        }
        let acAt = { (b: Double) -> Double in ac.or0(jsRoundIndex((60 * frameRate) / b)) }
        candidates = candidates.jsSorted { a, b in acAt(b) - acAt(a) }

        var testSet: [Double] = []
        func addCandidate(_ b: Double) {
            if b < 72 || b > 178 { return }
            if !testSet.contains(where: { abs($0 - b) < 1.2 }) { testSet.append(b) }
        }
        for c in candidates.prefix(4) {
            addCandidate(c)
            if c * 2 <= 172 { addCandidate(c * 2) }
            if c / 2 >= 76 { addCandidate(c / 2) }
        }
        if testSet.isEmpty { testSet.append(120) }

        func octaveWeight(_ bpm: Double) -> Double {
            if bpm >= 95 && bpm <= 152 { return 1.06 }
            if bpm >= 80 && bpm <= 165 { return 1.0 }
            return 0.92
        }

        var bestBpm = testSet[0]
        var bestScore = -1.0
        var secondBestScore = 0.0
        for baseBpm in testSet {
            var localBestBpm = baseBpm
            var localBest = -1.0
            var db = -1.2
            while db <= 1.201 {
                let b = baseBpm + db
                let s = scoreBpmWithBestPhase(env, start: start, end: end, frameRate: frameRate, bpm: b) * octaveWeight(b)
                if s > localBest {
                    localBest = s
                    localBestBpm = b
                }
                db += 0.2
            }
            if localBest > bestScore {
                secondBestScore = bestScore
                bestScore = localBest
                bestBpm = localBestBpm
            } else if localBest > secondBestScore {
                secondBestScore = localBest
            }
        }
        let confidence = bestScore > 0 ? JS.max(0.3, JS.min(1, 1 - (secondBestScore / (bestScore * 1.15)) * 0.5)) : 0.3
        return (bestBpm, confidence)
    }

    // MARK: DP beat tracker

    /// Dynamic-programming beat tracker (Ellis 2007). `periodAt(f)` gives the expected beat period at frame f.
    static func dpBeatTrack(_ env: [Float], periodAt: (Int) -> Double, tightness: Double, minRatio: Double, maxRatio: Double) -> [Int] {
        let N = env.count
        let basePeriod = periodAt(N / 2)
        if Double(N) < basePeriod * 4 { return [] }

        var mean = 0.0
        for i in 0..<N { mean += Double(env[i]) }
        mean /= Double(N)
        var variance = 0.0
        for i in 0..<N { variance += (Double(env[i]) - mean) * (Double(env[i]) - mean) }
        let sd = JS.or((variance / Double(N)).squareRoot(), 1)

        let sigma = JS.max(1, basePeriod / 32)
        let half = Int((sigma * 3).rounded(.up))
        var kernel = [Float](repeating: 0, count: half * 2 + 1)
        for k in -half...half { kernel[k + half] = Float(JS.exp(-0.5 * (Double(k) / sigma) * (Double(k) / sigma))) }
        var local = [Float](repeating: 0, count: N)
        var localMax = 0.0
        env.withUnsafeBufferPointer { e in
            kernel.withUnsafeBufferPointer { kern in
                for i in 0..<N {
                    var acc = 0.0
                    for k in -half...half {
                        let j = i + k
                        if j >= 0 && j < N { acc += Double(e[j]) * Double(kern[k + half]) }
                    }
                    local[i] = Float(acc / sd)
                    if Double(local[i]) > localMax { localMax = Double(local[i]) }
                }
            }
        }

        var C = [Float](repeating: 0, count: N)
        var back = [Int](repeating: -1, count: N)
        var firstBeat = true
        // tightness·log²(d/period) only changes with the period: cached per period value
        var cachedPeriod = Double.nan
        var cachedMinD = 0, cachedMaxD = -1
        var penalty: [Double] = []
        C.withUnsafeMutableBufferPointer { C in
            for f in 0..<N {
                let period = periodAt(f)
                if period != cachedPeriod || cachedPeriod.isNaN {
                    cachedPeriod = period
                    // a non-finite period scores no predecessor (best = -∞), as the JavaScript loop
                    cachedMinD = period.isFinite ? Int(JS.max(1, JS.round(period * minRatio))) : 1
                    cachedMaxD = period.isFinite ? Int(JS.round(period * maxRatio)) : 0
                    penalty = cachedMaxD >= cachedMinD ? (cachedMinD...cachedMaxD).map { d in
                        let l = JS.log(Double(d) / period)
                        return tightness * l * l
                    } : []
                }
                var best = -Double.infinity
                var bestP = -1
                if cachedMaxD >= cachedMinD {
                    for d in cachedMinD...cachedMaxD {
                        let p = f - d
                        let v = (p >= 0 ? Double(C[p]) : 0) - penalty[d - cachedMinD]
                        if v > best {
                            best = v
                            bestP = p
                        }
                    }
                }
                C[f] = Float(Double(local[f]) + best)
                if firstBeat && Double(local[f]) < 0.01 * localMax {
                    back[f] = -1
                } else {
                    back[f] = bestP
                    firstBeat = false
                }
            }
        }

        var peaks: [Double] = []
        if N > 2 {
            for f in 1..<(N - 1) where C[f] > C[f - 1] && C[f] >= C[f + 1] { peaks.append(Double(C[f])) }
        }
        let sortedPeaks = peaks.jsSortedAscending()
        let medianPeak = sortedPeaks.isEmpty ? 0 : sortedPeaks[sortedPeaks.count / 2]
        var last = N - 1
        var f = N - 2
        while f > 0 {
            if C[f] > C[f - 1] && C[f] >= C[f + 1] && Double(C[f]) > 0.5 * medianPeak {
                last = f
                break
            }
            f -= 1
        }

        var beats: [Int] = []
        var g = last
        while g >= 0 {
            beats.append(g)
            g = back[g]
        }
        return beats.reversed()
    }

    /// Precise constant tempo by comb-scoring the WHOLE song (±0.02 BPM resolution)
    static func refineTempoFullSong(_ env: [Float], frameRate: Double, roughBpm: Double) -> Double {
        var bestBpm = roughBpm
        var bestScore = -1.0
        func evalBpm(_ b: Double) {
            let s = scoreBpmWithBestPhase(env, start: 0, end: env.count, frameRate: frameRate, bpm: b)
            if s > bestScore {
                bestScore = s
                bestBpm = b
            }
        }
        var b = roughBpm - 0.8
        while b <= roughBpm + 0.801 {
            evalBpm(b)
            b += 0.05
        }
        let center = bestBpm
        b = center - 0.06
        while b <= center + 0.061 {
            evalBpm(b)
            b += 0.01
        }
        return bestBpm
    }

    // MARK: segment phase fit

    struct SegmentFit {
        var bpm: Double
        var beatOffset: Double
        var medianDev: Double
        var p85Dev: Double
        var ok: Bool
        var quantized = false
        var qBpm: Double?
        var qOffset: Double?
    }

    private struct PhasePoint {
        var t: Double
        var phase: Double
        var score: Double
    }

    /// Constant-tempo test: best beat phase in overlapping 8-second windows; its slope gives the exact BPM
    static func segmentPhaseFit(_ env: [Float], frameRate: Double, bpm: Double) -> SegmentFit {
        let P = (60 * frameRate) / bpm
        let W = JS.round(8 * frameRate)
        let H = JS.round(4 * frameRate)
        let steps = 200
        var pts: [PhasePoint] = []
        let len = Double(env.count)

        env.withUnsafeBufferPointer { e in
            let n = e.count
            var scores = [Double](repeating: 0, count: steps)
            var s = 0.0
            while s + W <= len {
                var best = -1.0
                var bestIdx = 0
                for p in 0..<steps {
                    let ph = (Double(p) / Double(steps)) * P
                    let k0 = ((s - ph) / P).rounded(.up)
                    var acc = 0.0
                    var cnt = 0.0
                    var pos = ph + k0 * P
                    while pos < s + W {
                        let i = Int(JS.round(pos))
                        let center = i >= 0 && i < n ? Double(e[i]) : .nan
                        let before = i - 1 >= 0 && i - 1 < n ? Double(e[i - 1]) : 0
                        let after = i + 1 >= 0 && i + 1 < n ? Double(e[i + 1]) : 0
                        acc += center + 0.5 * before + 0.5 * after
                        cnt += 1
                        pos += P
                    }
                    scores[p] = cnt > 0 ? acc / cnt : 0
                    if scores[p] > best {
                        best = scores[p]
                        bestIdx = p
                    }
                }
                let y0 = scores[(bestIdx - 1 + steps) % steps]
                let y2 = scores[(bestIdx + 1) % steps]
                let den = y0 - 2 * best + y2
                let delta = abs(den) > 1e-12 ? JS.max(-0.5, JS.min(0.5, (0.5 * (y0 - y2)) / den)) : 0
                pts.append(PhasePoint(t: s + W / 2, phase: ((Double(bestIdx) + delta) / Double(steps)) * P, score: best))
                s += H
            }
        }

        let fail = SegmentFit(bpm: bpm, beatOffset: 0, medianDev: 1, p85Dev: 1, ok: false)
        if pts.count < 6 { return fail }

        let sortedScores = pts.map(\.score).jsSortedAscending()
        let medScore = sortedScores[sortedScores.count / 2]
        var strong = pts.filter { $0.score >= medScore * 0.45 }
        if strong.count < 5 { return fail }

        let ref = strong.map(\.phase).jsSortedAscending()[strong.count / 2]
        for i in strong.indices {
            while strong[i].phase - ref > P / 2 { strong[i].phase -= P }
            while strong[i].phase - ref < -P / 2 { strong[i].phase += P }
        }

        // Robust weighted line fit: phase = c + d·t
        var mask = [Bool](repeating: true, count: strong.count)
        var c = ref
        var d = 0.0
        for _ in 0..<3 {
            var sw = 0.0, st = 0.0, sp = 0.0, stt = 0.0, stp = 0.0
            for (i, p) in strong.enumerated() where mask[i] {
                let w = p.score
                sw += w
                st += w * p.t
                sp += w * p.phase
                stt += w * p.t * p.t
                stp += w * p.t * p.phase
            }
            let den = sw * stt - st * st
            if sw <= 0 || abs(den) < 1e-9 { break }
            d = (sw * stp - st * sp) / den
            c = (sp - d * st) / sw
            let res = strong.map { abs($0.phase - (c + d * $0.t)) }
            let sortedRes = res.jsSortedAscending()
            let mad = sortedRes[sortedRes.count / 2] * 1.4826
            let limit = JS.max(1.5, 3 * mad)
            mask = res.map { $0 <= limit }
        }

        // Line most windows agree with (±10 ms): quantized tracks whose strongest layer switches
        let tol = 0.01 * frameRate
        var bestLine = (c: c, d: d, w: -1.0)
        for i in 0..<strong.count {
            for j in (i + 1)..<Swift.max(i + 1, strong.count) {
                let dt = strong[j].t - strong[i].t
                if dt < 30 * frameRate { continue }
                let dd = (strong[j].phase - strong[i].phase) / dt
                if abs(dd) > 0.004 { continue }
                let cc = strong[i].phase - dd * strong[i].t
                var w = 0.0
                for p in strong where abs(p.phase - (cc + dd * p.t)) <= tol { w += p.score }
                if w > bestLine.w { bestLine = (cc, dd, w) }
            }
        }
        let qIn = strong.filter { abs($0.phase - (bestLine.c + bestLine.d * $0.t)) <= tol }
        var qc = bestLine.c
        var qd = bestLine.d
        if qIn.count >= 3 {
            var sw = 0.0, st = 0.0, sp = 0.0, stt = 0.0, stp = 0.0
            for p in qIn {
                sw += p.score
                st += p.score * p.t
                sp += p.score * p.phase
                stt += p.score * p.t * p.t
                stp += p.score * p.t * p.phase
            }
            let den = sw * stt - st * st
            if abs(den) > 1e-9 {
                qd = (sw * stp - st * sp) / den
                qc = (sp - qd * st) / sw
            }
        }
        let qInlierFrac = Double(qIn.count) / Double(strong.count)
        let qSpan = qIn.isEmpty ? 0 : (qIn[qIn.count - 1].t - qIn[0].t) / len
        var fifths = Set<Double>()
        var strongFifths = Set<Double>()
        for p in strong { strongFifths.insert(JS.min(4, ((p.t / len) * 5).rounded(.down))) }
        for p in qIn { fifths.insert(JS.min(4, ((p.t / len) * 5).rounded(.down))) }
        let qCoverage = strongFifths.isEmpty ? 0 : Double(fifths.count) / Double(strongFifths.count)
        var steps2: [Double] = []
        if strong.count > 1 {
            for i in 1..<strong.count where abs(strong[i].t - strong[i - 1].t - H) < 1 {
                steps2.append(abs(strong[i].phase - strong[i - 1].phase) / frameRate)
            }
        }
        steps2 = steps2.jsSortedAscending()
        let jitter = steps2.isEmpty ? 1 : steps2[steps2.count / 2]
        let qPeriod = P / (1 - qd)
        var qOffset = qc / (1 - qd)
        qOffset = (qOffset.truncatingRemainder(dividingBy: qPeriod) + qPeriod).truncatingRemainder(dividingBy: qPeriod)
        let quantized = qCoverage >= 0.999 &&
            ((jitter <= 0.002 && qInlierFrac >= 0.35 && qSpan >= 0.6) || (jitter <= 0.005 && qInlierFrac >= 0.55 && qSpan >= 0.7))

        let devs = strong.map { abs($0.phase - (c + d * $0.t)) / frameRate }.jsSortedAscending()
        let medianDev = devs[devs.count / 2]
        let inliers = devs.filter { $0 < 0.009 }
        let inlierFrac = Double(inliers.count) / Double(devs.count)
        let p85Dev = inlierFrac >= 0.6 && !inliers.isEmpty
            ? inliers[Swift.min(inliers.count - 1, Int((Double(inliers.count) * 0.85).rounded(.down)))]
            : devs[Swift.min(devs.count - 1, Int((Double(devs.count) * 0.85).rounded(.down)))]

        let realPeriod = P / (1 - d)
        let realBpm = (60 * frameRate) / realPeriod
        var offsetFrames = c / (1 - d)
        offsetFrames = (offsetFrames.truncatingRemainder(dividingBy: realPeriod) + realPeriod).truncatingRemainder(dividingBy: realPeriod)
        return SegmentFit(bpm: realBpm, beatOffset: offsetFrames / frameRate, medianDev: medianDev, p85Dev: p85Dev, ok: true,
                          quantized: quantized, qBpm: (60 * frameRate) / qPeriod, qOffset: qOffset / frameRate)
    }

    // MARK: helpers

    /// Local linear smoothing of a beat sequence (±W beats)
    static func smoothBeats(_ beatTimes: [Double], _ W: Int, _ fallbackPeriod: Double) -> [Double] {
        let n = beatTimes.count
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = Swift.max(0, i - W)
            let hi = Swift.min(n - 1, i + W)
            var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            let m = Double(hi - lo + 1)
            for j in lo...hi {
                let jd = Double(j)
                sx += jd
                sy += beatTimes[j]
                sxx += jd * jd
                sxy += jd * beatTimes[j]
            }
            let den = m * sxx - sx * sx
            let b = den != 0 ? (m * sxy - sx * sy) / den : fallbackPeriod
            let a = (sy - b * sx) / m
            out[i] = a + b * Double(i)
        }
        if n > 1 {
            for i in 1..<n where out[i] <= out[i - 1] + fallbackPeriod * 0.5 { out[i] = out[i - 1] + fallbackPeriod }
        }
        return out
    }

    /// Iteratively re-weighted least squares fit of beatTime = a + b·index
    static func robustLineFit(_ times: [Double]) -> (a: Double, b: Double, residuals: [Double]) {
        let n = times.count
        var mask = [Bool](repeating: true, count: n)
        var a = 0.0, b = 0.0
        var residuals = [Double](repeating: 0, count: n)
        for _ in 0..<4 {
            var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0, m = 0.0
            for i in 0..<n where mask[i] {
                let id = Double(i)
                sx += id
                sy += times[i]
                sxx += id * id
                sxy += id * times[i]
                m += 1
            }
            let denom = m * sxx - sx * sx
            if m < 4 || abs(denom) < 1e-12 { break }
            b = (m * sxy - sx * sy) / denom
            a = (sy - b * sx) / m
            var absRes: [Double] = []
            absRes.reserveCapacity(n)
            for i in 0..<n {
                residuals[i] = times[i] - (a + b * Double(i))
                absRes.append(abs(residuals[i]))
            }
            absRes = absRes.jsSortedAscending()
            let mad = absRes[absRes.count / 2] * 1.4826
            let limit = JS.max(0.012, 3 * mad)
            for i in 0..<n { mask[i] = abs(residuals[i]) <= limit }
        }
        for i in 0..<n { residuals[i] = times[i] - (a + b * Double(i)) }
        return (a, b, residuals)
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        if values.isEmpty { return 0 }
        let s = values.jsSortedAscending()
        return s[Swift.min(s.count - 1, Int((p * Double(s.count)).rounded(.down)))]
    }

    static func detectDownbeat(_ onset: OnsetData, _ beatTimes: [Double]) -> Int {
        let env = onset.env, kickEnv = onset.kickEnv
        var scores = [0.0, 0.0, 0.0, 0.0]
        for i in 0..<beatTimes.count {
            guard let frame = jsRoundIndex(beatTimes[i] * onset.frameRate) else { continue }
            if frame < 1 || frame >= env.count - 1 { continue }
            scores[i % 4] += Double(env[frame]) + 0.5 * Double(kickEnv[frame])
        }
        var best = 0
        for i in 1..<4 where scores[i] > scores[best] { best = i }
        return best
    }

    /// Intros/outros without drums: extrapolate the tempo of the nearest reliable section
    static func stabilizeWeakEnds(_ beats: inout [Double], env: [Float], frameRate: Double) {
        let n = beats.count
        if n < 32 { return }
        var strength = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let f = jsRoundIndex(beats[i] * frameRate)
            var a = 0.0
            for k in -2...2 { a += env.or0(f.map { $0 + k }) }
            strength[i] = a
        }
        let sorted = strength.jsSortedAscending()
        let threshold = sorted[n / 2] * 0.35
        let win = 8
        func avgAt(_ i: Int) -> Double {
            var s = 0.0
            for k in 0..<win { s += strength[Swift.min(n - 1, Swift.max(0, i + k))] }
            return s / Double(win)
        }
        var first = 0
        while first < n - win && avgAt(first) < threshold { first += 1 }
        var last = n - 1
        while last > first + win && avgAt(last - win + 1) < threshold { last -= 1 }
        while last > first + win && strength[last] < threshold { last -= 1 }
        while first < last - win && strength[first] < threshold { first += 1 }
        if last - first < 24 { return }

        func medianInterval(_ from: Int, _ to: Int) -> Double {
            var iv: [Double] = []
            let lo = Swift.max(from + 1, 1), hi = Swift.min(to, n - 1)
            if lo <= hi { for i in lo...hi { iv.append(beats[i] - beats[i - 1]) } }
            iv = iv.jsSortedAscending()
            return iv.isEmpty ? .nan : iv[iv.count / 2]
        }
        let headPeriod = medianInterval(first, first + 16)
        let tailPeriod = medianInterval(last - 16, last)
        var i = first - 1
        while i >= 0 {
            beats[i] = beats[first] - Double(first - i) * headPeriod
            i -= 1
        }
        if last + 1 < n { for i in (last + 1)..<n { beats[i] = beats[last] + Double(i - last) * tailPeriod } }
    }

    /// Median distance (ms) between grid beats and the nearest real onset peak (±30 ms), on the stronger half
    static func alignmentErrorMs(_ env: [Float], frameRate: Double, _ beatTimes: [Double]) -> Double {
        var items: [(err: Double, strength: Double)] = []
        let radius = Int(JS.round(0.03 * frameRate))
        for i in 0..<beatTimes.count {
            let exact = beatTimes[i] * frameRate
            guard let f0 = jsRoundIndex(exact) else { continue }
            if f0 - radius < 1 || f0 + radius >= env.count - 1 { continue }
            var best = f0
            for f in (f0 - radius)...(f0 + radius) where env[f] > env[best] { best = f }
            if env[best] <= 0 { continue }
            items.append(((abs(Double(best) - exact) / frameRate) * 1000, Double(env[best])))
        }
        if items.count < 8 { return 99 }
        items = items.jsSorted { a, b in b.strength - a.strength }
        let strong = items.prefix(Swift.max(8, items.count / 2)).map(\.err).jsSortedAscending()
        return strong[strong.count / 2]
    }

    /// Most robust phase for a constant grid: comb-score the whole song at the final tempo (¼-frame resolution)
    static func refinePhaseGlobal(_ onset: OnsetData, bpm: Double, duration: Double, initialOffset: Double) -> Double {
        let env = onset.env, kickEnv = onset.kickEnv, frameRate = onset.frameRate
        let P = (60 * frameRate) / bpm
        @inline(__always) func sample(_ arr: UnsafeBufferPointer<Float>, _ x: Double) -> Double {
            let fl = x.rounded(.down)
            let f = x - fl
            guard let i = JS.index(fl) else { return 0 * (1 - f) + 0 * f }
            let a = i >= 0 && i < arr.count ? Double(arr[i]) : 0
            let b = i + 1 >= 0 && i + 1 < arr.count ? Double(arr[i + 1]) : 0
            return a * (1 - f) + b * f
        }
        let limit = duration * frameRate - 2
        return env.withUnsafeBufferPointer { e in
            kickEnv.withUnsafeBufferPointer { k in
                func score(_ phaseFrames: Double) -> Double {
                    var acc = 0.0
                    var n = 0.0
                    var pos = phaseFrames
                    while pos < limit {
                        acc += sample(e, pos) + 0.6 * sample(k, pos)
                        n += 1
                        pos += P
                    }
                    return n != 0 ? acc / n : 0
                }
                let initFrames = initialOffset * frameRate
                var best = initFrames
                var bestScore = score(initFrames)
                var ph = 0.0
                while ph < P {
                    let s = score(ph)
                    if s > bestScore * 1.0001 {
                        bestScore = s
                        best = ph
                    }
                    ph += 0.25
                }
                let initScore = score(initFrames)
                return bestScore > initScore * 1.04 ? best / frameRate : initialOffset
            }
        }
    }

    static func beatConfidence(_ env: [Float], frameRate: Double, _ beatTimes: [Double]) -> Double {
        var beatEnergy = 0.0
        var n = 0
        for t in beatTimes {
            if let f = jsRoundIndex(t * frameRate), f >= 0 && f < env.count {
                beatEnergy += Double(env[f])
                n += 1
            }
        }
        beatEnergy /= Double(Swift.max(1, n))
        var avgEnergy = 0.0
        for v in env { avgEnergy += Double(v) }
        avgEnergy /= env.isEmpty ? 1 : Double(env.count)
        return JS.max(0.2, JS.min(1, beatEnergy / (avgEnergy * 4 + 1e-9)))
    }

    static func gridTimes(offset: Double, period: Double, duration: Double) -> [Double] {
        var out: [Double] = []
        var t = offset
        while t < duration {
            out.append(t)
            t += period
        }
        return out
    }

    // MARK: beat grid

    /// Beat grid for a track: the DSP grid when it agrees with the neural reference, otherwise one built from
    /// the reference beats. The bar phase always comes from the reference when it has one.
    static func trackBeats(_ onset: OnsetData, roughBpm: Double, duration: Double, reference: ReferenceBeats?) -> BeatGridResult {
        combine(trackBeatsDsp(onset, roughBpm: roughBpm, duration: duration), onset: onset, duration: duration, reference: reference)
    }

    /// Second half of `trackBeats`, once the reference beats are known
    static func combine(_ dsp: BeatGridResult, onset: OnsetData, duration: Double, reference: ReferenceBeats?) -> BeatGridResult {
        var dspOut = dsp
        dspOut.source = "dsp"
        guard let reference, let ref = GridFromBeats.prepareReference(reference, duration: duration) else { return dspOut }
        let leveled = GridFromBeats.matchReferenceLevel(dsp, duration: duration, ref)
        var candidate = dsp
        if let leveled {
            candidate.bpm = leveled.bpm
            candidate.beatOffset = leveled.beatOffset
            candidate.beatMap = leveled.beatMap
        }
        var patched = 0
        if let map = candidate.beatMap {
            let fixed = GridFromBeats.patchMapWithReference(map, ref)
            candidate.beatMap = fixed.map
            patched = fixed.patched
        }
        let dspTimes = GridFromBeats.gridBeatTimes(candidate, duration: duration)
        if GridFromBeats.agreesWithReference(dspTimes, gridBpm: candidate.bpm, ref) {
            let db = GridFromBeats.downbeatVote(dspTimes, ref.downbeats)
            var out = candidate
            out.bpm = JS.round(candidate.bpm * 1000) / 1000
            out.downbeatIndex = db ?? dsp.downbeatIndex
            out.downbeatLocked = db != nil
            out.source = leveled != nil ? "dsp-leveled+beatthis" : patched > 0 ? "dsp-patched+beatthis" : "dsp+beatthis"
            return out
        }
        guard let fromRef = GridFromBeats.gridFromReferenceBeats(onset, duration: duration, ref) else { return dspOut }
        if candidate.beatMap == nil && GridFromBeats.sameBeatAsReference(dspTimes, gridBpm: candidate.bpm, ref) {
            let errDsp = alignmentErrorMs(onset.env, frameRate: onset.frameRate, dspTimes)
            let errRef = alignmentErrorMs(onset.env, frameRate: onset.frameRate, GridFromBeats.gridBeatTimes(fromRef, duration: duration))
            if errDsp + 1 < errRef {
                let db = GridFromBeats.downbeatVote(dspTimes, ref.downbeats)
                var out = candidate
                out.bpm = JS.round(candidate.bpm * 1000) / 1000
                out.downbeatIndex = db ?? dsp.downbeatIndex
                out.downbeatLocked = db != nil
                out.source = "dsp>beatthis"
                return out
            }
        }
        return fromRef
    }

    /// DSP beat tracking: whole-song tempo, constant-grid test, otherwise two-pass DP tracking → beat map
    static func trackBeatsDsp(_ onset: OnsetData, roughBpm: Double, duration: Double) -> BeatGridResult {
        let env = onset.env, kickEnv = onset.kickEnv, frameRate = onset.frameRate
        let N = env.count
        let fallback = BeatGridResult(bpm: JS.round(roughBpm * 100) / 100, beatOffset: 0, beatMap: nil, downbeatIndex: 0,
                                      confidence: 0.3, driftMs: 0)
        if Double(N) < frameRate * 10 { return fallback }

        let preciseBpm = refineTempoFullSong(env, frameRate: frameRate, roughBpm: roughBpm)

        // --- Constant-grid path ---
        var seg = segmentPhaseFit(env, frameRate: frameRate, bpm: preciseBpm)
        if seg.ok { seg = segmentPhaseFit(env, frameRate: frameRate, bpm: seg.bpm) }
        if seg.ok && seg.medianDev < 0.004 && seg.p85Dev < 0.009 {
            let offset = refinePhaseGlobal(onset, bpm: seg.bpm, duration: duration, initialOffset: seg.beatOffset)
            let gridTimes = gridTimes(offset: offset, period: 60 / seg.bpm, duration: duration)
            return BeatGridResult(bpm: JS.round(seg.bpm * 100) / 100, beatOffset: offset, beatMap: nil,
                                  downbeatIndex: detectDownbeat(onset, gridTimes),
                                  confidence: beatConfidence(env, frameRate: frameRate, gridTimes),
                                  driftMs: JS.round(seg.medianDev * 10000) / 10)
        }

        // --- Drifting tempo path ---
        let period0 = (60 * frameRate) / preciseBpm
        let pass1 = dpBeatTrack(env, periodAt: { _ in period0 }, tightness: 100, minRatio: 0.5, maxRatio: 2.0)
        if pass1.count < 24 { return fallback }
        let p1s = smoothBeats(pass1.map(Double.init), 12, period0)
        let n1 = p1s.count
        var periodByFrame = [Float](repeating: 0, count: N)
        var bi = 0
        for f in 0..<N {
            while bi < n1 - 2 && p1s[bi + 1] <= Double(f) { bi += 1 }
            var per = p1s.js(bi + 1) - p1s[bi]
            if !(per > 0) { per = period0 }
            periodByFrame[f] = Float(JS.max(period0 * 0.85, JS.min(period0 * 1.18, per)))
        }

        let beatFrames = periodByFrame.withUnsafeBufferPointer { pbf in
            dpBeatTrack(env, periodAt: { Double(pbf[$0]) }, tightness: 400, minRatio: 0.75, maxRatio: 1.35)
        }
        if beatFrames.count < 24 { return fallback }

        // Sub-frame refinement on the raw envelope (±2 frames, parabolic peak)
        var times = [Double](repeating: 0, count: beatFrames.count)
        for i in 0..<beatFrames.count {
            let f0 = beatFrames[i]
            var bestF = f0
            let lo = Swift.max(1, f0 - 2), hi = Swift.min(N - 2, f0 + 2)
            if lo <= hi { for f in lo...hi where env[f] > env[bestF] { bestF = f } }
            var delta = 0.0
            if bestF > 0 && bestF < N - 1 && env[bestF] > 0 {
                let y0 = Double(env[bestF - 1]), y1 = Double(env[bestF]), y2 = Double(env[bestF + 1])
                let den = y0 - 2 * y1 + y2
                if abs(den) > 1e-9 { delta = JS.max(-0.5, JS.min(0.5, (0.5 * (y0 - y2)) / den)) }
            }
            times[i] = (Double(bestF) + delta) / frameRate
        }

        // Off-beat lock check: if the half-beat positions carry more kick energy, shift by half a beat
        var onSum = 0.0, offSum = 0.0
        if times.count > 1 {
            for i in 0..<(times.count - 1) {
                onSum += kickEnv.or0(jsRoundIndex(times[i] * frameRate))
                offSum += kickEnv.or0(jsRoundIndex(((times[i] + times[i + 1]) / 2) * frameRate))
            }
        }
        var beatTimes = times
        if offSum > onSum * 1.25 {
            beatTimes = (0..<(times.count - 1)).map { (times[$0] + times[$0 + 1]) / 2 }
        }

        let fit = robustLineFit(beatTimes)
        // The beat tracker must agree with the whole-song tempo (±2 %), otherwise use the constant grid
        let dpBpm = 60 / fit.b
        if abs(dpBpm - preciseBpm) / preciseBpm > 0.02 {
            let s2 = seg.ok ? seg : segmentPhaseFit(env, frameRate: frameRate, bpm: preciseBpm)
            let bpmC = s2.ok ? s2.bpm : preciseBpm
            let offsetC = refinePhaseGlobal(onset, bpm: bpmC, duration: duration, initialOffset: s2.ok ? s2.beatOffset : 0)
            let gridTimes = gridTimes(offset: offsetC, period: 60 / bpmC, duration: duration)
            return BeatGridResult(bpm: JS.round(bpmC * 100) / 100, beatOffset: offsetC, beatMap: nil,
                                  downbeatIndex: detectDownbeat(onset, gridTimes),
                                  confidence: beatConfidence(env, frameRate: frameRate, gridTimes) * 0.7,
                                  driftMs: s2.ok ? JS.round(s2.medianDev * 10000) / 10 : 0)
        }
        stabilizeWeakEnds(&beatTimes, env: env, frameRate: frameRate)
        let smoothed = smoothBeats(beatTimes, 4, fit.b)
        let driftAbs = smoothed.enumerated().map { abs($0.element - (fit.a + fit.b * Double($0.offset))) }
        let driftMs = JS.round(percentile(driftAbs, 0.5) * 10000) / 10

        let beatMap = smoothed.map { Float($0) }
        var beatOffset = Double(beatMap[0]).truncatingRemainder(dividingBy: fit.b)
        if beatOffset < 0 { beatOffset += fit.b }

        // Keep the per-beat map only if it hits the drum onsets clearly better than the best constant grid
        let useQ = seg.ok && seg.quantized && seg.qBpm != nil && seg.qOffset != nil
        let constBpm = useQ ? seg.qBpm! : seg.ok ? seg.bpm : 60 / fit.b
        let constPeriod = 60 / constBpm
        var constOffset = useQ ? seg.qOffset! : seg.ok ? seg.beatOffset
            : (fit.a.truncatingRemainder(dividingBy: fit.b) + fit.b).truncatingRemainder(dividingBy: fit.b)
        constOffset = (constOffset.truncatingRemainder(dividingBy: constPeriod) + constPeriod).truncatingRemainder(dividingBy: constPeriod)
        if !useQ { constOffset = refinePhaseGlobal(onset, bpm: constBpm, duration: duration, initialOffset: constOffset) }
        let constTimes = gridTimes(offset: constOffset, period: constPeriod, duration: duration)
        let mapTimes = beatMap.map(Double.init)
        let errMap = alignmentErrorMs(env, frameRate: frameRate, mapTimes)
        let errConst = alignmentErrorMs(env, frameRate: frameRate, constTimes)
        if errMap > errConst - 2 {
            return BeatGridResult(bpm: JS.round(constBpm * 100) / 100, beatOffset: constOffset, beatMap: nil,
                                  downbeatIndex: detectDownbeat(onset, constTimes),
                                  confidence: beatConfidence(env, frameRate: frameRate, constTimes), driftMs: driftMs)
        }
        return BeatGridResult(bpm: JS.round((60 / fit.b) * 100) / 100, beatOffset: beatOffset, beatMap: beatMap,
                              downbeatIndex: detectDownbeat(onset, mapTimes),
                              confidence: beatConfidence(env, frameRate: frameRate, mapTimes), driftMs: driftMs)
    }
}
