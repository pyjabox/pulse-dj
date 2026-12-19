// Port of web/src/audio/dsp/waveform.ts and loudness.ts

/// Waveform buckets before quantisation (0...1)
struct WaveformBands: Sendable {
    var length: Int
    var peak: [Float]
    var low: [Float]
    var mid: [Float]
    var high: [Float]
}

enum WaveformExtractor {
    static let overviewBuckets = 720
    static let detailRate = 60.0

    /// Fast 3-band waveform extraction with bounded inner-bucket sampling
    static func extract(mono: [Float], sampleRate: Double, duration: Double) -> (overview: WaveformBands, detail: WaveformBands) {
        let detailLen = Int(JS.max(64, (duration * detailRate).rounded(.up)))
        let samplesPerDetail = Double(mono.count) / Double(detailLen)
        var dPeak = [Float](repeating: 0, count: detailLen)
        var dLow = dPeak, dMid = dPeak, dHigh = dPeak

        let stride = JS.max(1, (samplesPerDetail / 96).rounded(.down))
        let step = Int(stride)
        let effRate = sampleRate / stride
        let lpAlpha = 1 - JS.exp((-2 * Double.pi * 240) / effRate)
        let hpAlpha = 1 - JS.exp((-2 * Double.pi * 2200) / effRate)
        var lpState = 0.0
        var hpLpState = 0.0

        mono.withUnsafeBufferPointer { x in
            for b in 0..<detailLen {
                let start = Int((Double(b) * samplesPerDetail).rounded(.down))
                let end = Swift.min(mono.count, Int((Double(b + 1) * samplesPerDetail).rounded(.down)))
                var maxP = 0.0, lowAcc = 0.0, midAcc = 0.0, highAcc = 0.0
                var count = 0
                var i = start
                while i < end {
                    let s = Double(x[i])
                    let ax = s < 0 ? -s : s
                    if ax > maxP { maxP = ax }
                    lpState += lpAlpha * (s - lpState)
                    hpLpState += hpAlpha * (s - hpLpState)
                    let low = lpState
                    let high = s - hpLpState
                    let mid = hpLpState - lpState
                    lowAcc += low * low
                    midAcc += mid * mid
                    highAcc += high * high
                    count += 1
                    i += step
                }
                if count > 0 {
                    let c = Double(count)
                    dPeak[b] = Float(maxP)
                    dLow[b] = Float((lowAcc / c).squareRoot())
                    dMid[b] = Float((midAcc / c).squareRoot())
                    dHigh[b] = Float((highAcc / c).squareRoot())
                }
            }
        }

        var maxPeak = 0.001, maxLow = 0.001, maxMid = 0.001, maxHigh = 0.001
        for i in 0..<detailLen {
            if Double(dPeak[i]) > maxPeak { maxPeak = Double(dPeak[i]) }
            if Double(dLow[i]) > maxLow { maxLow = Double(dLow[i]) }
            if Double(dMid[i]) > maxMid { maxMid = Double(dMid[i]) }
            if Double(dHigh[i]) > maxHigh { maxHigh = Double(dHigh[i]) }
        }
        for i in 0..<detailLen {
            dPeak[i] = Float(JS.min(1, Double(dPeak[i]) / maxPeak))
            dLow[i] = Float(JS.min(1, Double(dLow[i]) / maxLow))
            dMid[i] = Float(JS.min(1, Double(dMid[i]) / maxMid))
            dHigh[i] = Float(JS.min(1, Double(dHigh[i]) / maxHigh))
        }

        let n = overviewBuckets
        var oPeak = [Float](repeating: 0, count: n)
        var oLow = oPeak, oMid = oPeak, oHigh = oPeak
        let ratio = Double(detailLen) / Double(n)
        for o in 0..<n {
            let start = Int((Double(o) * ratio).rounded(.down))
            let end = Swift.min(detailLen, Swift.max(start + 1, Int((Double(o + 1) * ratio).rounded(.down))))
            var p = 0.0, l = 0.0, m = 0.0, h = 0.0
            let cnt = Double(end - start)
            for i in start..<Swift.max(start, end) {
                if Double(dPeak[i]) > p { p = Double(dPeak[i]) }
                l += Double(dLow[i])
                m += Double(dMid[i])
                h += Double(dHigh[i])
            }
            oPeak[o] = Float(p)
            oLow[o] = Float(l / cnt)
            oMid[o] = Float(m / cnt)
            oHigh[o] = Float(h / cnt)
        }
        return (
            WaveformBands(length: n, peak: oPeak, low: oLow, mid: oMid, high: oHigh),
            WaveformBands(length: detailLen, peak: dPeak, low: dLow, mid: dMid, high: dHigh)
        )
    }
}

enum Loudness {
    /// Approximate perceived loudness (dB, mono RMS after a gentle 100 Hz high-pass), gated like EBU R128
    static func measureDb(mono: [Float], sampleRate: Double) -> Double {
        let blockSize = (sampleRate * 0.4).rounded(.down)
        let hopSize = (blockSize / 2).rounded(.down)
        let stride = 3.0
        if Double(mono.count) < blockSize { return -20 }

        let hpAlpha = JS.exp((-2 * Double.pi * 100) / (sampleRate / stride))
        var prevX = 0.0, prevY = 0.0
        let filteredLen = Int((Double(mono.count) / stride).rounded(.down))
        var filtered = [Float](repeating: 0, count: filteredLen)
        mono.withUnsafeBufferPointer { m in
            var i = 0
            for j in 0..<filteredLen {
                let x = Double(m[i])
                let y = hpAlpha * (prevY + x - prevX)
                prevX = x
                prevY = y
                filtered[j] = Float(y)
                i += 3
            }
        }

        let blockLen = Int((blockSize / stride).rounded(.down))
        let hopLen = Int((hopSize / stride).rounded(.down))
        var powers: [Double] = []
        filtered.withUnsafeBufferPointer { f in
            var start = 0
            while start + blockLen <= filteredLen {
                var sum = 0.0
                for i in start..<(start + blockLen) { sum += Double(f[i]) * Double(f[i]) }
                powers.append(sum / Double(blockLen))
                start += hopLen
            }
        }

        let absGate = JS.pow(10, -60.0 / 10)
        let gated = powers.filter { $0 > absGate }
        if gated.isEmpty { return -40 }
        let meanAbs = gated.reduce(0, +) / Double(gated.count)
        let relGate = meanAbs * 0.1
        let finalBlocks = gated.filter { $0 > relGate }
        let meanPower = finalBlocks.reduce(0, +) / Double(Swift.max(1, finalBlocks.count))
        return JS.round(10 * JS.log10(meanPower + 1e-12) * 10) / 10
    }
}
