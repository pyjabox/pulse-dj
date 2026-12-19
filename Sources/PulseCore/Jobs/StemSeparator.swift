import Foundation

/// Writes a track's stems the way web/scripts/stems-library.mjs does (STEMS_VERSION 2):
/// `.pulse/stem-audio/<hash>/<stem>.opus` (96 kbps) and `.pulse/stems/<hash>.json` (loudness curves),
/// from the four stereo stems as 16-bit PCM at 44.1 kHz (what `StemSeparator` produces).
public enum StemWriter {
    public static let sampleRate = 44100
    static let envRate = 50
    static let drumRate = 100
    static let kbps = 96

    /// `pcm`: the folder holding drums.s16, bass.s16, other.s16, vocals.s16 (interleaved stereo Int16)
    public static func write(relPath: String, cacheKey: String, pcm: URL, cache: PulseCache, device: String, ms: Int,
                             ffmpeg: String = FFmpeg.path) throws {
        let names = StemCurves.stemNames
        // Opus files first (4 encoders at once), then the curves file: the web app's "done" test
        let audioDir = cache.stemAudioDir(relPath)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let encoders = try names.map { name -> Process in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: ffmpeg)
            p.arguments = ["-v", "error", "-nostdin", "-y", "-f", "s16le", "-ar", String(sampleRate), "-ac", "2",
                           "-i", pcm.appendingPathComponent("\(name).s16").path,
                           "-c:a", "libopus", "-b:a", "\(kbps)k", "-vbr", "on", "-application", "audio", "-f", "opus",
                           audioDir.appendingPathComponent("\(name).opus.part").path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            return p
        }
        var payload: [String: Any] = [:]
        var frames = 0
        var curves: [String: String] = [:]
        for (k, name) in names.enumerated() {
            let data = try Data(contentsOf: pcm.appendingPathComponent("\(name).s16"), options: .alwaysMapped)
            let mono = monoFloat(data)
            frames = mono.count
            curves[name] = Data(levelCurve(mono)).base64EncodedString()
            if k == 0 {
                let (kick, hats) = drumCurves(mono)
                payload["drumsKick"] = Data(kick).base64EncodedString()
                payload["drumsHats"] = Data(hats).base64EncodedString()
            }
        }
        for p in encoders { p.waitUntilExit() }
        guard encoders.allSatisfy({ $0.terminationStatus == 0 }) else { throw StemJobError.encoder }
        for name in names {
            let part = audioDir.appendingPathComponent("\(name).opus.part"), final = audioDir.appendingPathComponent("\(name).opus")
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: part, to: final)
        }
        payload["relPath"] = relPath
        payload["cacheKey"] = cacheKey
        payload["version"] = StemCurves.supportedVersion
        payload["duration"] = Double(frames) / Double(sampleRate)
        payload["envRate"] = envRate
        payload["drumRate"] = drumRate
        payload["curves"] = curves
        payload["audio"] = ["format": "opus", "kbps": kbps, "stems": names] as [String: Any]
        payload["device"] = device
        payload["ms"] = ms
        let json = try JSONSerialization.data(withJSONObject: payload)
        let out = cache.stemCurvesURL(relPath)
        try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        try json.write(to: out, options: .atomic)
    }

    /// Mono (½ (L + R)) as Float32, like the web job's curve source
    public static func monoFloat(_ data: Data) -> [Float] {
        let n = data.count / 4
        var out = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            for i in 0..<n { out[i] = Float(0.5 * (Double(s[2 * i]) + Double(s[2 * i + 1])) / 32767) }
        }
        return out
    }

    /// RMS in dB, one byte per frame: round((dB + 80) · 3) in 0…255
    @inline(__always) static func dbByte(_ rms: Double) -> UInt8 {
        let db = 20 * log10(rms + 1e-7)
        return UInt8(max(0, min(255, ((db + 80) * 3 + 0.5).rounded(.down))))
    }

    /// 20 ms level curve
    public static func levelCurve(_ x: [Float]) -> [UInt8] {
        let hop = Double(sampleRate) / Double(envRate)
        let count = Int(Double(x.count) / hop)
        var out = [UInt8](repeating: 0, count: count)
        for f in 0..<count {
            let a = Int((Double(f) * hop + 0.5).rounded(.down)), b = Int((Double(f + 1) * hop + 0.5).rounded(.down))
            var acc = 0.0
            for i in a..<b { acc += Double(x[i]) * Double(x[i]) }
            out[f] = dbByte((acc / Double(b - a)).squareRoot())
        }
        return out
    }

    /// 10 ms curves of the drum stem below ~150 Hz (kick) and above ~5 kHz (hi-hats / cymbals)
    public static func drumCurves(_ x: [Float]) -> (kick: [UInt8], hats: [UInt8]) {
        let sr = Double(sampleRate)
        let aK = 1 - exp(-2 * Double.pi * 150 / sr), aH = 1 - exp(-2 * Double.pi * 5000 / sr)
        var k1 = 0.0, k2 = 0.0, h1 = 0.0
        let hop = sr / Double(drumRate)
        let count = Int(Double(x.count) / hop)
        var kick = [UInt8](repeating: 0, count: count), hats = [UInt8](repeating: 0, count: count)
        for f in 0..<count {
            let a = Int((Double(f) * hop + 0.5).rounded(.down)), b = Int((Double(f + 1) * hop + 0.5).rounded(.down))
            var ak = 0.0, ah = 0.0
            for i in a..<b {
                let s = Double(x[i])
                k1 += aK * (s - k1)
                k2 += aK * (k1 - k2)
                h1 += aH * (s - h1)
                ak += k2 * k2
                ah += (s - h1) * (s - h1)
            }
            kick[f] = dbByte((ak / Double(b - a)).squareRoot())
            hats[f] = dbByte((ah / Double(b - a)).squareRoot())
        }
        return (kick, hats)
    }
}

