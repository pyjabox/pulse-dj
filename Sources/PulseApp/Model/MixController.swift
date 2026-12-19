import Foundation
import Observation
import PulseAudio
import PulseCore
import PulseDSP

/// Where the selected transition sits on both tracks (seconds, track time), for the waveforms
struct MixMarks: Equatable {
    var outDeck: DeckID
    var start: Double
    var swap: Double?
    var end: Double
    var inDeck: DeckID
    var cue: Double
    var cueEnd: Double
}

/// Transitions, suggestions, the Up next queue and Auto-DJ (the web app's App.tsx driver, on the native
/// planners; transitions themselves run inside the engine).
@MainActor
@Observable
final class MixController {
    @ObservationIgnored unowned let app: AppModel

    var autoDJ = false {
        didSet {
            if persistSettings { UserDefaults.standard.set(autoDJ, forKey: "mix.autoDJ") }
            if autoDJ != oldValue { Activity.log("MIX", "Auto-DJ \(autoDJ ? "on" : "off")") }
        }
    }
    /// How transitions are planned: from the styles, or the DJ's choice (club / party / whole songs)
    var mode: MixMode = MixMode(rawValue: UserDefaults.standard.string(forKey: "mix.mode") ?? "") ?? .auto {
        didSet {
            if persistSettings { UserDefaults.standard.set(mode.rawValue, forKey: "mix.mode") }
            if mode != oldValue { Activity.log("MIX", "mode \(mode.label)") }
            invalidate()
        }
    }
    /// Pulse's rules (the web app's are kept for `pulse-lab golden`)
    var rules: PlannerRules { .pulse(mode) }
    /// The DJ's transitions per pair, and the log of what happened to the planner's proposals
    @ObservationIgnored lazy var memory = TransitionMemory(cache: app.cache)
    /// The pair is too far apart in tempo to beat-match: cuts and echo-outs only
    private(set) var tempoJumpPair = false
    /// Off for developer self-tests (they must not change your settings)
    @ObservationIgnored var persistSettings = true
    var styleMode: StyleMode = .close {
        didSet {
            UserDefaults.standard.set(styleMode.rawValue, forKey: "mix.styleMode")
            replanQueue = true
            invalidate()
        }
    }

    private(set) var candidates: [TransitionRecipe] = []
    /// Edited by hand: wins over the planner until the tracks change
    private(set) var manual: TransitionRecipe?
    private(set) var autoPick: TransitionRecipe? {
        didSet { if let p = autoPick, !p.same(as: oldValue) { Activity.log("PLAN", "planner's choice: \(describe(p))") } }
    }
    private(set) var suggestions: [SuggestedTrack] = []
    var suggestOffset = 0 { didSet { invalidate() } }
    private(set) var queue: QueueState = .empty
    private(set) var vetoed: Set<String> = []

    // transition in the engine
    private(set) var txState: Int32 = 0
    private(set) var txBars: Double = 0
    private(set) var txOutgoing: DeckID = .a
    private(set) var running: TransitionRecipe?
    private(set) var marks: MixMarks?

    // headphone preview of the selected transition
    enum PreviewState: Equatable {
        case idle, rendering, playing
        case failed(String)
    }

    private(set) var preview: PreviewState = .idle
    @ObservationIgnored private var previewClip: TransitionPreview?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewStarted = Date.distantPast
    @ObservationIgnored private var previewKey = ""
    /// Last line of news ("Transition done", "Back to manual"…)
    var status = "" { didSet { if !status.isEmpty && status != oldValue { Activity.log("MIX", status) } } }

    @ObservationIgnored private var lastSerial: UInt32 = 0
    @ObservationIgnored private var candidateKey = ""
    @ObservationIgnored private var suggestKey = ""
    @ObservationIgnored private var queueKey = ""
    @ObservationIgnored private var replanQueue = false
    @ObservationIgnored private var busyUntil = Date.distantPast
    /// "Move on" asked for: the next track comes in on the next phrase, in a short blend (until then)
    private(set) var moveOnUntil: Date?
    var moveOnPending: Bool { moveOnUntil.map { Date() < $0 } ?? false }

    init(app: AppModel) {
        self.app = app
        autoDJ = UserDefaults.standard.bool(forKey: "mix.autoDJ")
        if let m = UserDefaults.standard.string(forKey: "mix.styleMode").flatMap(StyleMode.init(rawValue:)) { styleMode = m }
    }

    var transitionActive: Bool { txState == Int32(PULSE_TX_ARMED) || txState == Int32(PULSE_TX_RUNNING) }

    // MARK: decks

    /// The deck on air: the transition's outgoing deck, else the one playing alone, else the crossfader side
    var outgoing: DeckModel {
        if transitionActive { return app.deck(txOutgoing) }
        let a = app.deck(.a), b = app.deck(.b)
        if a.playing && !b.playing { return a }
        if b.playing && !a.playing { return b }
        return app.crossfaderShown <= 0 ? a : b
    }

