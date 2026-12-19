import Foundation

// Port of web/src/audio/dsp/analyzeTrack.ts, analysisCodec.ts (encodeAnalysis) and version.ts

/// Decoded audio and tags for one track (web: AnalysisInput)
public struct AnalysisInput: Sendable {
    /// (L + R) / 2 at `sampleRate`
    public var mono: [Float]
    /// (L − R) / 2: stereo-centre vocal estimation (optional)
    public var side: [Float]?
    public var sampleRate: Double
    /// Stereo sample peak (dBFS, rounded to 0.1)
    public var peakDb: Double
    public var embeddedBpm: Double?
    public var embeddedKey: String?

    public init(mono: [Float], side: [Float]?, sampleRate: Double, peakDb: Double, embeddedBpm: Double?, embeddedKey: String?) {
        self.mono = mono
        self.side = side
        self.sampleRate = sampleRate
        self.peakDb = peakDb
        self.embeddedBpm = embeddedBpm
        self.embeddedKey = embeddedKey
    }

    /// Mono / side / peak from interleaved stereo float32, exactly as web/scripts/analyze-library.mjs builds them
    public init(interleavedStereo x: [Float], sampleRate: Double, embeddedBpm: Double?, embeddedKey: String?) {
        let n = x.count / 2
        var mono = [Float](repeating: 0, count: n)
        var side = [Float](repeating: 0, count: n)
        var peak: Float = 0
        x.withUnsafeBufferPointer { x in
            for i in 0..<n {
                let l = x[2 * i], r = x[2 * i + 1]
                mono[i] = Float(0.5 * (Double(l) + Double(r)))
                side[i] = Float(0.5 * (Double(l) - Double(r)))
                let al = l < 0 ? -l : l, ar = r < 0 ? -r : r
                if al > peak { peak = al }
                if ar > peak { peak = ar }
            }
        }
        self.init(mono: mono, side: side, sampleRate: sampleRate, peakDb: JS.round(20 * JS.log10(Double(peak) + 1e-9) * 10) / 10,
                  embeddedBpm: embeddedBpm, embeddedKey: embeddedKey)
    }
}

/// The web app's TrackAnalysis, with the waveforms already quantised (0...255) as they are stored
public struct TrackAnalysis: Sendable {
    public var version: Int
    public var duration: Double
    public var bpm: Double
    public var bpmConfidence: Double
    public var beatOffset: Double
    public var beatMap: [Float]?
    public var driftMs: Double
    public var downbeatIndex: Int
    /// Which method produced the beat grid
    public var gridSource: String
    public var musicalKey: String?
    public var keyDetected: Bool
    public var loudnessDb: Double
    public var peakDb: Double
    public var detailRate: Double
    public var overview: WaveformPeaks
    public var detail: WaveformPeaks
    public var bars: BarFeatures
    public var sections: [TrackSection]
    public var mix: MixPoints
    public var style: StyleFeatures
}

public enum AnalysisEngine {
    /// web/src/audio/dsp/version.ts ANALYSIS_VERSION
    public static let version = 11

    /// web analyzeTrack(): full analysis of decoded audio. `referenceBeats` are the Beat This! beats (nil = DSP only).
    public static func analyzeTrack(_ input: AnalysisInput, referenceBeats: ReferenceBeats?) -> TrackAnalysis {
        analyzeTrack(input) { referenceBeats }
    }

