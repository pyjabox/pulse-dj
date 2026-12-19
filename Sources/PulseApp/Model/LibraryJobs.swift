import CoreServices
import Foundation
import Observation
import PulseCore

/// FSEvents on the music folder (recursive); `.pulse` and Finder litter ignored. Calls back on the main thread.
final class FolderWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let onChange: @MainActor () -> Void

    init(_ url: URL, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let me = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            let relevant = list.contains { p in
                let parts = p.split(separator: "/")
                return !parts.contains(".pulse") && !(parts.last?.hasPrefix(".") ?? false) && !(parts.last?.hasPrefix("._") ?? false)
            }
            if relevant { MainActor.assumeIsolated { me.onChange() } }
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        stream = FSEventStreamCreate(nil, callback, &ctx, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }
}

/// New and changed tracks: the folder is watched, then each track is analysed (the native port of the web
/// app's analysis, identical output; the web app's own script if the model can't load), its MP3 decoder
/// offset measured and its stems separated (MLX), into the shared caches. Decks holding a track pick its
/// results up as they land.
@MainActor
@Observable
final class LibraryJobs {
    @ObservationIgnored unowned let app: AppModel
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private let analysis: NodeAnalysisRunner?
    @ObservationIgnored private let separator: StemSeparator
    @ObservationIgnored private var stemTask: Task<Void, Never>?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var offsetTask: Task<Void, Never>?
    @ObservationIgnored private var failedAnalysis: Set<String> = []
    @ObservationIgnored private var failedStems: Set<String> = []
    @ObservationIgnored private var analysisAgain = false
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var analyzer: NativeAnalyzer?
    @ObservationIgnored private var nativeUnavailable = false
    private(set) var analysisCurrent: String?
    @ObservationIgnored private var analysedOK: Set<String> = []

    /// Tracks waiting for (or in) analysis / stem separation
    private(set) var analysing: Set<String> = []
    private(set) var stemsQueued: Set<String> = []
    private(set) var stemCurrent: String?
    private(set) var analysisRunning = false
    /// Something keeps a job from running (shown in the top bar)
    private(set) var problem: String?
    private(set) var settingUp = false
    private(set) var lastError: String?
    /// Stem separation keeps the GPU busy and the waveforms stutter: it waits while a deck plays, except
    /// for tracks asked for with "stems now"
    private(set) var stemsHeld = false
    private(set) var forced: Set<String> = []

    /// PULSE_JOBS_LOG=1: progress on stderr
    @ObservationIgnored private let logging = ProcessInfo.processInfo.environment["PULSE_JOBS_LOG"] != nil
    @ObservationIgnored private let t0 = Date()

    private func log(_ s: @autoclosure () -> String) {
        let line = s()
        Activity.log("JOBS", line)
        guard logging else { return }
        FileHandle.standardError.write(String(format: "[jobs %6.1fs] %@\n", Date().timeIntervalSince(t0), line).data(using: .utf8)!)
    }

    init(app: AppModel) {
        self.app = app
        analysis = NodeAnalysisRunner(musicRoot: app.musicRoot)
        let script = Bundle.main.url(forResource: "pulse_stems", withExtension: "py") ?? Self.sourceFile("tools/pulse_stems.py")
        separator = StemSeparator(script: script)
    }

    /// A file of the source tree, for the bare binary run from .build (in the app, the bundled copy is used):
    /// looked for in the folders above the executable
    static func sourceFile(_ rel: String) -> URL {
        var dir = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<6 {
            let f = dir.appendingPathComponent(rel)
            if FileManager.default.fileExists(atPath: f.path) { return f }
            dir.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: rel)
    }

    func start() {
        watcher = FolderWatcher(app.musicRoot) { [weak self] in self?.scheduleScan() }
        refresh()
    }

    func stop() {
        watcher?.stop()
        analysisTask?.cancel()
        analysis?.stop()
        stemTask?.cancel()
        separator.stop()
    }

    // MARK: status

