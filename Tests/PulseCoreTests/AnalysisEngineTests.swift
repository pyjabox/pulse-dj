import Foundation
import Testing
@testable import PulseCore

/// The native port of the web analysis (PulseCore/AnalysisEngine). Whole-track equality with the web app's cached
/// results is checked by `pulse-lab analyze-golden`; these cover the JavaScript-compatibility layer and small pieces.
@Suite struct JSCompatTests {
    @Test func mathMatchesV8() {
        // Arguments where Darwin's libm differs from V8 in the last bit (values printed by Node 24)
        #expect(JS.cos(-0.25157284921324513) == 0.9685220942744173)
        #expect(JS.sin(-0.521553467881118) == -0.4982276669727818)
        #expect(JS.exp(-3.7008881571630874) == 0.024701577841566708)
        #expect(JS.exp(7.894224229120484) == 2681.7483470849775)
        #expect(JS.log(2.2220262529086514) == 0.7984195061380339)
        #expect(JS.log1p(4.32374479096595) == 1.6721769638027673)
        #expect(JS.log10(0.0023480617211660486) == -2.6292904914067363)
        #expect(JS.log2(0.7164382978649053) == -0.48108563491835643)
    }

    @Test func mathRound() {
        #expect(JS.round(0.5) == 1)
        #expect(JS.round(2.5) == 3)
        #expect(JS.round(-2.5) == -2)
        #expect(JS.round(-0.4).sign == .minus)
        #expect(JS.round(0.49999999999999994) == 0)
        #expect(JS.round(1.4999999999999998) == 1)
    }

    @Test func minMaxSignedZero() {
        #expect(JS.max(0, -0.0).sign == .plus)
        #expect(JS.min(0, -0.0).sign == .minus)
        #expect(JS.max(1, .nan).isNaN)
    }

