import CryptoKit
import Foundation
import PulseCore

/// What Pulse needs on a Mac, checked and installed for the user (the setup assistant), in the user's account
/// only (~/Library/Application Support/Pulse; the separation model and a downloaded Python in their own user
/// caches): no admin password, no Terminal.
/// - ffmpeg / ffprobe (reading the music files): Homebrew's if installed, else downloaded (pinned release,
///   SHA-256 and the publisher's Developer ID signature checked)
/// - stem separation (scripts/setup-stems.sh: Python 3.12 and demucs-mlx; nothing needed beforehand)
@MainActor
@Observable
final class Setup {
    static let shared = Setup()

    enum Job: Equatable {
        case idle
        case running(String, progress: Double?)
        case failed(String)
    }

    /// The assistant is on screen
    var shown = false
    private(set) var ffmpegReady = FFmpeg.available
    private(set) var ffmpegSource = FFmpeg.source
    private(set) var stemsReady = StemSeparator.isInstalled
    private(set) var ffmpegJob: Job = .idle
    private(set) var stemsJob: Job = .idle
    /// Bumped when a tool is installed (the library jobs start what waited for it)
    private(set) var revision = 0

    /// Shown at launch when something required is missing, or stems were never offered
    var shouldShowAtLaunch: Bool {
        guard ProcessInfo.processInfo.environment["PULSE_SELFTEST"] == nil else { return false }
        return !ffmpegReady || (!stemsReady && !UserDefaults.standard.bool(forKey: "setup.seen"))
    }

    func check() {
        ffmpegReady = FFmpeg.available
        ffmpegSource = FFmpeg.source
        stemsReady = StemSeparator.isInstalled
    }

    func close() {
        shown = false
        UserDefaults.standard.set(true, forKey: "setup.seen")
    }

    // MARK: ffmpeg

    struct Download: Sendable {
        var name: String
        var url: String
        var sha256: String
    }

    /// FFmpeg 9.1 for Apple silicon (Martin Riedl's static builds, signed with his Developer ID)
    nonisolated static let ffmpegDownloads = [
        Download(name: "ffmpeg", url: "https://ffmpeg.martin-riedl.de/download/macos/arm64/1795207104_9.1/ffmpeg.zip",
                 sha256: "1f66e9a690a7f1c9e60b012379f8869c11818d1797f45b21dbb2f2564ba61ae1"),
        Download(name: "ffprobe", url: "https://ffmpeg.martin-riedl.de/download/macos/arm64/1795207104_9.1/ffprobe.zip",
                 sha256: "6ef2df5f575042923a28537ab37adf936f28bf3e7b85de23a1447ed447ec1dbd"),
    ]
    nonisolated static let ffmpegSigner = "KU3N25YGLU"

    enum InstallError: Error, CustomStringConvertible {
        case download(String, String)
        case checksum(String)
        case signature(String)
        case broken(String)

        var description: String {
            switch self {
            case .download(let name, let why): "Couldn't download \(name): \(why). Check the internet connection and try again."
            case .checksum(let name): "The \(name) download is damaged (checksum mismatch). Try again."
            case .signature(let name): "The \(name) download isn't signed by its publisher: not installed."
            case .broken(let name): "\(name) was installed but doesn't run on this Mac."
            }
        }
    }

    func installFFmpeg() {
        if case .running = ffmpegJob { return }
        ffmpegJob = .running("Downloading ffmpeg…", progress: 0)
        Activity.log("SETUP", "installing ffmpeg into \(FFmpeg.toolsDir.path)")
        Task {
            do {
                let n = Double(Self.ffmpegDownloads.count)
                for (i, d) in Self.ffmpegDownloads.enumerated() {
                    ffmpegJob = .running("Downloading \(d.name)…", progress: Double(i) / n)
                    try await Self.install(d) { [weak self] p in
                        Task { @MainActor in self?.ffmpegJob = .running("Downloading \(d.name)…", progress: (Double(i) + p * 0.9) / n) }
                    }
                }
                check()
                revision += 1
                ffmpegJob = .idle
                Activity.log("SETUP", "ffmpeg installed")
            } catch {
                ffmpegJob = .failed("\(error)")
                Activity.log("SETUP", "ffmpeg install failed: \(error)")
            }
        }
    }

