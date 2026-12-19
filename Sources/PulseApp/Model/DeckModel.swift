import AppKit
import Foundation
import Observation
import PulseAudio
import PulseCore
import PulseDSP

/// Live play position of a deck, interpolated between audio buffers on the audio clock
struct DeckClock {
    var time: Double
    var rate: Double
    var status: PulseDeckStatus
}

@MainActor
@Observable
final class DeckModel {
    let id: DeckID
    @ObservationIgnored unowned let app: AppModel

    // track
    private(set) var track: LibraryTrack?
    private(set) var heavy: HeavyAnalysis?
    private(set) var grid: BeatGrid?
    private(set) var loading = false
    private(set) var loadError: String?
    private(set) var stemsReady = false
    /// Frames of the loaded audio at the engine rate (stems attach with the same length)
    @ObservationIgnored private var audioFrames = 0
    private(set) var loadInfo = ""
    /// Bumped whenever cues / grid change (renderers rebuild cached data)
    private(set) var revision = 0

    // cues & loop
    private(set) var cuePoint: Double = 0
    private(set) var hotCues: [Double?] = [nil, nil, nil, nil]
    private(set) var loopActive = false
    private(set) var loopBeats: Double = 4
    private(set) var loopStart: Double = 0
    private(set) var loopEnd: Double = 0

    // tempo
    var tempoFader: Double = 0 {
        didSet {
            guard !mirroring else { return }
            applyTempo()
            Activity.change("\(logArea).tempo", logArea, "tempo", from: oldValue * pitchRange, to: tempoFader * pitchRange, format: Activity.percent)
        }
    }
    var pitchRange: Double = 0.16 {
        didSet {
            guard !mirroring else { return }
            applyTempo()
            if pitchRange != oldValue { log(String(format: "pitch range ±%.0f %%", pitchRange * 100)) }
        }
    }
    var keyLock = true {
        didSet {
            app.engine.setKeyLock(id, keyLock)
            if keyLock != oldValue { log("key lock \(keyLock ? "on" : "off")") }
        }
    }

    /// "DECK 1" / "DECK 2" in the activity log
    var logArea: String { id == .a ? "DECK 1" : "DECK 2" }
    func log(_ text: String) { Activity.log(logArea, text) }
    private var at: String { "at " + Activity.time(clock().time) }
    private(set) var syncOn = false

    /// Mirrors of the engine state for views that don't animate (updated by AppModel's 10 Hz tick)
    private(set) var playing = false
    private(set) var idleTime: Double = 0
    /// Per-bar content (vocals / drums / bass / melody) for the transition planner
    private(set) var content: TrackContent?
    /// Set while values come from the engine (no echo back, no "user touched")
    @ObservationIgnored private var mirroring = false

    func tick() {
        let c = clock()
        let p = c.status.playing == 1
        if p != playing { playing = p }
        if !p, abs(c.time - idleTime) > 0.005 { idleTime = c.time }
        if p { checkPlayed() }
        // the engine owns sync during transitions and tempo glides after them: follow it (not while a
        // change made here may still be on its way to the engine)
        guard c.status.loaded == 1, Date().timeIntervalSince(lastUserChange) > 0.3 else { return }
        let engineSync = c.status.synced == 1
        if engineSync != syncOn { mirror { syncOn = engineSync } }
        if !syncOn, abs(c.status.tempo - (1 + tempoFader * pitchRange)) > 1e-4 {
            let r = c.status.tempo
            mirror {
                if abs(r - 1) > pitchRange { pitchRange = abs(r - 1) > 0.16 ? 0.5 : 0.16 }
                tempoFader = (r - 1) / pitchRange
            }
        }
    }

    /// Last tempo / sync change made from the app (the engine catches up within a buffer)
    @ObservationIgnored private var lastUserChange = Date.distantPast

