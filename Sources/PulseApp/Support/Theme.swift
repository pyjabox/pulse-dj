import AppKit
import PulseAudio
import PulseCore
import SwiftUI

/// A colour usable both by SwiftUI and by the Metal renderers
struct RGBA: Hashable {
    var r: Float, g: Float, b: Float, a: Float

    init(_ r: Float, _ g: Float, _ b: Float, _ a: Float = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    init(hex: UInt32, alpha: Float = 1) {
        r = Float((hex >> 16) & 0xff) / 255
        g = Float((hex >> 8) & 0xff) / 255
        b = Float(hex & 0xff) / 255
        a = alpha
    }

    func alpha(_ a: Float) -> RGBA { RGBA(r, g, b, a) }
    var simd: SIMD4<Float> { SIMD4(r, g, b, a) }
    var color: Color { Color(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: Double(a)) }
}

enum Theme {
    static let bg = RGBA(hex: 0x090B10)
    static let panel = RGBA(hex: 0x10131A)
    static let panel2 = RGBA(hex: 0x161A23)
    static let line = RGBA(hex: 0x232A36)
    static let text = RGBA(hex: 0xE6EBF5)
    static let dim = RGBA(hex: 0x8A94A8)
    static let faint = RGBA(hex: 0x4B5466)
    static let deckA = RGBA(hex: 0x00C8FF)
    static let deckB = RGBA(hex: 0xFF3344)
    static let green = RGBA(hex: 0x22E584)
    static let amber = RGBA(hex: 0xFFB020)
    static let orange = RGBA(hex: 0xF97316)
    static let hotCues = [RGBA(hex: 0x00E5FF), RGBA(hex: 0x22E584), RGBA(hex: 0xFFB020), RGBA(hex: 0xE879F9)]
    static let stemColors = [RGBA(hex: 0x60A5FA), RGBA(hex: 0x22E584), RGBA(hex: 0xFACC15), RGBA(hex: 0xF472B6)]

    static func deck(_ d: DeckID) -> RGBA { d == .a ? deckA : deckB }

    static func section(_ label: SectionLabel) -> RGBA {
        switch label {
        case .intro: RGBA(hex: 0x22E584)
        case .build: RGBA(hex: 0xFACC15)
        case .main: RGBA(hex: 0x60A5FA)
        case .peak: RGBA(hex: 0xF97316)
        case .breakdown: RGBA(hex: 0xA78BFA)
        case .outro: RGBA(hex: 0xFFB020)
        }
    }

    static func mono(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func ui(_ size: CGFloat, _ weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight)
    }
}

func formatTime(_ s: Double) -> String {
    guard s.isFinite else { return "--:--" }
    let t = max(0, s)
    let m = Int(t) / 60
    let sec = Int(t) % 60
    let tenth = Int((t - floor(t)) * 10)
    return String(format: "%d:%02d.%d", m, sec, tenth)
}

func formatDuration(_ s: Double) -> String {
    guard s.isFinite, s > 0 else { return "--:--" }
    return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
}

extension StyleInfo {
    var color: RGBA { RGBA(hex: colorHex) }
}
