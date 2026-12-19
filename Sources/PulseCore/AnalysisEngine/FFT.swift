// FFTs of the web analysis, ported operation for operation so the spectra match bit for bit:
// web/src/audio/dsp/fft.ts (radix-2, complex) and the fft.js package's real radix-4 transform (Beat This! features).

/// web/src/audio/dsp/fft.ts: in-place radix-2 FFT on separate real / imaginary arrays
final class Radix2FFT: @unchecked Sendable {
    let size: Int
    private let cosTable: [Double]
    private let sinTable: [Double]
    private let rev: [Int]

    init(size: Int) {
        self.size = size
        let n = Double(size)
        cosTable = (0..<size / 2).map { JS.cos((-2 * Double.pi * Double($0)) / n) }
        sinTable = (0..<size / 2).map { JS.sin((-2 * Double.pi * Double($0)) / n) }
        let bits = size.trailingZeroBitCount
        rev = (0..<size).map { i in
            var r = 0
            for b in 0..<bits { r = (r << 1) | ((i >> b) & 1) }
            return r
        }
    }

    func transform(_ re: UnsafeMutablePointer<Double>, _ im: UnsafeMutablePointer<Double>) {
        let n = size
        rev.withUnsafeBufferPointer { rev in
            for i in 0..<n {
                let j = rev[i]
                if j > i {
                    var t = re[i]
                    re[i] = re[j]
                    re[j] = t
                    t = im[i]
                    im[i] = im[j]
                    im[j] = t
                }
            }
        }
        cosTable.withUnsafeBufferPointer { cosT in
            sinTable.withUnsafeBufferPointer { sinT in
                var len = 2
                while len <= n {
                    let halfLen = len >> 1
                    let step = n / len
                    var i = 0
                    while i < n {
                        for k in 0..<halfLen {
                            let wr = cosT[k * step]
                            let wi = sinT[k * step]
                            let a = i + k
                            let b = a + halfLen
                            let xr = re[b] * wr - im[b] * wi
                            let xi = re[b] * wi + im[b] * wr
                            re[b] = re[a] - xr
                            im[b] = im[a] - xi
                            re[a] += xr
                            im[a] += xi
                        }
                        i += len
                    }
                    len <<= 1
                }
            }
        }
    }
}

/// fft.js 4.0.4 `realTransform` (radix-4, forward): real input of `size` values → interleaved complex output.
/// Bins 0...size/2 are complete (the upper half is not needed).
final class RealFFT4: @unchecked Sendable {
    let size: Int
    private let csize: Int
    private let table: [Double]
    private let width: Int
    private let bitrev: [Int]

    init(size: Int) {
        self.size = size
        csize = size << 1
        var t = [Double](repeating: 0, count: size * 2)
        var i = 0
        while i < t.count {
            let angle = Double.pi * Double(i) / Double(size)
            t[i] = JS.cos(angle)
            t[i + 1] = -JS.sin(angle)
            i += 2
        }
        table = t
        var power = 0
        var p = 1
        while size > p {
            p <<= 1
            power += 1
        }
        width = power % 2 == 0 ? power - 1 : power
        var br = [Int](repeating: 0, count: 1 << width)
        for j in 0..<br.count {
            var shift = 0
            while shift < width {
                let revShift = width - shift - 2
                br[j] |= ((j >> shift) & 3) << revShift
                shift += 2
            }
        }
        bitrev = br
    }