    /// Top bar text while something runs
    var summary: String? {
        var parts: [String] = []
        if !analysing.isEmpty { parts.append("Analysing \(analysing.count)") }
        if stemCurrent != nil || !stemsQueued.isEmpty {
            parts.append("Stems \(stemsQueued.count + (stemCurrent == nil ? 0 : 1))\(stemsHeld ? " (after playback)" : "")")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var detail: String {
        var lines: [String] = []
        if !analysing.isEmpty { lines.append("Beat grid, key, sections: \(analysing.count) track(s)\(analysisRunning ? "" : " (waiting)")") }
        if let c = analysisCurrent { lines.append("Analysing: \(app.library.track(c)?.title ?? c)") }
        if let c = stemCurrent { lines.append("Separating stems: \(app.library.track(c)?.title ?? c)") }
        if stemsHeld { lines.append("Stem separation waits while a deck plays (it would make the waveforms stutter); STEMS NOW on a deck forces it") }
        if !stemsQueued.isEmpty { lines.append("\(stemsQueued.count) more track(s) for stems") }
        if let e = lastError { lines.append("Last problem: \(e)") }
        return lines.joined(separator: "\n")
    }

    // MARK: scanning

    private func scheduleScan() {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await self?.rescan()
        }
    }

    /// Files still being written (changed in the last few seconds) wait for the next pass
    private func rescan() async {
        let root = app.musicRoot
        let files = await Task.detached(priority: .utility) { LibraryScanner.scan(root: root) }.value
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let settling = files.filter { now - $0.mtimeMs < 4000 }
        let known = Dictionary(uniqueKeysWithValues: app.library.tracks.map { ($0.id, $0.file) })
        // a file being copied keeps its previous row (if any) until it settles
        let stable = files.compactMap { f -> LibraryFile? in now - f.mtimeMs < 4000 ? known[f.relPath] : f }
        let changed = await app.library.apply(scan: stable)
        for id in changed {
            failedAnalysis.remove(id)
            failedStems.remove(id)
        }
        if !changed.isEmpty { app.mix.invalidate() }
        if !settling.isEmpty { scheduleScan() }
        refresh()
    }

    // MARK: the web app's own jobs

    /// The web app (if running) analyses and separates the same new files into the same caches: while its
    /// job runs, ours waits (two writers of one file would spoil it)
    nonisolated static func webJobRunning(_ script: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", script]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        let pids = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { Int32($0) }
        let me = getpid()
        return pids.contains { pid in
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return false }
            return info.kp_eproc.e_ppid != me // not one of ours
        }
    }

    @ObservationIgnored private var retryTask: Task<Void, Never>?

