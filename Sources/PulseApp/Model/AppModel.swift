import AppKit
import Foundation
import Observation
import PulseAudio
import PulseCore
import PulseDSP

@MainActor
@Observable
final class AppModel {
    let musicRoot: URL
    let cache: PulseCache
    let edits: EditsStore
    let offsets: DecoderOffsetStore
    let library: LibraryModel
    let engine: DJEngine
    let router: AudioRouter
    /// Device output latency (seconds), compensated in every playhead
    var outputLatency: Double { router.masterLatency }
    private(set) var notice: String?
    var showAudioSettings = false

    @ObservationIgnored private var deckModels: [DeckModel] = []
    @ObservationIgnored private var mixController: MixController?
    @ObservationIgnored private var libraryJobs: LibraryJobs?
    @ObservationIgnored private var midiController: MidiController?
    @ObservationIgnored private var session: SessionStore?
    @ObservationIgnored private var mixRecorder: MixRecorder?
    /// Recording of the mix with its tracklist
    var recorder: MixRecorder { mixRecorder! }
    /// Quick listens in the headphones (Up next, Suggested, library)
    @ObservationIgnored private var headphoneListen: HeadphoneListen?
    var listen: HeadphoneListen { headphoneListen! }
    /// Self-tests never touch the saved session
    @ObservationIgnored private let selfTesting = ProcessInfo.processInfo.environment["PULSE_SELFTEST"] != nil
    /// DJ controllers over MIDI
    var midi: MidiController { midiController! }
    var showMidi = false
    /// Decks and mixer on one row of controls (more room for the library)
    var decksCompact = ProcessInfo.processInfo.environment["PULSE_COMPACT"] == "1" || UserDefaults.standard.bool(forKey: "layout.decksCompact") {
        didSet { UserDefaults.standard.set(decksCompact, forKey: "layout.decksCompact") }
    }
    /// New tracks: folder watching, analysis, decoder offsets, stems
    var jobs: LibraryJobs { libraryJobs! }
    /// Transitions, suggestions, Up next, Auto-DJ
    var mix: MixController { mixController! }
    var decks: [DeckModel] { deckModels }
    var anyPlaying: Bool { deckModels.contains { $0.playing } }

    func deck(_ id: DeckID) -> DeckModel { deckModels[id.rawValue] }

    // mixer
    var crossfader: Double = -1 {
        didSet {
            crossfaderShown = crossfader
            guard !mirroringCrossfader else { return }
            Activity.change("crossfader", "MIXER", "crossfader", from: oldValue, to: crossfader)
            engine.setCrossfader(Float(crossfader))
            mixController?.userTouched(nil)
            for d in deckModels { d.checkPlayed() }
        }
    }
    @ObservationIgnored private var mirroringCrossfader = false

    /// The crossfader where the engine left it (after a transition)
    func mirrorCrossfader(_ why: String) {
        let before = crossfader
        mirroringCrossfader = true
        crossfader = Double(engine.masterStatus().crossfaderSet) // where it rests (still gliding there, perhaps)
        mirroringCrossfader = false
        if abs(crossfader - before) > 0.005 { Activity.log("MIXER", String(format: "crossfader %+.2f → %+.2f (%@)", before, crossfader, why)) }
    }
    var curve: CrossfaderCurve = .smooth {
        didSet {
            engine.setCrossfaderCurve(curve)
            Activity.log("MIXER", "crossfader curve \(curve)")
        }
    }
    var fadeSeconds: Double = 8 { didSet { Activity.log("MIXER", "auto fade length \(Int(fadeSeconds)) s") } }
    var masterVolume: Double = 1 {
        didSet {
            engine.setMaster(Float(masterVolume))
            Activity.change("master", "MIXER", "master volume", from: oldValue, to: masterVolume)
        }
    }
    var headphoneMix: Double = UserDefaults.standard.object(forKey: "audio.hpMix") as? Double ?? 0 {
        didSet {
            applyHeadphones()
            Activity.change("hpMix", "MIXER", "headphones cue ↔ master", from: oldValue, to: headphoneMix)
        }
    }
    var headphoneVolume: Double = UserDefaults.standard.object(forKey: "audio.hpVolume") as? Double ?? 0.85 {
        didSet {
            applyHeadphones()
            Activity.change("hpVolume", "MIXER", "headphones volume", from: oldValue, to: headphoneVolume)
        }
    }
    /// Scrolling waveform zoom (points per second)
    var zoom: Double = 96
    var showShortcuts = false
    private(set) var autoFading = false
    @ObservationIgnored private var ticker: Timer?

    init(musicRoot: URL) {
        self.musicRoot = musicRoot
        cache = PulseCache(musicRoot: musicRoot)
        edits = EditsStore(cache: cache)
        offsets = DecoderOffsetStore(cache: cache)
        library = LibraryModel(cache: cache)

        // the engine runs at the main output's own rate (no conversion on the way out)
        engine = DJEngine(sampleRate: AudioRouter.preferredMasterDevice()?.sampleRate ?? 48000)
        router = AudioRouter(engine: engine)
        deckModels = DeckID.allCases.map { DeckModel(id: $0, app: self) }
        mixController = MixController(app: self)
        libraryJobs = LibraryJobs(app: self)
        midiController = MidiController(app: self)
        session = SessionStore(app: self)
        mixRecorder = MixRecorder(app: self)
        headphoneListen = HeadphoneListen(app: self)
        engine.setCrossfader(Float(crossfader))
        engine.setMaster(Float(masterVolume))
        applyHeadphones()
        for d in deckModels { engine.setFader(d.id, Float(d.volume)) }
        router.start()
    }