    /// Download (with progress), checksum, unzip, signature, a test run, then into Pulse's tools folder
    nonisolated private static func install(_ d: Download, progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("pulse-setup-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let zip = work.appendingPathComponent("\(d.name).zip")
        do {
            let (tmp, response) = try await URLSession.shared.download(from: URL(string: d.url)!, delegate: DownloadProgress(progress))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw InstallError.download(d.name, "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
            }
            try fm.moveItem(at: tmp, to: zip)
        } catch let e as InstallError {
            throw e
        } catch {
            throw InstallError.download(d.name, error.localizedDescription)
        }
        let digest = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        guard digest == d.sha256 else { throw InstallError.checksum(d.name) }
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path]) == 0 else { throw InstallError.broken(d.name) }
        let bin = work.appendingPathComponent(d.name)
        let requirement = "anchor apple generic and certificate leaf[subject.OU] = \"\(ffmpegSigner)\""
        guard run("/usr/bin/codesign", ["--verify", "--strict", "-R=\(requirement)", bin.path]) == 0 else { throw InstallError.signature(d.name) }
        guard run(bin.path, ["-hide_banner", "-version"]) == 0 else { throw InstallError.broken(d.name) }
        try fm.createDirectory(at: FFmpeg.toolsDir, withIntermediateDirectories: true)
        let dest = FFmpeg.toolsDir.appendingPathComponent(d.name)
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: bin, to: dest)
    }

    @discardableResult
    nonisolated private static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    // MARK: stems

    /// The steps setup-stems.sh announces (for the progress shown)
    static let stemSteps = 4
    private var stemStep = 0
    /// Its last lines (shown when it fails)
    private(set) var stemsOutput: [String] = []

    func installStems() {
        if case .running = stemsJob { return }
        guard ffmpegReady else { return }
        let script = Bundle.main.url(forResource: "setup-stems", withExtension: "sh") ?? LibraryJobs.sourceFile("scripts/setup-stems.sh")
        stemStep = 0
        stemsOutput = []
        stemsJob = .running("Starting…", progress: 0)
        Activity.log("SETUP", "installing stem separation")
        Task {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = [script.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
            } catch {
                stemsJob = .failed("The setup couldn't start: \(error.localizedDescription)")
                return
            }
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    stemsLine(line)
                }
            } catch {}
            let status = await Task.detached { p.waitUntilExit(); return p.terminationStatus }.value
            check()
            if status == 0 && stemsReady {
                revision += 1
                stemsJob = .idle
                Activity.log("SETUP", "stem separation installed")
            } else {
                let why = stemsOutput.last { $0.hasPrefix("ERROR") || $0.lowercased().contains("error") } ?? stemsOutput.last ?? "exit \(status)"
                stemsJob = .failed("The setup stopped: \(why.replacingOccurrences(of: "ERROR: ", with: ""))")
                Activity.log("SETUP", "stem separation setup failed (exit \(status)): \(stemsOutput.suffix(8).joined(separator: " | "))")
            }
        }
    }

    private func stemsLine(_ line: String) {
        let text = line.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        stemsOutput = Array((stemsOutput + [text]).suffix(40))
        if text.hasPrefix("STEP: ") {
            stemStep += 1
            let step = String(text.dropFirst(6))
            stemsJob = .running(step, progress: Double(stemStep - 1) / Double(Self.stemSteps))
            Activity.log("SETUP", "stems: \(step)")
        }
    }
}

/// Download progress (bytes written / expected) for a URLSession task
private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let onProgress: @Sendable (Double) -> Void

    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
