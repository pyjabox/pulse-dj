import Foundation
import PulseCore

/// stems-check <relPath>: separates one track with the MLX helper into a temporary cache and compares it
/// with the web app's stems of the same track (curves, timing, files). Read-only on the music folder.
@MainActor func stemsCheck() throws {
    let rel = args.first ?? "Disco/ABBA - Dancing Queen.m4a"
    guard let file = LibraryScanner.scan(root: musicRoot).first(where: { $0.relPath == rel }) else { print("not in the library: \(rel)"); return }
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-stems-check")
    try? FileManager.default.removeItem(at: tmp)
    let outCache = PulseCache(musicRoot: tmp.appendingPathComponent("music"))
    let pcm = tmp.appendingPathComponent("pcm")
    let script = repoRoot.appendingPathComponent("native/tools/pulse_stems.py")

    // 1. the curve code on the web app's own stems (decoded from its Opus files): same formulas?
    if let urls = cache.stemAudioURLs(rel), let old = cache.stemCurves(for: file) {
        var worst = 0, total = 0, sum = 0
        for name in StemCurves.stemNames {
            let s16 = try decodeS16(urls[name]!)
            let c = StemWriter.levelCurve(StemWriter.monoFloat(s16))
            let ref = old.curves[name] ?? []
            for i in 0..<min(c.count, ref.count) {
                let d = abs(Int(c[i]) - Int(ref[i]))
                worst = max(worst, d); sum += d; total += 1
            }
        }
        print(String(format: "curve code on the web stems (via Opus): mean |Δ| %.2f steps (⅓ dB), max %d", Double(sum) / Double(max(1, total)), worst))
    }

    // 2. MLX separation → files, compared with the web app's
    let sep = StemSeparator(script: script)
    var t = Date()
    let r = try sep.separate(musicRoot.appendingPathComponent(rel), into: pcm)
    print(String(format: "separated %.1f s of audio in %.1f s (helper start included: %.1f s)", Double(r.frames) / 44100, r.seconds, Date().timeIntervalSince(t)))
    t = Date()
    try StemWriter.write(relPath: rel, cacheKey: file.cacheKey, pcm: pcm, cache: outCache, device: "mlx", ms: Int(r.seconds * 1000))
    print(String(format: "curves + 4 Opus files written in %.1f s", Date().timeIntervalSince(t)))
    sep.stop()
    guard let new = outCache.stemCurves(for: file), let newURLs = outCache.stemAudioURLs(rel) else { print("output unreadable"); return }
    if let old = cache.stemCurves(for: file) {
        print(String(format: "duration %.3f s (web %.3f s)", new.duration, old.duration))
        for name in StemCurves.stemNames {
            let a = new.curves[name] ?? [], b = old.curves[name] ?? []
            let n = min(a.count, b.count)
            let loud = (0..<n).filter { b[$0] > 120 } // above -40 dB
            let mean = loud.isEmpty ? 0 : Double(loud.reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) }) / Double(loud.count) / 3
            print(String(format: "  %-6@ frames %d/%d, mean |Δ| where audible %.2f dB", name as NSString, a.count, b.count, mean))
        }
        // timing: cross-correlate the vocals curves around lag 0
        let a = new.curves["drums"] ?? [], b = old.curves["drums"] ?? []
        var best = (lag: 0, score: -1.0)
        for lag in -10...10 {
            var s = 0.0
            for i in 20..<(min(a.count, b.count) - 20) { s += Double(a[i + lag]) * Double(b[i]) }
            if s > best.score { best = (lag, s) }
        }
        print("timing vs web stems: best lag \(best.lag) frames of 20 ms")
    }
    for name in StemCurves.stemNames {
        let size = (try? FileManager.default.attributesOfItem(atPath: newURLs[name]!.path)[.size] as? Int) ?? 0
        print("  \(name).opus \(size / 1024) KB")
    }
    print("output in \(tmp.path)")
}

private func decodeS16(_ url: URL) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: FFmpeg.path)
    p.arguments = ["-v", "error", "-nostdin", "-i", url.path, "-ac", "2", "-ar", "44100", "-f", "s16le", "pipe:1"]
    let out = Pipe()
    p.standardOutput = out
    try p.run()
    let d = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return d
}