    /// Same, computing the reference beats (`reference`, e.g. the neural tracker) concurrently with the DSP stages
    public static func analyzeTrack(_ input: AnalysisInput, reference: @escaping @Sendable () -> ReferenceBeats?) -> TrackAnalysis {
        let mono = input.mono
        let sampleRate = input.sampleRate
        let duration = Double(mono.count) / sampleRate

        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        let refBox = Box<ReferenceBeats?>(), waveBox = Box<(overview: WaveformBands, detail: WaveformBands)>()
        let onsetBox = Box<OnsetData>(), roughBox = Box<(bpm: Double, confidence: Double)>(), dspBox = Box<BeatGridResult>()
        let keyBox = Box<String?>(), loudBox = Box<Double>(), specBox = Box<SpectralFrames>()

        queue.async(group: group) { refBox.value = .some(reference()) }
        queue.async(group: group) {
            let onset = Rhythm.onsetEnvelope(mono: mono, sampleRate: sampleRate)
            let rough = Rhythm.estimateGlobalTempo(onset, embeddedBpm: input.embeddedBpm)
            onsetBox.value = onset
            roughBox.value = rough
            dspBox.value = Rhythm.trackBeatsDsp(onset, roughBpm: rough.bpm, duration: duration)
        }
        queue.async(group: group) { specBox.value = Structure.computeSpectralFrames(mono: mono, side: input.side, sampleRate: sampleRate) }
        // `embeddedKey ? null : detectKey(…)` (an empty string is falsy)
        let embeddedKeyTruthy = !(input.embeddedKey ?? "").isEmpty
        queue.async(group: group) {
            keyBox.value = .some(embeddedKeyTruthy ? nil : KeyDetector.detect(mono: mono, sampleRate: sampleRate))
        }
        queue.async(group: group) {
            waveBox.value = WaveformExtractor.extract(mono: mono, sampleRate: sampleRate, duration: duration)
            loudBox.value = Loudness.measureDb(mono: mono, sampleRate: sampleRate)
        }
        group.wait()

        let onset = onsetBox.value!, rough = roughBox.value!
        let grid = Rhythm.combine(dspBox.value!, onset: onset, duration: duration, reference: refBox.value!)
        let structure = Structure.analyze(
            mono: mono, spec: specBox.value!, sampleRate: sampleRate, duration: duration,
            grid: AnalysisGrid(bpm: grid.bpm, beatOffset: grid.beatOffset, downbeatIndex: grid.downbeatIndex, beatMap: grid.beatMap,
                               downbeatLocked: grid.downbeatLocked),
            onset: onset
        )
        let key = keyBox.value!
        let wave = waveBox.value!
        return TrackAnalysis(
            version: version,
            duration: duration,
            bpm: grid.bpm,
            bpmConfidence: JS.max(0.2, rough.confidence * 0.5 + grid.confidence * 0.5),
            beatOffset: grid.beatOffset,
            beatMap: grid.beatMap,
            driftMs: grid.driftMs,
            downbeatIndex: structure.downbeatIndex,
            gridSource: grid.source ?? "dsp",
            musicalKey: input.embeddedKey ?? key,
            keyDetected: !embeddedKeyTruthy && key != nil,
            loudnessDb: loudBox.value!,
            peakDb: input.peakDb,
            detailRate: WaveformExtractor.detailRate,
            overview: AnalysisCodec.quantize(wave.overview),
            detail: AnalysisCodec.quantize(wave.detail),
            bars: structure.bars,
            sections: structure.sections,
            mix: structure.mix,
            style: structure.style
        )
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T?
}

/// web/src/audio/dsp/analysisCodec.ts encodeAnalysis(): the stored JSON, key for key
public enum AnalysisCodec {
    static func uint8(_ x: Double) -> UInt8 { x.isNaN ? 0 : UInt8(Swift.max(0, Swift.min(255, x))) }

    static func quantize(_ arr: [Float]) -> [UInt8] { arr.map { uint8(JS.max(0, JS.min(255, JS.round(Double($0) * 255)))) } }

    static func quantize(_ w: WaveformBands) -> WaveformPeaks {
        WaveformPeaks(length: w.length, peak: quantize(w.peak), low: quantize(w.low), mid: quantize(w.mid), high: quantize(w.high))
    }

    static func peaks(_ w: WaveformPeaks) -> JSONValue {
        .object([
            ("length", .int(w.length)),
            ("peak", .string(JSBase64.encode(w.peak))),
            ("low", .string(JSBase64.encode(w.low))),
            ("mid", .string(JSBase64.encode(w.mid))),
            ("high", .string(JSBase64.encode(w.high))),
        ])
    }