    /// `out` holds 2·size doubles, `data` size doubles
    func realTransform(_ out: UnsafeMutablePointer<Double>, _ data: UnsafePointer<Double>) {
        let size = csize
        var step = 1 << width
        var len = (size / step) << 1
        bitrev.withUnsafeBufferPointer { bitrev in
            var outOff = 0
            var t = 0
            if len == 4 {
                while outOff < size {
                    Self.singleRealTransform2(out, data, outOff, bitrev[t] >> 1, step >> 1)
                    outOff += len
                    t += 1
                }
            } else {
                while outOff < size {
                    Self.singleRealTransform4(out, data, outOff, bitrev[t] >> 1, step >> 1)
                    outOff += len
                    t += 1
                }
            }
        }
        table.withUnsafeBufferPointer { table in
            step >>= 2
            while step >= 2 {
                len = (size / step) << 1
                let halfLen = len >> 1
                let quarterLen = halfLen >> 1
                let hquarterLen = quarterLen >> 1
                var outOff = 0
                while outOff < size {
                    var i = 0
                    var k = 0
                    while i <= hquarterLen {
                        let A = outOff + i
                        let B = A + quarterLen
                        let C = B + quarterLen
                        let D = C + quarterLen

                        let Ar = out[A], Ai = out[A + 1]
                        let Br = out[B], Bi = out[B + 1]
                        let Cr = out[C], Ci = out[C + 1]
                        let Dr = out[D], Di = out[D + 1]

                        let MAr = Ar, MAi = Ai

                        let tableBr = table[k], tableBi = table[k + 1]
                        let MBr = Br * tableBr - Bi * tableBi
                        let MBi = Br * tableBi + Bi * tableBr

                        let tableCr = table[2 * k], tableCi = table[2 * k + 1]
                        let MCr = Cr * tableCr - Ci * tableCi
                        let MCi = Cr * tableCi + Ci * tableCr

                        let tableDr = table[3 * k], tableDi = table[3 * k + 1]
                        let MDr = Dr * tableDr - Di * tableDi
                        let MDi = Dr * tableDi + Di * tableDr

                        let T0r = MAr + MCr, T0i = MAi + MCi
                        let T1r = MAr - MCr, T1i = MAi - MCi
                        let T2r = MBr + MDr, T2i = MBi + MDi
                        let T3r = MBr - MDr, T3i = MBi - MDi

                        out[A] = T0r + T2r
                        out[A + 1] = T0i + T2i
                        out[B] = T1r + T3i
                        out[B + 1] = T1i - T3r

                        if i == 0 {
                            out[C] = T0r - T2r
                            out[C + 1] = T0i - T2i
                            i += 2
                            k += step
                            continue
                        }
                        if i == hquarterLen {
                            i += 2
                            k += step
                            continue
                        }

                        let ST0r = T1r, ST0i = -T1i
                        let ST1r = T0r, ST1i = -T0i
                        let ST2r = -T3i, ST2i = -T3r
                        let ST3r = -T2i, ST3i = -T2r

                        let SA = outOff + quarterLen - i
                        let SB = outOff + halfLen - i
                        out[SA] = ST0r + ST2r
                        out[SA + 1] = ST0i + ST2i
                        out[SB] = ST1r + ST3i
                        out[SB + 1] = ST1i - ST3r
                        i += 2
                        k += step
                    }
                    outOff += len
                }
                step >>= 2
            }
        }
    }

    @inline(__always)
    private static func singleRealTransform2(_ out: UnsafeMutablePointer<Double>, _ data: UnsafePointer<Double>, _ outOff: Int, _ off: Int, _ step: Int) {
        let evenR = data[off]
        let oddR = data[off + step]
        out[outOff] = evenR + oddR
        out[outOff + 1] = 0
        out[outOff + 2] = evenR - oddR
        out[outOff + 3] = 0
    }

    @inline(__always)
    private static func singleRealTransform4(_ out: UnsafeMutablePointer<Double>, _ data: UnsafePointer<Double>, _ outOff: Int, _ off: Int, _ step: Int) {
        let Ar = data[off]
        let Br = data[off + step]
        let Cr = data[off + step * 2]
        let Dr = data[off + step * 3]
        let T0r = Ar + Cr
        let T1r = Ar - Cr
        let T2r = Br + Dr
        let T3r = Br - Dr
        out[outOff] = T0r + T2r
        out[outOff + 1] = 0
        out[outOff + 2] = T1r
        out[outOff + 3] = -T3r
        out[outOff + 4] = T0r - T2r
        out[outOff + 5] = 0
        out[outOff + 6] = T1r
        out[outOff + 7] = T3r
    }
}
