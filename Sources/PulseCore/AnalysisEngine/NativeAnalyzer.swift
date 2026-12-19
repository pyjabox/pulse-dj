import Foundation

/// BPM / key tags as the web analysis job reads them (music-metadata `common.bpm` / `common.key`)
public struct EmbeddedTags: Sendable, Equatable {
    /// 55...210, rounded to 0.1 (music-metadata parses the tag as an integer)
    public var bpm: Double?
    /// Camelot (8A, 12B…), leading zero dropped
    public var key: String?

    public init(bpm: Double?, key: String?) {
        self.bpm = bpm
        self.key = key
    }
}

/// The web app's library analysis (web/scripts/analyze-library.mjs) in-process: ffmpeg decode, embedded tags,
/// Beat This! on ONNX Runtime, the DSP port, and the same JSON file. Thread-safe; reuse one instance per library.
public final class NativeAnalyzer: @unchecked Sendable {
    public static let sampleRate = 22050.0

    public let ffmpeg: String
    public let ffprobe: String
    private let tracker: BeatThisTracker?

    /// `modelPath` (web/models/beat-this.onnx) and `ortDylib` (libonnxruntime.1.31.1.dylib) enable the neural
    /// beat tracker; with either nil the grid is DSP-only, as the web job without a model.
    public init(modelPath: String?, ortDylib: String?, ffmpeg: String = FFmpeg.path, ffprobe: String = NativeAnalyzer.ffprobePath,
                threads: Int = 2, parallelWindows: Int = BeatThisTracker.defaultParallelWindows) throws {
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        if let modelPath, let ortDylib {
            tracker = try BeatThisTracker(model: modelPath, ortDylib: ortDylib, threads: threads, parallelWindows: parallelWindows)
        } else {
            tracker = nil
        }
    }

    /// One-shot: the full stored file `{relPath, cacheKey, analyzedAt, ms, analysis}` for `fileURL`
    public static func analyze(fileURL: URL, relPath: String, cacheKey: String, modelPath: String?, ortDylib: String?,
                               ffmpeg: String = FFmpeg.path) throws -> Data {
        try NativeAnalyzer(modelPath: modelPath, ortDylib: ortDylib, ffmpeg: ffmpeg).analyze(fileURL: fileURL, relPath: relPath, cacheKey: cacheKey)
    }

    /// The JSON file analyze-library.mjs would write for this track (write it to `music/.pulse/analysis/<hash>.json`)
    public func analyze(fileURL: URL, relPath: String, cacheKey: String) throws -> Data {
        let tags = Self.readTags(fileURL, ffprobe: ffprobe)
        let started = Date()
        let analysis = try analyzeTrack(fileURL: fileURL, tags: tags)
        let ms = Int((Date().timeIntervalSince(started) * 1000).rounded(.down))
        return AnalysisCodec.encodeFile(relPath: relPath, cacheKey: cacheKey, analyzedAt: Date(), ms: ms, analysis: analysis)
    }

    /// Decodes and analyses a file (`tags` nil = read them with ffprobe)
    public func analyzeTrack(fileURL: URL, tags: EmbeddedTags? = nil) throws -> TrackAnalysis {
        let tags = tags ?? Self.readTags(fileURL, ffprobe: ffprobe)
        let pcm = try Self.decodeStereo(fileURL, ffmpeg: ffmpeg)
        let input = AnalysisInput(interleavedStereo: pcm, sampleRate: Self.sampleRate, embeddedBpm: tags.bpm, embeddedKey: tags.key)
        return analyzeTrack(input)
    }

    /// Analysis of decoded audio (22,050 Hz); the neural beat tracker runs alongside the DSP stages
    public func analyzeTrack(_ input: AnalysisInput) -> TrackAnalysis {
        let tracker = self.tracker
        let mono = input.mono
        return AnalysisEngine.analyzeTrack(input) { tracker.flatMap { try? $0.track(mono) } }
    }

    /// Beat This! beats / downbeats of mono 22,050 Hz PCM (nil without a model)
    public func referenceBeats(_ mono: [Float]) throws -> ReferenceBeats? { try tracker?.track(mono) }

