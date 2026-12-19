import Foundation
import Observation
import PulseAudio

/// The last message received, for the MIDI sheet
struct MidiActivity: Equatable {
    var device: String
    var message: MidiMessage
    /// What it did (nil: not mapped)
    var action: MidiAction?
}

/// DJ controllers over MIDI: owns the input and the bindings (`<music>/.pulse/native/midi.json`), learns
/// new bindings, plays mapped messages on the decks and the mixer, lights the controller's LEDs.
@MainActor
@Observable
final class MidiController {
    @ObservationIgnored unowned let app: AppModel
    @ObservationIgnored let input = MidiInput()
    @ObservationIgnored private let url: URL

    private(set) var map: MidiMap
    /// Connected sources (controllers)
    private(set) var devices: [String] = []
    /// Destinations that take LED feedback (same name as a source)
    private(set) var feedbackDevices: Set<String> = []
    private(set) var activity: MidiActivity?
    /// Waiting for a control to bind to this action
    private(set) var learning: MidiAction?
    /// The learned control is added to the action's others (instead of replacing them)
    private(set) var learnAdds = false
    private(set) var shift = false
    private(set) var error: String?

    @ObservationIgnored private var decoder = MidiDecoder()
    @ObservationIgnored private var takeover: [MidiBindingKey: MidiSoftTakeover] = [:]
    @ObservationIgnored private var jogs = [MidiJogMotion(), MidiJogMotion()]
    @ObservationIgnored private var jogTask: Task<Void, Never>?
    @ObservationIgnored private var bendButtons: [(down: Bool, up: Bool)] = [(false, false), (false, false)]
    @ObservationIgnored private var scrub: [(target: Double, at: Double)?] = [nil, nil]
    @ObservationIgnored private var leds: [MidiBindingKey: Bool] = [:]
    @ObservationIgnored private var ledTimer: Timer?

    /// Pitch bend of the bend buttons (like the deck's − / + pads)
    static let bendStep = 0.05
    /// Jog while playing: bend per step per second (≈ +10 % at one turn a second on a 720-step wheel)
    static let jogBend = 0.00015
    /// Jog while paused: seconds per step (×10 with Shift, also while playing)
    static let jogScrub = 0.004

    init(app: AppModel) {
        self.app = app
        url = app.cache.nativeDir.appendingPathComponent("midi.json")
        map = MidiMap.load(url) ?? MidiMap()
    }