public enum StemJobError: Error, CustomStringConvertible {
    case notInstalled
    case helperDied(String)
    case failed(String)
    case encoder

    public var description: String {
        switch self {
        case .notInstalled: "stem separation is not set up (native/scripts/setup-stems.sh)"
        case .helperDied(let s): "the stem helper stopped: \(s)"
        case .failed(let s): s
        case .encoder: "Opus encoding failed"
        }
    }
}

/// The MLX stem separation helper (native/tools/pulse_stems.py, Python from scripts/setup-stems.sh): one
/// long-running process, model loaded once, one track at a time.
public final class StemSeparator: @unchecked Sendable {
    public struct Result: Sendable {
        public var frames: Int
        public var seconds: Double
    }

    /// The environment setup-stems.sh makes (PULSE_STEMS_VENV for tests, like the script)
    public static let venv = ProcessInfo.processInfo.environment["PULSE_STEMS_VENV"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulse/mlx")
    public static let python = venv.appendingPathComponent("bin/python3")
    /// Set up completely: the environment and demucs-mlx in it (a setup stopped halfway doesn't count)
    public static var isInstalled: Bool {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: python.path) else { return false }
        let lib = venv.appendingPathComponent("lib")
        let pythons = (try? fm.contentsOfDirectory(atPath: lib.path)) ?? []
        return pythons.contains { fm.fileExists(atPath: lib.appendingPathComponent("\($0)/site-packages/demucs_mlx").path) }
    }

    private let script: URL
    /// One separation at a time (held for its whole duration)
    private let lock = NSLock()
    /// The helper's process id, readable at any time (suspend / stop never wait for a separation)
    private let pidLock = NSLock()
    private var runningPid: Int32?
    private var process: Process?
    private var input: FileHandle?
    private var reader: LineReader?
    private var counter = 0
    private let log = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-stems.log")

    /// Background QoS (lower GPU priority) instead of a nice level
    public var background = ProcessInfo.processInfo.environment["PULSE_STEMS_QOS"] == "background"

    public init(script: URL) {
        self.script = script
    }

    public var pid: Int32? { pidLock.withLock { runningPid } }

    /// Separates one track into `dir` (drums / bass / other / vocals .s16). Blocking: call off the main thread.
    public func separate(_ file: URL, into dir: URL, ffmpeg: String = FFmpeg.path) throws -> Result {
        lock.lock()
        defer { lock.unlock() }
        try ensureRunning()
        counter += 1
        let id = "j\(counter)"
        let job: [String: Any] = ["id": id, "file": file.path, "out": dir.path, "ffmpeg": ffmpeg]
        var line = try JSONSerialization.data(withJSONObject: job)
        line.append(0x0A)
        do { try input?.write(contentsOf: line) } catch {
            shutDown()
            throw StemJobError.helperDied("\(error)")
        }
        while let text = reader?.next() {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], obj["id"] as? String == id else { continue }
            if obj["ok"] as? Bool == true {
                return Result(frames: obj["frames"] as? Int ?? 0, seconds: obj["sec"] as? Double ?? 0)
            }
            throw StemJobError.failed(obj["error"] as? String ?? "separation failed")
        }
        shutDown()
        throw StemJobError.helperDied(lastLogLine())
    }

    /// Freezes / resumes the helper (SIGSTOP / SIGCONT)
    public func suspend(_ on: Bool) {
        if let pid { kill(pid, on ? SIGSTOP : SIGCONT) }
    }

    public func stop() {
        guard let pid else { return }
        kill(pid, SIGCONT)
        kill(pid, SIGTERM)
    }

    private func ensureRunning() throws {
        if let p = process, p.isRunning { return }
        guard Self.isInstalled else { throw StemJobError.notInstalled }
        let p = Process()
        if background {
            // background QoS: its GPU work yields to the app's frames
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/taskpolicy")
            p.arguments = ["-b", Self.python.path, "-u", script.path]
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
            p.arguments = ["-n", "10", Self.python.path, "-u", script.path]
        }
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        FileManager.default.createFile(atPath: log.path, contents: nil)
        p.standardError = (try? FileHandle(forWritingTo: log)) ?? FileHandle.nullDevice
        try p.run()
        process = p
        pidLock.withLock { runningPid = p.processIdentifier }
        input = inPipe.fileHandleForWriting
        reader = LineReader(outPipe.fileHandleForReading)
        // the model loads (≈ 2 s) before the first answer
        while let text = reader?.next() {
            if text.contains("\"ready\"") { return }
        }
        shutDown()
        throw StemJobError.helperDied(lastLogLine())
    }

    private func shutDown() {
        try? input?.close()
        if let p = process, p.isRunning { p.terminate() }
        pidLock.withLock { runningPid = nil }
        process = nil
        input = nil
        reader = nil
    }

    private func lastLogLine() -> String {
        let text = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").last.map(String.init) ?? "no output"
    }
}

/// Blocking line reader over a pipe
final class LineReader {
    private let handle: FileHandle
    private var buffer = Data()

    init(_ handle: FileHandle) {
        self.handle = handle
    }

    func next() -> String? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return String(decoding: line, as: UTF8.self)
            }
            let chunk = handle.availableData
            if chunk.isEmpty { return nil }
            buffer.append(chunk)
        }
    }
}