    /// Knob values from the engine (a transition moves them)
    func mirrorMixer() {
        let st = app.engine.status(id)
        mirror {
            if abs(Double(st.eq.0) - eqLow) > 1e-4 { eqLow = Double(st.eq.0) }
            if abs(Double(st.eq.1) - eqMid) > 1e-4 { eqMid = Double(st.eq.1) }
            if abs(Double(st.eq.2) - eqHigh) > 1e-4 { eqHigh = Double(st.eq.2) }
            if abs(Double(st.eq.3) - filter) > 1e-4 { filter = Double(st.eq.3) }
            let stems = [st.stems.0, st.stems.1, st.stems.2, st.stems.3].map(Double.init)
            if stems != stemGains { stemGains = stems }
        }
    }

    private func mirror(_ body: () -> Void) {
        mirroring = true
        body()
        mirroring = false
    }

    /// The planners' view of the loaded track (its full grid, per-beat map included)
    var mixTrack: MixTrack? {
        guard let t = track, let g = grid else { return nil }
        var m = app.library.mixTrack(app.library.track(t.id) ?? t)
        m.grid = g
        return m
    }

    // channel strip
    var gainDb: Double = 0 {
        didSet {
            applyTrim()
            Activity.change("\(logArea).gain", logArea, "gain", from: oldValue, to: gainDb) { String(format: "%+.1f dB", $0) }
        }
    }
    private(set) var autoGainDb: Double = 0
    var eqHigh: Double = 0 { didSet { if !mirroring { applyEQ(); touched("EQ high", oldValue, eqHigh) } } }
    var eqMid: Double = 0 { didSet { if !mirroring { applyEQ(); touched("EQ mid", oldValue, eqMid) } } }
    var eqLow: Double = 0 { didSet { if !mirroring { applyEQ(); touched("EQ low", oldValue, eqLow) } } }
    var filter: Double = 0 {
        didSet {
            guard !mirroring else { return }
            app.engine.setFilter(id, Float(filter))
            touched("filter", oldValue, filter)
        }
    }
    var volume: Double = 0.88 {
        didSet {
            app.engine.setFader(id, Float(volume))
            checkPlayed()
            Activity.change("\(logArea).fader", logArea, "channel fader", from: oldValue, to: volume) { String(format: "%.2f", $0) }
        }
    }
    var pfl = false {
        didSet {
            app.engine.setPFL(id, pfl)
            if pfl != oldValue { log("headphone cue \(pfl ? "on" : "off")") }
        }
    }

    /// A knob of this deck moved by hand: logged, and it hands a running transition's mixer back
    private func touched(_ name: String, _ from: Double, _ to: Double) {
        Activity.change("\(logArea).\(name)", logArea, name, from: from, to: to)
        app.mix.userTouched(id)
    }
    /// Live stem levels: drums, bass, other (melody), vocals
    private(set) var stemGains: [Double] = [1, 1, 1, 1]

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private let loadGate = LoadGate()
    @ObservationIgnored private var token: UInt64 = 0
    @ObservationIgnored private var taps: [Double] = []
    @ObservationIgnored private var cuePreview = false

    static let channelHeadroom = 0.72

    init(id: DeckID, app: AppModel) {
        self.id = id
        self.app = app
    }

    var color: RGBA { Theme.deck(id) }
    var engine: DJEngine { app.engine }

    // MARK: clock

    func clock() -> DeckClock {
        let st = engine.status(id)
        guard st.loaded == 1 else { return DeckClock(time: cuePoint, rate: 0, status: st) }
        // at the moment the frame being drawn will be on screen (both on the mach host clock)
        let dt = FrameClock.now - HostClock.seconds(st.hostTime) - app.outputLatency
        return DeckClock(time: st.position + dt * st.rate, rate: st.rate, status: st)
    }

    /// Smoothed steady speed for the scrolling lane's scale (τ 0.4 s, snaps on big changes): phase
    /// corrections and the beat-to-beat tempo of live-played tracks must not shake the picture
    @ObservationIgnored private var scale: (rate: Double, at: Double)?