    /// Beat This! model and ONNX Runtime: inside the app bundle (Contents/Resources/beat-this.onnx,
    /// Contents/Frameworks/libonnxruntime.1.31.1.dylib), else next to the sources (native/Vendor, from
    /// scripts/fetch-deps.sh; or the web app's web/models)
    public static func locateBeatThis(bundle: Bundle = .main, repoRoot: URL? = nil) -> (model: String, ortDylib: String)? {
        let fm = FileManager.default
        let dylibName = "libonnxruntime.1.31.1.dylib"
        var candidates: [(String, String)] = []
        if let res = bundle.resourceURL, let fw = bundle.privateFrameworksURL {
            candidates.append((res.appendingPathComponent("beat-this.onnx").path, fw.appendingPathComponent(dylibName).path))
        }
        if let repoRoot {
            let ort = repoRoot.appendingPathComponent("native/Vendor/onnxruntime/lib/\(dylibName)").path
            candidates.append((repoRoot.appendingPathComponent("native/Vendor/beat-this/beat-this.onnx").path, ort))
            candidates.append((repoRoot.appendingPathComponent("web/models/beat-this.onnx").path, ort))
        }
        return candidates.first { fm.fileExists(atPath: $0.0) && fm.fileExists(atPath: $0.1) }.map { (model: $0.0, ortDylib: $0.1) }
    }

    // MARK: decoding and tags

    public static let ffprobePath: String = {
        for p in ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"] where FileManager.default.isExecutableFile(atPath: p) { return p }
        return "ffprobe"
    }()

    /// Interleaved stereo float32 at 22,050 Hz: `ffmpeg -v error -nostdin -i file -ac 2 -ar 22050 -f f32le pipe:1`
    public static func decodeStereo(_ url: URL, ffmpeg: String = FFmpeg.path) throws -> [Float] {
        let (out, err, status) = try run(ffmpeg, ["-v", "error", "-nostdin", "-i", url.path, "-ac", "2", "-ar", String(Int(sampleRate)), "-f", "f32le", "pipe:1"])
        guard status == 0 else {
            throw NativeAnalysisError.decode("ffmpeg failed (\(status)): \(String(decoding: err.prefix(200), as: UTF8.self))")
        }
        return out.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(out.count / 4)) }
    }

    /// TBPM / TKEY (ID3), BPM / KEY (Vorbis comments), tmpo (MP4), through ffprobe
    public static func readTags(_ url: URL, ffprobe: String = NativeAnalyzer.ffprobePath) -> EmbeddedTags {
        guard let (out, _, status) = try? run(ffprobe, ["-v", "error", "-show_entries", "format_tags:stream_tags", "-of", "json", url.path]),
              status == 0, let json = try? JSONSerialization.jsonObject(with: out) as? [String: Any] else { return EmbeddedTags(bpm: nil, key: nil) }
        var tags: [(String, String)] = []
        for (k, v) in (json["format"] as? [String: Any])?["tags"] as? [String: Any] ?? [:] { tags.append((k, "\(v)")) }
        for stream in json["streams"] as? [[String: Any]] ?? [] {
            for (k, v) in stream["tags"] as? [String: Any] ?? [:] { tags.append((k, "\(v)")) }
        }
        return embeddedTags(tags, fileExtension: url.pathExtension.lowercased())
    }

    /// The analysis job's filters on music-metadata's common tags
    static func embeddedTags(_ tags: [(String, String)], fileExtension: String) -> EmbeddedTags {
        func value(_ names: [String]) -> String? {
            for n in names { if let v = tags.first(where: { $0.0.caseInsensitiveCompare(n) == .orderedSame })?.1 { return v } }
            return nil
        }
        let isMP4 = ["m4a", "mp4", "aac", "alac"].contains(fileExtension)
        let rawBpm = isMP4 ? value(["tmpo"]) : value(["TBPM", "TBP", "BPM"])
        let rawKey = isMP4 ? nil : value(["TKEY", "INITIALKEY", "KEY"])
        var bpm: Double?
        if let n = rawBpm.flatMap(parseInt), n >= 55 && n <= 210 { bpm = JS.round(n * 10) / 10 }
        var key: String?
        if let k = rawKey?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
           k.range(of: "^(1[0-2]|0?[1-9])[AB]$", options: .regularExpression) != nil {
            key = k.hasPrefix("0") ? String(k.dropFirst()) : k
        }
        return EmbeddedTags(bpm: bpm, key: key)
    }

    /// `Number.parseInt(s, 10)`: optional sign and leading digits after whitespace, nil (NaN) without digits
    static func parseInt(_ s: String) -> Double? {
        var chars = Substring(s.trimmingCharacters(in: .whitespacesAndNewlines))
        var sign = 1.0
        if let c = chars.first, c == "+" || c == "-" {
            sign = c == "-" ? -1 : 1
            chars = chars.dropFirst()
        }
        let digits = chars.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, let v = Double(digits) else { return nil }
        return sign * v
    }

    private static func run(_ tool: String, _ args: [String]) throws -> (Data, Data, Int32) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { throw NativeAnalysisError.tool("\(tool): \(error.localizedDescription)") }
        let errData = Box<Data>()
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { errData.value = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        p.waitUntilExit()
        return (data, errData.value ?? Data(), p.terminationStatus)
    }
}
