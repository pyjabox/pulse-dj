import Foundation
import PulseCore

// pulse-lab analyze-golden: the native analysis (PulseCore/AnalysisEngine) against the web app's cached results
// (music/.pulse/analysis, written by web/scripts/analyze-library.mjs), field by field. Read-only on the music folder.
//
//   analyze-golden [--all | --only <substring> | --count N] [--beats] [--e2e] [--model <onnx>] [--ort <dylib>]
//                  [--threads N] [--windows N]
//
// --beats also runs the Node tracker (web/scripts/beat-this/tracker.mjs, via a script in the temp dir) to compare the
// Beat This! beats and the embedded tags alone; --e2e times the public one-call API (decode + tags + overlapped stages).

func analyzeGolden(args: [String], musicRoot: URL, repoRoot: URL) throws {
    var args = args
    func option(_ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        defer { args.removeSubrange(i...(i + 1)) }
        return args[i + 1]
    }
    func flag(_ name: String) -> Bool {
        guard let i = args.firstIndex(of: name) else { return false }
        args.remove(at: i)
        return true
    }
    let all = flag("--all"), compareBeats = flag("--beats"), e2e = flag("--e2e")
    let only = option("--only")
    let count = Int(option("--count") ?? "") ?? 30
    let threads = Int(option("--threads") ?? "") ?? 2
    let windows = Int(option("--windows") ?? "") ?? BeatThisTracker.defaultParallelWindows
    let vendored = repoRoot.appendingPathComponent("native/Vendor/beat-this/beat-this.onnx").path
    let model = option("--model") ?? (FileManager.default.fileExists(atPath: vendored) ? vendored : repoRoot.appendingPathComponent("web/models/beat-this.onnx").path)
    let ort = option("--ort") ?? repoRoot.appendingPathComponent("native/Vendor/onnxruntime/lib/libonnxruntime.1.31.1.dylib").path
    let cache = PulseCache(musicRoot: musicRoot)

    // tracks with a current cached analysis
    var files = LibraryScanner.scan(root: musicRoot).filter { f in
        guard let data = try? Data(contentsOf: cache.pulseDir.appendingPathComponent("analysis/\(f.hash).json")),
              let h = try? AnalysisFile.header(data) else { return false }
        return h.cacheKey == f.cacheKey
    }
    if let only { files = files.filter { $0.relPath.localizedCaseInsensitiveContains(only) } } else if !all { files = GoldenSelection.spread(files, count: count) }
    print("analyze-golden: \(files.count) tracks, Beat This! model \(model)")

    var t = DispatchTime.now()
    let analyzer = try NativeAnalyzer(modelPath: model, ortDylib: ort, threads: threads, parallelWindows: windows)
    print(String(format: "ONNX Runtime %@ loaded, session ready in %.0f ms", OnnxSession.runtimeVersion ?? "?", goldenMs(since: t)))

    var nodeRef: [String: NodeReference] = [:]
    if compareBeats {
        t = DispatchTime.now()
        nodeRef = try NodeReference.run(files.map { musicRoot.appendingPathComponent($0.relPath).path }, repoRoot: repoRoot)
        print(String(format: "Node tracker: %d tracks in %.1f s", nodeRef.count, goldenMs(since: t) / 1000))
    }

    let stats = GoldenStats()
    var timings: [(rel: String, seconds: Double, decode: Double, beats: Double, dsp: Double)] = []
    for (n, f) in files.enumerated() {
        let url = musicRoot.appendingPathComponent(f.relPath)
        guard let cached = try? Data(contentsOf: cache.pulseDir.appendingPathComponent("analysis/\(f.hash).json")) else {
            print("[\(n + 1)/\(files.count)] \(f.relPath): no cached analysis any more, skipped")
            continue
        }
        let tags = NativeAnalyzer.readTags(url)
        t = DispatchTime.now()
        let pcm: [Float]
        do { pcm = try NativeAnalyzer.decodeStereo(url) } catch {
            print("[\(n + 1)/\(files.count)] \(f.relPath): \(error), skipped")
            continue
        }
        let input = AnalysisInput(interleavedStereo: pcm, sampleRate: NativeAnalyzer.sampleRate, embeddedBpm: tags.bpm, embeddedKey: tags.key)
        let decodeMs = goldenMs(since: t)
        t = DispatchTime.now()
        let ref = try analyzer.referenceBeats(input.mono)
        let beatsMs = goldenMs(since: t)
        t = DispatchTime.now()
        let analysis = AnalysisEngine.analyzeTrack(input, referenceBeats: ref)
        let dspMs = goldenMs(since: t)
        let seconds = Double(input.mono.count) / NativeAnalyzer.sampleRate
        timings.append((f.relPath, seconds, decodeMs, beatsMs, dspMs))

        let ours = AnalysisCodec.encode(analysis)
        stats.compare(rel: f.relPath, ours: ours, cachedFile: cached)
        if let node = nodeRef[url.path] {
            stats.compareBeats(rel: f.relPath, ours: ref, node: node)
            stats.count("tags (bpm, key) = music-metadata", tags == EmbeddedTags(bpm: node.embeddedBpm, key: node.embeddedKey), f.relPath)
        }
        print(String(format: "[%3d/%d] %@  %.0f s audio: decode %.0f ms, Beat This! %.0f ms, DSP %.0f ms  %@", n + 1, files.count, f.relPath,
                     seconds, decodeMs, beatsMs, dspMs, stats.lastIdentical ? "IDENTICAL" : "differs: " + stats.lastDiffs.joined(separator: ", ")))
    }

    if e2e {
        print("\nend-to-end (NativeAnalyzer.analyze: tags + decode + Beat This! alongside the DSP):")
        for f in files.prefix(5) {
            t = DispatchTime.now()
            let data = try analyzer.analyze(fileURL: musicRoot.appendingPathComponent(f.relPath), relPath: f.relPath, cacheKey: f.cacheKey)
            let ms = goldenMs(since: t)
            let file = try AnalysisFile.decode(data, heavy: true)
            print(String(format: "  %@: %.0f ms (%.0f s of audio, %d KB JSON, decodes as AnalysisFile: %@)", f.relPath, ms, file.light.duration,
                         data.count / 1024, file.heavy?.detail != nil ? "yes" : "no"))
        }
    }

    stats.report()
    if !timings.isEmpty {
        let per4 = timings.map { ($0.decode + $0.beats + $0.dsp) / $0.seconds * 240 / 1000 }.sorted()
        let total = timings.reduce(0.0) { $0 + $1.decode + $1.beats + $1.dsp }
        print(String(format: "\ntime (sequential stages): %.1f s for %d tracks; per 4 min of audio: median %.2f s, max %.2f s",
                     total / 1000, timings.count, per4[per4.count / 2], per4.last!))
        let beats = timings.map { $0.beats / $0.seconds * 240 }.sorted(), dsp = timings.map { $0.dsp / $0.seconds * 240 }.sorted()
        let dec = timings.map { $0.decode / $0.seconds * 240 }.sorted()
        print(String(format: "  per 4 min, median: decode %.0f ms, Beat This! %.0f ms, DSP %.0f ms", dec[dec.count / 2], beats[beats.count / 2], dsp[dsp.count / 2]))
    }
}

