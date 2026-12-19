import Foundation

enum MidiMessageType: String, Codable, Sendable {
    case note, cc, pitchBend
}

/// A MIDI 1.0 channel message a DJ controller sends: Note On / Off, Control Change, Pitch Bend
struct MidiMessage: Hashable, Sendable {
    var type: MidiMessageType
    /// 0…15
    var channel: Int
    /// Note or controller number (0 for pitch bend)
    var number: Int
    /// Velocity (0 = note off), 7-bit CC value, or 14-bit pitch bend (centre 8192)
    var value: Int

    var bits: Int { type == .pitchBend ? 14 : 7 }

    var label: String {
        switch type {
        case .note: "Note \(number) · ch \(channel + 1) · \(value == 0 ? "off" : "vel \(value)")"
        case .cc: "CC \(number) · ch \(channel + 1) · \(value)"
        case .pitchBend: "Pitch bend · ch \(channel + 1) · \(value)"
        }
    }
}

enum MidiParser {
    /// A channel voice message from its status and data bytes (note on with velocity 0 = note off)
    static func parse(status: UInt8, _ data1: UInt8, _ data2: UInt8) -> MidiMessage? {
        let ch = Int(status & 0x0F), d1 = Int(data1 & 0x7F), d2 = Int(data2 & 0x7F)
        switch status & 0xF0 {
        case 0x80: return MidiMessage(type: .note, channel: ch, number: d1, value: 0)
        case 0x90: return MidiMessage(type: .note, channel: ch, number: d1, value: d2)
        case 0xB0: return MidiMessage(type: .cc, channel: ch, number: d1, value: d2)
        case 0xE0: return MidiMessage(type: .pitchBend, channel: ch, number: 0, value: d2 << 7 | d1)
        default: return nil
        }
    }

    /// A Universal MIDI Packet word of type 2 (MIDI 1.0 channel voice); other types are ignored
    static func parse(ump word: UInt32) -> MidiMessage? {
        guard word >> 28 == 0x2 else { return nil }
        return parse(status: UInt8(truncatingIfNeeded: word >> 16), UInt8(truncatingIfNeeded: word >> 8), UInt8(truncatingIfNeeded: word))
    }

    /// Words in the UMP message starting with `word` (from its message type)
    static func wordCount(_ word: UInt32) -> Int {
        switch word >> 28 {
        case 0x0, 0x1, 0x2, 0x6, 0x7: 1
        case 0x3, 0x4, 0x8, 0x9, 0xA: 2
        case 0xB, 0xC: 3
        default: 4
        }
    }

    /// The UMP word for a message (MIDI 1.0 channel voice, group 0)
    static func ump(_ m: MidiMessage) -> UInt32 {
        let ch = UInt32(m.channel & 0x0F)
        let (status, d1, d2): (UInt32, UInt32, UInt32) = switch m.type {
        case .note: (m.value > 0 ? 0x90 : 0x80, UInt32(m.number & 0x7F), UInt32(m.value & 0x7F))
        case .cc: (0xB0, UInt32(m.number & 0x7F), UInt32(m.value & 0x7F))
        case .pitchBend: (0xE0, UInt32(m.value & 0x7F), UInt32((m.value >> 7) & 0x7F))
        }
        return 0x2 << 28 | (status | ch) << 16 | d1 << 8 | d2
    }
}

/// Absolute values to control units
enum MidiValue {
    /// 0…1 from a 7- or 14-bit value
    static func unit(_ raw: Int, bits: Int) -> Double {
        let top = (1 << bits) - 1
        return Double(min(max(raw, 0), top)) / Double(top)
    }

    /// −1…1 with the centre (64, or 8192 at 14 bits) at 0: flat within ±`deadZone`, continuous outside
    static func bipolar(_ raw: Int, bits: Int, deadZone: Double) -> Double {
        let centre = 1 << (bits - 1), top = (1 << bits) - 1
        let r = min(max(raw, 0), top)
        let x = r >= centre ? Double(r - centre) / Double(top - centre) : Double(r - centre) / Double(centre)
        guard abs(x) > deadZone else { return 0 }
        return (x < 0 ? -1 : 1) * (abs(x) - deadZone) / (1 - deadZone)
    }
}

/// How a relative control (jog wheel, endless encoder) encodes a signed step in 7 bits
enum MidiEncoding: String, Codable, CaseIterable, Sendable {
    /// 1…63 forward, 127…65 back (−1…−63)
    case twosComplement
    /// 64 = still: 65 = +1, 63 = −1
    case offset64
    /// Bit 6 is the sign: 1 = +1, 65 = −1
    case signBit

    func ticks(_ value: Int) -> Int {
        let v = value & 0x7F
        switch self {
        case .twosComplement: return v >= 64 ? v - 128 : v
        case .offset64: return v - 64
        case .signBit: return v & 0x40 != 0 ? -(v & 0x3F) : v & 0x3F
        }
    }

    /// Best guess from the first message of a turn: values around 64 are centred, near 0 / 127 two's complement
    static func guess(_ value: Int) -> MidiEncoding {
        (32...96).contains(value) ? .offset64 : .twosComplement
    }

    var label: String {
        switch self {
        case .twosComplement: "Relative (1 / 127)"
        case .offset64: "Relative (63 / 65)"
        case .signBit: "Relative (1 / 65)"
        }
    }
}

/// Pickup for absolute controls: a fader or knob takes over only once it reaches (or crosses) the value the
/// app holds, so one moved elsewhere (sync, a transition, the mouse) doesn't jump. Positions are 0…1.
struct MidiSoftTakeover: Sendable {
    static let threshold = 0.035
    /// A control in use keeps control (the app may not show its last value yet)
    static let holdTime = 0.06

    /// What this control set last, and when
    private var sent: (position: Double, time: Double)?
    /// Its previous position, taken or not
    private var previous: Double?

    mutating func accept(_ position: Double, current: Double, time: Double) -> Bool {
        defer { previous = position }
        let ok: Bool
        if let s = sent, abs(s.position - current) < 0.002 || time - s.time < Self.holdTime {
            ok = true // still where this control left it
        } else if abs(position - current) <= Self.threshold {
            ok = true
        } else if let p = previous, (p - current) * (position - current) <= 0 {
            ok = true // moved across it since the previous message
        } else {
            ok = false
        }
        if ok { sent = (position, time) }
        return ok
    }
}

/// Jog wheel speed: relative steps over a short sliding window (host-clock seconds)
struct MidiJogMotion: Sendable {
    var window = 0.08
    private var steps: [(time: Double, ticks: Int)] = []

    var isIdle: Bool { steps.isEmpty }

    mutating func add(_ ticks: Int, at time: Double) {
        steps.append((time, ticks))
        trim(time)
    }

    /// Steps per second
    mutating func speed(at time: Double) -> Double {
        trim(time)
        return Double(steps.reduce(0) { $0 + $1.ticks }) / window
    }

    mutating func reset() { steps.removeAll() }

    private mutating func trim(_ time: Double) {
        if let i = steps.firstIndex(where: { $0.time > time - window }) {
            if i > 0 { steps.removeFirst(i) }
        } else {
            steps.removeAll()
        }
    }
}
