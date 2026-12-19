import AVFoundation
import Foundation

/// PCM of a whole file, one array per channel, at the file's own sample rate.
public struct DecodedAudio: Sendable {
    public var sampleRate: Double
    public var channels: [[Float]]

    public var frameCount: Int { channels.first?.count ?? 0 }
    public var duration: Double { Double(frameCount) / sampleRate }

    public func mono() -> [Float] {
        guard channels.count > 1 else { return channels.first ?? [] }
        let n = frameCount
        var out = [Float](repeating: 0, count: n)
        let g = 1 / Float(channels.count)
        for ch in channels {
            for i in 0..<n { out[i] += ch[i] * g }
        }
        return out
    }

    /// Moves the audio onto ffmpeg's timeline (`DecoderOffset.offsetFrames`, at this sample rate):
    /// positive = prepend silence, negative = drop leading frames.
    public func shifted(byFrames offset: Int) -> DecodedAudio {
        guard offset != 0 else { return self }
        let shiftedChannels = channels.map { ch -> [Float] in
            offset > 0 ? [Float](repeating: 0, count: offset) + ch : Array(ch.dropFirst(min(-offset, ch.count)))
        }
        return DecodedAudio(sampleRate: sampleRate, channels: shiftedChannels)
    }
}

public enum AudioDecodeError: Error, CustomStringConvertible {
    case cannotOpen(String, Error)
    case readFailed(String, Error)
    case ffmpegFailed(String)

    public var description: String {
        switch self {
        case .cannotOpen(let p, let e): "cannot open \(p): \(e.localizedDescription)"
        case .readFailed(let p, let e): "read failed \(p): \(e.localizedDescription)"
        case .ffmpegFailed(let msg): "ffmpeg: \(msg)"
        }
    }
}

public enum AudioDecoder {
    /// Decodes a whole file sequentially with Core Audio (MP3, AAC/M4A, Ogg Opus, FLAC, WAV, AIFF...).
    /// Sequential reading never relies on seeking, which can be approximate in VBR MP3s.
    public static func decode(_ url: URL) throws -> DecodedAudio {
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw AudioDecodeError.cannotOpen(url.path, error) }
        let fmt = file.processingFormat
        let nch = Int(fmt.channelCount)
        let chunk: AVAudioFrameCount = 1 << 16
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: chunk) else {
            throw AudioDecodeError.readFailed(url.path, NSError(domain: "pulse", code: 1))
        }
        var channels = [[Float]](repeating: [], count: nch)
        let estimate = max(0, Int(file.length))
        for c in 0..<nch { channels[c].reserveCapacity(estimate + Int(chunk)) }
        // AVAudioFile throws (instead of returning 0 frames) when asked to read past the end
        while file.framePosition < file.length {
            let want = AVAudioFrameCount(min(Int64(chunk), file.length - file.framePosition))
            do {
                try file.read(into: buf, frameCount: want)
            } catch {
                // Some MP3s announce a few hundred frames more than they hold: a failure in the last
                // 200 ms is the end of the file
                if Double(file.length - file.framePosition) < fmt.sampleRate * 0.2 { break }
                throw AudioDecodeError.readFailed(url.path, error)
            }
            let n = Int(buf.frameLength)
            if n == 0 { break }
            for c in 0..<nch {
                channels[c].append(contentsOf: UnsafeBufferPointer(start: buf.floatChannelData![c], count: n))
            }
        }
        return DecodedAudio(sampleRate: fmt.sampleRate, channels: channels)
    }

    /// Mono decode through ffmpeg: the decoder the web app's analysis (and Chrome) used.
    public static func decodeWithFFmpeg(_ url: URL, sampleRate: Int, ffmpeg: String = FFmpeg.path) throws -> [Float] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-nostdin", "-i", url.path, "-ac", "1", "-ar", String(sampleRate), "-f", "f32le", "pipe:1"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { throw AudioDecodeError.ffmpegFailed(error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AudioDecodeError.ffmpegFailed(String(msg.prefix(200)))
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

extension AudioDecoder {
    /// A stereo extract through ffmpeg (`seconds` from `start`, at `sampleRate`): what a quick listen needs,
    /// without decoding the whole file. Empty past the end of the file.
    public static func decodeExtract(_ url: URL, start: Double, seconds: Double, sampleRate: Int,
                                     ffmpeg: String = FFmpeg.path) throws -> (left: [Float], right: [Float]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-nostdin", "-ss", String(format: "%.3f", max(0, start)), "-t", String(format: "%.3f", seconds),
                       "-i", url.path, "-ac", "2", "-ar", String(sampleRate), "-f", "f32le", "pipe:1"]
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do { try p.run() } catch { throw AudioDecodeError.ffmpegFailed(error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw AudioDecodeError.ffmpegFailed(String(msg.prefix(200)))
        }
        let frames = data.count / 8
        var left = [Float](repeating: 0, count: frames), right = left
        data.withUnsafeBytes { raw in
            let f = raw.bindMemory(to: Float.self)
            for i in 0..<frames {
                left[i] = f[2 * i]
                right[i] = f[2 * i + 1]
            }
        }
        return (left, right)
    }
}

/// ffmpeg / ffprobe: Homebrew's when installed, else the copies Pulse downloads into its own folder (the setup
/// assistant). Looked up on each use, so a fresh install is picked up at once.
public enum FFmpeg {
    /// Pulse's own tools: `~/Library/Application Support/Pulse/bin` (PULSE_TOOLS_DIR for tests)
    public static var toolsDir: URL {
        if let d = ProcessInfo.processInfo.environment["PULSE_TOOLS_DIR"] { return URL(fileURLWithPath: d) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Pulse/bin")
    }

    /// Developer checks of a Mac without Homebrew's: PULSE_IGNORE_SYSTEM_TOOLS=1
    static var systemDirs: [String] {
        ProcessInfo.processInfo.environment["PULSE_IGNORE_SYSTEM_TOOLS"] != nil ? [] : ["/opt/homebrew/bin", "/usr/local/bin"]
    }

    static func find(_ name: String) -> String? {
        (systemDirs + [toolsDir.path]).map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    public static var path: String { find("ffmpeg") ?? "ffmpeg" }
    public static var probePath: String { find("ffprobe") ?? "ffprobe" }
    /// Both found
    public static var available: Bool { find("ffmpeg") != nil && find("ffprobe") != nil }
    /// "Homebrew" or "Pulse" (nil when missing)
    public static var source: String? {
        guard let p = find("ffmpeg") else { return nil }
        return p.hasPrefix(toolsDir.path) ? "Pulse" : "Homebrew"
    }
}