    /// Looks again in 30 s (the web app's job may be done by then)
    private func retryLater() {
        guard retryTask == nil else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            self?.retryTask = nil
            self?.refresh()
        }
    }

    // MARK: work

    /// Looks for tracks missing an analysis or stems and starts the jobs
    func refresh() {
        let tracks = app.library.tracks
        analysing = Set(tracks.filter { $0.light == nil && !failedAnalysis.contains($0.id) }.map(\.id))
        stemsQueued = Set(tracks.filter { !$0.hasStems && !failedStems.contains($0.id) && $0.id != stemCurrent }.map(\.id))
        log("refresh: \(analysing.count) to analyse, \(stemsQueued.count) for stems")
        startAnalysis()
        startStems()
        startOffsets(tracks.map(\.file))
    }

    /// A deck just loaded this track: its analysis and stems come first
    func prioritize(_ id: String) {
        if analysing.contains(id) { analysis?.prioritize(id) }
    }

    /// Separates this track's stems now, even while playing (brief waveform stutters)
    func stemsNow(_ id: String) {
        forced.insert(id)
        if stemsQueued.contains(id) || stemCurrent == id { startStems() }
    }

    func waitsForStems(_ id: String) -> Bool { stemsQueued.contains(id) || stemCurrent == id }

    /// 10 Hz (AppModel's tick): freezes / resumes the separation with playback
    func tick() {
        let hold = app.anyPlaying && !(stemCurrent.map { forced.contains($0) } ?? false)
        let waiting = stemCurrent != nil || !stemsQueued.isEmpty
        if hold != stemsHeld, waiting || !hold {
            stemsHeld = hold
            separator.suspend(hold && stemCurrent != nil)
        }
    }

    private func startAnalysis() {
        guard !analysing.isEmpty else { return }
        if analysisTask != nil { return } // the loop takes new tracks as it goes
        if Self.webJobRunning("analyze-library.mjs") {
            problem = "Waiting for the web app's analysis job"
            retryLater()
            return
        }
        if !nativeUnavailable {
            startNativeAnalysis()
            return
        }
        guard let analysis else {
            problem = "New tracks need the web app's analysis script next to the music folder"
            return
        }
        if analysis.isRunning {
            analysisAgain = true // it scanned before these files arrived
            return
        }
        if Self.webJobRunning("analyze-library.mjs") {
            problem = "Waiting for the web app's analysis job"
            retryLater()
            return
        }
        analysisAgain = false
        do {
            try analysis.start { [weak self] event in
                Task { @MainActor in self?.handle(event) }
            }
            analysisRunning = true
            if problem?.hasPrefix("Waiting for the web app") == true { problem = nil }
            if problem?.hasPrefix("Analysis can't start") == true { problem = nil }
        } catch {
            problem = "Analysis can't start: \(error)"
        }
    }

    /// One track at a time (Beat This! already runs 4 windows in parallel), deck tracks first
    private func startNativeAnalysis() {
        let root = app.musicRoot, cache = app.cache, repoRoot = app.musicRoot.deletingLastPathComponent()
        analysisRunning = true
        if problem?.hasPrefix("Waiting for the web app's analysis") == true { problem = nil }
        analysisTask = Task { [weak self] in
            if self?.analyzer == nil {
                let made = await Task.detached(priority: .utility) { () -> NativeAnalyzer? in
                    guard let paths = NativeAnalyzer.locateBeatThis(bundle: .main, repoRoot: repoRoot) else { return nil }
                    return try? NativeAnalyzer(modelPath: paths.model, ortDylib: paths.ortDylib)
                }.value
                guard let self else { return }
                guard let made else {
                    // no model / runtime: the web app's script instead
                    self.log("native analyzer unavailable: the web app's script instead")
                    self.nativeUnavailable = true
                    self.analysisTask = nil
                    self.analysisRunning = false
                    self.startAnalysis()
                    return
                }
                self.analyzer = made
            }
            while let self, !Task.isCancelled, let next = self.nextAnalysisTrack(), let analyzer = self.analyzer {
                self.analysisCurrent = next.id
                let file = next.file, started = Date()
                let error = await Task.detached(priority: .utility) { () -> String? in
                    do {
                        let data = try analyzer.analyze(fileURL: root.appendingPathComponent(file.relPath), relPath: file.relPath, cacheKey: file.cacheKey)
                        let url = cache.analysisURL(file.relPath)
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: url, options: .atomic)
                        return nil
                    } catch {
                        return "\(error)"
                    }
                }.value
                self.analysisCurrent = nil
                self.log(String(format: "analysed %@: %@ in %.1f s", next.id, error ?? "ok", Date().timeIntervalSince(started)))
                if let error {
                    self.failedAnalysis.insert(next.id)
                    self.analysing.remove(next.id)
                    self.lastError = "\(next.title): \(error)"
                } else {
                    await self.app.library.refresh(next.id)
                    self.analysing.remove(next.id)
                    self.trackUpdated(next.id)
                }
            }
            self?.analysisTask = nil
            self?.analysisRunning = false
        }
    }

    /// Deck tracks first, then Up next, then the library order
    private func nextAnalysisTrack() -> LibraryTrack? {
        let lib = app.library
        let order = app.decks.compactMap { $0.track?.id } + app.mix.queue.entries.map(\.trackID)
        for id in order where analysing.contains(id) { if let t = lib.track(id), t.light == nil { return t } }
        return lib.tracks.first { analysing.contains($0.id) && $0.light == nil }
    }

    private func handle(_ event: NodeAnalysisRunner.Event) {
        switch event {
        case .started:
            break
        case .analysed(let rel, let ok, let error):
            log("analysed \(rel): \(ok ? "ok" : error ?? "failed")")
            if ok {
                analysedOK.insert(rel)
                Task {
                    await app.library.refresh(rel)
                    analysing.remove(rel)
                    trackUpdated(rel)
                }
            } else {
                failedAnalysis.insert(rel)
                analysing.remove(rel)
                lastError = "\(rel): \(error ?? "analysis failed")"
            }
        case .finished(let ok, let message):
            log("analysis run finished (\(ok ? "ok" : message ?? "failed"))")
            analysisRunning = false
            if !ok { lastError = "analysis: \(message ?? "stopped")" }
            let left = Set(app.library.tracks.filter { $0.light == nil && !failedAnalysis.contains($0.id) && !analysedOK.contains($0.id) }.map(\.id))
            if ok && analysisAgain && !left.isEmpty {
                // files that arrived during the run
                analysing = left
                startAnalysis()
            } else {
                // skipped by the script (unreadable, too short) or a failed run: not retried this session
                failedAnalysis.formUnion(left)
                analysing.subtract(left)
            }
        }
    }

    private func startStems() {
        guard stemTask == nil, !stemsQueued.isEmpty else { return }
        guard StemSeparator.isInstalled else {
            problem = "Stem separation isn't set up"
            return
        }
        if Self.webJobRunning("stems-library.mjs") {
            problem = "Waiting for the web app's stems job"
            retryLater()
            return
        }
        if problem?.hasPrefix("Waiting for the web app's stems") == true { problem = nil }
        stemTask = Task { [weak self] in
            while let self, !Task.isCancelled, let next = self.nextStemTrack() {
                // while a deck plays only forced tracks go; the others wait for a pause
                if self.app.anyPlaying && !self.forced.contains(next.id) {
                    try? await Task.sleep(for: .seconds(2))
                    continue
                }
                self.stemsQueued.remove(next.id)
                self.stemCurrent = next.id
                self.log("stems: \(next.id)…")
                let started = Date()
                let file = next.file, root = self.app.musicRoot, cache = self.app.cache, sep = self.separator
                let result = await Task.detached(priority: .utility) { () -> String? in
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-stems-\(file.hash)")
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    do {
                        let t0 = Date()
                        _ = try sep.separate(root.appendingPathComponent(file.relPath), into: tmp)
                        try StemWriter.write(relPath: file.relPath, cacheKey: file.cacheKey, pcm: tmp, cache: cache, device: "mlx",
                                             ms: Int(Date().timeIntervalSince(t0) * 1000))
                        return nil
                    } catch {
                        return "\(error)"
                    }
                }.value
                self.stemCurrent = nil
                self.log(String(format: "stems: %@ %@ in %.1f s", next.id, result ?? "ok", Date().timeIntervalSince(started)))
                if let result {
                    self.failedStems.insert(next.id)
                    self.lastError = "\(next.title): \(result)"
                    if !StemSeparator.isInstalled {
                        self.problem = "Stem separation isn't set up"
                        break
                    }
                } else {
                    await self.app.library.refresh(next.id)
                    self.trackUpdated(next.id)
                }
            }
            self?.stemTask = nil
        }
    }

    /// Forced first, then deck tracks, Up next, the library order
    private func nextStemTrack() -> LibraryTrack? {
        let lib = app.library
        let order = Array(forced) + app.decks.compactMap { $0.track?.id } + app.mix.queue.entries.map(\.trackID)
        for id in order where stemsQueued.contains(id) { if let t = lib.track(id) { return t } }
        return lib.tracks.first { stemsQueued.contains($0.id) }
    }

    /// MP3s without a measured decoder offset get one in the background (decks then load them at once)
    private func startOffsets(_ files: [LibraryFile]) {
        let offsets = app.offsets, root = app.musicRoot
        let todo = files.filter { DecoderOffsetStore.needsCalibration($0) && offsets.offset(for: $0) == nil }
        guard offsetTask == nil, !todo.isEmpty else { return }
        log("decoder offsets: \(todo.count) MP3(s)")
        offsetTask = Task { [weak self] in
            let results = await Task.detached(priority: .utility) {
                todo.map { f in "\(f.relPath): \((try? offsets.offsetMeasuringIfNeeded(f, root: root)).map { "\($0) frames" } ?? "not measurable")" }
            }.value
            for r in results { self?.log("decoder offset \(r)") }
            self?.offsetTask = nil
        }
    }

    private func trackUpdated(_ id: String) {
        for d in app.decks where d.track?.id == id { d.trackUpdated() }
        app.mix.invalidate()
    }

    // MARK: setup

    /// Installs the stem separation (scripts/setup-stems.sh: Python + demucs-mlx + the model, ≈ 450 MB)
    func setUpStems() {
        guard !settingUp else { return }
        let script = Bundle.main.url(forResource: "setup-stems", withExtension: "sh") ?? Self.sourceFile("scripts/setup-stems.sh")
        settingUp = true
        problem = "Setting up stem separation (one time, a few minutes)…"
        Task.detached { [weak self] in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = [script.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
            let ok = p.terminationStatus == 0
            await MainActor.run {
                self?.settingUp = false
                self?.problem = ok ? nil : "Stem separation setup failed (run native/scripts/setup-stems.sh in Terminal)"
                if ok { self?.refresh() }
            }
        }
    }
}