    func start() {
        guard !input.started else { return }
        input.onReceive = { [weak self] batch in self?.receive(batch) }
        input.onChange = { [weak self] in self?.devicesChanged() }
        input.start()
        error = input.error
        devicesChanged()
        ledTimer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateLEDs() }
        }
        RunLoop.main.add(t, forMode: .common)
        ledTimer = t
    }

    /// LEDs off, timers stopped (app quit)
    func stop() {
        ledTimer?.invalidate()
        ledTimer = nil
        jogTask?.cancel()
        jogTask = nil
        for (key, on) in leds where on { input.send(Self.ledMessage(key, false), to: key.device) }
        leds.removeAll()
    }

    // MARK: learn & edit

    /// Starts learning `action` (again: cancels); the next fitting message binds to it
    func learn(_ action: MidiAction, adding: Bool = false) {
        if learning == action && learnAdds == adding {
            learning = nil
        } else {
            learning = action
            learnAdds = adding
        }
    }

    func cancelLearn() { learning = nil }

    func clear(_ action: MidiAction) {
        for b in map.bindings(of: action) { ledOff(b.key) }
        map.clear(action)
        save()
    }

    func clearAll() {
        for b in map.bindings { ledOff(b.key) }
        map.clearAll()
        learning = nil
        save()
    }

    /// Changes the options of the controls bound to `action`
    func update(_ action: MidiAction, _ change: (inout MidiBinding) -> Void) {
        map.update(action, change)
        for b in map.bindings(of: action) { takeover[b.key] = nil }
        save()
    }

    /// "CC 7 · ch 1", with the device when several are known
    func bindingText(_ action: MidiAction) -> String? {
        let list = map.bindings(of: action)
        guard !list.isEmpty else { return nil }
        let devicesUsed = Set(map.bindings.map(\.key.device))
        return list.map { b in
            var s = b.key.label
            if devicesUsed.count > 1 || !devices.contains(b.key.device) { s += " · \(b.key.device)" }
            return s
        }.joined(separator: ", ")
    }

    private func save() {
        do {
            try map.save(url)
            error = input.error
        } catch {
            self.error = "Can't save \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: input

    private func devicesChanged() {
        let now = input.sources.map(\.name)
        if !Set(devices).isSubset(of: now) {
            // a controller went away: nothing stays held
            shift = false
            bendButtons = [(false, false), (false, false)]
            for d in app.decks { applyBend(d) }
        }
        devices = now
        feedbackDevices = Set(devices.filter { input.hasDestination($0) })
        leds.removeAll() // a controller plugged in again gets every LED
    }

    private func receive(_ batch: [MidiInput.Received]) {
        var last: MidiActivity?
        for r in batch {
            last = MidiActivity(device: r.device, message: r.message, action: handle(r))
        }
        if let last { activity = last }
    }

    private func handle(_ r: MidiInput.Received) -> MidiAction? {
        if let action = learning {
            guard let b = MidiBinding(learning: action, from: r.message, device: r.device) else { return nil }
            Activity.log("MIDI", "learned: \(action.control.label) ← \(r.device)")
            for old in map.bindings where old.key == b.key || (!learnAdds && old.action == action) { ledOff(old.key) }
            map.bind(b, adding: learnAdds)
            takeover[b.key] = nil
            learning = nil
            save()
            return action
        }
        // a mapped control with nothing to do for this message (a button's release) still shows its action
        guard let c = decoder.decode(r.message, device: r.device, time: r.time, map: map) else {
            return map.binding(for: MidiBindingKey(device: r.device, r.message))?.action
        }
        perform(c, time: r.time)
        return c.action
    }

    // MARK: actions

    private func perform(_ c: MidiCommand, time: Double) {
        let a = c.action
        let name = (a.deck.map { "deck \($0 + 1) " } ?? "") + a.control.label
        switch c.event {
        case .press: Activity.log("MIDI", "\(name) pressed")
        case .value(let v): Activity.change("midi.\(name)", "MIDI", name, from: v, to: v) { String(format: "%.2f", $0) }
        case .ticks(let t): Activity.add("midi.\(name)", "MIDI", name, Double(t)) { String(format: "%+.0f ticks", $0) }
        case .release: break
        }
        switch c.event {
        case .press: press(a)
        case .release: release(a)
        case .value(let v): move(c.binding, to: v, time: time)
        case .ticks(let t):
            if a.control == .jog { jog(a, ticks: t, sensitivity: c.binding.sensitivity ?? 1, time: time) } else { step(c.binding, t) }
        }
    }

    private func deck(_ a: MidiAction) -> DeckModel? {
        a.deck.flatMap(DeckID.init(rawValue:)).map { app.deck($0) }
    }

    private func press(_ a: MidiAction) {
        let mix = app.mix
        if let d = deck(a) {
            switch a.control {
            case .play: d.togglePlay()
            case .cue: d.cueDown()
            case .sync: d.toggleSync()
            case .keyLock: d.keyLock.toggle()
            case .pfl: d.pfl.toggle()
            case .hotCue1, .hotCue2, .hotCue3, .hotCue4:
                let i = a.control.hotCueIndex!
                if shift { d.clearHotCue(i) } else { d.hotCue(i) }
            case .loop4: d.toggleLoop(4)
            case .loop8: d.toggleLoop(8)
            case .loopToggle: d.toggleLoop()
            case .tempoRange: d.cycleRange()
            case .tempoReset: d.resetTempo()
            case .bendDown, .bendUp: bendButton(d, up: a.control == .bendUp, held: true)
            case .stem1, .stem2, .stem3, .stem4: if d.stemsReady { d.toggleStem(a.control.stemIndex!) }
            default: break
            }
            return
        }
        switch a.control {
        case .autoDJ: mix.autoDJ.toggle()
        case .moveOn: mix.moveOn()
        case .mixNow:
            guard !mix.transitionActive else { return }
            if shift { mix.arm() } else { mix.mixNow() }
        case .cancelMix: if mix.transitionActive { mix.cancel() }
        case .shift: shift = true
        default: break
        }
    }

    private func release(_ a: MidiAction) {
        if let d = deck(a) {
            switch a.control {
            case .cue: d.cueUp()
            case .bendDown, .bendUp: bendButton(d, up: a.control == .bendUp, held: false)
            default: break
            }
        } else if a.control == .shift {
            shift = false
        }
    }

    /// An absolute control's value in MIDI units (0…1, or −1…1 for bipolar controls)
    private func level(_ a: MidiAction) -> Double? {
        if let d = deck(a) {
            switch a.control {
            case .tempo:
                // synced: where the fader would sit for the speed the deck plays at
                return d.syncOn ? min(1, max(-1, (d.tempoRate - 1) / d.pitchRange)) : d.tempoFader
            case .gain: return min(1, max(-1, d.gainDb / 12))
            case .eqHigh: return d.eqHigh
            case .eqMid: return d.eqMid
            case .eqLow: return d.eqLow
            case .filter: return d.filter
            case .volume: return d.volume
            default: return nil
            }
        }
        switch a.control {
        case .crossfader:
            // the engine's while it moves it, else the last value set
            let engineMoves = app.autoFading || app.mix.transitionActive
            return engineMoves ? Double(app.engine.masterStatus().crossfader) : app.crossfaderShown
        case .masterVolume: return app.masterVolume
        case .headphoneMix: return app.headphoneMix
        case .headphoneVolume: return app.headphoneVolume
        default: return nil
        }
    }

    private func setLevel(_ a: MidiAction, _ v: Double) {
        if let d = deck(a) {
            switch a.control {
            case .tempo:
                if d.syncOn { d.setSync(false) }
                d.tempoFader = v
            case .gain: d.gainDb = v * 12
            case .eqHigh: d.eqHigh = v
            case .eqMid: d.eqMid = v
            case .eqLow: d.eqLow = v
            case .filter: d.filter = v
            case .volume: d.volume = v
            default: break
            }
            return
        }
        switch a.control {
        case .crossfader: app.crossfader = v
        case .masterVolume: app.masterVolume = v
        case .headphoneMix: app.headphoneMix = v
        case .headphoneVolume: app.headphoneVolume = v
        default: break
        }
    }

    /// A fader or knob moved, with pickup when it doesn't match the app's value
    private func move(_ b: MidiBinding, to v: Double, time: Double) {
        guard let current = level(b.action) else { return }
        if b.takesOver {
            let pos = { (x: Double) in b.action.control.bipolar ? (x + 1) / 2 : x }
            guard takeover[b.key, default: MidiSoftTakeover()].accept(pos(v), current: pos(current), time: time) else { return }
        }
        if abs(v - current) > 1e-9 { setLevel(b.action, v) }
    }

    /// An endless encoder on a knob: 1/100 of the range per step
    private func step(_ b: MidiBinding, _ ticks: Int) {
        guard let current = level(b.action) else { return }
        let c = b.action.control
        let lo = c.bipolar ? -1.0 : 0.0
        setLevel(b.action, min(1, max(lo, current + Double(ticks) * (1 - lo) / 100 * (b.sensitivity ?? 1))))
    }

    // MARK: jog & bend

    /// Playing: bends the speed in proportion to the wheel's; paused (or Shift): scrubs
    private func jog(_ a: MidiAction, ticks: Int, sensitivity: Double, time: Double) {
        guard let d = deck(a), let track = d.track, !d.loading else { return }
        let i = d.id.rawValue
        if d.playing && !shift {
            jogs[i].add(ticks, at: time)
            applyBend(d)
            runJog()
            return
        }
        let now = MidiClock.now
        let from = scrub[i].flatMap { now - $0.at < 0.3 ? $0.target : nil } ?? d.clock().time
        let target = min(max(0, from + Double(ticks) * Self.jogScrub * sensitivity * (shift ? 10 : 1)), track.duration)
        scrub[i] = (target, now)
        d.seek(to: target)
    }

    private func bendButton(_ d: DeckModel, up: Bool, held: Bool) {
        if up { bendButtons[d.id.rawValue].up = held } else { bendButtons[d.id.rawValue].down = held }
        applyBend(d)
    }

    private func applyBend(_ d: DeckModel) {
        let i = d.id.rawValue
        let buttons = (bendButtons[i].up ? Self.bendStep : 0) - (bendButtons[i].down ? Self.bendStep : 0)
        let sensitivity = map.bindings(of: MidiAction(.jog, deck: i)).first?.sensitivity ?? 1
        let wheel = jogs[i].speed(at: MidiClock.now) * Self.jogBend * sensitivity
        d.setBend(buttons + min(0.4, max(-0.4, wheel)))
    }

    /// Follows the wheels' speed until they stop
    private func runJog() {
        guard jogTask == nil else { return }
        jogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(15))
                guard let self else { return }
                var active = false
                for d in DeckID.allCases {
                    let i = d.rawValue
                    guard !self.jogs[i].isIdle else { continue }
                    self.applyBend(self.app.deck(d))
                    active = active || !self.jogs[i].isIdle
                }
                if !active {
                    self.jogTask = nil
                    return
                }
            }
        }
    }

    // MARK: LEDs

    /// Lit state of an action's LED (nil: no LED)
    private func lit(_ a: MidiAction) -> Bool? {
        if let d = deck(a) {
            switch a.control {
            case .play: return d.playing
            case .cue: return d.track != nil && !d.playing
            case .sync: return d.syncOn
            case .keyLock: return d.keyLock
            case .pfl: return d.pfl
            case .hotCue1, .hotCue2, .hotCue3, .hotCue4: return d.hotCues[a.control.hotCueIndex!] != nil
            case .loop4: return d.loopActive && d.loopBeats == 4
            case .loop8: return d.loopActive && d.loopBeats == 8
            case .loopToggle: return d.loopActive
            case .stem1, .stem2, .stem3, .stem4: return d.stemsReady && d.stemGains[a.control.stemIndex!] > 0.5
            default: return nil
            }
        }
        switch a.control {
        case .autoDJ: return app.mix.autoDJ
        case .moveOn: return app.mix.moveOnPending
        case .mixNow, .cancelMix: return app.mix.transitionActive
        case .shift: return shift
        default: return nil
        }
    }

    private func updateLEDs() {
        guard !feedbackDevices.isEmpty else { return }
        for b in map.bindings where b.key.type != .pitchBend && feedbackDevices.contains(b.key.device) {
            guard let on = lit(b.action), leds[b.key] != on else { continue }
            if input.send(Self.ledMessage(b.key, on), to: b.key.device) { leds[b.key] = on }
        }
    }

    private func ledOff(_ key: MidiBindingKey) {
        if leds.removeValue(forKey: key) == true { input.send(Self.ledMessage(key, false), to: key.device) }
    }

    private static func ledMessage(_ key: MidiBindingKey, _ on: Bool) -> MidiMessage {
        MidiMessage(type: key.type, channel: key.channel, number: key.number, value: on ? 127 : 0)
    }
}
