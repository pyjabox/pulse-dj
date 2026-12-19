import Foundation

/// What a hardware control can do
enum MidiControl: String, CaseIterable, Codable, Sendable {
    // deck
    case play, cue, sync, keyLock, pfl
    case hotCue1, hotCue2, hotCue3, hotCue4
    case loop4, loop8, loopToggle
    case tempo, tempoRange, tempoReset, bendDown, bendUp, jog
    case gain, eqHigh, eqMid, eqLow, filter, volume
    case stem1, stem2, stem3, stem4
    // mixer
    case crossfader, masterVolume, headphoneMix, headphoneVolume
    // global
    case autoDJ, moveOn, mixNow, cancelMix, shift

    enum Kind: Sendable {
        /// Acts on press
        case button
        /// Acts on press and release
        case hold
        /// A fader or knob (or an endless encoder, with a relative encoding)
        case absolute
        /// Relative steps
        case jog
    }

    enum Group: Sendable { case deck, mixer, global }

    var kind: Kind {
        switch self {
        case .cue, .bendDown, .bendUp, .shift: .hold
        case .tempo, .gain, .eqHigh, .eqMid, .eqLow, .filter, .volume,
             .crossfader, .masterVolume, .headphoneMix, .headphoneVolume: .absolute
        case .jog: .jog
        default: .button
        }
    }

    var group: Group {
        switch self {
        case .crossfader, .masterVolume, .headphoneMix, .headphoneVolume: .mixer
        case .autoDJ, .moveOn, .mixNow, .cancelMix, .shift: .global
        default: .deck
        }
    }

    /// −1…1 around a centre; else 0…1
    var bipolar: Bool {
        switch self {
        case .tempo, .gain, .eqHigh, .eqMid, .eqLow, .filter, .crossfader: true
        default: false
        }
    }

    /// Flat zone around the centre of a bipolar control (fraction of half its range)
    var deadZone: Double {
        switch self {
        case .tempo: 0.004
        case .crossfader: 0.015
        default: 0.025
        }
    }

    var label: String {
        switch self {
        case .play: "Play / pause"
        case .cue: "Cue"
        case .sync: "Sync"
        case .keyLock: "Key lock"
        case .pfl: "Headphone cue (PFL)"
        case .hotCue1, .hotCue2, .hotCue3, .hotCue4: "Hot cue \(hotCueIndex! + 1) (Shift: clear)"
        case .loop4: "Loop 4 beats"
        case .loop8: "Loop 8 beats"
        case .loopToggle: "Loop on / off"
        case .tempo: "Tempo fader"
        case .tempoRange: "Tempo range"
        case .tempoReset: "Reset tempo"
        case .bendDown: "Pitch bend −"
        case .bendUp: "Pitch bend +"
        case .jog: "Jog wheel"
        case .gain: "Gain"
        case .eqHigh: "EQ high"
        case .eqMid: "EQ mid"
        case .eqLow: "EQ low"
        case .filter: "Filter"
        case .volume: "Channel fader"
        case .stem1: "Stem: drums"
        case .stem2: "Stem: bass"
        case .stem3: "Stem: melody"
        case .stem4: "Stem: vocals"
        case .crossfader: "Crossfader"
        case .masterVolume: "Master volume"
        case .headphoneMix: "Headphones cue ↔ master"
        case .headphoneVolume: "Headphones volume"
        case .autoDJ: "Auto-DJ on / off"
        case .moveOn: "Move on (next track)"
        case .mixNow: "Mix now (Shift: at its start)"
        case .cancelMix: "Cancel mix"
        case .shift: "Shift"
        }
    }

    var hotCueIndex: Int? {
        switch self {
        case .hotCue1: 0
        case .hotCue2: 1
        case .hotCue3: 2
        case .hotCue4: 3
        default: nil
        }
    }

    var stemIndex: Int? {
        switch self {
        case .stem1: 0
        case .stem2: 1
        case .stem3: 2
        case .stem4: 3
        default: nil
        }
    }
}

/// A control of a deck (0 / 1), the mixer or the app
struct MidiAction: Hashable, Sendable, Identifiable {
    let control: MidiControl
    let deck: Int?

    init(_ control: MidiControl, deck: Int? = nil) {
        self.control = control
        self.deck = control.group == .deck ? (deck ?? 0) : nil
    }

    /// "deck1.play", "crossfader"
    var id: String { deck.map { "deck\($0 + 1).\(control.rawValue)" } ?? control.rawValue }

    init?(id: String) {
        let parts = id.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2, parts[0].hasPrefix("deck"), let n = Int(parts[0].dropFirst(4)), n == 1 || n == 2,
           let c = MidiControl(rawValue: parts[1]), c.group == .deck {
            self.init(c, deck: n - 1)
        } else if parts.count == 1, let c = MidiControl(rawValue: parts[0]), c.group != .deck {
            self.init(c)
        } else {
            return nil
        }
    }

