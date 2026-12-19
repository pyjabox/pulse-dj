import Foundation

/// Musical style of a track from its crate (folder) or genre tag, and which styles follow each other
/// naturally on a dancefloor. Port of web/src/audio/styles.ts.
public struct StyleInfo: Hashable, Sendable {
    public var id: String
    public var label: String
    public var short: String
    public var colorHex: UInt32
}

public enum StyleMode: String, CaseIterable, Sendable, Codable {
    case same, close, any

    /// Minimum compatibility allowed (the "same" mode also requires the same style)
    public var minCompat: Double {
        switch self {
        case .same: 1
        case .close: 0.45
        case .any: 0
        }
    }

    public var label: String {
        switch self {
        case .same: "Same"
        case .close: "Close"
        case .any: "Any"
        }
    }

    public var help: String {
        switch self {
        case .same: "Stay in the same style (switches to the closest style only when it runs out of tracks)"
        case .close: "Same style first, or a style that flows naturally (e.g. House → Disco Edits, Disco → Funk). Never a clash like House → 80s."
        case .any: "Style counts only a little: tempo, key and sound decide"
        }
    }
}

public enum Styles {
    private struct Def {
        let info: StyleInfo
        let regex: NSRegularExpression
        init(_ id: String, _ label: String, _ short: String, _ color: UInt32, _ pattern: String) {
            info = StyleInfo(id: id, label: label, short: short, colorHex: color)
            regex = try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
    }

