import CryptoKit
import Darwin
import Foundation

/// Cache naming shared with the web app (web/server/analysisJob.ts, web/scripts/*.mjs).
///
/// - A track is identified by its path inside the music folder, with `/` separators (`relPath`).
/// - Cache files are named after the first 16 hex digits of SHA-1(relPath as UTF-8).
/// - A cache entry is valid for `relPath::size::round(mtimeMs)`; any change to the file invalidates it.
public enum CacheKeys {
    /// `sha1(relPath)[0..<16]`, the file name used under `.pulse/analysis`, `.pulse/stems`, `.pulse/stem-audio`
    public static func hash(_ relPath: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(relPath.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// `relPath::size::mtimeMs`, exactly as Node builds it from `fs.statSync`
    public static func cacheKey(relPath: String, size: Int64, mtimeMs: Int64) -> String {
        "\(relPath)::\(size)::\(mtimeMs)"
    }

    /// File size and modification time in whole milliseconds, rounded like Node's `Math.round(stat.mtimeMs)`
    public static func fileInfo(_ path: String) -> (size: Int64, mtimeMs: Int64)? {
        var st = Darwin.stat()
        guard stat(path, &st) == 0 else { return nil }
        let ms = Double(st.st_mtimespec.tv_sec) * 1000 + Double(st.st_mtimespec.tv_nsec) / 1e6
        return (Int64(st.st_size), Int64((ms + 0.5).rounded(.down)))
    }
}