private func goldenMs(since t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }

enum GoldenSelection {
    /// A spread over the folders: round-robin, evenly spaced within each folder
    static func spread(_ files: [LibraryFile], count: Int) -> [LibraryFile] {
        var byFolder: [String: [LibraryFile]] = [:]
        for f in files { byFolder[f.folder, default: []].append(f) }
        let folders = byFolder.keys.sorted()
        var picked: [LibraryFile] = []
        var round = 0
        while picked.count < min(count, files.count) {
            var added = false
            for folder in folders where picked.count < count {
                let list = byFolder[folder]!
                let perFolder = max(1, (count + folders.count - 1) / folders.count)
                guard round < min(list.count, perFolder) else { continue }
                picked.append(list[(round * list.count) / min(list.count, perFolder) + (list.count / min(list.count, perFolder)) / 2])
                added = true
            }
            if !added { break }
            round += 1
        }
        return picked
    }
}

/// Beats and tags from the web pipeline's own code (Node), for one list of files
struct NodeReference {
    var beats: [Double]
    var downbeats: [Double]
    var embeddedBpm: Double?
    var embeddedKey: String?

    static let script = #"""
    // Dumps Beat This! beats (web/scripts/beat-this/tracker.mjs) and music-metadata tags, as analyze-library.mjs gets them
    import { spawn } from 'node:child_process';
    const [web, ...files] = process.argv.slice(2);
    const { createBeatTracker } = await import(web + '/scripts/beat-this/tracker.mjs');
    const { parseFile } = await import(web + '/node_modules/music-metadata/lib/index.js');
    const tracker = await createBeatTracker(web + '/models/beat-this.onnx', 2);
    const CAMELOT_RE = /^(1[0-2]|0?[1-9])[AB]$/i;
    const decode = (file) => new Promise((resolve, reject) => {
      const proc = spawn('ffmpeg', ['-v', 'error', '-nostdin', '-i', file, '-ac', '2', '-ar', '22050', '-f', 'f32le', 'pipe:1']);
      const chunks = []; proc.stdout.on('data', (c) => chunks.push(c)); proc.on('error', reject);
      proc.on('close', (code) => { if (code) return reject(new Error('ffmpeg ' + code)); const b = Buffer.concat(chunks); resolve(new Float32Array(b.buffer, b.byteOffset, Math.floor(b.byteLength / 4))); });
    });
    for (const file of files) {
      const x = await decode(file);
      const n = Math.floor(x.length / 2);
      const mono = new Float32Array(n);
      for (let i = 0; i < n; i++) mono[i] = 0.5 * (x[2 * i] + x[2 * i + 1]);
      const ref = await tracker.track(mono);
      let embeddedBpm = null, embeddedKey = null;
      try {
        const meta = await parseFile(file, { duration: false, skipCovers: true });
        const bpm = meta.common.bpm;
        embeddedBpm = typeof bpm === 'number' && bpm >= 55 && bpm <= 210 ? Math.round(bpm * 10) / 10 : null;
        const key = meta.common.key?.trim().toUpperCase() ?? null;
        embeddedKey = key && CAMELOT_RE.test(key) ? key.replace(/^0/, '') : null;
      } catch {}
      process.stdout.write(JSON.stringify({ file, beats: ref.beats, downbeats: ref.downbeats, embeddedBpm, embeddedKey }) + '\n');
    }
    """#

    static func run(_ files: [String], repoRoot: URL) throws -> [String: NodeReference] {
        let fm = FileManager.default
        guard let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: { fm.isExecutableFile(atPath: $0) }) else {
            throw NativeAnalysisError.tool("node not found")
        }
        let scriptURL = fm.temporaryDirectory.appendingPathComponent("pulse-beat-this-reference.mjs")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = [scriptURL.path, repoRoot.appendingPathComponent("web").path] + files
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var result: [String: NodeReference] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], let file = o["file"] as? String else { continue }
            result[file] = NodeReference(beats: (o["beats"] as? [NSNumber] ?? []).map(\.doubleValue),
                                         downbeats: (o["downbeats"] as? [NSNumber] ?? []).map(\.doubleValue),
                                         embeddedBpm: (o["embeddedBpm"] as? NSNumber)?.doubleValue, embeddedKey: o["embeddedKey"] as? String)
        }
        return result
    }
}

/// Per-field exact-match counts and largest differences
final class GoldenStats {
    private struct Field {
        var same = 0
        var total = 0
        var maxDiff = 0.0
        var tracks: [String] = []
    }

    private var fields: [String: Field] = [:]
    private var order: [String] = []
    private(set) var lastIdentical = true
    private(set) var lastDiffs: [String] = []

    func count(_ name: String, _ same: Bool, _ rel: String, diff: Double = 0) {
        if fields[name] == nil {
            fields[name] = Field()
            order.append(name)
        }
        fields[name]!.total += 1
        if same { fields[name]!.same += 1 } else {
            fields[name]!.tracks.append(rel)
            lastDiffs.append(name)
        }
        if diff.isFinite { fields[name]!.maxDiff = max(fields[name]!.maxDiff, diff) } else if !same { fields[name]!.maxDiff = .infinity }
    }

    private static func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private func numbers(_ name: String, _ a: Any?, _ b: Any?, _ rel: String) {
        let x = Self.num(a), y = Self.num(b)
        let same = (x == nil && y == nil) || (x != nil && y != nil && x! == y!)
        count(name, same, rel, diff: x != nil && y != nil ? abs(x! - y!) : (same ? 0 : .infinity))
    }

    private func floats(_ name: String, _ a: String?, _ b: String?, _ rel: String) {
        let x = a.flatMap { Data(base64Encoded: $0) }.map { d in d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        let y = b.flatMap { Data(base64Encoded: $0) }.map { d in d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        guard let x, let y, x.count == y.count else {
            count(name, x == nil && y == nil, rel, diff: x == nil && y == nil ? 0 : .infinity)
            return
        }
        var d = 0.0
        for i in x.indices { d = max(d, Double(abs(x[i] - y[i]))) }
        count(name, a == b, rel, diff: d)
    }

    private func bytes(_ name: String, _ a: String?, _ b: String?, _ rel: String) {
        let x = a.flatMap { Data(base64Encoded: $0) }, y = b.flatMap { Data(base64Encoded: $0) }
        guard let x, let y, x.count == y.count else {
            count(name, false, rel, diff: .infinity)
            return
        }
        var d = 0
        for (p, q) in zip(x, y) { d = max(d, abs(Int(p) - Int(q))) }
        count(name, x == y, rel, diff: Double(d))
    }

    /// Compares our encodeAnalysis() JSON with the cached file's `analysis`
    func compare(rel: String, ours: Data, cachedFile: Data) {
        lastDiffs = []
        guard let mine = try? JSONSerialization.jsonObject(with: ours) as? [String: Any],
              let file = try? JSONSerialization.jsonObject(with: cachedFile) as? [String: Any],
              let theirs = file["analysis"] as? [String: Any] else {
            count("JSON parse", false, rel)
            lastIdentical = false
            return
        }
        // byte-for-byte: the cached file is JSON.stringify({relPath, cacheKey, analyzedAt, ms, analysis})
        let text = String(decoding: cachedFile, as: UTF8.self)
        let cachedAnalysis = text.range(of: ",\"analysis\":").map { String(text[$0.upperBound...].dropLast()) }
        let identical = cachedAnalysis == String(decoding: ours, as: UTF8.self)
        count("whole analysis JSON (bytes)", identical, rel)
        lastIdentical = identical

        for k in ["duration", "bpm", "bpmConfidence", "beatOffset", "driftMs", "loudnessDb", "peakDb"] { numbers(k, mine[k], theirs[k], rel) }
        for k in ["gridSource", "downbeatIndex", "musicalKey", "keyDetected", "hasBeatMap", "detailRate", "version"] {
            count(k, "\(mine[k] ?? "nil")" == "\(theirs[k] ?? "nil")", rel)
        }
        floats("beatMap", mine["beatMap"] as? String, theirs["beatMap"] as? String, rel)

        let s1 = mine["sections"] as? [[String: Any]] ?? [], s2 = theirs["sections"] as? [[String: Any]] ?? []
        count("sections (count)", s1.count == s2.count, rel)
        if s1.count == s2.count {
            var same = true
            var d = 0.0
            for (a, b) in zip(s1, s2) {
                for k in ["start", "end", "startBar", "bars", "energy", "vocal", "drums"] {
                    let x = Self.num(a[k]) ?? .nan, y = Self.num(b[k]) ?? .nan
                    if x != y { same = false }
                    if k == "start" || k == "end" { d = max(d, abs(x - y)) }
                }
                if (a["label"] as? String) != (b["label"] as? String) { same = false }
            }
            count("sections (all fields)", same, rel, diff: d)
        } else {
            count("sections (all fields)", false, rel, diff: .infinity)
        }

        let m1 = mine["mix"] as? [String: Any] ?? [:], m2 = theirs["mix"] as? [String: Any] ?? [:]
        for k in ["mixIn", "introEnd", "introBars", "outroStart", "mixOutEnd", "outroBars", "beatlessIntroBars", "beatlessOutroBars",
                  "introQuality", "outroQuality"] { numbers("mix.\(k)", m1[k], m2[k], rel) }

        let st1 = mine["style"] as? [String: Any] ?? [:], st2 = theirs["style"] as? [String: Any] ?? [:]
        for k in ["timbre", "groove"] {
            let a = (st1[k] as? [NSNumber] ?? []).map(\.doubleValue), b = (st2[k] as? [NSNumber] ?? []).map(\.doubleValue)
            count("style.\(k)", a == b, rel, diff: a.count == b.count ? zip(a, b).map { abs($0 - $1) }.max() ?? 0 : .infinity)
        }
        for k in ["density", "brightness", "kick", "loudnessRange", "vocalRaw"] { numbers("style.\(k)", st1[k], st2[k], rel) }

        let b1 = mine["bars"] as? [String: Any] ?? [:], b2 = theirs["bars"] as? [String: Any] ?? [:]
        numbers("bars.count", b1["count"], b2["count"], rel)
        floats("bars.start", b1["start"] as? String, b2["start"] as? String, rel)
        for k in ["energy", "vocal", "drums"] { bytes("bars.\(k)", b1[k] as? String, b2[k] as? String, rel) }

        for w in ["overview", "detail"] {
            let a = mine[w] as? [String: Any] ?? [:], b = theirs[w] as? [String: Any] ?? [:]
            numbers("\(w).length", a["length"], b["length"], rel)
            for k in ["peak", "low", "mid", "high"] { bytes("\(w).\(k)", a[k] as? String, b[k] as? String, rel) }
        }
    }

    func compareBeats(rel: String, ours: ReferenceBeats?, node: NodeReference) {
        let b = ours?.beats ?? [], d = ours?.downbeats ?? []
        let bd = b.count == node.beats.count ? zip(b, node.beats).map { abs($0 - $1) }.max() ?? 0 : .infinity
        let dd = d.count == node.downbeats.count ? zip(d, node.downbeats).map { abs($0 - $1) }.max() ?? 0 : .infinity
        count("Beat This! beats = Node", b == node.beats, rel, diff: bd)
        count("Beat This! downbeats = Node", d == node.downbeats, rel, diff: dd)
    }

    func report() {
        print("\nfield                               identical        max |diff|   differing tracks")
        for name in order {
            let f = fields[name]!
            let diff = f.maxDiff == 0 ? "0" : f.maxDiff.isInfinite ? "shape" : String(format: "%.3g", f.maxDiff)
            let list = f.tracks.prefix(3).joined(separator: "; ") + (f.tracks.count > 3 ? " …" : "")
            let counts = "\(f.same) / \(f.total)"
            print(name.padding(toLength: 35, withPad: " ", startingAt: 0) + counts.padding(toLength: 12, withPad: " ", startingAt: 0)
                + String(repeating: " ", count: max(0, 12 - diff.count)) + diff + "   " + list)
        }
    }
}