    private static let defs: [Def] = [
        Def("slow", "Slows", "SLOW", 0xF9A8D4, #"^slows?\b|ballad|slow ?dance"#),
        Def("house", "House / Electro", "HOUSE", 0xA78BFA, #"^dance ?[13]$|house|techno|electro|club|tech|minimal|trance"#),
        Def("nudisco", "Disco Edits", "EDITS", 0xF472B6, #"^dance ?2$|nu.?disco|re.?edit|edits?\b"#),
        Def("disco", "Disco", "DISCO", 0xFBBF24, #"disco"#),
        Def("funk", "Funk / Soul", "FUNK", 0xFB923C, #"funk|boogie|soul|r.?n.?b|motown"#),
        Def("dance90", "90s–00s Dance", "90s", 0x34D399, #"^90|90s|00s|2000|eurodance|french touch"#),
        Def("chanson", "Chansons FR / Fête", "FÊTE", 0xFACC15, #"chanson|f[êe]te|singalong|vari[ée]t[ée]"#),
        Def("eighties", "80s", "80s", 0xE879F9, #"^80|80s|ann[ée]es? ?80|new wave"#),
        Def("pop", "Pop", "POP", 0x60A5FA, #"pop|no[eë]l|christmas|xmas"#),
        Def("rock", "Rock", "ROCK", 0xF87171, #"rock|blues|punk|indie"#),
        Def("tropical", "Zouk / Tropical", "ZOUK", 0x2DD4BF, #"zouk|latin|tropical|reggae|kuduro|afro|salsa|kompa|kizomba|dancehall|cumbia|bachata"#),
        Def("lounge", "Lounge / Warm-up", "LOUNGE", 0x94A3B8, #"ambian|lounge|chill|downtempo|dinner|ap[ée]ro|warm|balearic"#),
    ]

    private static let known = Set(defs.map(\.info.id))

    /// Symmetric compatibility (1 = same style). Pairs not listed are clashes (0.1).
    private static let compat: [String: Double] = {
        let pairs: [(String, String, Double)] = [
            ("house", "nudisco", 0.8), ("house", "dance90", 0.55), ("house", "disco", 0.45), ("house", "lounge", 0.45),
            ("house", "tropical", 0.35), ("house", "pop", 0.35), ("house", "funk", 0.3), ("house", "eighties", 0.15),
            ("nudisco", "disco", 0.85), ("nudisco", "funk", 0.65), ("nudisco", "lounge", 0.6), ("nudisco", "eighties", 0.55),
            ("nudisco", "dance90", 0.5), ("nudisco", "pop", 0.45), ("nudisco", "rock", 0.25), ("nudisco", "tropical", 0.25),
            ("disco", "funk", 0.9), ("disco", "eighties", 0.6), ("disco", "pop", 0.5), ("disco", "dance90", 0.45),
            ("disco", "lounge", 0.45), ("disco", "tropical", 0.35), ("disco", "rock", 0.3),
            ("funk", "eighties", 0.55), ("funk", "pop", 0.55), ("funk", "lounge", 0.45), ("funk", "dance90", 0.4),
            ("funk", "rock", 0.4), ("funk", "tropical", 0.4),
            ("eighties", "dance90", 0.7), ("eighties", "pop", 0.65), ("eighties", "rock", 0.6), ("eighties", "tropical", 0.35),
            ("eighties", "lounge", 0.2),
            ("dance90", "pop", 0.7), ("dance90", "tropical", 0.4), ("dance90", "rock", 0.2), ("dance90", "lounge", 0.2),
            ("pop", "tropical", 0.5), ("pop", "rock", 0.45), ("pop", "lounge", 0.25),
            ("tropical", "lounge", 0.3), ("rock", "lounge", 0.15), ("rock", "tropical", 0.1),
            ("chanson", "eighties", 0.7), ("chanson", "disco", 0.6), ("chanson", "tropical", 0.55), ("chanson", "rock", 0.5),
            ("chanson", "pop", 0.5), ("chanson", "dance90", 0.45), ("chanson", "funk", 0.45), ("chanson", "nudisco", 0.3),
            ("chanson", "lounge", 0.15), ("chanson", "house", 0.1),
            // Slows are a deliberate choice: never picked automatically in Close mode
            ("slow", "eighties", 0.3), ("slow", "pop", 0.3), ("slow", "lounge", 0.3), ("slow", "chanson", 0.25), ("slow", "funk", 0.2),
        ]
        var m: [String: Double] = [:]
        for (a, b, v) in pairs {
            m["\(a)|\(b)"] = v
            m["\(b)|\(a)"] = v
        }
        return m
    }()

    /// Genre tags that are ratings / codes rather than styles (e.g. "7X")
    private static let notAGenre = try! NSRegularExpression(pattern: #"^\s*(\d+\s*x?|x+|\*+|-)\s*$"#, options: [.caseInsensitive])

    private static func classify(_ text: String) -> StyleInfo? {
        let range = NSRange(text.startIndex..., in: text)
        return defs.first { $0.regex.firstMatch(in: text, range: range) != nil }?.info
    }

    /// Crate name first, then a usable genre tag, else the crate itself as a style
    public static func style(folder: String, genre: String?) -> StyleInfo? {
        let folder = folder.trimmingCharacters(in: .whitespaces)
        var g = genre?.trimmingCharacters(in: .whitespaces) ?? ""
        if notAGenre.firstMatch(in: g, range: NSRange(g.startIndex..., in: g)) != nil { g = "" }
        if !folder.isEmpty, let s = classify(folder) { return s }
        if !g.isEmpty, let s = classify(g) { return s }
        let name = folder.isEmpty ? g : folder
        guard !name.isEmpty else { return nil }
        return StyleInfo(id: "crate:\(name.lowercased())", label: name, short: String(name.prefix(6)).uppercased(), colorHex: 0x64748B)
    }

    /// 0...1 how naturally style B follows style A (unknown styles are neutral)
    public static func compatibility(_ a: StyleInfo?, _ b: StyleInfo?) -> Double {
        guard let a, let b else { return 0.5 }
        if a.id == b.id { return 1 }
        if !known.contains(a.id) || !known.contains(b.id) { return 0.4 }
        return compat["\(a.id)|\(b.id)"] ?? 0.1
    }
}

/// Camelot keys (e.g. "8A")
public enum Camelot {
    public enum Relation: String, Sendable { case exact, harmonic, relative, none }

    public static func parse(_ key: String?) -> (num: Int, letter: Character)? {
        guard var k = key?.trimmingCharacters(in: .whitespaces).uppercased(), k.count >= 2 else { return nil }
        if k.hasPrefix("0") { k.removeFirst() }
        guard let letter = k.last, letter == "A" || letter == "B", let n = Int(k.dropLast()), (1...12).contains(n) else { return nil }
        return (n, letter)
    }

    public static func relation(_ a: String?, _ b: String?) -> Relation {
        guard let x = parse(a), let y = parse(b) else { return .none }
        if x.num == y.num && x.letter == y.letter { return .exact }
        if x.num == y.num { return .relative }
        if x.letter == y.letter {
            let d = abs(x.num - y.num)
            if d == 1 || d == 11 { return .harmonic }
        }
        return .none
    }
}
