import Accelerate
import Foundation

/// How a file's Core Audio decode lines up with ffmpeg's, the timeline every analysis, beat grid and hot
/// cue was made on. `ffmpegFrame = nativeFrame + offsetFrames` (e.g. +529: Core Audio skips 529 more
/// samples at the start of some MP3s, so they play 12 ms early unless compensated).
public struct DecoderOffset: Codable, Sendable, Hashable {
    public var relPath: String
    public var cacheKey: String
    public var sampleRate: Double
    /// Measured near the start of the track
    public var offsetFrames: Int
    /// Measured again around 70 % of the track: must match, or the decoders drift apart
    public var lateOffsetFrames: Int
    public var correlation: Double
    public var lateCorrelation: Double
    public var nativeFrames: Int
    public var ffmpegFrames: Int

    /// Both windows agree and both correlations are near-perfect
    public var isReliable: Bool {
        offsetFrames == lateOffsetFrames && correlation > 0.98 && lateCorrelation > 0.98
    }
}

public enum DecoderCalibration {
    static let windowSeconds = 2.0
    static let maxLag = 4096

    public static func measure(_ file: LibraryFile, root: URL) throws -> DecoderOffset {
        let url = root.appendingPathComponent(file.relPath)
        let native = try AudioDecoder.decode(url)
        let sr = native.sampleRate
        let a = native.mono()
        let b = try AudioDecoder.decodeWithFFmpeg(url, sampleRate: Int(sr))
        let win = Int(windowSeconds * sr)
        let dur = Double(min(a.count, b.count)) / sr

        let earlyStart = loudestWindow(b, from: 1.0 * sr, to: min(40, dur * 0.5) * sr, length: win, step: Int(sr))
        let lateStart = loudestWindow(b, from: dur * 0.6 * sr, to: dur * 0.85 * sr, length: win, step: Int(sr))
        let early = bestLag(native: a, ffmpeg: b, windowStart: earlyStart, length: win)
        let late = bestLag(native: a, ffmpeg: b, windowStart: lateStart, length: win)
        return DecoderOffset(
            relPath: file.relPath,
            cacheKey: file.cacheKey,
            sampleRate: sr,
            offsetFrames: -early.lag,
            lateOffsetFrames: -late.lag,
            correlation: early.corr,
            lateCorrelation: late.corr,
            nativeFrames: a.count,
            ffmpegFrames: b.count
        )
    }

    /// Start of the most energetic window between two positions (frames)
    public static func loudestWindow(_ x: [Float], from: Double, to: Double, length: Int, step: Int) -> Int {
        let lo = max(maxLag, Int(from))
        let hi = min(x.count - length - maxLag - 1, Int(to))
        guard hi > lo else { return max(maxLag, min(x.count - length - maxLag - 1, lo)) }
        var best = lo
        var bestE: Float = -1
        var s = lo
        while s <= hi {
            var e: Float = 0
            x.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + s, 1, &e, vDSP_Length(length)) }
            if e > bestE { bestE = e; best = s }
            s += step
        }
        return best
    }

    /// Lag maximising the normalised correlation `native[i + lag] ~ ffmpeg[i]` for i in the window
    public static func bestLag(native a: [Float], ffmpeg b: [Float], windowStart: Int, length: Int) -> (lag: Int, corr: Double) {
        let sigStart = windowStart - maxLag
        let outCount = 2 * maxLag + 1
        guard sigStart >= 0, sigStart + outCount + length <= a.count, windowStart + length <= b.count else { return (0, 0) }
        var dots = [Float](repeating: 0, count: outCount)
        a.withUnsafeBufferPointer { ap in
            b.withUnsafeBufferPointer { bp in
                vDSP_conv(ap.baseAddress! + sigStart, 1, bp.baseAddress! + windowStart, 1, &dots, 1,
                          vDSP_Length(outCount), vDSP_Length(length))
            }
        }
        // Energy of each native window (running sum of squares, in Double to keep precision)
        var energyB: Float = 0
        b.withUnsafeBufferPointer { vDSP_svesq($0.baseAddress! + windowStart, 1, &energyB, vDSP_Length(length)) }
        var e: Double = 0
        for i in 0..<length { let v = Double(a[sigStart + i]); e += v * v }
        var best = (lag: 0, corr: -2.0)
        for k in 0..<outCount {
            if k > 0 {
                let out = Double(a[sigStart + k - 1]), inn = Double(a[sigStart + k - 1 + length])
                e += inn * inn - out * out
            }
            let c = Double(dots[k]) / ((max(e, 1e-12) * Double(max(energyB, 1e-12))).squareRoot())
            if c > best.corr { best = (k - maxLag, c) }
        }
        return best
    }
}