    func displayScaleRate(_ c: DeckClock) -> Double {
        let target = max(0.25, c.status.tempo > 0 ? c.status.tempo : tempoRate)
        let now = FrameClock.now
        guard let s = scale, abs(target - s.rate) < 0.06, now > s.at else {
            scale = (target, now)
            return target
        }
        let k = 1 - exp(-(now - s.at) / 0.4)
        let r = s.rate + (target - s.rate) * k
        scale = (r, now)
        return r
    }

    var isPlaying: Bool { engine.status(id).playing == 1 }

    /// Speed the deck plays at (sync / tempo), also while paused; steady (no phase corrections)
    var tempoRate: Double {
        let st = engine.status(id)
        if st.loaded == 1, st.tempo > 0 { return st.tempo }
        return 1 + tempoFader * pitchRange
    }

    func effectiveBpm(at t: Double? = nil) -> Double? {
        guard let g = grid else { return nil }
        let local = g.localBpm(at: t ?? clock().time) ?? g.bpm
        return local.map { $0 * tempoRate }
    }

    // MARK: loading

    func load(_ t: LibraryTrack) {
        log("load \"\(t.title)\" – \(t.artist) (\(t.folder), \(t.bpm.map { String(format: "%.1f BPM", $0) } ?? "no BPM"), \(t.key ?? "no key"))")
        // the track on air keeps its tempo: a playing deck synced to this one lets go, at its current speed
        let other = app.deck(id.other)
        if other.syncOn && other.playing { other.setSync(false) }
        loadTask?.cancel()
        engine.setPlaying(id, false)
        if syncOn { setSync(false) }
        track = t
        heavy = nil
        content = nil
        grid = BeatGrid(bpm: t.bpm, beatOffset: t.light?.beatOffset ?? 0, downbeatIndex: t.light?.downbeatIndex ?? 0)
        loading = true
        loadError = nil
        stemsReady = false
        loopActive = false
        cuePoint = 0
        hotCues = [nil, nil, nil, nil]
        tempoFader = 0
        stemGains = [1, 1, 1, 1]
        engine.setStemGains(id, [1, 1, 1, 1])
        revision += 1

        let file = t.file, cache = app.cache, offsets = app.offsets, rate = engine.sampleRate, deck = id, engine = engine
        let gate = loadGate, generation = loadGate.next()
        loadTask = Task { [weak self] in
            let started = Date()
            async let analysis = Task.detached(priority: .userInitiated) { cache.analysis(for: file, heavy: true) }.value
            let loaded: (frames: Int, token: UInt64)
            do {
                loaded = try await Task.detached(priority: .userInitiated) {
                    let (audio, _) = try TrackAudioLoader.loadOriginal(file, root: cache.musicRoot, offsets: offsets, rate: rate)
                    // only the latest load of this deck reaches the engine
                    guard let token = gate.ifCurrent(generation, { engine.load(deck, audio: audio) }) else { throw CancellationError() }
                    return (audio.frameCount, token)
                }.value
            } catch {
                guard let self, self.track?.id == t.id else { return }
                self.loading = false
                self.loadError = "\(error)"
                self.log("load failed: \(error)")
                return
            }
            let a = await analysis
            guard let self, !Task.isCancelled, self.track?.id == t.id else { return }
            self.token = loaded.token
            self.audioFrames = loaded.frames
            self.heavy = a?.heavy
            self.applyAnalysis(t, a)
            self.loading = false
            self.loadInfo = String(format: "%.0f ms", Date().timeIntervalSince(started) * 1000)
            self.log("loaded in \(self.loadInfo)\(a == nil ? " (not analysed yet)" : "")")
            self.engine.setKeyLock(deck, self.keyLock)
            self.computeContent(file: file, heavy: a?.heavy)

            if a == nil { self.app.jobs.prioritize(t.id) }
            // stems in the background: the deck already plays the original
            await self.loadStems(t)
        }
    }

