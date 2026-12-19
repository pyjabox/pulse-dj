import Foundation

/// One audio file of the music folder, keyed like the web app.
public struct LibraryFile: Sendable, Hashable {
    /// Path inside the music folder with `/` separators
    public let relPath: String
    public let fileName: String
    /// First folder of `relPath` (the crate), or "Library" at the root
    public let folder: String
    public let size: Int64
    public let mtimeMs: Int64

    public var cacheKey: String { CacheKeys.cacheKey(relPath: relPath, size: size, mtimeMs: mtimeMs) }
    public var hash: String { CacheKeys.hash(relPath) }
    public var fileExtension: String { (fileName as NSString).pathExtension.lowercased() }

    /// "Artist - Title" from the file name (leading track numbers dropped), like the web app
    public static func names(fromFileName name: String) -> (title: String, artist: String) {
        var base = (name as NSString).deletingPathExtension.trimmingCharacters(in: .whitespaces)
        if let r = base.range(of: #"^\d{1,3}\s*[-._)]\s*"#, options: .regularExpression) { base.removeSubrange(r) }
        if let sep = base.range(of: " - "), sep.lowerBound > base.startIndex {
            return (String(base[sep.upperBound...]).trimmingCharacters(in: .whitespaces),
                    String(base[..<sep.lowerBound]).trimmingCharacters(in: .whitespaces))
        }
        return (base.isEmpty ? name : base, "Unknown Artist")
    }
}

/// Walks the music folder with the same rules as web/server/localMusicPlugin.ts `scanLibrary`.
public enum LibraryScanner {
    public static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "ogg", "opus", "webm", "aif", "aiff"]

    /// Files smaller than this are junk stubs (same threshold as the web app)
    static let minSize: Int64 = 4096

    public static func scan(root: URL) -> [LibraryFile] {
        let rootPath = root.standardizedFileURL.path
        var out: [LibraryFile] = []
        walk(rootPath, components: [], into: &out)
        return out.sorted { $0.relPath.localizedStandardCompare($1.relPath) == .orderedAscending }
    }

    private static func walk(_ dir: String, components: [String], into out: inout [LibraryFile]) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
        for name in names {
            if name == "__MACOSX" || name.hasPrefix("._") || name == ".DS_Store" || name == ".pulse" { continue }
            let full = dir + "/" + name
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                walk(full, components: components + [name], into: &out)
                continue
            }
            let ext = (name as NSString).pathExtension.lowercased()
            guard audioExtensions.contains(ext), let st = CacheKeys.fileInfo(full), st.size >= minSize else { continue }
            let parts = components + [name]
            out.append(LibraryFile(
                relPath: parts.joined(separator: "/"),
                fileName: name,
                folder: parts.count > 1 ? parts[0] : "Library",
                size: st.size,
                mtimeMs: st.mtimeMs
            ))
        }
    }
}