    @Test func numberFormatting() {
        let cases: [(Double, String)] = [
            (0, "0"), (-0.0, "0"), (5, "5"), (-12, "-12"), (0.1, "0.1"), (175.72861678004534, "175.72861678004534"),
            (0.03200000151991844, "0.03200000151991844"), (1e-6, "0.000001"), (1e-7, "1e-7"), (1.5e-7, "1.5e-7"),
            (123456789, "123456789"), (1e21, "1e+21"), (1.25e22, "1.25e+22"), (999999999999999900000, "999999999999999900000"),
            (0.000123, "0.000123"), (100, "100"), (.nan, "null"), (.infinity, "null"),
        ]
        for (x, s) in cases { #expect(JSONValue.format(x) == s, "\(x)") }
    }

    @Test func stringifyLikeJavaScript() {
        let v = JSONValue.object([("a/b", .string("Noël \"x\"\n\u{01}")), ("n", .array([.int(1), .number(0.5), .null, .bool(true)]))])
        #expect(String(decoding: v.serialized(), as: UTF8.self) == #"{"a/b":"Noël \"x\"\n\u0001","n":[1,0.5,null,true]}"#)
    }

    @Test func stableSortLikeArrayPrototypeSort() {
        let items = [(1, "a"), (0, "b"), (1, "c"), (0, "d")]
        #expect(items.jsSorted { Double($0.0 - $1.0) }.map(\.1) == ["b", "d", "a", "c"])
    }
}

@Suite struct AnalysisPiecesTests {
    @Test func radix2MatchesDFT() {
        let n = 64
        let x = (0..<n).map { sin(Double($0) * 0.7) + 0.3 * cos(Double($0) * 2.1) }
        var re = x, im = [Double](repeating: 0, count: n)
        re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in Radix2FFT(size: n).transform(r.baseAddress!, i.baseAddress!) } }
        for k in [0, 1, 5, 17, 32] {
            var dr = 0.0, di = 0.0
            for t in 0..<n {
                dr += x[t] * cos(-2 * .pi * Double(k * t) / Double(n))
                di += x[t] * sin(-2 * .pi * Double(k * t) / Double(n))
            }
            #expect(abs(re[k] - dr) < 1e-9 && abs(im[k] - di) < 1e-9)
        }
    }

    @Test func realRadix4MatchesDFT() {
        let n = 1024
        let x = (0..<n).map { sin(Double($0) * 0.37) * Double($0 % 7) }
        var out = [Double](repeating: 0, count: 2 * n)
        out.withUnsafeMutableBufferPointer { o in x.withUnsafeBufferPointer { RealFFT4(size: n).realTransform(o.baseAddress!, $0.baseAddress!) } }
        for k in [0, 3, 100, 511, 512] {
            var dr = 0.0, di = 0.0
            for t in 0..<n {
                dr += x[t] * cos(-2 * .pi * Double(k * t) / Double(n))
                di += x[t] * sin(-2 * .pi * Double(k * t) / Double(n))
            }
            #expect(abs(out[2 * k] - dr) < 1e-8 && abs(out[2 * k + 1] - di) < 1e-8)
        }
    }

    @Test func beatThisPeakPicking() {
        // plateau of two equal maxima → their mean; negative scores are never beats
        var beat = [Float](repeating: -1, count: 200)
        beat[50] = 2; beat[51] = 2; beat[100] = 3; beat[150] = -0.5
        var downbeat = [Float](repeating: -1, count: 200)
        downbeat[99] = 1
        let r = BeatThisTracker.postprocess(beat: beat, downbeat: downbeat)
        #expect(r.beats == [50.5 / 50, 2.0])
        #expect(r.downbeats == [2.0])
    }

    @Test func embeddedTagsLikeMusicMetadata() {
        let t = NativeAnalyzer.embeddedTags([("TBPM", "125.9"), ("TKEY", " 08a ")], fileExtension: "mp3")
        #expect(t == EmbeddedTags(bpm: 125, key: "8A"))
        #expect(NativeAnalyzer.embeddedTags([("TBPM", "53"), ("TKEY", "Am")], fileExtension: "mp3") == EmbeddedTags(bpm: nil, key: nil))
        #expect(NativeAnalyzer.embeddedTags([("tmpo", "128"), ("initialkey", "8A")], fileExtension: "m4a") == EmbeddedTags(bpm: 128, key: nil))
    }

    @Test func isoDateLikeJavaScript() {
        #expect(AnalysisCodec.isoString(Date(timeIntervalSince1970: 1797244306.794)) == "2026-12-14T10:31:46.794Z")
    }

    /// 40 s of 120 BPM clicks: DSP-only analysis finds the tempo and writes a file the app can read
    @Test func syntheticClickTrack() throws {
        let rate = 22050.0
        var mono = [Float](repeating: 0, count: Int(rate * 40))
        var seed: UInt32 = 1
        for beat in 0..<80 {
            let start = Int(Double(beat) * 0.5 * rate) + 1000
            for i in 0..<400 where start + i < mono.count {
                seed = seed &* 1_103_515_245 &+ 12345
                let noise = Float(Int32(bitPattern: seed >> 1) % 1000) / 1000
                mono[start + i] = (sin(Float(i) * 0.03) * 0.8 + noise * 0.3) * exp(-Float(i) / 120)
            }
        }
        let input = AnalysisInput(mono: mono, side: nil, sampleRate: rate, peakDb: -1, embeddedBpm: nil, embeddedKey: "8A")
        let a = AnalysisEngine.analyzeTrack(input, referenceBeats: nil)
        #expect(abs(a.bpm - 120) < 0.5)
        #expect(a.musicalKey == "8A" && !a.keyDetected)
        #expect(a.gridSource == "dsp")
        let data = AnalysisCodec.encodeFile(relPath: "x/y.mp3", cacheKey: "x/y.mp3::1::2", analyzedAt: Date(), ms: 5, analysis: a)
        let file = try AnalysisFile.decode(data, heavy: true)
        #expect(file.light.bpm == a.bpm)
        #expect(file.heavy?.detail?.length == a.detail.length)
    }
}