    private func loadStems(_ t: LibraryTrack) async {
        let file = t.file, cache = app.cache, rate = engine.sampleRate, deck = id, engine = engine, frames = audioFrames, token = token
        guard let urls = cache.stemAudioURLs(file.relPath), cache.stemCurves(for: file) != nil else { return }
        let builder = try? await Task.detached(priority: .utility) {
            try TrackAudioLoader.loadStems(urls, frames: frames, rate: rate)
        }.value
        guard !Task.isCancelled, track?.id == t.id, self.token == token, let builder else { return }
        builder.attach(to: engine, deck: deck, token: token)
        stemsReady = true
    }

    /// A background job finished for the loaded track (new analysis or stems): picked up without
    /// interrupting playback
    func trackUpdated() {
        guard let t = track, !loading, let row = app.library.track(t.id), row.file == t.file else { return }
        track = row
        if heavy == nil, row.light != nil {
            let cache = app.cache, file = t.file
            Task {
                let a = await Task.detached(priority: .userInitiated) { cache.analysis(for: file, heavy: true) }.value
                guard let a, self.track?.id == t.id, self.heavy == nil else { return }
                self.heavy = a.heavy
                self.applyAnalysis(row, a, seek: !self.playing)
                self.computeContent(file: file, heavy: a.heavy)
            }
        }
        if !stemsReady, row.hasStems {
            Task {
                await loadStems(row)
                computeContent(file: row.file, heavy: heavy)
            }
        }
    }

    /// Per-bar content from the stem curves (or the analysis until they exist), off the main thread
    private func computeContent(file: LibraryFile, heavy: HeavyAnalysis?) {
        guard let m = mixTrack else { return }
        let cache = app.cache, id = track?.id
        Task.detached(priority: .utility) {
            let c = cache.stemCurves(for: file).flatMap { TrackContent.fromStems(m, $0) } ?? heavy?.bars.flatMap { TrackContent.fromAnalysis(m, $0) }
            await MainActor.run { [weak self] in
                if self?.track?.id == id { self?.content = c }
            }
        }
    }

    private func applyAnalysis(_ t: LibraryTrack, _ a: AnalysisFile?, seek: Bool = true) {
        let edits = app.edits.edits(for: t.file)
        var g = BeatGrid(bpm: a?.light.bpm ?? t.bpm, beatOffset: a?.light.beatOffset ?? 0,
                         downbeatIndex: a?.light.downbeatIndex ?? 0, beatMap: a?.heavy?.beatMap)
        if let edits { g = edits.apply(to: g) }
        grid = g
        engine.setGrid(id, g)
        hotCues = edits?.hotCues ?? [nil, nil, nil, nil]
        if let c = edits?.cuePoint {
            cuePoint = c
        } else if let d = g.firstDownbeat(atOrAfter: 0), d < 30 {
            cuePoint = d
        } else {
            cuePoint = 0
        }
        if seek { engine.seek(id, to: cuePoint) }
        if let l = a?.light {
            var gain = -17 - l.loudnessDb
            gain = min(gain, 5 - l.peakDb)
            autoGainDb = (min(12, max(-10, gain)) * 10).rounded() / 10
        } else {
            autoGainDb = 0
        }
        applyTrim()
        applyEQ()
        engine.setFilter(id, Float(filter))
        engine.setFader(id, Float(volume))
        applyTempo()
        revision += 1
    }

    // MARK: transport

    func togglePlay() {
        guard track != nil, !loading else { return }
        let playing = !isPlaying
        log("\(playing ? "play" : "pause") \(at)")
        engine.setPlaying(id, playing)
        if playing { checkPlayed() }
    }