    func start() async {
        let info = Bundle.main.infoDictionary
        Activity.log("APP", "Pulse \(info?["CFBundleShortVersionString"] as? String ?? "dev") (\(info?["CFBundleVersion"] as? String ?? "-")) started · music \(musicRoot.path) · engine \(Int(engine.sampleRate)) Hz"
                     + (selfTesting ? " · self-test \(ProcessInfo.processInfo.environment["PULSE_SELFTEST"] ?? "")" : ""))
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        midi.start()
        importWebEditsIfPresent()
        await library.load(edits: edits)
        importWebEditsIfPresent()
        let selftest = ProcessInfo.processInfo.environment["PULSE_SELFTEST"]
        if selftest == nil || selftest == "jobs" || selftest == "newtrack" || selftest == "setup" { jobs.start() }
        if selftest == "session-save" || selftest == "session-restore" {
            await selfTestSession(save: selftest == "session-save")
            return
        }
        if selftest == "tempo" {
            await selfTestTempo()
            return
        }
        if selftest == "upnext" {
            await selfTestUpNext()
            return
        }
        if selftest == "preview" {
            await selfTestPreview()
            return
        }
        if selftest == "setup" {
            await selfTestSetup()
            return
        }
        if selftest == "ending" {
            await selfTestEnding()
            return
        }
        if selftest == "listen" {
            await selfTestListen()
            return
        }
        if selftest == "newtrack" {
            await selfTestNewTrack()
            return
        }
        if let m = ProcessInfo.processInfo.environment["PULSE_SELFTEST"], m == "mix" || m == "next" {
            await selfTestMix(moveOn: m == "next")
            return
        }
        if ProcessInfo.processInfo.environment["PULSE_SELFTEST"] != nil {
            await selfTest()
            return
        }
        if ProcessInfo.processInfo.environment["PULSE_OPEN"] == "audio" { showAudioSettings = true }
        let restored = await session?.restore() ?? false
        if !restored, deck(.a).track == nil, let starter = starterTrack() { deck(.a).load(starter) }
        sessionReady = true
    }

