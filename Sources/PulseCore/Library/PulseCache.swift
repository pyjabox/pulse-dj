import Foundation

/// Read access to the web app's caches in `<music>/.pulse` (never written by this type).
public struct PulseCache: Sendable {
    public let musicRoot: URL

    public init(musicRoot: URL) {
        self.musicRoot = musicRoot.standardizedFileURL
    }

    public var pulseDir: URL { musicRoot.appendingPathComponent(".pulse", isDirectory: true) }

    /// The native app's own data (decoder offsets, metadata index, covers, DJ edits)
    public var nativeDir: URL { pulseDir.appendingPathComponent("native", isDirectory: true) }

    public func analysisURL(_ relPath: String) -> URL {
        pulseDir.appendingPathComponent("analysis/\(CacheKeys.hash(relPath)).json")
    }

    public func stemCurvesURL(_ relPath: String) -> URL {
        pulseDir.appendingPathComponent("stems/\(CacheKeys.hash(relPath)).json")
    }

    public func stemAudioDir(_ relPath: String) -> URL {
        pulseDir.appendingPathComponent("stem-audio/\(CacheKeys.hash(relPath))", isDirectory: true)
    }

    /// The four stem files (drums, bass, other, vocals), or nil if any is missing
    public func stemAudioURLs(_ relPath: String) -> [String: URL]? {
        let dir = stemAudioDir(relPath)
        var out: [String: URL] = [:]
        for name in StemCurves.stemNames {
            let url = dir.appendingPathComponent("\(name).opus")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            out[name] = url
        }
        return out
    }

    /// Analysis of a file if present, current (version 11) and made from this exact file
    public func analysis(for file: LibraryFile, heavy: Bool) -> AnalysisFile? {
        guard let data = try? Data(contentsOf: analysisURL(file.relPath)),
              let a = try? AnalysisFile.decode(data, heavy: heavy),
              a.cacheKey == file.cacheKey else { return nil }
        return a
    }

    public func stemCurves(for file: LibraryFile) -> StemCurves? {
        guard let data = try? Data(contentsOf: stemCurvesURL(file.relPath)),
              let s = try? StemCurves.decode(data),
              s.cacheKey == file.cacheKey else { return nil }
        return s
    }

    /// relPath → previous cache key (and seconds trimmed from the start) after a library reorganisation
    public func formerKeys() -> [String: FormerKey] {
        guard let data = try? Data(contentsOf: pulseDir.appendingPathComponent("former-keys.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var out: [String: FormerKey] = [:]
        for (rel, v) in obj {
            if let key = v as? String {
                out[rel] = FormerKey(key: key, shiftSec: 0)
            } else if let d = v as? [String: Any], let key = d["key"] as? String {
                out[rel] = FormerKey(key: key, shiftSec: (d["shiftSec"] as? Double) ?? 0)
            }
        }
        return out
    }
}

public struct FormerKey: Sendable, Hashable {
    public var key: String
    /// Seconds cut from the start of the file since then (cue points move back by that much)
    public var shiftSec: Double
}