    /// CDJ cue: while playing, back to the cue point and stop; while stopped at the cue point, preview
    /// while held; elsewhere, set the cue point here.
    func cueDown() {
        guard track != nil, !loading else { return }
        let c = clock()
        log("cue \(at)\(c.status.playing == 1 ? ": back to the cue point " + Activity.time(cuePoint) + ", stopped" : abs(c.time - cuePoint) < 0.15 ? ": preview while held" : ": cue point set")")
        if c.status.playing == 1 {
            engine.setPlaying(id, false)
            engine.seek(id, to: cuePoint)
        } else if abs(c.time - cuePoint) < 0.15 {
            cuePreview = true
            engine.seek(id, to: cuePoint)
            engine.setPlaying(id, true)
        } else {
            setCuePoint(c.time)
        }
    }

    func cueUp() {
        guard cuePreview else { return }
        cuePreview = false
        engine.setPlaying(id, false)
        engine.seek(id, to: cuePoint)
    }

    private func setCuePoint(_ t: Double) {
        cuePoint = max(0, t)
        engine.seek(id, to: cuePoint)
        if let f = track?.file { app.edits.update(f) { $0.cuePoint = self.cuePoint } }
        revision += 1
    }

    func seek(to t: Double) {
        guard let track, !loading else { return }
        let to = min(max(0, t), max(0, track.duration - 0.05))
        Activity.change("\(logArea).seek", logArea, "seek", from: clock().time, to: to, format: Activity.time)
        engine.seek(id, to: to)
    }

    func nudge(_ seconds: Double) {
        Activity.add("\(logArea).nudge", logArea, "nudge", seconds) { String(format: "%+.0f ms", $0 * 1000) }
        engine.nudge(id, by: seconds)
    }

    func setBend(_ delta: Double) { engine.setBend(id, delta) }

    // MARK: hot cues

    /// Jumps to a set hot cue (starting playback if stopped), or stores the current position
    func hotCue(_ i: Int) {
        guard let track, !loading else { return }
        log(hotCues[i].map { "hot cue \(i + 1): jump to \(Activity.time($0)) from \(Activity.time(clock().time))" } ?? "hot cue \(i + 1) set \(at)")
        if let t = hotCues[i] {
            engine.seek(id, to: t)
            if !isPlaying {
                engine.setPlaying(id, true)
                checkPlayed()
            }
        } else {
            hotCues[i] = clock().time
            app.edits.update(track.file) { $0.hotCues = self.hotCues }
            revision += 1
        }
    }

    func clearHotCue(_ i: Int) {
        guard let track else { return }
        log("hot cue \(i + 1) cleared")
        hotCues[i] = nil
        app.edits.update(track.file) { $0.hotCues = self.hotCues }
        revision += 1
    }

    // MARK: loops

    /// Beat-snapped loop of `beats` from the nearest beat; the same size again releases it
    func toggleLoop(_ beats: Double? = nil) {
        guard let track, let grid else { return }
        let size = beats ?? loopBeats
        if loopActive && (beats == nil || beats == loopBeats) {
            log("loop off \(at)")
            loopActive = false
            engine.clearLoop(id)
            revision += 1
            return
        }
        let now = clock().time
        guard let pos = grid.beatPosition(at: now) else { return }
        let k = (pos * (size < 1 ? 1 / size : 1)).rounded() / (size < 1 ? 1 / size : 1)
        let start = max(0, grid.time(atBeat: k) ?? now)
        let end = min(track.duration - 0.02, grid.time(atBeat: k + size) ?? start)
        guard end - start > 0.05 else { return }
        loopBeats = size
        loopStart = start
        loopEnd = end
        loopActive = true
        log("loop \(size < 1 ? "1/\(Int(1 / size))" : "\(Int(size))") beats \(Activity.time(start))–\(Activity.time(end))")
        engine.setLoop(id, start: start, end: end)
        revision += 1
    }

    // MARK: tempo & sync

    private func applyTempo() {
        lastUserChange = Date()
        guard !syncOn else { return }
        engine.setTempo(id, 1 + tempoFader * pitchRange)
    }

