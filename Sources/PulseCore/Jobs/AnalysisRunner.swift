import Foundation

/// Tools the background jobs need, found the way a shell would (apps opened from Finder get a bare PATH)
public enum Tools {
    public static let node: String? = {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "\(home)/.volta/bin/node"]
        if let versions = try? fm.contentsOfDirectory(atPath: "\(home)/.nvm/versions/node") {
            candidates += versions.sorted().reversed().map { "\(home)/.nvm/versions/node/\($0)/bin/node" }
        }
        if let p = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) { return p }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v node"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return fm.isExecutableFile(atPath: s) ? s : nil
    }()

    /// PATH for child processes: where node and ffmpeg live first
    public static var childPath: String {
        let dirs = [node, FFmpeg.path].compactMap { $0 }.map { ($0 as NSString).deletingLastPathComponent }
        return (dirs + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
    }
}

/// Runs the web app's analysis script (web/scripts/analyze-library.mjs) in a low-priority child process:
/// it analyses every track of the music folder that has no current analysis and reports each one.
public final class NodeAnalysisRunner: @unchecked Sendable {
    public enum Event: Sendable {
        case started(total: Int)
        case analysed(relPath: String, ok: Bool, error: String?)
        case finished(ok: Bool, message: String?)
    }

    public let webRoot: URL
    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private let log = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-analysis.log")

    /// The web app next to the music folder whose `music` link points at this folder, or nil
    public init?(musicRoot: URL) {
        let web = musicRoot.deletingLastPathComponent().appendingPathComponent("web")
        let script = web.appendingPathComponent("scripts/analyze-library.mjs")
        let link = web.appendingPathComponent("music").resolvingSymlinksInPath().standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: script.path),
              link == musicRoot.resolvingSymlinksInPath().standardizedFileURL.path else { return nil }
        webRoot = web
    }

    public var isRunning: Bool { lock.withLock { process?.isRunning ?? false } }

    public func start(threads: Int = 4, onEvent: @escaping @Sendable (Event) -> Void) throws {
        try lock.withLock {
            guard process?.isRunning != true else { return }
            guard let node = Tools.node else { throw StemJobError.failed("Node.js not found") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/nice")
            p.arguments = ["-n", "12", node, webRoot.appendingPathComponent("scripts/analyze-library.mjs").path]
            p.currentDirectoryURL = webRoot
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = Tools.childPath
            env["PULSE_ANALYSIS_THREADS"] = String(threads)
            p.environment = env
            let inPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            FileManager.default.createFile(atPath: log.path, contents: nil)
            p.standardError = (try? FileHandle(forWritingTo: log)) ?? FileHandle.nullDevice
            buffer = Data()
            outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
                let chunk = h.availableData
                guard let self, !chunk.isEmpty else { return }
                for line in self.lines(chunk) { self.handle(line, onEvent) }
            }
            p.terminationHandler = { [weak self] p in
                outPipe.fileHandleForReading.readabilityHandler = nil
                let tail = self.flatMap { try? String(contentsOf: $0.log, encoding: .utf8) }?.split(separator: "\n").last.map(String.init)
                onEvent(.finished(ok: p.terminationStatus == 0, message: p.terminationStatus == 0 ? nil : tail))
            }
            try p.run()
            process = p
            input = inPipe.fileHandleForWriting
        }
    }

    /// Analyse this track next (it was just loaded on a deck)
    public func prioritize(_ relPath: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: ["priority": relPath]) else { return }
        lock.withLock { try? input?.write(contentsOf: data + Data([0x0A])) }
    }

    public func suspend(_ on: Bool) {
        lock.withLock { if let p = process, p.isRunning { kill(p.processIdentifier, on ? SIGSTOP : SIGCONT) } }
    }

    public func stop() {
        lock.withLock {
            if let p = process, p.isRunning {
                kill(p.processIdentifier, SIGCONT)
                p.terminate()
            }
            process = nil
        }
    }

    private func lines(_ chunk: Data) -> [String] {
        lock.withLock {
            buffer.append(chunk)
            var out: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                out.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
            return out
        }
    }

    private func handle(_ line: String, _ onEvent: @Sendable (Event) -> Void) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let type = obj["type"] as? String else { return }
        switch type {
        case "start": onEvent(.started(total: obj["total"] as? Int ?? 0))
        case "progress":
            if let rel = obj["relPath"] as? String {
                onEvent(.analysed(relPath: rel, ok: obj["ok"] as? Bool ?? false, error: obj["error"] as? String))
            }
        default: break
        }
    }
}