    var incoming: DeckModel { app.deck(outgoing.id.other) }

    /// The transition shown / armed: hand-edited if it still fits the decks, else the planner's pick
    var selected: TransitionRecipe? {
        if transitionActive, let running { return running }
        guard let o = outgoing.track, let i = incoming.track else { return nil }
        if let m = manual, m.fromTrackID == o.id, m.toTrackID == i.id { return m }
        return autoPick
    }

    var stemsReady: Bool { outgoing.stemsReady && incoming.stemsReady }

    /// The free deck's track was already played this session
    var incomingPlayed: Bool { incoming.track.flatMap { app.library.track($0.id)?.played } ?? false }

    func invalidate() {
        candidateKey = ""
        suggestKey = ""
        queueKey = ""
    }

    // MARK: tick (10 Hz)

    func tick() {
        pollTransition()
        previewStep()
        updateCandidates()
        updateMarks()
        updateSuggestions()
        updateQueue()
        moveOnStep()
        autoDJStep()
    }

    private func pollTransition() {
        let st = app.engine.transitionStatus()
        let was = txState
        txState = st.state
        txBars = st.bars
        txOutgoing = st.transition.outgoing == 0 ? .a : .b
        if transitionActive {
            for d in app.decks { d.mirrorMixer() }
        }
        if st.state == Int32(PULSE_TX_RUNNING), Date().timeIntervalSince(lastSnapshot) >= 1 {
            lastSnapshot = Date()
            Activity.log("TX", snapshot(st))
        }
        guard st.serial == lastSerial, was != st.state else { return }
        logTransition(st, from: was)
        if st.state == Int32(PULSE_TX_DONE) {
            for d in app.decks { d.mirrorMixer() }
            app.mirrorCrossfader("left by the transition")
            if let r = running {
                app.library.markPlayed(r.toTrackID)
                memory.log("played", r)
            }
            status = "Transition done — \(running.flatMap { app.library.track($0.toTrackID)?.title } ?? outgoing.track?.title ?? "")"
            running = nil
            manual = nil
            invalidate()
        } else if st.state == Int32(PULSE_TX_CANCELLED) {
            for d in app.decks { d.mirrorMixer() }
            app.mirrorCrossfader("left by the cancelled transition")
            if quietCancel { // re-planned for another next track: nothing for the DJ to take over
                quietCancel = false
                running = nil
                invalidate()
                return
            }
            if let r = running { memory.log("cancelled", r) }
            let muted = app.decks.filter { $0.stemsReady && $0.stemGains.contains { $0 < 0.5 } }.map { $0.id == .a ? "1" : "2" }
            status = "Back to manual: the mixer stays where it was"
                + (muted.isEmpty ? "" : " · deck \(muted.joined(separator: " & ")) stems muted: ALL ON brings them back")
            running = nil
            invalidate()
        }
    }