    func setTempoPercent(_ percent: Double) {
        let rate = 1 + percent / 100
        if syncOn { setSync(false) }
        let need = abs(rate - 1)
        if need > pitchRange { pitchRange = need > 0.16 ? 0.5 : 0.16 }
        tempoFader = (rate - 1) / pitchRange
    }

    func cycleRange() {
        let rate = 1 + tempoFader * pitchRange
        let next: Double = pitchRange < 0.1 ? 0.16 : pitchRange < 0.3 ? 0.5 : 0.08
        pitchRange = max(next, abs(rate - 1))
        tempoFader = (rate - 1) / pitchRange
    }

    func resetTempo() {
        if syncOn { setSync(false) }
        tempoFader = 0
    }

    func toggleSync() { setSync(!syncOn) }

    func setSync(_ on: Bool) {
        guard on != syncOn else { return }
        lastUserChange = Date()
        log("sync \(on ? "on" : "off")\(on ? "" : " (keeps ×" + String(format: "%.4f", tempoRate) + ")")")
        if on {
            guard grid?.bpm != nil, app.deck(id.other).grid?.bpm != nil else { return }
            syncOn = true
            app.deck(id.other).syncDropped()
            engine.setSync(id, true)
        } else {
            // keep the speed the deck was synced at
            let rate = tempoRate
            syncOn = false
            engine.setSync(id, false)
            let need = abs(rate - 1)
            if need > pitchRange { pitchRange = need > 0.16 ? 0.5 : 0.16 }
            tempoFader = (rate - 1) / pitchRange
        }
    }

    /// The other deck took sync: this one is the master now
    fileprivate func syncDropped() {
        guard syncOn else { return }
        log("sync off: the other deck took sync (keeps ×\(String(format: "%.4f", tempoRate)))")
        let rate = tempoRate
        syncOn = false
        let need = abs(rate - 1)
        if need > pitchRange { pitchRange = need > 0.16 ? 0.5 : 0.16 }
        tempoFader = (rate - 1) / pitchRange
    }

    // MARK: grid edits

    /// Tap tempo: ≥ 3 taps, last 8, reset after 2 s
    func tap() {
        let now = Date().timeIntervalSince1970
        if let last = taps.last, now - last > 2 { taps.removeAll() }
        taps.append(now)
        if taps.count > 8 { taps.removeFirst() }
        guard taps.count >= 3 else { return }
        let interval = (taps.last! - taps.first!) / Double(taps.count - 1)
        let bpm = 60 / interval / tempoRate
        if bpm >= 60 && bpm <= 200 { setBpm((bpm * 100).rounded() / 100) }
    }

    func halfBpm() { if let b = grid?.bpm { setBpm(b / 2) } }
    func doubleBpm() { if let b = grid?.bpm { setBpm(b * 2) } }

    /// Manual tempo. ½× / 2× thin out / subdivide a per-beat map; any other value becomes a constant
    /// grid anchored on the first beat (same rules as the web app).
    func setBpm(_ bpm: Double) {
        guard let track, var g = grid, bpm > 20 else { return }
        var change: (inout TrackEdits) -> Void
        if let map = g.beatMap, map.count > 8, let old = g.bpm {
            let ratio = bpm / old
            if abs(ratio - 0.5) < 0.01 {
                g.beatMap = stride(from: 0, to: map.count, by: 2).map { map[$0] }
                g.downbeatIndex = (g.downbeatIndex / 2) % 4
            } else if abs(ratio - 2) < 0.02 {
                var m: [Float] = []
                for i in map.indices {
                    m.append(map[i])
                    if i < map.count - 1 { m.append((map[i] + map[i + 1]) / 2) }
                }
                g.beatMap = m
                g.downbeatIndex = (g.downbeatIndex * 2) % 4
            } else {
                g.beatMap = nil
            }
        } else {
            g.beatMap = nil
        }
        if g.beatMap == nil {
            let anchor = grid?.beatMap?.first.map(Double.init) ?? g.beatOffset
            let period = 60 / bpm
            g.beatOffset = (anchor.truncatingRemainder(dividingBy: period) + period).truncatingRemainder(dividingBy: period)
        }
        g.bpm = bpm
        let snapshot = g
        change = { e in
            e.bpm = bpm
            e.beatOffset = snapshot.beatOffset
            e.downbeatIndex = snapshot.downbeatIndex
            if let m = snapshot.beatMap {
                e.beatMap = m
                e.beatMapCleared = nil
            } else {
                e.beatMap = nil
                e.beatMapCleared = true
            }
        }
        log(String(format: "BPM %.2f → %.2f (grid edit%@)", grid?.bpm ?? 0, bpm, g.beatMap != nil ? ", beat map kept" : ""))
        commitGrid(g, track: track, change)
        app.library.setGrid(track.id, g)
    }