    static func encodeValue(_ a: TrackAnalysis) -> JSONValue {
        let sections: [JSONValue] = a.sections.map { s in
            .object([
                ("start", .number(JS.round(s.start * 1000) / 1000)),
                ("end", .number(JS.round(s.end * 1000) / 1000)),
                ("startBar", .int(s.startBar)),
                ("bars", .int(s.bars)),
                ("label", .string(s.label.rawValue)),
                ("energy", .number(JS.round(s.energy * 100) / 100)),
                ("vocal", .number(JS.round(s.vocal * 100) / 100)),
                ("drums", .number(JS.round(s.drums * 100) / 100)),
            ])
        }
        let m = a.mix
        let mix = JSONValue.object([
            ("mixIn", .number(m.mixIn)),
            ("introEnd", .number(m.introEnd)),
            ("introBars", .int(m.introBars)),
            ("outroStart", .number(m.outroStart)),
            ("mixOutEnd", .number(m.mixOutEnd)),
            ("outroBars", .int(m.outroBars)),
            ("beatlessIntroBars", .int(m.beatlessIntroBars)),
            ("beatlessOutroBars", .int(m.beatlessOutroBars)),
            ("introQuality", .number(m.introQuality)),
            ("outroQuality", .number(m.outroQuality)),
        ])
        let s = a.style
        let style = JSONValue.object([
            ("timbre", .numbers(s.timbre)),
            ("groove", .numbers(s.groove)),
            ("density", .number(s.density)),
            ("brightness", .number(s.brightness)),
            ("kick", .number(s.kick)),
            ("loudnessRange", .number(s.loudnessRange)),
            ("vocalRaw", .number(s.vocalRaw)),
        ])
        return .object([
            ("version", .int(a.version)),
            ("duration", .number(a.duration)),
            ("bpm", .number(a.bpm)),
            ("bpmConfidence", .number(JS.round(a.bpmConfidence * 1000) / 1000)),
            ("beatOffset", .number(a.beatOffset)),
            ("driftMs", .number(a.driftMs)),
            ("gridSource", .string(a.gridSource)),
            ("downbeatIndex", .int(a.downbeatIndex)),
            ("musicalKey", a.musicalKey.map { .string($0) } ?? .null),
            ("keyDetected", .bool(a.keyDetected)),
            ("loudnessDb", .number(a.loudnessDb)),
            ("peakDb", .number(a.peakDb)),
            ("sections", .array(sections)),
            ("mix", mix),
            ("style", style),
            ("hasBeatMap", .bool(a.beatMap != nil)),
            ("beatMap", a.beatMap.map { .string(JSBase64.encode($0)) } ?? .null),
            ("detailRate", .number(a.detailRate)),
            ("overview", peaks(a.overview)),
            ("detail", peaks(a.detail)),
            ("bars", .object([
                ("count", .int(a.bars.count)),
                ("start", .string(JSBase64.encode(a.bars.start))),
                ("energy", .string(JSBase64.encode(a.bars.energy))),
                ("vocal", .string(JSBase64.encode(a.bars.vocal))),
                ("drums", .string(JSBase64.encode(a.bars.drums))),
            ])),
        ])
    }

    /// `JSON.stringify(encodeAnalysis(a))`
    public static func encode(_ a: TrackAnalysis) -> Data { encodeValue(a).serialized() }

    /// The whole `music/.pulse/analysis/<hash>.json` file, as web/scripts/analyze-library.mjs writes it
    public static func encodeFile(relPath: String, cacheKey: String, analyzedAt: Date, ms: Int, analysis: TrackAnalysis) -> Data {
        JSONValue.object([
            ("relPath", .string(relPath)),
            ("cacheKey", .string(cacheKey)),
            ("analyzedAt", .string(isoString(analyzedAt))),
            ("ms", .int(ms)),
            ("analysis", encodeValue(analysis)),
        ]).serialized()
    }

    /// `Date.prototype.toISOString()`: 2026-12-14T10:33:50.835Z
    static func isoString(_ date: Date) -> String {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        let secs = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
        let millis = ms - secs * 1000
        var t = time_t(secs)
        var tmv = tm()
        gmtime_r(&t, &tmv)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d.%03dZ", Int(tmv.tm_year) + 1900, Int(tmv.tm_mon) + 1, Int(tmv.tm_mday),
                      Int(tmv.tm_hour), Int(tmv.tm_min), Int(tmv.tm_sec), Int(millis))
    }
}