    /// A hand on a control of a deck taking part in the transition hands the mixer back
    func userTouched(_ deck: DeckID?) {
        guard transitionActive else { return }
        if txState == Int32(PULSE_TX_ARMED) { return } // nothing moves yet
        Activity.log("TX", "a hand on \(deck.map { "deck \($0 == .a ? 1 : 2)'s controls" } ?? "the crossfader"): the mixer is handed back")
        app.engine.cancelTransition()
    }

    @ObservationIgnored private var lastSnapshot = Date.distantPast

    /// Both decks and the mixer, one line (every second while a transition runs, and when it ends)
    private func snapshot(_ st: PulseTransitionStatus) -> String {
        func deck(_ d: DeckModel) -> String {
            let s = app.engine.status(d.id)
            return String(format: "%@ %@ ×%.4f%@ stems D%.1f B%.1f M%.1f V%.1f EQ %+.1f/%+.1f/%+.1f F%+.1f", d.id == .a ? "1" : "2",
                          s.playing == 1 ? Activity.time(s.position) : "stopped", s.rate, s.synced == 1 ? " sync" : "",
                          s.stems.0, s.stems.1, s.stems.2, s.stems.3, s.eq.0, s.eq.1, s.eq.2, s.eq.3)
        }
        return String(format: "bar %.2f/%.0f · ", st.bars, st.transition.lengthBars) + deck(app.deck(.a)) + " · " + deck(app.deck(.b))
            + { m in String(format: " · crossfader %+.2f (shown %+.2f)", m.crossfader, m.crossfaderShown) }(app.engine.masterStatus())
    }

    private func logTransition(_ st: PulseTransitionStatus, from was: Int32) {
        let reasons: [Int32: String] = [
            Int32(PULSE_TX_END_FINISHED): "finished",
            Int32(PULSE_TX_END_CANCELLED): "cancelled by the app (a hand on a control, Stop, or re-planned)",
            Int32(PULSE_TX_END_OUTGOING_STOPPED): "the outgoing deck was stopped",
            Int32(PULSE_TX_END_TRACK_CHANGED): "a deck changed track",
            Int32(PULSE_TX_END_OUTGOING_ENDED): "the outgoing track ran out: the incoming one took the air",
        ]
        switch st.state {
        case Int32(PULSE_TX_RUNNING):
            let i = app.engine.status(st.transition.outgoing == 0 ? .b : .a)
            Activity.log("TX", String(format: "running: deck %d in at %@, ×%.4f%@", st.transition.outgoing == 0 ? 2 : 1, Activity.time(i.position),
                                      i.rate, i.synced == 1 ? " synced" : " at its own tempo"))
        case Int32(PULSE_TX_DONE):
            Activity.log("TX", "done: " + (reasons[st.endReason] ?? "finished") + " · " + snapshot(st))
        case Int32(PULSE_TX_CANCELLED):
            Activity.log("TX", "stopped: " + (reasons[st.endReason] ?? "cancelled") + " · " + snapshot(st))
        default:
            break
        }
    }

    // MARK: planning

    private func updateCandidates() {
        let o = outgoing, i = incoming
        // a track played earlier still gets its transitions when you keep it on the deck (only Auto-DJ
        // replaces it with the next one of Up next)
        guard let A = o.mixTrack, let B = i.mixTrack else {
            if !candidates.isEmpty { candidates = [] }
            autoPick = nil
            candidateKey = ""
            return
        }
        let now = o.clock().time
        let key = "\(A.id)|\(B.id)|\(Int(now / 2))|\(o.content != nil)|\(i.content != nil)|\(stemsReady)|\(o.revision)|\(i.revision)"
        guard key != candidateKey, !transitionActive else { return }
        candidateKey = key
        let playing = o.effectiveBpm() ?? A.bpm
        let jump = playing.flatMap { p in B.bpm.map { abs(TempoMatch.change(from: p, to: $0)) > TempoMatch.reach } } ?? false
        // the DJ's own transition for this pair comes back (scored with today's data), if it's still ahead and
        // still playable (a beat-matched one needs tempos within reach)
        if manual.map({ $0.fromTrackID != A.id || $0.toTrackID != B.id }) ?? true, var mine = memory.recipe(from: A.id, to: B.id),
           Double(mine.startBarA) >= (A.barAt(now) ?? 0) + 2, !(jump && mine.sync) {
            mine = rescored(mine)
            mine.auto = false
            mine.label = "Your transition"
            manual = mine
        }
        // too far apart in tempo to beat-match (the incoming track would play way off its tempo): cuts, echo-outs
        if jump, let playing, let bpm = B.bpm {
            tempoJumpPair = true
            let jumps = TransitionCandidates.tempoJump(from: A, to: B, nowA: now, playingBpm: playing,
                                                       change: TempoMatch.change(from: playing, to: bpm), contentB: i.content, rules: rules)
            candidates = jumps
            autoPick = jumps.first
            return
        }
        tempoJumpPair = false
        let list = TransitionCandidates.plan(from: A, to: B, nowA: now, contentA: o.content, contentB: i.content, stems: stemsReady, rules: rules)
        candidates = list
        // automatic pick with hysteresis: keep the current option unless a clearly better one appears
        let best = list.first
        let kept = autoPick.flatMap { prev in list.first { $0.same(as: prev) } }
        autoPick = kept.flatMap { k in best.map { (k.score ?? 0) >= ($0.score ?? 0) - 6 ? k : $0 } } ?? best
    }

    private func updateMarks() {
        var m: MixMarks?
        if let r = selected, let A = outgoing.mixTrack, let B = incoming.mixTrack,
           let start = A.timeAtBar(Double(r.startBarA)), let end = A.timeAtBar(Double(r.startBarA + r.lengthBars)),
           let cue = B.timeAtBar(Double(r.cueBarB)), let cueEnd = B.timeAtBar(Double(r.cueBarB + r.lengthBars)) {
            let swap = r.style == .cut || r.swapBars <= 0 || r.swapBars >= r.lengthBars ? nil : A.timeAtBar(Double(r.startBarA + r.swapBars))
            m = MixMarks(outDeck: outgoing.id, start: start, swap: swap, end: min(end, A.duration), inDeck: incoming.id,
                         cue: max(0, cue), cueEnd: min(cueEnd, B.duration))
        }
        if m != marks { marks = m }
    }

    private func updateSuggestions() {
        let o = outgoing
        guard let src = o.mixTrack ?? incoming.mixTrack else {
            if !suggestions.isEmpty { suggestions = [] }
            return
        }
        let bpm = o.effectiveBpm().map { ($0 * 2).rounded() / 2 }
        let t = Int(o.clock().time / 15)
        let key = "\(src.id)|\(bpm ?? 0)|\(t)|\(app.library.playedCount)|\(styleMode)|\(suggestOffset)|\(app.deck(.a).track?.id ?? "")|\(app.deck(.b).track?.id ?? "")|\(app.library.tracks.count)"
        guard key != suggestKey else { return }
        suggestKey = key
        let exclude = Set([app.deck(.a).track?.id, app.deck(.b).track?.id].compactMap { $0 })
        suggestions = Suggestions.next(tracks: app.library.mixTracks, source: src, effectiveSourceBpm: bpm, exclude: exclude,
                                       profiles: app.library.profiles, sourceTime: Double(t * 15), styleMode: styleMode,
                                       limit: 6, offset: suggestOffset)
    }

    private func updateQueue() {
        let o = outgoing, i = incoming
        guard let anchor = o.mixTrack ?? i.mixTrack else {
            if queue != .empty { queue = .empty }
            return
        }
        let head = i.mixTrack.flatMap { h in h.id != anchor.id && !(app.library.track(h.id)?.played ?? false) ? h : nil }
        let decks = [app.deck(.a).track?.id, app.deck(.b).track?.id].compactMap { $0 }
        // the DJ's picks leave the list once played or on air
        let live = picks.filter { id in id != anchor.id && !(app.library.track(id)?.played ?? true) }
        if live != picks { picks = live }
        let key = "\(anchor.id)|\(head?.id ?? "")|\(decks)|\(styleMode)|\(app.library.playedCount)|\(vetoed.count)|\(app.library.tracks.count)|\(replanQueue)|\(picks)|\(noBridge.count)"
        guard key != queueKey else { return }
        queueKey = key
        let replan = replanQueue
        replanQueue = false
        let next = picks.isEmpty
            ? AutoDJQueue.update(prev: queue, anchor: anchor, anchorBpm: o.effectiveBpm() ?? anchor.bpm, head: head,
                                 deckTrackIDs: decks, vetoed: vetoed, replan: replan, tracks: app.library.mixTracks,
                                 profiles: app.library.profiles, styleMode: styleMode, maxTempoChange: TempoMatch.reach)
            : AutoDJQueue.update(prev: queue, anchor: anchor, anchorBpm: o.effectiveBpm() ?? anchor.bpm, head: head,
                                 deckTrackIDs: decks, vetoed: vetoed, picks: picks, noBridge: noBridge, tracks: app.library.mixTracks,
                                 profiles: app.library.profiles, styleMode: styleMode, maxTempoChange: TempoMatch.reach)
        if next != queue { queue = next }
    }

    // MARK: Up next, edited by the DJ

    /// Tracks placed by the DJ, in order (the planner keeps them and fills around them)
    private(set) var picks: [String] = []
    @ObservationIgnored private var noBridge: Set<String> = []
    /// What is being dragged from Pulse (library, Up next): fit previews before the drop
    @ObservationIgnored var dragging: [String] = []
    @ObservationIgnored private var quietCancel = false

    struct QueueSnapshot {
        var picks: [String]
        var vetoed: Set<String>
        var noBridge: Set<String>
    }

    private func snapshot() -> QueueSnapshot { QueueSnapshot(picks: picks, vetoed: vetoed, noBridge: noBridge) }

    private func restore(_ s: QueueSnapshot) {
        picks = s.picks
        vetoed = s.vetoed
        noBridge = s.noBridge
        queueKey = ""
    }

    /// Edit ▸ Undo / Redo for Up next changes
    private func registerUndo(_ undo: UndoManager?, _ name: String, back: QueueSnapshot) {
        guard let undo else { return }
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                let forward = target.snapshot()
                target.restore(back)
                target.registerUndo(undo, name, back: forward)
            }
        }
        undo.setActionName(name)
    }

    /// Puts `ids` at row `index` of Up next as shown (0 = next). The rows above become part of the DJ's
    /// plan too; the free deck follows row 1.
    func place(_ ids: [String], at index: Int, undo: UndoManager? = nil) {
        let ids = ids.filter { app.library.track($0) != nil }
        guard !ids.isEmpty else { return }
        Activity.log("UP NEXT", "\(titles(ids)) placed at row \(index + 1)")
        let before = snapshot()
        let shown = queue.entries.map(\.trackID)
        let pinned = Set(queue.entries.filter(\.pinned).map(\.trackID)).union(picks)
        var rows = shown.filter { !ids.contains($0) }
        let at = min(rows.count, max(0, index - shown.prefix(max(0, index)).filter { ids.contains($0) }.count))
        rows.insert(contentsOf: ids, at: at)
        let lastPlaced = at + ids.count - 1
        picks = rows.enumerated().filter { $0.offset <= lastPlaced || pinned.contains($0.element) }.map(\.element)
        vetoed.subtract(ids)
        queueKey = ""
        if let first = rows.first { follow(first) }
        registerUndo(undo, ids.count > 1 ? "Move \(ids.count) Tracks" : "Move Track", back: before)
    }

    func playNext(_ ids: [String], undo: UndoManager? = nil) { place(ids, at: 0, undo: undo) }

    /// After the DJ's own picks (before the planner's suggestions)
    func addToUpNext(_ ids: [String], undo: UndoManager? = nil) {
        let lastMine = queue.entries.lastIndex { $0.pinned || $0.manual }.map { $0 + 1 } ?? min(1, queue.entries.count)
        place(ids, at: lastMine, undo: undo)
    }

    /// Out of Up next (and not suggested again this session); a removed bridge leaves that join alone
    func removeFromUpNext(_ ids: [String], undo: UndoManager? = nil) {
        guard !ids.isEmpty else { return }
        Activity.log("UP NEXT", "removed \(titles(ids))")
        memory.log("skipped", nil, ["tracks": ids, "after": outgoing.track?.id ?? ""])
        let before = snapshot()
        let shown = queue.entries
        for (i, e) in shown.enumerated() where ids.contains(e.trackID) && e.bridge {
            let prev = i > 0 ? shown[i - 1].trackID : outgoing.track?.id
            if let prev, i + 1 < shown.count { noBridge.insert("\(prev)>\(shown[i + 1].trackID)") }
        }
        vetoed.formUnion(ids)
        picks.removeAll { ids.contains($0) }
        queueKey = ""
        if let head = shown.first?.trackID, ids.contains(head), let next = shown.first(where: { !ids.contains($0.trackID) }) {
            follow(next.trackID)
        }
        registerUndo(undo, ids.count > 1 ? "Remove \(ids.count) Tracks" : "Remove Track", back: before)
    }

    /// The free deck takes row 1 when it changes (not while it plays or a transition runs; an armed one is
    /// planned again for the new track)
    private func follow(_ id: String) {
        let i = incoming
        guard id != i.track?.id, !i.playing, txState != Int32(PULSE_TX_RUNNING), let t = app.library.track(id) else { return }
        if txState == Int32(PULSE_TX_ARMED) {
            quietCancel = true
            app.engine.cancelTransition()
            running = nil
        }
        manual = nil
        i.load(t)
        status = "Next: \(t.title)"
        busyUntil = Date().addingTimeInterval(0.6)
    }

    /// How dragged tracks would fit at row `index`: after the row above, and before the row below
    func fit(_ ids: [String], at index: Int) -> (after: QueueEntry?, before: QueueEntry?) {
        guard let first = ids.first.flatMap({ app.library.track($0) }), let last = ids.last.flatMap({ app.library.track($0) }) else { return (nil, nil) }
        let lib = app.library
        let rows = queue.entries.map(\.trackID).filter { !ids.contains($0) }
        let prevID = index > 0 && !rows.isEmpty ? rows[min(index, rows.count) - 1] : outgoing.track?.id
        let nextID = index < rows.count ? rows[index] : nil
        let prev = prevID.flatMap { lib.track($0) }.map(lib.mixTrack)
        let next = nextID.flatMap { lib.track($0) }.map(lib.mixTrack)
        let after = prev.map { AutoDJQueue.join(from: $0, bpm: $0.bpm, to: lib.mixTrack(first), profiles: lib.profiles, styleMode: styleMode) }
        let before = next.map { AutoDJQueue.join(from: lib.mixTrack(last), bpm: last.bpm, to: $0, profiles: lib.profiles, styleMode: styleMode) }
        return (after, before)
    }

    private func titles(_ ids: [String]) -> String {
        ids.map { "\"\(app.library.track($0)?.title ?? $0)\"" }.joined(separator: ", ")
    }

    func clearPicks(undo: UndoManager? = nil) {
        Activity.log("UP NEXT", "picks cleared")
        let before = snapshot()
        picks = []
        noBridge = []
        replanQueue = true
        queueKey = ""
        registerUndo(undo, "Clear My Picks", back: before)
    }

    /// The DJ's picks of the session being resumed
    func restorePicks(_ ids: [String]) {
        picks = ids.filter { app.library.track($0) != nil }
        queueKey = ""
    }

    func skip(_ index: Int, undo: UndoManager? = nil) {
        guard index < queue.entries.count else { return }
        removeFromUpNext([queue.entries[index].trackID], undo: undo)
    }

    /// Skips of the session being resumed
    func restoreSkips(_ ids: [String]) {
        vetoed.formUnion(ids)
        replanQueue = true
        queueKey = ""
    }

    func resetSkips() {
        vetoed.removeAll()
        replanQueue = true
        queueKey = ""
    }

    /// When each queued track comes in: the planned start, then each track's intro-to-outro time
    func queueETAs() -> [Double] {
        let o = outgoing
        guard let anchor = o.mixTrack else { return [] }
        let rate = max(0.5, o.tempoRate)
        let handover = selected.flatMap { r in anchor.timeAtBar(Double(r.startBarA)) } ?? anchor.mix?.outroStart ?? anchor.duration * 0.85
        var t = max(0, (handover - o.clock().time) / rate)
        var out: [Double] = []
        for e in queue.entries {
            out.append(t)
            if let tr = app.library.track(e.trackID) { t += AutoDJQueue.mixPlaySeconds(app.library.mixTrack(tr)) }
        }
        return out
    }

    // MARK: editing (any edit makes the transition yours: "Custom")

    /// Any edit makes the transition the DJ's: still scored (its warnings stay), and remembered for the pair
    func edit(_ change: (inout TransitionRecipe) -> Void) {
        guard var r = selected, !transitionActive else { return }
        change(&r)
        r.auto = false
        r.score = nil
        r.reasons = []
        r.warnings = []
        r = rescored(r)
        r.label = "Custom"
        manual = r
        memory.remember(r)
        memory.log("edited", r)
        Activity.log("MIX", "edited: \(describe(r))")
    }

    /// Score, reasons and warnings of a recipe for the decks as they are (Pulse's rules)
    private func rescored(_ r: TransitionRecipe) -> TransitionRecipe {
        guard let A = outgoing.mixTrack, let B = incoming.mixTrack, A.id == r.fromTrackID, B.id == r.toTrackID else { return r }
        return TransitionCandidates.rescore(r, from: A, to: B, nowA: outgoing.clock().time, contentA: outgoing.content,
                                            contentB: incoming.content, rules: rules)
    }

    /// "Vocal ride 1 → 2 · 3:12 → from 0:42 · 16 bars · swap 3:29 · synced · score 91 (Night Fever → Get Down On It)"
    func describe(_ r: TransitionRecipe) -> String {
        let lib = app.library
        let names = "\(lib.track(r.fromTrackID)?.title ?? r.fromTrackID) → \(lib.track(r.toTrackID)?.title ?? r.toTrackID)"
        var where_ = "start bar \(r.startBarA), cue bar \(r.cueBarB), \(r.lengthBars) bars, swap \(r.swapBars)"
        if let A = lib.track(r.fromTrackID).map(lib.mixTrack), let B = lib.track(r.toTrackID).map(lib.mixTrack) {
            where_ = TransitionCandidates.describe(r, A, B)
        }
        return "\(r.label ?? r.style.label) [\(r.style.rawValue)] · \(where_) · \(r.sync ? "synced" : r.overlapUnsynced ? "unsynced overlap" : "own tempo")"
            + (r.score.map { " · score \($0)" } ?? "") + " (\(names))"
    }

    /// Swap point for a technique and length (on the phrase with Pulse's rules)
    private func swapFor(_ style: TransitionStyle, _ length: Int) -> Int {
        style == .echoOut ? 1 : rules.improved ? TransitionRecipe.phraseSwapBars(style, length) : TransitionRecipe.defaultSwapBars(style, length)
    }

    /// The bar a transition starts at to play "now": its swap (or its cut, its exit) on the next phrase line
    /// (4 bars) at least 1.5 bars ahead
    private func startNow(_ r: TransitionRecipe, _ A: MixTrack, _ now: Double) -> Int {
        let origin = TransitionCandidates.phraseOrigin(A)
        let lead = r.style == .cut || r.style == .echoOut ? r.swapBars : 0
        let target = now + 1.5 + Double(lead)
        return origin + Int(((target - Double(origin)) / 4).rounded(.up)) * 4 - lead
    }

    func moveStart(_ bars: Int) {
        let nowBar = outgoing.mixTrack.flatMap { $0.barAt(outgoing.clock().time) } ?? 0
        edit { $0.startBarA = max(Int((nowBar + 2).rounded(.up)), $0.startBarA + bars) }
    }

    func moveCue(_ bars: Int) {
        let first = incoming.mixTrack.flatMap { $0.barAt(0) }.map { Int($0.rounded(.up)) } ?? 0
        edit { $0.cueBarB = max(first, $0.cueBarB + bars) }
    }

    func setLength(_ bars: Int) {
        let swap = swapFor
        edit {
            guard $0.style != .cut && $0.style != .echoOut else { return }
            $0.lengthBars = bars
            $0.swapBars = swap($0.style, bars)
        }
    }

    func moveSwap(_ bars: Int) {
        edit { $0.swapBars = min(max(1, $0.lengthBars - 1), max(1, $0.swapBars + bars)) }
    }

    func setStyle(_ style: TransitionStyle) {
        if tempoJumpPair, style != .cut, style != .echoOut {
            status = "Too far apart in tempo to beat-match: a cut or an echo out"
            return
        }
        let jump = tempoJumpPair, swap = swapFor
        edit {
            let was = $0.style
            $0.style = style
            $0.overlapUnsynced = false
            switch style {
            case .echoOut:
                // the last bar into the echo, the next track on the next one, 2 bars of tail
                if was != .echoOut { $0.startBarA += $0.swapBars - 1 }
                $0.lengthBars = 3
                $0.swapBars = 1
                $0.sync = false
            case .cut:
                $0.lengthBars = jump ? 1 : 2
                $0.swapBars = $0.lengthBars
                $0.sync = !jump
            default:
                if was == .cut || was == .echoOut { $0.lengthBars = 16 }
                $0.swapBars = swap(style, $0.lengthBars)
                $0.sync = true
            }
        }
    }

    func pick(_ r: TransitionRecipe) {
        var m = r
        m.auto = false
        manual = m
        memory.log("picked", m)
        Activity.log("MIX", "picked: \(describe(m))")
    }

    /// The planner decides again (the DJ's transition for this pair is forgotten)
    func backToAuto() {
        if let m = manual {
            memory.forget(from: m.fromTrackID, to: m.toTrackID)
            memory.log("back to auto", m)
        }
        Activity.log("MIX", "back to the planner's choice")
        manual = nil
    }

    // MARK: running

    /// Bars until the selected transition starts (nil: no transition)
    var barsToStart: Double? {
        guard let r = selected, let A = outgoing.mixTrack, let now = A.barAt(outgoing.clock().time) else { return nil }
        return Double(r.startBarA) - now
    }

    func arm(_ recipe: TransitionRecipe? = nil, how: String = "arm") {
        guard let r = recipe ?? selected else { return }
        start(r, how: how)
    }

    /// The selected transition, moved to the next 4-bar phrase (at least 1.5 bars ahead)
    func mixNow() {
        guard var r = selected, let A = outgoing.mixTrack, let now = A.barAt(outgoing.clock().time) else { return }
        r.startBarA = startNow(r, A, now)
        r.auto = false
        manual = r
        start(r, how: "mix now")
    }

    func cancel() {
        Activity.log("TX", "Stop: back to manual")
        app.engine.cancelTransition()
    }

    private func start(_ recipe: TransitionRecipe, how: String) {
        let o = outgoing, i = incoming
        guard o.track?.id == recipe.fromTrackID, i.track?.id == recipe.toTrackID, let B = i.mixTrack else { return }
        var r = recipe
        var note = ""
        // it must end before the outgoing track does (Mix now late in the track, an old plan): shorter, else the
        // engine hands over when the track runs out
        if let A = o.mixTrack {
            let end = TransitionCandidates.endBar(A), stems = r.style.isStem && stemsReady
            if r.startBarA + r.barsOnOutgoing(stems: stems) > end {
                if let s = r.shortened(toEndBy: end, stems: stems, swap: swapFor) {
                    note = "\(r.lengthBars) bars don't fit before the end of \(o.track?.title ?? "the track"): \(s.lengthBars) bars"
                    r = s
                } else {
                    note = "Runs past the end of \(o.track?.title ?? "the track"): the next track takes over when it ends"
                }
            }
        }
        if o.syncOn { o.setSync(false) } // the outgoing deck leads, at its current speed
        let firstBarB = B.barAt(0).map { Int($0.rounded(.up)) } ?? 0
        let pre = Double(min(1, max(0, r.cueBarB - firstBarB)))
        let t = PulseTransition(style: r.style.engineCode, outgoing: Int32(o.id.rawValue), startBarA: Double(r.startBarA),
                                cueBarB: Double(r.cueBarB), lengthBars: Double(r.lengthBars), swapBars: Double(r.swapBars),
                                preBars: r.sync ? pre : 0, useStems: r.style.isStem && stemsReady ? 1 : 0, noSync: r.engineNoSync)
        running = r
        manual = r
        // the engine numbers each transition it takes: this one is the next number. Read before starting it (read
        // after, the audio thread may already have counted it, and its progress and end would go unnoticed)
        lastSerial = app.engine.transitionStatus().serial &+ 1
        app.engine.startTransition(t)
        memory.log("armed", r, ["how": how, "autoDJ": autoDJ, "mode": mode.rawValue])
        Activity.log("TX", "armed (\(how)): deck \(o.id == .a ? 1 : 2) → \(i.id == .a ? 1 : 2) · \(describe(r))"
                     + (r.style.isStem && !stemsReady ? " · without stems: its EQ version" : ""))
        status = [r.style.isStem && !stemsReady ? "\(r.style.label) without stems: its EQ version" : "", note].filter { !$0.isEmpty }.joined(separator: " · ")
        busyUntil = Date().addingTimeInterval(0.6)
    }

    // MARK: headphone preview

    var headphonesReady: Bool { app.router.cueActive }

    /// Bars from the transition start at the preview's playhead
    var previewBars: Double? {
        guard preview == .playing, let c = previewClip else { return nil }
        return c.bars(at: app.engine.masterStatus().previewPosition)
    }

    /// Renders the selected transition offline (≈ 1–2 s) and plays it in the headphones only
    func startPreview() {
        guard let r = selected, !transitionActive else { return }
        stopPreview()
        app.listen.stop()
        Activity.log("MIX", "preview in the headphones: \(describe(r))")
        let o = outgoing, i = incoming
        preview = .rendering
        previewKey = "\(r.fromTrackID)|\(r.toTrackID)"
        let useStems = r.style.isStem && stemsReady
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let clip = try await TransitionPreview.render(app: self.app, recipe: r, outgoing: o, incoming: i, useStems: useStems)
                guard !Task.isCancelled, self.preview == .rendering else { return }
                self.previewClip = clip
                self.app.engine.loadPreview(left: clip.left, right: clip.right)
                self.app.engine.playPreview(true)
                self.previewStarted = Date()
                self.preview = .playing
            } catch is CancellationError {
            } catch {
                if self.preview == .rendering { self.preview = .failed("Preview failed: \(error)") }
            }
        }
    }

    func stopPreview() {
        if preview != .idle { Activity.log("MIX", "preview stopped") }
        previewTask?.cancel()
        previewTask = nil
        app.engine.playPreview(false)
        previewClip = nil
        if preview != .idle { preview = .idle }
    }

    /// Ends with its clip, when a transition starts, or when the decks change
    private func previewStep() {
        guard preview == .playing || preview == .rendering else { return }
        let ended = preview == .playing && app.engine.masterStatus().previewPlaying == 0 && Date().timeIntervalSince(previewStarted) > 0.5
        let key = "\(outgoing.track?.id ?? "")|\(incoming.track?.id ?? "")"
        if ended || txState == Int32(PULSE_TX_RUNNING) || key != previewKey { stopPreview() }
    }

    // MARK: Auto-DJ

    private func autoDJStep() {
        guard autoDJ, !moveOnPending, Date() > busyUntil, !transitionActive else { return }
        let o = outgoing, i = incoming
        guard o.playing, let outTrack = o.mixTrack, nextTrackReady() else { return }
        guard let r = selected, r.toTrackID == i.track?.id else { return }
        let now = outTrack.barAt(o.clock().time) ?? 0
        if Double(r.startBarA) >= now + 2 { arm(r, how: "auto-dj") } else { mixNow() }
    }

    /// The free deck holds a fresh track, ready to mix; if not, the head of Up next is loaded on it
    /// (same style or close, never wider)
    private func nextTrackReady() -> Bool {
        let i = incoming
        if i.playing { return false }
        let incPlayed = i.track.map { app.library.track($0.id)?.played ?? false } ?? true
        if i.track == nil || incPlayed {
            let onDecks = [app.deck(.a).track?.id, app.deck(.b).track?.id]
            guard let next = queue.entries.first(where: { e in !onDecks.contains(e.trackID) && !(app.library.track(e.trackID)?.played ?? true) }),
                  let t = app.library.track(next.trackID) else { return false }
            i.load(t)
            busyUntil = Date().addingTimeInterval(0.6)
            return false
        }
        return !i.loading && i.grid != nil
    }

    // MARK: move on

    /// Moves on to the next track now: it comes in on the next phrase, in a blend of at most 8 bars
    /// (the planned technique and entry point kept). An armed transition is brought forward; the next
    /// track is loaded first when the free deck has none.
    func moveOn() {
        Activity.log("MIX", "move on (next ⏭)")
        guard outgoing.playing else { return }
        if txState == Int32(PULSE_TX_RUNNING) {
            status = "Already moving on"
            return
        }
        if !transitionActive && incoming.playing {
            status = "Both decks are playing: stop one first"
            return
        }
        moveOnUntil = Date().addingTimeInterval(30)
        status = "Moving on: the next track is being prepared…"
        busyUntil = .distantPast
        moveOnStep()
    }

    private func moveOnStep() {
        guard let until = moveOnUntil else { return }
        if Date() > until {
            moveOnUntil = nil
            status = "Nothing to move on to (Up next is empty)"
            return
        }
        guard Date() > busyUntil, outgoing.playing, let A = outgoing.mixTrack, let now = A.barAt(outgoing.clock().time) else { return }
        if txState == Int32(PULSE_TX_RUNNING) {
            moveOnUntil = nil
            return
        }
        guard transitionActive || nextTrackReady(), let B = incoming.mixTrack else { return }
        // the planner's choice (or the armed one); without one, a plain swap from the track's mix-in point
        var r = selected ?? {
            let cue = B.mix.flatMap { B.barAt($0.mixIn) }.map { Int($0.rounded()) } ?? max(0, Int((B.barAt(0) ?? 0).rounded(.up)))
            return TransitionRecipe(fromTrackID: A.id, toTrackID: B.id, startBarA: 0, cueBarB: cue, lengthBars: 8,
                                    swapBars: 6, style: .eqSwap)
        }()
        guard r.fromTrackID == A.id, r.toTrackID == B.id else { return }
        if r.style == .cut {
            r.lengthBars = r.sync ? 2 : 1
            r.swapBars = r.lengthBars
        } else if r.style != .echoOut {
            r.lengthBars = min(8, r.lengthBars)
            r.swapBars = swapFor(r.style, r.lengthBars)
        }
        r.startBarA = startNow(r, A, now)
        r.auto = false
        r.label = "Move on"
        moveOnUntil = nil
        start(r, how: "move on")
        let secs = (Double(r.startBarA) - now) * 4 * 60 / max(1, outgoing.effectiveBpm() ?? 120)
        let title = app.library.track(B.id)?.title ?? B.id
        status = String(format: "Moving on: %@ in %.0f s (%d-bar %@)", title, secs, r.lengthBars, r.style.label.lowercased())
    }
}