    var title: String { deck.map { "Deck \($0 + 1) · \(control.label)" } ?? control.label }

    /// The catalogue, in display order
    static let all: [MidiAction] = deckActions(0) + deckActions(1)
        + MidiControl.allCases.filter { $0.group != .deck }.map { MidiAction($0) }

    static func deckActions(_ deck: Int) -> [MidiAction] {
        MidiControl.allCases.filter { $0.group == .deck }.map { MidiAction($0, deck: deck) }
    }

    static func actions(_ group: MidiControl.Group) -> [MidiAction] {
        MidiControl.allCases.filter { $0.group == group }.map { MidiAction($0) }
    }
}

extension MidiAction: Codable {
    init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let a = MidiAction(id: s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown MIDI action \(s)"))
        }
        self = a
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(id)
    }
}

/// A hardware control: source device, message type, channel, note / controller number
struct MidiBindingKey: Hashable, Sendable {
    var device: String
    var type: MidiMessageType
    var channel: Int
    var number: Int

    init(device: String, type: MidiMessageType, channel: Int, number: Int) {
        self.device = device
        self.type = type
        self.channel = channel
        self.number = type == .pitchBend ? 0 : number
    }

    init(device: String, _ m: MidiMessage) {
        self.init(device: device, type: m.type, channel: m.channel, number: m.number)
    }

    var label: String {
        switch type {
        case .note: "Note \(number) · ch \(channel + 1)"
        case .cc: "CC \(number) · ch \(channel + 1)"
        case .pitchBend: "Pitch bend · ch \(channel + 1)"
        }
    }
}

/// A hardware control bound to an action, with its options
struct MidiBinding: Hashable, Sendable {
    var key: MidiBindingKey
    var action: MidiAction
    var invert = false
    /// Relative steps (jog wheels, endless encoders on knobs); nil = absolute
    var encoding: MidiEncoding?
    /// Soft takeover for absolute controls (nil = on)
    var pickup: Bool?
    /// Speed factor for jog wheels and encoders (nil = 1)
    var sensitivity: Double?

    var takesOver: Bool { pickup ?? true }
}

extension MidiBinding {
    /// The binding the next message makes for `action` in learn mode (nil: not a fit, keep listening).
    /// Buttons bind on press, faders and knobs on CC or pitch bend, jog wheels on CC (encoding guessed).
    init?(learning action: MidiAction, from m: MidiMessage, device: String) {
        let key = MidiBindingKey(device: device, m)
        switch action.control.kind {
        case .button, .hold:
            guard m.type != .pitchBend, m.value > 0 else { return nil }
            self.init(key: key, action: action)
        case .absolute:
            guard m.type != .note else { return nil }
            self.init(key: key, action: action)
        case .jog:
            guard m.type == .cc else { return nil }
            self.init(key: key, action: action, encoding: MidiEncoding.guess(m.value))
        }
    }
}

extension MidiBinding: Codable {
    private enum CodingKeys: String, CodingKey {
        case device, type, channel, number, action, invert, encoding, pickup, sensitivity
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = MidiBindingKey(device: try c.decode(String.self, forKey: .device), type: try c.decode(MidiMessageType.self, forKey: .type),
                             channel: try c.decode(Int.self, forKey: .channel), number: try c.decodeIfPresent(Int.self, forKey: .number) ?? 0)
        action = try c.decode(MidiAction.self, forKey: .action)
        invert = try c.decodeIfPresent(Bool.self, forKey: .invert) ?? false
        encoding = try c.decodeIfPresent(MidiEncoding.self, forKey: .encoding)
        pickup = try c.decodeIfPresent(Bool.self, forKey: .pickup)
        sensitivity = try c.decodeIfPresent(Double.self, forKey: .sensitivity)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(key.device, forKey: .device)
        try c.encode(key.type, forKey: .type)
        try c.encode(key.channel, forKey: .channel)
        try c.encode(key.number, forKey: .number)
        try c.encode(action, forKey: .action)
        if invert { try c.encode(invert, forKey: .invert) }
        try c.encodeIfPresent(encoding, forKey: .encoding)
        try c.encodeIfPresent(pickup, forKey: .pickup)
        try c.encodeIfPresent(sensitivity, forKey: .sensitivity)
    }
}

/// The bindings: each hardware control does one thing; an action may have several controls
struct MidiMap: Equatable, Sendable {
    private(set) var bindings: [MidiBinding] = []
    private var index: [MidiBindingKey: Int] = [:]

    init(_ bindings: [MidiBinding] = []) {
        for b in bindings { bind(b, adding: true) }
    }

    func binding(for key: MidiBindingKey) -> MidiBinding? { index[key].map { bindings[$0] } }

    func bindings(of action: MidiAction) -> [MidiBinding] { bindings.filter { $0.action == action } }

