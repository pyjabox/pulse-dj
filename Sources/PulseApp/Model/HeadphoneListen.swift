import Foundation
import PulseAudio
import PulseCore

/// A quick listen in the headphones: 30 s of a track from its hook (or its intro) on the engine's headphone
/// preview (the room never hears it), at the decks' loudness match. One at a time; the transition preview
/// and a listen take the headphones from each other.
@MainActor
@Observable
final class HeadphoneListen {
    enum Part { case hook, intro }

    static let seconds = 30.0

    private(set) var trackID: String?
    private(set) var loading = false
    private(set) var part: Part = .hook
    /// Track time where the extract starts, and its length (s)
    private(set) var from: Double = 0
    private(set) var length: Double = 0

    @ObservationIgnored private unowned let app: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var startedAt = Date.distantPast

    init(app: AppModel) { self.app = app }

    /// A headphone output is set up (without one the extract would play nowhere)
    var ready: Bool { app.router.cueActive }

    func isListening(_ id: String) -> Bool { trackID == id }

    /// 0…1 through the extract
    var progress: Double {
        guard trackID != nil, !loading, length > 0 else { return 0 }
        return min(1, app.engine.masterStatus().previewPosition / length)
    }

    /// Plays the extract, or stops it when it is already playing (the other part: switches to it)
    func toggle(_ t: LibraryTrack, part: Part = .hook) {
        if trackID == t.id && self.part == part { stop() } else { start(t, part: part) }
    }

    func start(_ t: LibraryTrack, part: Part = .hook) {
        app.mix.stopPreview()
        stop()
        Activity.log("LISTEN", "\"\(t.title)\" from its \(part == .hook ? "hook" : "intro") (\(Activity.time(Self.extractStart(t, part: part))))")
        trackID = t.id
        self.part = part
        loading = true
        let from = Self.extractStart(t, part: part)
        let gain = Float(DeckModel.channelHeadroom * pow(10, Self.autoGainDb(t) / 20))
        let url = app.musicRoot.appendingPathComponent(t.id)
        let file = t.file, root = app.musicRoot, offsets = app.offsets
        let rate = app.engine.sampleRate, seconds = Self.seconds
        task = Task { [weak self] in
            let clip = await Task.detached(priority: .userInitiated) { () -> (left: [Float], right: [Float])? in
                var c: (left: [Float], right: [Float])
                if let x = try? AudioDecoder.decodeExtract(url, start: from, seconds: seconds, sampleRate: Int(rate)), !x.left.isEmpty {
                    c = x
                } else if let (audio, _) = try? TrackAudioLoader.loadOriginal(file, root: root, offsets: offsets, rate: rate) {
                    // no ffmpeg: the whole track, cut
                    let lo = min(audio.frameCount, Int(from * rate)), hi = min(audio.frameCount, lo + Int(seconds * rate))
                    let l = audio.channels[0], r = audio.channels.count > 1 ? audio.channels[1] : l
                    c = (Array(l[lo..<hi]), Array(r[lo..<hi]))
                } else {
                    return nil
                }
                guard !c.left.isEmpty else { return nil }
                Self.shape(&c, gain: gain, rate: rate)
                return c
            }.value
            guard let self, !Task.isCancelled, self.trackID == t.id, self.loading else { return }
            guard let clip else {
                self.trackID = nil
                self.loading = false
                self.app.mix.status = "Couldn't read an extract of \(t.title)"
                return
            }
            self.app.engine.loadPreview(left: clip.left, right: clip.right)
            self.app.engine.playPreview(true)
            self.from = from
            self.length = Double(clip.left.count) / rate
            self.startedAt = Date()
            self.loading = false
        }
    }

    func stop() {
        if let id = trackID { Activity.log("LISTEN", "stopped \"\(app.library.track(id)?.title ?? id)\"") }
        task?.cancel()
        task = nil
        if trackID != nil && !loading { app.engine.playPreview(false) }
        trackID = nil
        loading = false
    }

    /// Ends with its extract
    func tick() {
        guard trackID != nil, !loading, Date().timeIntervalSince(startedAt) > 0.5 else { return }
        if app.engine.masterStatus().previewPlaying == 0 {
            Activity.log("LISTEN", "extract ended")
            trackID = nil
        }
    }

    /// The hook: the first peak (chorus, drop) unless it comes late, else the first main part after the intro,
    /// else the loudest part; the intro: from the first downbeat
    static func extractStart(_ t: LibraryTrack, part: Part) -> Double {
        let duration = t.duration
        var start: Double
        switch part {
        case .intro:
            start = t.grid?.firstDownbeat(atOrAfter: 0).flatMap { $0 < 30 ? max(0, $0) : nil } ?? 0
        case .hook:
            let sections = t.light?.sections ?? []
            let peak = sections.first { $0.label == .peak && (duration <= 0 || $0.start < duration * 0.75) }
            let main = sections.first { $0.label == .main && $0.start > 5 }
            start = (peak ?? main ?? sections.max { $0.energy < $1.energy })?.start ?? (duration > 0 ? duration * 0.3 : 30)
        }
        if duration > seconds { start = min(start, duration - seconds) }
        return max(0, start)
    }

    /// The decks' loudness match (-17 LUFS-ish, peaks kept under +5 dB)
    static func autoGainDb(_ t: LibraryTrack) -> Double {
        guard let l = t.light else { return 0 }
        return min(12, max(-10, min(-17 - l.loudnessDb, 5 - l.peakDb)))
    }

    /// Level, a short fade in and a 1.5 s fade out
    nonisolated static func shape(_ c: inout (left: [Float], right: [Float]), gain: Float, rate: Double) {
        let n = c.left.count
        let fadeIn = min(n / 4, Int(rate * 0.015)), fadeOut = min(n / 3, Int(rate * 1.5))
        for i in 0..<n {
            var g = gain
            if i < fadeIn { g *= Float(i) / Float(max(1, fadeIn)) }
            if i >= n - fadeOut { g *= Float(n - 1 - i) / Float(max(1, fadeOut)) }
            c.left[i] *= g
            c.right[i] *= g
        }
    }
}
