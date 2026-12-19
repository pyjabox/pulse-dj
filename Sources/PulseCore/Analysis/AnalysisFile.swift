import Foundation

// Mirrors web/src/audio/dsp/analysisCodec.ts (SerializedAnalysis, ANALYSIS_VERSION 11) and
// web/src/audio/dsp/structure.ts. Typed arrays are stored as base64 in the JSON files.

public enum SectionLabel: String, Codable, Sendable, CaseIterable {
    case intro, build, main, peak, breakdown, outro
}

public struct TrackSection: Codable, Sendable, Hashable {
    public var start: Double
    public var end: Double
    public var startBar: Int
    public var bars: Int
    public var label: SectionLabel
    /// 0..1 relative loudness / intensity within the track
    public var energy: Double
    /// 0..1 vocal / lead-melody presence
    public var vocal: Double
    /// 0..1 drum (kick) presence
    public var drums: Double
}

public struct MixPoints: Codable, Sendable, Hashable {
    /// Where to start this track when mixing it in (first bar with drums)
    public var mixIn: Double
    /// End of the DJ-friendly intro: the ideal swap point
    public var introEnd: Double
    public var introBars: Int
    /// Suggested moment to start bringing the next track in
    public var outroStart: Double
    /// Drums end here: the next track must have taken over by then
    public var mixOutEnd: Double
    public var outroBars: Int
    public var beatlessIntroBars: Int
    public var beatlessOutroBars: Int
    public var introQuality: Double
    public var outroQuality: Double
}

public struct StyleFeatures: Codable, Sendable, Hashable {
    /// Spectral shape over 24 log bands (dB, mean removed)
    public var timbre: [Double]
    /// Off-beat strength ratios [8th, 16th]
    public var groove: [Double]
    public var density: Double
    public var brightness: Double
    public var kick: Double
    public var loudnessRange: Double
    public var vocalRaw: Double
}

/// Waveform buckets, kept quantised (0...255), as stored. `mid` is unused by the UI.
public struct WaveformPeaks: Sendable {
    public var length: Int
    public var peak: [UInt8]
    public var low: [UInt8]
    public var mid: [UInt8]
    public var high: [UInt8]
}

/// Per-bar features (0...255) and bar start times
public struct BarFeatures: Sendable {
    public var count: Int
    public var start: [Float]
    public var energy: [UInt8]
    public var vocal: [UInt8]
    public var drums: [UInt8]
}

/// Everything needed for the library list, suggestions and planning (no waveforms / beat map / bars)
public struct LightAnalysis: Codable, Sendable {
    public var version: Int
    public var duration: Double
    public var bpm: Double
    public var bpmConfidence: Double
    public var beatOffset: Double
    public var driftMs: Double
    public var gridSource: String?
    public var downbeatIndex: Int
    public var musicalKey: String?
    public var keyDetected: Bool
    public var loudnessDb: Double
    public var peakDb: Double
    public var sections: [TrackSection]
    public var mix: MixPoints
    public var style: StyleFeatures
    public var hasBeatMap: Bool
}

/// Waveforms, beat map and bars: loaded when a track goes on a deck
public struct HeavyAnalysis: Sendable {
    /// Time (s) of every beat for live-played tracks; nil = constant grid
    public var beatMap: [Float]?
    /// Buckets per second of `detail`
    public var detailRate: Double
    public var overview: WaveformPeaks?
    public var detail: WaveformPeaks?
    public var bars: BarFeatures?
}

/// One `music/.pulse/analysis/<hash>.json` file
public struct AnalysisFile: Sendable {
    public static let supportedVersion = 11

    public var relPath: String
    public var cacheKey: String
    public var light: LightAnalysis
    public var heavy: HeavyAnalysis?
}

// MARK: - JSON decoding

private struct RawPeaks: Decodable {
    var length: Int
    var peak: String
    var low: String
    var mid: String
    var high: String
}

private struct RawBars: Decodable {
    var count: Int
    var start: String
    var energy: String
    var vocal: String
    var drums: String
}

private struct RawHeavy: Decodable {
    var beatMap: String?
    var detailRate: Double?
    var overview: RawPeaks?
    var detail: RawPeaks?
    var bars: RawBars?
}

private struct RawFileHeader: Decodable {
    var relPath: String
    var cacheKey: String
}

private struct RawLightFile: Decodable {
    var relPath: String
    var cacheKey: String
    var analysis: LightAnalysis
}

private struct RawHeavyFile: Decodable {
    var analysis: RawHeavy
}

public enum AnalysisDecodeError: Error, CustomStringConvertible {
    case badBase64(String)
    case unsupportedVersion(Int)

    public var description: String {
        switch self {
        case .badBase64(let field): "invalid base64 in \(field)"
        case .unsupportedVersion(let v): "analysis version \(v) (expected \(AnalysisFile.supportedVersion))"
        }
    }
}

enum Base64 {
    static func bytes(_ s: String, field: String) throws -> [UInt8] {
        guard let d = Data(base64Encoded: s) else { throw AnalysisDecodeError.badBase64(field) }
        return [UInt8](d)
    }

    static func floats(_ s: String, field: String) throws -> [Float] {
        guard let d = Data(base64Encoded: s) else { throw AnalysisDecodeError.badBase64(field) }
        return d.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self).prefix(d.count / 4))
        }
    }
}

extension AnalysisFile {
    /// Decodes a file. `heavy: false` skips the waveforms / beat map / bars (library listing).
    public static func decode(_ data: Data, heavy: Bool) throws -> AnalysisFile {
        let dec = JSONDecoder()
        let light = try dec.decode(RawLightFile.self, from: data)
        guard light.analysis.version == supportedVersion else {
            throw AnalysisDecodeError.unsupportedVersion(light.analysis.version)
        }
        var file = AnalysisFile(relPath: light.relPath, cacheKey: light.cacheKey, light: light.analysis, heavy: nil)
        if heavy {
            let raw = try dec.decode(RawHeavyFile.self, from: data).analysis
            file.heavy = try HeavyAnalysis(raw)
        }
        return file
    }

    /// Only `relPath` and `cacheKey` (cheap validity check)
    public static func header(_ data: Data) throws -> (relPath: String, cacheKey: String) {
        let h = try JSONDecoder().decode(RawFileHeader.self, from: data)
        return (h.relPath, h.cacheKey)
    }
}

extension HeavyAnalysis {
    fileprivate init(_ raw: RawHeavy) throws {
        beatMap = try raw.beatMap.map { try Base64.floats($0, field: "beatMap") }
        detailRate = raw.detailRate ?? 60
        overview = try raw.overview.map { try WaveformPeaks($0, field: "overview") }
        detail = try raw.detail.map { try WaveformPeaks($0, field: "detail") }
        bars = try raw.bars.map {
            BarFeatures(
                count: $0.count,
                start: try Base64.floats($0.start, field: "bars.start"),
                energy: try Base64.bytes($0.energy, field: "bars.energy"),
                vocal: try Base64.bytes($0.vocal, field: "bars.vocal"),
                drums: try Base64.bytes($0.drums, field: "bars.drums")
            )
        }
    }
}

extension WaveformPeaks {
    fileprivate init(_ raw: RawPeaks, field: String) throws {
        length = raw.length
        peak = try Base64.bytes(raw.peak, field: "\(field).peak")
        low = try Base64.bytes(raw.low, field: "\(field).low")
        mid = try Base64.bytes(raw.mid, field: "\(field).mid")
        high = try Base64.bytes(raw.high, field: "\(field).high")
    }
}