    /// Developer check (PULSE_SELFTEST=mix): deck 1 near its outro, muted, Auto-DJ does the rest;
    /// the transition's progress is logged to stderr every second. PULSE_SELFTEST=next: deck 1 mid-track,
    /// "move on" pressed after 8 s
    private func selfTestMix(moveOn: Bool = false) async {
        muteForSelfTest()
        let pool = library.tracks.filter { ($0.bpm ?? 0) >= 118 && ($0.bpm ?? 0) <= 130 && $0.hasStems && $0.light?.mix != nil }
        guard let first = pool.first(where: { $0.folder == "House" }) ?? pool.first else { return }
        let a = deck(.a)
        a.load(first)
        while a.loading { try? await Task.sleep(for: .milliseconds(50)) }
        if moveOn {
            a.seek(to: 60)
        } else if let outro = first.light?.mix.outroStart {
            a.seek(to: max(0, outro - 25))
        }
        crossfader = -1
        a.togglePlay()
        mix.persistSettings = false
        mix.autoDJ = true
        let recording = ProcessInfo.processInfo.environment["PULSE_RECORDINGS_DIR"] != nil
        if recording { recorder.start() }
        let t0 = Date()
        var doneAt: Date?
        func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }
        log("selftest mix: A = \(first.title) (\(first.bpm ?? 0) BPM)")
        var pressed = false
        while Date().timeIntervalSince(t0) < 150 {
            try? await Task.sleep(for: .seconds(1))
            if moveOn, !pressed, Date().timeIntervalSince(t0) > 8 {
                pressed = true
                mix.moveOn()
                log("selftest: NEXT pressed — \(mix.status)")
            }
            let tx = engine.transitionStatus()
            let sa = engine.status(.a), sb = engine.status(.b), m = engine.masterStatus()
            let rec = mix.selected.map { "\($0.style.rawValue) start \($0.startBarA) cue \($0.cueBarB) L\($0.lengthBars) s\($0.swapBars) score \($0.score ?? -1)" } ?? "—"
            log(String(format: "%5.1fs tx %d bars %6.2f | A %@ %.2fs eqLow %+.2f stems %.2f/%.2f | B %@ %@ %.2fs ×%.4f eqLow %+.2f stems %.2f/%.2f | xf %+.2f | %@",
                       Date().timeIntervalSince(t0), tx.state, tx.bars,
                       sa.playing == 1 ? "▶" : "■", sa.position, sa.eq.0, sa.stems.0, sa.stems.3,
                       sb.playing == 1 ? "▶" : "■", sb.synced == 1 ? "SYNC" : "free", sb.position, sb.rate, sb.eq.0, sb.stems.0, sb.stems.3,
                       m.crossfader, rec))
            if tx.state == Int32(PULSE_TX_DONE) && doneAt == nil { doneAt = Date() }
            if let d = doneAt, Date().timeIntervalSince(d) > 4 { break }
        }
        log("selftest mix: end — A \(deck(.a).track?.title ?? "") / B \(deck(.b).track?.title ?? "") · \(mix.status)")
        if recording {
            let entries = recorder.tracklist.map { String(format: "%.1f s %@ — %@", $0.seconds, $0.artist, $0.title) }
            recorder.stop()
            while recorder.saved == nil { try? await Task.sleep(for: .milliseconds(100)) }
            log("recorded \(recorder.saved?.lastPathComponent ?? "?"), tracklist: \(entries.joined(separator: " | "))")
            NSApp.terminate(nil)
        }
    }

    /// Developer check (PULSE_SELFTEST=newtrack): a copied file appears, is loaded and played (muted)
    /// before its analysis, which then lands on the deck; stems wait for playback, then "stems now"; the
    /// file is removed at the end (with its caches). Logged to stderr, then the app quits.
    private func selfTestNewTrack() async {
        muteForSelfTest()
        func log(_ s: String) { FileHandle.standardError.write(("newtrack: " + s + "\n").data(using: .utf8)!) }
        func wait(_ what: String, _ seconds: Double, _ cond: () -> Bool) async -> Bool {
            let t = Date()
            while !cond() {
                if Date().timeIntervalSince(t) > seconds { log("TIMEOUT waiting for \(what)"); return false }
                try? await Task.sleep(for: .milliseconds(200))
            }
            log(String(format: "%@ after %.1f s", what, Date().timeIntervalSince(t)))
            return true
        }
        guard let src = library.tracks.first(where: { $0.id == "Disco/ABBA - Dancing Queen.m4a" }) ?? library.tracks.first else { return }
        // a deck already plays when the new track arrives: its stems must wait
        if let other = library.tracks.first(where: { $0.hasStems && $0.id != src.id }) {
            deck(.b).load(other)
            _ = await wait("deck 2", 20, { !deck(.b).loading })
            deck(.b).togglePlay()
        }
        let rel = "_PulseTest/Pulse Selftest - \(Int(Date().timeIntervalSince1970)).m4a"
        let dst = musicRoot.appendingPathComponent(rel)
        try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try FileManager.default.copyItem(at: musicRoot.appendingPathComponent(src.id), to: dst) } catch { log("copy failed: \(error)"); return }
        log("copied \(src.id) → \(rel)")
        guard await wait("the new row", 30, { library.track(rel) != nil }), let t = library.track(rel) else { return }
        log("row: analysed \(t.light != nil), stems \(t.hasStems), queued: analysis \(jobs.analysing.contains(rel)), stems \(jobs.waitsForStems(rel))")
        let a = deck(.a)
        a.load(t)
        _ = await wait("the audio", 20, { !a.loading })
        a.togglePlay()
        log("deck 1 plays it before its analysis: grid \(a.grid?.bpm.map { String(format: "%.2f", $0) } ?? "none"), waveform \(a.heavy != nil)")
        _ = await wait("the analysis on the deck", 60, { a.heavy != nil })
        let pos = a.clock().time
        log(String(format: "deck 1: %.2f BPM, key %@, waveform %d buckets, still playing %@ at %.1f s", a.grid?.bpm ?? 0,
                   a.track?.key ?? "?", a.heavy?.detail?.length ?? 0, a.playing ? "yes" : "no", pos))
        try? await Task.sleep(for: .seconds(3))
        log("stems while playing: held \(jobs.stemsHeld), current \(jobs.stemCurrent ?? "none"), deck stems \(a.stemsReady), queued \(jobs.waitsForStems(rel))")
        let tick = Date()
        jobs.stemsNow(rel)
        log(String(format: "stems now: main thread back after %.0f ms", Date().timeIntervalSince(tick) * 1000))
        _ = await wait("the stems on the deck (stems now)", 90, { a.stemsReady })
        log("deck 1: stems \(a.stemsReady), content \(a.content != nil), still playing \(a.playing)")
        a.togglePlay()
        deck(.b).togglePlay()
        try? FileManager.default.removeItem(at: dst)
        _ = await wait("the row to go", 30, { library.track(rel) == nil })
        for u in [cache.analysisURL(rel), cache.stemCurvesURL(rel), cache.stemAudioDir(rel)] { try? FileManager.default.removeItem(at: u) }
        if (try? FileManager.default.contentsOfDirectory(atPath: dst.deletingLastPathComponent().path))?.isEmpty == true {
            try? FileManager.default.removeItem(at: dst.deletingLastPathComponent())
        }
        log("done (test file and its caches removed)")
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=session-save / session-restore, PULSE_SESSION_FILE=<tmp>): a state saved
    /// by one run comes back in the next
    private func selfTestSession(save: Bool) async {
        func log(_ s: String) { FileHandle.standardError.write(("session: " + s + "\n").data(using: .utf8)!) }
        func describe() -> String {
            app_describe()
        }
        func app_describe() -> String {
            let parts = decks.map { d in
                String(format: "%@ @ %.1f s, tempo %+.3f, key lock %@, EQ low %+.2f, filter %+.2f, vol %.2f", d.track?.title ?? "—",
                       d.clock().time, d.tempoFader * d.pitchRange, d.keyLock ? "on" : "off", d.eqLow, d.filter, d.volume)
            }
            return parts.joined(separator: " | ") + String(format: " | xf %+.2f, zoom %.0f, played %d, skipped %d", crossfaderShown, zoom,
                                                           library.playedCount, mix.vetoed.count)
        }
        if save {
            let pool = library.tracks.filter { $0.light != nil }
            deck(.a).load(pool[3])
            deck(.b).load(pool[40])
            while deck(.a).loading || deck(.b).loading { try? await Task.sleep(for: .milliseconds(50)) }
            deck(.a).seek(to: 63.4)
            deck(.a).tempoFader = 0.25
            deck(.a).eqLow = -0.5
            deck(.b).filter = 0.3
            deck(.b).keyLock = false
            crossfader = 0.3
            zoom = 140
            library.markPlayed(pool[7].id)
            library.markPlayed(pool[8].id)
            mix.restoreSkips([pool[9].id])
            try? await Task.sleep(for: .milliseconds(300))
            session?.save(force: true)
            log("saved: " + describe())
        } else {
            let ok = await session?.restore() ?? false
            try? await Task.sleep(for: .milliseconds(500))
            log("restored \(ok): " + describe())
        }
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=upnext): Up next edited through its API (what drag and drop calls),
    /// logged, then the app quits
    private func selfTestUpNext() async {
        muteForSelfTest()
        mix.persistSettings = false
        func log(_ s: String) { FileHandle.standardError.write(("upnext: " + s + "\n").data(using: .utf8)!) }
        func rows() -> String {
            mix.queue.entries.prefix(7).map { e in
                let flag = e.pinned ? "📌" : e.bridge ? "🌉" : e.manual ? "✋" : "✨"
                let bpm = library.track(e.trackID)?.bpm.map { String(format: "%.0f", $0) } ?? "?"
                return "\(flag)\(bpm)[\(e.quality.rawValue)]"
            }.joined(separator: " ")
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(400)) }
        let pool = library.tracks.filter { ($0.bpm ?? 0) >= 120 && ($0.bpm ?? 0) <= 128 && $0.light != nil }
        guard pool.count > 4 else { return }
        // played marks: reset, then undo
        let marks = UndoManager()
        marks.groupsByEvent = false
        for t in pool.prefix(3) { library.markPlayed(t.id) }
        marks.beginUndoGrouping()
        library.setPlayed(false, undo: marks)
        marks.endUndoGrouping()
        let afterReset = library.playedCount
        marks.undo()
        log("played: 3 marked → reset \(afterReset) → ⌘Z \(library.playedCount)")
        library.setPlayed(false)
        let a = deck(.a)
        a.load(pool[0])
        while a.loading { try? await Task.sleep(for: .milliseconds(50)) }
        a.togglePlay()
        crossfader = -1
        for _ in 0..<50 where mix.queue.entries.count < 4 { try? await Task.sleep(for: .milliseconds(200)) }
        log("planner only (\(pool[0].bpm ?? 0) BPM playing): \(rows())")
        let undo = UndoManager()
        undo.groupsByEvent = false
        func edit(_ body: () -> Void) async {
            undo.beginUndoGrouping()
            body()
            undo.endUndoGrouping()
            await settle()
        }
        let inQueue = Set(mix.queue.entries.map(\.trackID))
        guard let far = library.tracks.first(where: { ($0.bpm ?? 0) >= 108 && ($0.bpm ?? 0) <= 113 && $0.light != nil && $0.style?.id == pool[0].style?.id }),
              let other = pool.first(where: { !inQueue.contains($0.id) && $0.id != pool[0].id }) else { log("no test tracks"); NSApp.terminate(nil); return }
        await edit { mix.place([far.id], at: 1, undo: undo) }
        log("+ \(far.bpm ?? 0) BPM placed 2nd: \(rows()) · picks \(mix.picks.count)")
        await edit { mix.playNext([other.id], undo: undo) }
        for _ in 0..<25 where deck(.b).track?.id != other.id { try? await Task.sleep(for: .milliseconds(200)) }
        await settle()
        log("play next \(other.title): free deck has it \(deck(.b).track?.id == other.id) · \(rows())")
        await edit { mix.removeFromUpNext([far.id], undo: undo) }
        log("removed the \(far.bpm ?? 0) BPM pick: \(rows()) · still listed \(mix.queue.entries.contains { $0.trackID == far.id })")
        undo.undo()
        await settle()
        log("⌘Z: back \(mix.queue.entries.contains { $0.trackID == far.id }) · \(rows())")
        undo.undo()
        await settle()
        log("⌘Z again (play next undone): picks \(mix.picks.count), first row \(library.track(mix.queue.entries.first?.trackID)?.title ?? "—")")
        if let hold = ProcessInfo.processInfo.environment["PULSE_SELFTEST_HOLD"].flatMap(Double.init) {
            undo.redo()
            try? await Task.sleep(for: .seconds(hold)) // a look at the panel
        }
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=tempo): what Auto-DJ picks after a 100 BPM track, and a track too far
    /// in tempo forced on the free deck (a cut at its own tempo), logged, then the app quits
    private func selfTestTempo() async {
        muteForSelfTest()
        mix.persistSettings = false
        func log(_ s: String) { FileHandle.standardError.write(("tempo: " + s + "\n").data(using: .utf8)!) }
        guard let ella = library.track("80s FR/France Gall - Ella, elle l'a.m4a"),
              let toM = library.track("80s International/a-ha - Take On Me.m4a") else { log("tracks missing"); return }
        let a = deck(.a), b = deck(.b)
        a.load(ella)
        while a.loading { try? await Task.sleep(for: .milliseconds(50)) }
        a.seek(to: max(0, (ella.light?.mix.outroStart ?? 200) - 40))
        a.togglePlay()
        crossfader = -1
        mix.styleMode = .same
        for _ in 0..<50 where mix.queue.entries.count < 3 { try? await Task.sleep(for: .milliseconds(200)) }
        let ups = mix.queue.entries.prefix(5).compactMap { library.track($0.trackID) }.map { "\($0.title) \(String(format: "%.0f", $0.bpm ?? 0))" }
        log("Up next after Ella (100 BPM): \(ups.joined(separator: " · "))")
        b.load(toM)
        while b.loading { try? await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<30 where mix.selected?.toTrackID != toM.id { try? await Task.sleep(for: .milliseconds(200)) }
        if let r = mix.selected { log("Take On Me forced: \(r.label ?? r.style.label), sync \(r.sync) · \(r.reasons.joined(separator: " · "))") }
        log("options: \(mix.candidates.map { "\($0.label ?? $0.style.label) (start \($0.startBarA), L\($0.lengthBars))" }.joined(separator: " | "))")
        if let hold = ProcessInfo.processInfo.environment["PULSE_SELFTEST_HOLD"].flatMap(Double.init) {
            try? await Task.sleep(for: .seconds(hold)) // a look at the panel
        }
        mix.moveOn()
        log(mix.status)
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 40 {
            try? await Task.sleep(for: .seconds(1))
            let st = engine.status(.b), tx = engine.transitionStatus()
            if st.playing == 1 {
                try? await Task.sleep(for: .seconds(2))
                let s2 = engine.status(.b)
                log(String(format: "Take On Me playing: ×%.3f, synced %d, transition %d, Ella playing %d", s2.rate, s2.synced, engine.transitionStatus().state, engine.status(.a).playing))
                break
            }
            _ = tx
        }
        NSApp.terminate(nil)
    }

    /// Self-tests are silent: master and headphones at zero in the engine (no setting saved)
    private func muteForSelfTest() {
        masterVolume = 0
        engine.setHeadphones(mix: 0, volume: 0)
    }

    /// Developer check (PULSE_SELFTEST=setup, with PULSE_IGNORE_SYSTEM_TOOLS=1, an empty PULSE_TOOLS_DIR and a scratch
    /// PULSE_MUSIC_ROOT): a Mac without ffmpeg. The assistant shows what's missing, an MP3 still loads, ffmpeg is
    /// installed (download, checksum, signature), then the library gets analysed. PULSE_SELFTEST_HOLD: pauses for
    /// screenshots (before the install, after the analysis)
    private func selfTestSetup() async {
        muteForSelfTest()
        func log(_ s: String) { FileHandle.standardError.write(("setup: " + s + "\n").data(using: .utf8)!) }
        let hold = ProcessInfo.processInfo.environment["PULSE_SELFTEST_HOLD"].flatMap(Double.init)
        let setup = Setup.shared
        setup.check()
        setup.shown = true
        try? await Task.sleep(for: .seconds(2))
        log("before: ffmpeg \(setup.ffmpegReady ? "ready" : "missing"), stems \(setup.stemsReady ? "ready" : "missing"), jobs: \(jobs.problem ?? "—"), \(library.tracks.count) tracks, \(library.tracks.filter { $0.light != nil }.count) analysed")
        if let mp3 = library.tracks.first(where: { $0.id.lowercased().hasSuffix(".mp3") }) {
            deck(.a).load(mp3)
            while deck(.a).loading { try? await Task.sleep(for: .milliseconds(50)) }
            log("MP3 without ffmpeg: \(deck(.a).loadError ?? "loaded (\(deck(.a).loadInfo))")")
        }
        if let hold { try? await Task.sleep(for: .seconds(hold)) }
        let t0 = Date()
        setup.installFFmpeg()
        var seen = ""
        while Date().timeIntervalSince(t0) < 180 {
            try? await Task.sleep(for: .milliseconds(200))
            if case .running(let what, let p) = setup.ffmpegJob, what != seen {
                seen = what
                log(String(format: "  %@ (%.0f %%)", what, (p ?? 0) * 100))
            }
            if case .failed(let why) = setup.ffmpegJob { log("FAILED: \(why)"); break }
            if setup.ffmpegReady { break }
        }
        log(String(format: "ffmpeg %@ in %.1f s: %@ (%@)", setup.ffmpegReady ? "installed" : "NOT installed", Date().timeIntervalSince(t0),
                   FFmpeg.path, setup.ffmpegSource ?? "—"))
        let t1 = Date()
        while Date().timeIntervalSince(t1) < 120, library.tracks.contains(where: { $0.light == nil }) { try? await Task.sleep(for: .seconds(1)) }
        log(String(format: "analysed %d of %d in %.0f s; jobs: %@", library.tracks.filter { $0.light != nil }.count, library.tracks.count,
                   Date().timeIntervalSince(t1), jobs.problem ?? "no problem"))
        for t in library.tracks { log("  \(t.title): \(t.bpm.map { String(format: "%.1f BPM", $0) } ?? "—"), \(t.key ?? "—")") }
        // PULSE_SELFTEST_STEMS=1 (with PULSE_STEMS_VENV): the stem separation installed from nothing, through the assistant
        if ProcessInfo.processInfo.environment["PULSE_SELFTEST_STEMS"] != nil {
            log("stems before: \(setup.stemsReady ? "ready" : "missing") (\(StemSeparator.venv.path))")
            let t2 = Date()
            setup.installStems()
            var step = ""
            while Date().timeIntervalSince(t2) < 600 {
                try? await Task.sleep(for: .milliseconds(200))
                if case .running(let what, let p) = setup.stemsJob, what != step {
                    step = what
                    log(String(format: "  %@ (%.0f %%)", what, (p ?? 0) * 100))
                }
                if case .failed(let why) = setup.stemsJob { log("FAILED: \(why)"); break }
                if case .idle = setup.stemsJob, setup.stemsReady { break }
            }
            log(String(format: "stems %@ in %.0f s", setup.stemsReady ? "installed" : "NOT installed", Date().timeIntervalSince(t2)))
        }
        if let hold { try? await Task.sleep(for: .seconds(hold)) }
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=ending): Night Fever → Get Down On It, a 16-bar vocal ride with "Mix now"
    /// 25 s before Night Fever ends (it used to outlive the track: the crossfader went back to the silent deck);
    /// the activity log's lines of the run are printed at the end
    private func selfTestEnding() async {
        muteForSelfTest()
        mix.persistSettings = false
        func log(_ s: String) { FileHandle.standardError.write(("ending: " + s + "\n").data(using: .utf8)!) }
        guard let nf = library.tracks.first(where: { $0.title == "Night Fever" }),
              let gd = library.tracks.first(where: { $0.title == "Get Down On It" }) else { log("tracks missing"); NSApp.terminate(nil); return }
        let a = deck(.a), b = deck(.b)
        a.load(nf)
        b.load(gd)
        while a.loading || b.loading { try? await Task.sleep(for: .milliseconds(50)) }
        for _ in 0..<100 where !(a.stemsReady && b.stemsReady) { try? await Task.sleep(for: .milliseconds(100)) }
        crossfader = -1
        a.seek(to: nf.duration - 27)
        a.togglePlay()
        try? await Task.sleep(for: .seconds(1))
        guard let A = a.mixTrack, let B = b.mixTrack, let cue = B.barAt(42) else { log("no grids"); NSApp.terminate(nil); return }
        mix.pick(TransitionRecipe(fromTrackID: A.id, toTrackID: B.id, startBarA: 0, cueBarB: Int(cue.rounded()), lengthBars: 16, swapBars: 8,
                                  style: .vocalRide))
        mix.mixNow()
        log("mix now at \(Activity.time(a.clock().time)) of \(Activity.time(nf.duration)): \(mix.status)")
        let t0 = Date()
        var lastX = crossfaderShown
        while Date().timeIntervalSince(t0) < 45 {
            try? await Task.sleep(for: .milliseconds(250))
            if abs(crossfaderShown - lastX) > 0.01 {
                log(String(format: "%.1f s: crossfader %+.2f → %+.2f", Date().timeIntervalSince(t0), lastX, crossfaderShown))
                lastX = crossfaderShown
            }
        }
        let sb = engine.status(.b)
        log(String(format: "after 45 s: deck 1 %@, deck 2 %@ at %@ ×%.4f %@, stems %.0f %.0f %.0f %.0f, crossfader %+.2f (engine %+.2f)",
                   a.isPlaying ? "playing" : "stopped", b.isPlaying ? "playing" : "stopped", Activity.time(sb.position), sb.rate,
                   sb.synced == 1 ? "synced" : "free", sb.stems.0, sb.stems.1, sb.stems.2, sb.stems.3, crossfaderShown, engine.masterStatus().crossfader))
        Activity.flush()
        if let text = try? String(contentsOf: Activity.currentFile, encoding: .utf8) {
            log("activity log (\(Activity.currentFile.path)):")
            for line in text.split(separator: "\n").suffix(60) { log("  " + line) }
        }
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=listen): quick listens in the (muted) headphones: the hook of one track,
    /// the intro of another, stopped; PULSE_SELFTEST_HOLD=<s>: deck 1 loaded and Up next's first track
    /// listened to, for a look at the buttons
    private func selfTestListen() async {
        muteForSelfTest()
        func log(_ s: String) { FileHandle.standardError.write(("listen: " + s + "\n").data(using: .utf8)!) }
        func ready() async { while listen.loading { try? await Task.sleep(for: .milliseconds(10)) } }
        let pool = library.tracks.filter { $0.light != nil }
        guard let one = pool.first(where: { $0.light?.sections.contains { $0.label == .peak } == true }), let two = pool.last(where: { $0.id != one.id }) else {
            log("no tracks")
            NSApp.terminate(nil)
            return
        }
        let peak = one.light?.sections.first { $0.label == .peak }.map { String(format: "%.1f", $0.start) } ?? "—"
        var t0 = Date()
        listen.toggle(one)
        await ready()
        log(String(format: "%@: hook from %.1f s (first peak %@ s), %.1f s long, ready in %.0f ms, gain %+.1f dB", one.title, listen.from, peak,
                   listen.length, Date().timeIntervalSince(t0) * 1000, HeadphoneListen.autoGainDb(one)))
        try? await Task.sleep(for: .seconds(1.5))
        var m = engine.masterStatus()
        log(String(format: "after 1.5 s: engine playing %d at %.2f s, progress %.2f, listening to it %@", m.previewPlaying, m.previewPosition,
                   listen.progress, listen.isListening(one.id) ? "yes" : "no"))
        t0 = Date()
        listen.toggle(two, part: .intro)
        await ready()
        try? await Task.sleep(for: .seconds(0.5))
        m = engine.masterStatus()
        log(String(format: "%@: intro from %.1f s in %.0f ms; engine playing %d at %.2f s; the first one still listed %@", two.title, listen.from,
                   Date().timeIntervalSince(t0) * 1000 - 500, m.previewPlaying, m.previewPosition, listen.isListening(one.id) ? "yes" : "no"))
        listen.toggle(two, part: .intro)
        try? await Task.sleep(for: .seconds(0.3))
        log("clicked again: listening \(listen.trackID ?? "nothing"), engine playing \(engine.masterStatus().previewPlaying)")
        if let hold = ProcessInfo.processInfo.environment["PULSE_SELFTEST_HOLD"].flatMap(Double.init) {
            deck(.a).load(one)
            for _ in 0..<50 where mix.queue.entries.isEmpty { try? await Task.sleep(for: .milliseconds(200)) }
            if let next = mix.queue.entries.first.flatMap({ library.track($0.trackID) }) {
                listen.toggle(next)
                log("listening to Up next's first track: \(next.title)")
            }
            try? await Task.sleep(for: .seconds(hold))
        }
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=preview): a planned transition rendered and played on the (muted)
    /// headphone bus, its playhead followed, then the app quits
    private func selfTestPreview() async {
        muteForSelfTest()
        func log(_ s: String) { FileHandle.standardError.write(("preview: " + s + "\n").data(using: .utf8)!) }
        let pool = library.tracks.filter { ($0.bpm ?? 0) >= 118 && ($0.bpm ?? 0) <= 130 && $0.hasStems && $0.light?.mix != nil }
        guard pool.count >= 2 else { return }
        let a = deck(.a), b = deck(.b)
        a.load(pool[0])
        b.load(pool[1])
        while a.loading || b.loading { try? await Task.sleep(for: .milliseconds(50)) }
        a.togglePlay()
        crossfader = -1
        var t = Date()
        while mix.selected == nil, Date().timeIntervalSince(t) < 10 { try? await Task.sleep(for: .milliseconds(100)) }
        guard let r = mix.selected else { log("no transition planned"); NSApp.terminate(nil); return }
        log("\(r.style.rawValue) \(r.lengthBars) bars at bar \(r.startBarA), stems \(mix.stemsReady)")
        t = Date()
        mix.startPreview()
        while mix.preview == .rendering { try? await Task.sleep(for: .milliseconds(50)) }
        log(String(format: "rendered in %.2f s → %@", Date().timeIntervalSince(t), "\(mix.preview)"))
        for _ in 0..<6 {
            try? await Task.sleep(for: .seconds(1))
            let m = engine.masterStatus()
            log(String(format: "clip %.1f s, playing %d, bars %@, deck 1 at %.1f s (playing %@), xf %+.2f", m.previewPosition, m.previewPlaying,
                       mix.previewBars.map { String(format: "%+.2f", $0) } ?? "—", a.clock().time, a.playing ? "yes" : "no", m.crossfader))
        }
        mix.stopPreview()
        log("stopped: \(mix.preview), engine playing \(engine.masterStatus().previewPlaying)")
        NSApp.terminate(nil)
    }

    /// Developer check (PULSE_SELFTEST=1): two decks playing synced with the master volume at zero
    private func selfTest() async {
        muteForSelfTest()
        let pool = library.tracks.filter { ($0.bpm ?? 0) >= 120 && ($0.bpm ?? 0) <= 128 && $0.hasStems }
        guard pool.count >= 2 else { return }
        let a = deck(.a), b = deck(.b)
        a.load(pool[0])
        b.load(pool[pool.count / 2])
        while a.loading || b.loading { try? await Task.sleep(for: .milliseconds(50)) }
        a.togglePlay()
        crossfader = 0
        try? await Task.sleep(for: .seconds(1))
        b.keyLock = true
        b.setSync(true)
        b.togglePlay()
        notice = "Self-test: \(pool[0].bpm ?? 0) + \(pool[pool.count / 2].bpm ?? 0) BPM, muted"
        // PULSE_SELFTEST=log: the mixer state every second for 25 s, then quit (MIDI checks)
        guard ProcessInfo.processInfo.environment["PULSE_SELFTEST"] == "log" else { return }
        for k in 0..<25 {
            try? await Task.sleep(for: .seconds(1))
            FileHandle.standardError.write(String(format: "state %2d: xf %+.2f · deck 1 %@ · deck 2 %@ · midi %@ · last %@\n", k,
                                                  engine.masterStatus().crossfader, a.playing ? "▶" : "■", b.playing ? "▶" : "■",
                                                  midi.devices.joined(separator: ","), midi.activity.map { "\($0.message.type.rawValue) \($0.message.number)=\($0.message.value) → \($0.action?.id ?? "unmapped")" } ?? "—").data(using: .utf8)!)
        }
        NSApp.terminate(nil)
    }

    /// Engine state for views that don't animate continuously
    private func tick() {
        for d in deckModels { d.tick() }
        mixController?.tick()
        libraryJobs?.tick()
        mixRecorder?.tick()
        headphoneListen?.tick()
        if sessionReady && !selfTesting { session?.save() }
        if autoFading, engine.masterStatus().autoFading == 0 {
            autoFading = false
            crossfaderShown = Double(engine.masterStatus().crossfader)
        }
    }

    /// Crossfader position as last set by hand or reached by an auto fade
    private(set) var crossfaderShown: Double = -1

    @ObservationIgnored private var sessionReady = false

    func shutdown() {
        Activity.log("APP", "quit")
        Activity.flush()
        if sessionReady && !selfTesting { session?.save(force: true) }
        mixRecorder?.stopNow()
        ticker?.invalidate()
        libraryJobs?.stop()
        midiController?.stop()
        edits.saveNow()
        router.stop()
    }

    private func applyHeadphones() {
        engine.setHeadphones(mix: Float(headphoneMix), volume: Float(headphoneVolume))
        UserDefaults.standard.set(headphoneMix, forKey: "audio.hpMix")
        UserDefaults.standard.set(headphoneVolume, forKey: "audio.hpVolume")
    }

    // MARK: library actions

    /// Double-click: deck 1 if empty, else deck 2 if empty, else the deck that doesn't hold it
    func smartLoad(_ t: LibraryTrack) {
        if deck(.a).track == nil { return deck(.a).load(t) }
        if deck(.b).track == nil { return deck(.b).load(t) }
        if deck(.a).track?.id == t.id { return deck(.b).load(t) }
        if deck(.b).track?.id == t.id { return deck(.a).load(t) }
        // the deck that isn't playing (or not on air)
        if !deck(.b).isPlaying { return deck(.b).load(t) }
        if !deck(.a).isPlaying { return deck(.a).load(t) }
    }

    /// A first track for deck 1: 118–132 BPM with mix points, like the web app
    private func starterTrack() -> LibraryTrack? {
        let candidates = library.tracks.filter { t in
            guard let b = t.bpm, let l = t.light else { return false }
            return b >= 118 && b <= 132 && l.mix.mixIn >= 0
        }
        return candidates.randomElement()
    }

    // MARK: mixer actions

    func autoFade(to d: DeckID) {
        Activity.log("MIXER", "auto fade to deck \(d == .a ? 1 : 2) over \(Int(fadeSeconds)) s")
        engine.autoFade(to: d == .a ? -1 : 1, seconds: fadeSeconds)
        autoFading = true
    }

    func nudgeCrossfader(_ delta: Double) {
        crossfader = min(1, max(-1, Double(engine.masterStatus().crossfader) + delta))
    }

    func cycleFadeSeconds() { fadeSeconds = fadeSeconds == 4 ? 8 : fadeSeconds == 8 ? 16 : 4 }

    func cycleCurve() {
        curve = curve == .smooth ? .linear : curve == .linear ? .cut : .smooth
    }

    // MARK: web edits

    /// Imports `pulse-edits.json` (exported from the web app) when a newer one is found
    private func importWebEditsIfPresent() {
        guard library.loaded else { return }
        let candidates = [cache.pulseDir.appendingPathComponent("pulse-edits.json"),
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/pulse-edits.json")]
        let last = UserDefaults.standard.double(forKey: "webEditsImportedAt")
        for url in candidates {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let date = attrs[.modificationDate] as? Date, date.timeIntervalSince1970 > last else { continue }
            let n = edits.importWebExport(url, files: library.tracks.map(\.file))
            UserDefaults.standard.set(date.timeIntervalSince1970, forKey: "webEditsImportedAt")
            notice = "Imported web app edits for \(n) tracks"
            for t in library.tracks { if let e = edits.edits(for: t.file), let g = t.grid { library.setGrid(t.id, e.apply(to: g)) } }
            return
        }
    }

    // MARK: music folder

    static func findMusicRoot() -> URL? {
        let fm = FileManager.default
        // tests on a scratch library (nothing saved)
        if let root = ProcessInfo.processInfo.environment["PULSE_MUSIC_ROOT"] { return URL(fileURLWithPath: root) }
        if let saved = UserDefaults.standard.string(forKey: "musicFolder"), fm.fileExists(atPath: saved) {
            return URL(fileURLWithPath: saved)
        }
        var dir = Bundle.main.bundleURL
        for _ in 0..<8 {
            let m = dir.appendingPathComponent("music")
            if fm.fileExists(atPath: m.appendingPathComponent(".pulse").path) { return m }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    static func chooseMusicFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use This Folder"
        panel.message = "Choose the folder with your music (one subfolder per crate: House, Disco, 80s…)"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        UserDefaults.standard.set(url.path, forKey: "musicFolder")
        return url
    }
}
