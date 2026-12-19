import AppKit
import AVFoundation
import Foundation
import Observation
import PulseAudio
import PulseCore
import PulseDSP

/// Records the master mix (after the limiter, before the master volume: the room's volume doesn't change
/// the recording) to `~/Music/Pulse Recordings/Pulse Mix <date>.m4a` (AAC 256 kbps), with its tracklist
/// (`.txt`, `.cue`): each track from the moment it comes in.
@MainActor
@Observable
final class MixRecorder {
    @ObservationIgnored unowned let app: AppModel
    private(set) var recording = false
    private(set) var startedAt: Date?
    private(set) var saved: URL?
    private(set) var error: String?
    private(set) var tracklist: [Entry] = []

    struct Entry: Equatable {
        var seconds: Double
        var artist: String
        var title: String
    }

    @ObservationIgnored private var writer: RecordWriter?
    @ObservationIgnored private var url: URL?
    @ObservationIgnored private var candidate: (id: String, since: Date)?

    init(app: AppModel) {
        self.app = app
    }

    var elapsed: Double { startedAt.map { Date().timeIntervalSince($0) } ?? 0 }

    func toggle() { recording ? stop() : start() }

    func start() {
        guard !recording else { return }
        let dir = ProcessInfo.processInfo.environment["PULSE_RECORDINGS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/Pulse Recordings", isDirectory: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm"
        let url = dir.appendingPathComponent("Pulse Mix \(f.string(from: Date())).m4a")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            writer = try RecordWriter(engine: app.engine, url: url)
        } catch {
            self.error = "Recording failed: \(error.localizedDescription)"
            Activity.log("REC", self.error ?? "")
            return
        }
        self.url = url
        tracklist = []
        candidate = nil
        error = nil
        saved = nil
        startedAt = Date()
        recording = true
        Activity.log("REC", "recording to \(url.lastPathComponent)")
        if let t = onAir() { log(t) }
    }

    func stop() {
        guard recording, let writer, let url else { return }
        recording = false
        Activity.log("REC", "stopped: \(url.lastPathComponent)")
        let entries = tracklist
        self.writer = nil
        startedAt = nil
        writer.finish { [weak self] dropped in
            Self.writeTracklist(entries, audio: url)
            Task { @MainActor in
                self?.saved = url
                if dropped > 0 { self?.error = String(format: "%.1f s of the recording were lost (the disk was too slow)", Double(dropped) / 48000) }
            }
        }
    }

    /// Quitting: the file is finished before the app goes
    func stopNow() {
        guard recording, let writer, let url else { return }
        recording = false
        writer.finishNow()
        Self.writeTracklist(tracklist, audio: url)
        self.writer = nil
    }

    func reveal() {
        if let saved { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
    }

    // MARK: tracklist

    /// 10 Hz: a transition's incoming track counts from the moment it starts; a track mixed by hand once
    /// it has been on air for 5 s
    func tick() {
        guard recording else { return }
        let mix = app.mix
        if mix.txState == Int32(PULSE_TX_RUNNING), let r = mix.running, let t = app.library.track(r.toTrackID) {
            if tracklist.last?.title != t.title || tracklist.last?.artist != t.artist { log(t) }
            candidate = nil
            return
        }
        guard let t = onAir() else { return }
        if let last = tracklist.last, last.title == t.title, last.artist == t.artist { return }
        if candidate?.id != t.id { candidate = (t.id, Date()) }
        if let c = candidate, Date().timeIntervalSince(c.since) >= 5 {
            log(t, at: max(0, elapsed - 5))
            candidate = nil
        }
    }

    private func onAir() -> LibraryTrack? {
        let d = app.mix.outgoing
        guard d.playing, let t = d.track else { return nil }
        return app.library.track(t.id) ?? t
    }

    private func log(_ t: LibraryTrack, at seconds: Double? = nil) {
        tracklist.append(Entry(seconds: seconds ?? elapsed, artist: t.artist, title: t.title))
    }

    nonisolated static func writeTracklist(_ entries: [Entry], audio: URL) {
        func clock(_ s: Double) -> String {
            let t = Int(s)
            return String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
        }
        let txt = entries.map { "\(clock($0.seconds))  \($0.artist) — \($0.title)" }.joined(separator: "\n") + "\n"
        try? txt.write(to: audio.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        var cue = "PERFORMER \"Pulse\"\nTITLE \"\(audio.deletingPathExtension().lastPathComponent)\"\nFILE \"\(audio.lastPathComponent)\" MP4\n"
        for (i, e) in entries.enumerated() {
            let frames = Int(e.seconds * 75)
            cue += String(format: "  TRACK %02d AUDIO\n    PERFORMER \"%@\"\n    TITLE \"%@\"\n    INDEX 01 %02d:%02d:%02d\n", i + 1,
                          e.artist.replacingOccurrences(of: "\"", with: "'"), e.title.replacingOccurrences(of: "\"", with: "'"),
                          frames / 75 / 60, frames / 75 % 60, frames % 75)
        }
        try? cue.write(to: audio.deletingPathExtension().appendingPathExtension("cue"), atomically: true, encoding: .utf8)
    }
}

/// Drains the engine's recording ring 10 times a second into the file (its own queue: start, reads and
/// stop all happen there, as the engine requires)
final class RecordWriter: @unchecked Sendable {
    private let engine: DJEngine
    private var file: AVAudioFile?
    private let queue = DispatchQueue(label: "pulse.recording", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let buffer: AVAudioPCMBuffer

    init(engine: DJEngine, url: URL) throws {
        self.engine = engine
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: engine.sampleRate,
                                       AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        self.file = file
        guard let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16384) else { throw CocoaError(.fileWriteUnknown) }
        buffer = b
        let raw = engine.raw
        queue.sync { pulse_engine_record_start(raw, Int64(engine.sampleRate * 10)) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.drain() }
        t.resume()
        timer = t
    }

    private func drain() {
        guard let file, let l = buffer.floatChannelData?[0], let r = buffer.floatChannelData?[1] else { return }
        while true {
            let n = pulse_engine_record_read(engine.raw, l, r, Int64(buffer.frameCapacity))
            guard n > 0 else { return }
            buffer.frameLength = AVAudioFrameCount(n)
            try? file.write(from: buffer)
        }
    }

    /// Last frames, ring released, file closed; then `done(dropped frames)` (on the writer's queue)
    func finish(_ done: @escaping @Sendable (UInt32) -> Void) {
        queue.async { [self] in
            let dropped = close()
            done(dropped)
        }
    }

    func finishNow() {
        queue.sync { _ = close() }
    }

    private func close() -> UInt32 {
        timer?.cancel()
        timer = nil
        drain()
        let dropped = pulse_engine_record_dropped(engine.raw)
        pulse_engine_record_stop(engine.raw)
        file?.close()
        file = nil
        return dropped
    }
}
