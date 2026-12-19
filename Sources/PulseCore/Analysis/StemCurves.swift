import Foundation

/// One `music/.pulse/stems/<hash>.json` file (web/scripts/stems-library.mjs, STEMS_VERSION 2).
///
/// Curves are RMS levels in dB, one byte per frame: `dB = byte / 3 - 80` (-80...+5 dBFS, 1/3 dB steps).
public struct StemCurves: Sendable {
    public static let supportedVersion = 2
    public static let stemNames = ["drums", "bass", "other", "vocals"]

    public var relPath: String
    public var cacheKey: String
    public var duration: Double
    /// Frames per second of `curves` (50 = 20 ms)
    public var envRate: Double
    /// Frames per second of `drumsKick` / `drumsHats` (100 = 10 ms)
    public var drumRate: Double
    /// Level curves per stem: drums, bass, other, vocals
    public var curves: [String: [UInt8]]
    /// Drum stem below ~150 Hz
    public var drumsKick: [UInt8]
    /// Drum stem above ~5 kHz
    public var drumsHats: [UInt8]

    @inline(__always) public static func db(_ byte: UInt8) -> Double { Double(byte) / 3 - 80 }
}

private struct RawStems: Decodable {
    var relPath: String
    var cacheKey: String
    var version: Int
    var duration: Double
    var envRate: Double
    var drumRate: Double
    var curves: [String: String]
    var drumsKick: String
    var drumsHats: String
}

extension StemCurves {
    public static func decode(_ data: Data) throws -> StemCurves {
        let raw = try JSONDecoder().decode(RawStems.self, from: data)
        guard raw.version == supportedVersion else { throw AnalysisDecodeError.unsupportedVersion(raw.version) }
        var curves: [String: [UInt8]] = [:]
        for (k, v) in raw.curves { curves[k] = try Base64.bytes(v, field: "curves.\(k)") }
        return StemCurves(
            relPath: raw.relPath,
            cacheKey: raw.cacheKey,
            duration: raw.duration,
            envRate: raw.envRate,
            drumRate: raw.drumRate,
            curves: curves,
            drumsKick: try Base64.bytes(raw.drumsKick, field: "drumsKick"),
            drumsHats: try Base64.bytes(raw.drumsHats, field: "drumsHats")
        )
    }
}
