// Port of web/src/audio/dsp/keyDetect.ts (KeyFinder profile, as the analysis uses)

enum KeyDetector {
    private static let major = [7.239, 3.5035, 3.5847, 2.8404, 5.3813, 4.2982, 3.5227, 6.171, 3.2921, 4.1077, 3.9289, 4.3233]
    private static let minor = [7.0026, 3.1439, 4.3592, 5.4036, 3.6742, 4.0889, 3.9125, 6.2059, 3.6322, 2.8708, 5.3485, 3.8335]
    private static let camelotMajor = ["8B", "3B", "10B", "5B", "12B", "7B", "2B", "9B", "4B", "11B", "6B", "1B"]
    private static let camelotMinor = ["5A", "12A", "7A", "2A", "9A", "4A", "11A", "6A", "1A", "8A", "3A", "10A"]

    private static func pearson(_ a: [Double], _ b: [Double]) -> Double {
        let n = Double(a.count)
        var ma = 0.0, mb = 0.0
        for i in 0..<a.count {
            ma += a[i]
            mb += b[i]
        }
        ma /= n
        mb /= n
        var num = 0.0, da = 0.0, db = 0.0
        for i in 0..<a.count {
            num += (a[i] - ma) * (b[i] - mb)
            da += (a[i] - ma) * (a[i] - ma)
            db += (b[i] - mb) * (b[i] - mb)
        }
        return num / JS.or((da * db).squareRoot(), 1)
    }

    /// Harmonic pitch class profile averaged over the song (spectral peaks, sub-harmonic weighting)
    static func computeChroma(mono: [Float], sampleRate: Double) -> [Double]? {
        let size = 16384
        if mono.count < size * 6 { return nil }
        let fft = Radix2FFT(size: size)
        var re = [Double](repeating: 0, count: size)
        var im = [Double](repeating: 0, count: size)
        let window = (0..<size).map { 0.5 - 0.5 * JS.cos((2 * Double.pi * Double($0)) / Double(size - 1)) }

        let binHz = sampleRate / Double(size)
        let minBin = Int(JS.max(2, (100 / binHz).rounded(.up)))
        let maxBin = Int(JS.min(Double(size / 2 - 2), (5000 / binHz).rounded(.down)))
        var mag = [Double](repeating: 0, count: maxBin + 2)

        let startSample = Int((Double(mono.count) * 0.04).rounded(.down))
        let endSample = Int((Double(mono.count) * 0.96).rounded(.down)) - size
        let frames = Swift.min(140.0, JS.max(6, (Double(endSample - startSample) / Double(size / 2)).rounded(.down)))
        let step = Int(JS.max(Double(size / 2), (Double(endSample - startSample) / frames).rounded(.down)))

        var chroma = [Double](repeating: 0, count: 12)
        var used = 0
        var pos = startSample
        while pos < endSample {
            defer { pos += step }
            var energy = 0.0
            mono.withUnsafeBufferPointer { m in
                for i in 0..<size {
                    let v = Double(m[pos + i]) * window[i]
                    re[i] = v
                    im[i] = 0
                    energy += v * v
                }
            }
            if energy < 1e-3 { continue }
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { i in fft.transform(r.baseAddress!, i.baseAddress!) }
            }

            var frameMax = 0.0
            for k in (minBin - 1)...(maxBin + 1) {
                mag[k] = (re[k] * re[k] + im[k] * im[k]).squareRoot()
                if mag[k] > frameMax { frameMax = mag[k] }
            }
            if frameMax <= 0 { continue }
            let floor = frameMax * 0.01

            var peaks: [(f: Double, a: Double)] = []
            for k in minBin...maxBin {
                let m = mag[k]
                if m <= floor || m <= mag[k - 1] || m < mag[k + 1] { continue }
                let a = JS.log(mag[k - 1] + 1e-12)
                let b = JS.log(m + 1e-12)
                let c = JS.log(mag[k + 1] + 1e-12)
                let den = a - 2 * b + c
                let delta = abs(den) > 1e-12 ? JS.max(-0.5, JS.min(0.5, (0.5 * (a - c)) / den)) : 0
                peaks.append(((Double(k) + delta) * binHz, m))
            }
            peaks = peaks.jsSorted { x, y in y.a - x.a }

            var frameChroma = [Double](repeating: 0, count: 12)
            for pk in peaks.prefix(60) {
                let energyW = pk.a * pk.a
                for h in 1...4 {
                    let f0 = pk.f / Double(h)
                    if f0 < 50 { break }
                    let w = energyW * JS.pow(0.6, Double(h - 1))
                    let midi = 69 + 12 * JS.log2(f0 / 440)
                    let nearest = JS.round(midi)
                    let d = abs(midi - nearest)
                    if d > 0.5 { continue }
                    let cw = JS.cos((Double.pi / 2) * (d / 0.5))
                    let pc = Int((nearest.truncatingRemainder(dividingBy: 12) + 12).truncatingRemainder(dividingBy: 12))
                    frameChroma[pc] += w * cw * cw
                }
            }
            var fmax = 0.0
            for i in 0..<12 where frameChroma[i] > fmax { fmax = frameChroma[i] }
            if fmax <= 0 { continue }
            for i in 0..<12 { chroma[i] += frameChroma[i] / fmax }
            used += 1
        }
        return used < 5 ? nil : chroma
    }

    static func keyFromChroma(_ chroma: [Double]) -> String {
        var scores: [(camelot: String, r: Double)] = []
        for tonic in 0..<12 {
            let rotMaj = (0..<12).map { major[($0 - tonic + 12) % 12] }
            let rotMin = (0..<12).map { minor[($0 - tonic + 12) % 12] }
            scores.append((camelotMajor[tonic], pearson(chroma, rotMaj)))
            scores.append((camelotMinor[tonic], pearson(chroma, rotMin)))
        }
        return scores.jsSorted { a, b in b.r - a.r }[0].camelot
    }

    /// Musical key (Camelot notation) of a whole song, or nil when there is too little tonal content
    static func detect(mono: [Float], sampleRate: Double) -> String? {
        computeChroma(mono: mono, sampleRate: sampleRate).map(keyFromChroma)
    }
}