    /// Moves every beat by deltaSec (◀ ▶ grid shift, 15 ms steps)
    func shiftGrid(_ deltaSec: Double) {
        guard let track, let g = grid else { return }
        Activity.add("\(logArea).gridShift", logArea, "grid shifted", deltaSec) { String(format: "%+.0f ms", $0 * 1000) }
        let s = g.shifted(by: deltaSec)
        commitGrid(s, track: track) { e in
            e.beatOffset = s.beatOffset
            if let m = s.beatMap {
                e.beatMap = m
                e.beatMapCleared = nil
            }
        }
    }

    private func commitGrid(_ g: BeatGrid, track: LibraryTrack, _ change: @escaping (inout TrackEdits) -> Void) {
        grid = g
        engine.setGrid(id, g)
        app.edits.update(track.file, change)
        app.library.setGrid(track.id, g)
        computeContent(file: track.file, heavy: heavy)
        revision += 1
    }

    // MARK: channel strip

    /// Channel trim as the engine applies it (gain knob + auto gain, with headroom)
    var trimLevel: Float { Float(Self.channelHeadroom * pow(10, (gainDb + autoGainDb) / 20)) }

    private func applyTrim() {
        engine.setTrim(id, trimLevel)
    }

    private func applyEQ() {
        engine.setEQ(id, low: Float(eqLow), mid: Float(eqMid), high: Float(eqHigh))
    }

    /// Every stem back on (a cancelled stem transition leaves them where they were)
    func allStemsOn() {
        log("all stems on")
        app.mix.userTouched(id)
        stemGains = [1, 1, 1, 1]
        engine.setStemGains(id, [1, 1, 1, 1])
    }

    func toggleStem(_ i: Int) {
        app.mix.userTouched(id)
        stemGains[i] = stemGains[i] > 0.5 ? 0 : 1
        log("\(["drums", "bass", "melody", "vocals"][i]) \(stemGains[i] > 0.5 ? "on" : "off")")
        engine.setStemGains(id, stemGains.map(Float.init))
    }

    func checkPlayed() {
        guard let track, !track.played || app.library.track(track.id)?.played == false, isPlaying, volume >= 0.15 else { return }
        let x = (Double(app.engine.masterStatus().crossfader) + 1) / 2
        let g = id == .a ? cos(x * .pi / 2) : sin(x * .pi / 2)
        if g > 0.25 { app.library.markPlayed(track.id) }
    }
}

/// Lets only the most recent load of a deck reach the engine
final class LoadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0

    func next() -> Int { lock.withLock { generation += 1; return generation } }

    func ifCurrent<T>(_ g: Int, _ body: () -> T) -> T? {
        lock.withLock { g == generation ? body() : nil }
    }
}

enum HostClock {
    private static let secondsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    /// A mach host time in CACurrentMediaTime seconds
    static func seconds(_ hostTime: UInt64) -> Double { Double(hostTime) * secondsPerTick }
}