    /// Binds a control (it leaves any other action); unless `adding`, the action's other controls are dropped
    mutating func bind(_ b: MidiBinding, adding: Bool = false) {
        bindings.removeAll { $0.key == b.key || (!adding && $0.action == b.action) }
        bindings.append(b)
        reindex()
    }

    mutating func clear(_ action: MidiAction) {
        bindings.removeAll { $0.action == action }
        reindex()
    }

    mutating func clearAll() {
        bindings.removeAll()
        index.removeAll()
    }

    /// Changes the options of every control bound to `action`
    mutating func update(_ action: MidiAction, _ change: (inout MidiBinding) -> Void) {
        for i in bindings.indices where bindings[i].action == action { change(&bindings[i]) }
    }

    private mutating func reindex() {
        index = Dictionary(bindings.enumerated().map { ($1.key, $0) }, uniquingKeysWith: { _, last in last })
    }

    // MARK: file

    private struct File: Codable {
        var version = 1
        var bindings: [Lenient]
    }

    /// One binding, or nothing when it can't be read (a newer or hand-edited file)
    private struct Lenient: Codable {
        var binding: MidiBinding?
        init(_ b: MidiBinding) { binding = b }
        init(from decoder: Decoder) throws { binding = try? MidiBinding(from: decoder) }
        func encode(to encoder: Encoder) throws { try binding?.encode(to: encoder) }
    }

    static func load(_ url: URL) -> MidiMap? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    static func decode(_ data: Data) -> MidiMap? {
        guard let f = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        return MidiMap(f.bindings.compactMap(\.binding))
    }

    func encoded() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(File(bindings: bindings.map(Lenient.init)))
    }

    func save(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoded().write(to: url, options: .atomic)
    }
}

/// What a mapped message does
enum MidiEvent: Equatable, Sendable {
    case press, release
    /// Absolute, in the control's units: 0…1, or −1…1 for bipolar controls
    case value(Double)
    /// Relative steps (jog wheels, endless encoders)
    case ticks(Int)
}

struct MidiCommand: Equatable, Sendable {
    var binding: MidiBinding
    var event: MidiEvent
    var action: MidiAction { binding.action }
}

/// Mapped messages → commands. A CC 0–31 bound to a fader or knob turns 14-bit when its LSB (CC + 32,
/// itself unbound) follows it within `pairWindow`: from then on the pair acts on the LSB.
struct MidiDecoder: Sendable {
    static let pairWindow = 0.01
    private var msb: [MidiBindingKey: (value: Int, time: Double)] = [:]
    private var fine: Set<MidiBindingKey> = []

    /// `time`: host-clock seconds of the message
    mutating func decode(_ m: MidiMessage, device: String, time: Double = 0, map: MidiMap) -> MidiCommand? {
        let key = MidiBindingKey(device: device, m)
        if m.type == .cc, (32..<64).contains(m.number), map.binding(for: key) == nil {
            var hi = key
            hi.number -= 32
            guard let b = map.binding(for: hi), b.action.control.kind == .absolute, b.encoding == nil,
                  let v = msb[hi], fine.contains(hi) || abs(time - v.time) <= Self.pairWindow else { return nil }
            fine.insert(hi)
            return MidiCommand(binding: b, event: .value(Self.level(b, raw: v.value << 7 | m.value, bits: 14)))
        }
        guard let b = map.binding(for: key) else { return nil }
        switch b.action.control.kind {
        case .button, .hold:
            guard m.type != .pitchBend else { return nil }
            let down = (m.value > 0) != b.invert
            if !down && b.action.control.kind == .button { return nil }
            return MidiCommand(binding: b, event: down ? .press : .release)
        case .absolute:
            if let enc = b.encoding {
                guard m.type == .cc else { return nil }
                return MidiCommand(binding: b, event: .ticks(Self.ticks(b, enc.ticks(m.value))))
            }
            if m.type == .cc, m.number < 32 {
                msb[key] = (m.value, time)
                if fine.contains(key) { return nil }
            }
            return MidiCommand(binding: b, event: .value(Self.level(b, raw: m.value, bits: m.bits)))
        case .jog:
            guard m.type == .cc else { return nil }
            let t = Self.ticks(b, (b.encoding ?? .twosComplement).ticks(m.value))
            return t == 0 ? nil : MidiCommand(binding: b, event: .ticks(t))
        }
    }

    static func level(_ b: MidiBinding, raw: Int, bits: Int) -> Double {
        let c = b.action.control
        if c.bipolar {
            let x = MidiValue.bipolar(raw, bits: bits, deadZone: c.deadZone)
            return b.invert ? -x : x
        }
        let u = MidiValue.unit(raw, bits: bits)
        return b.invert ? 1 - u : u
    }

    private static func ticks(_ b: MidiBinding, _ t: Int) -> Int { b.invert ? -t : t }
}
