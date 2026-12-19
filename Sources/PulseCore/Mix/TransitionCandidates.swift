import Foundation

/// How a transition is played. Port of web/src/audio/transitionRecipe.ts.
public enum TransitionStyle: String, CaseIterable, Sendable, Codable {
    case eqSwap = "eq-swap", filterBlend = "filter-blend", cut, vocalRide = "vocal-ride", stemBlend = "stem-blend", drumBridge = "drum-bridge"
    case echoOut = "echo-out"

    /// Played from the separated stems
    public var isStem: Bool { self == .vocalRide || self == .stemBlend || self == .drumBridge }

    /// What a stem style becomes without its stems (EQ / filter version of the same idea)
    public var fallback: TransitionStyle { self == .drumBridge ? .filterBlend : isStem ? .eqSwap : self }

    public var label: String {
        switch self {
        case .eqSwap: "Smooth swap"
        case .filterBlend: "Filter blend"
        case .cut: "Cut on the phrase"
        case .vocalRide: "Voice over beat"
        case .stemBlend: "Stem blend"
        case .drumBridge: "Drum bridge"
        case .echoOut: "Echo out"
        }
    }

    public var hint: String {
        switch self {
        case .eqSwap: "The next track comes in without bass or vocals, the crossfader glides to the middle, then bass and vocals swap in one move on the phrase"
        case .filterBlend: "The next track rises through a high-pass filter while this one filters away: smooth, for long blends and tracks without a clean intro"
        case .cut: "Straight cut on the downbeat: for an energy jump or when the tracks share little"
        case .vocalRide: "Stems: the next track's drums, then melody slip in; at the swap its bass and beat take over while this track's voice keeps singing over it, then fades on an echo. Never two voices at once"
        case .stemBlend: "Stems: each part crosses over on its own — drums first and longest, a clean bass swap, this voice leaves on an echo before the next one sings"
        case .drumBridge: "Stems: this track strips down to its drums, the next track's drums take over, then its music comes in. No chords overlap: safe when the keys clash"
        case .echoOut: "This track throws its last beats into an echo and goes; the echo rings on while the next track drops in on the one, at its own tempo. For a change of key, tempo or style"
        }
    }

    /// PULSE_TX_* code of the engine
    public var engineCode: Int32 {
        switch self {
        case .eqSwap: 0
        case .filterBlend: 1
        case .cut: 2
        case .vocalRide: 3
        case .stemBlend: 4
        case .drumBridge: 5
        case .echoOut: 6
        }
    }
}

public struct TransitionRecipe: Sendable, Hashable, Codable {
    public var fromTrackID: String
    public var toTrackID: String
    /// Bar of the outgoing track where the incoming one starts (bar 0 = first downbeat)
    public var startBarA: Int
    /// Bar of the incoming track that plays at that moment
    public var cueBarB: Int
    public var lengthBars: Int
    /// Bars from the start where bass + vocals hand over (or the cut)
    public var swapBars: Int
    public var style: TransitionStyle
    public var label: String?
    public var score: Int?
    public var reasons: [String] = []
    public var warnings: [String] = []
    /// Picked by the planner (vs. edited by hand)
    public var auto = true
    /// Beat-matched (the incoming deck synced); false: the incoming track plays at its own tempo, starting at
    /// the swap (cut, echo out) or, with `overlapUnsynced`, at the start (its beatless intro under this one)
    public var sync = true
    public var overlapUnsynced = false
    /// The engine's start mode: 0 synced, 1 in at the swap, 2 from the start, unsynced
    public var engineNoSync: Int32 { sync ? 0 : overlapUnsynced ? 2 : 1 }

    /// Pulse's rules: the swap on a phrase of both tracks (half the blend)
    public static func phraseSwapBars(_ style: TransitionStyle, _ length: Int) -> Int {
        if style == .cut { return length }
        if style == .echoOut { return max(1, length - 2) }
        return max(1, length / 2)
    }

    public init(fromTrackID: String, toTrackID: String, startBarA: Int, cueBarB: Int, lengthBars: Int, swapBars: Int,
                style: TransitionStyle, label: String? = nil, score: Int? = nil, reasons: [String] = [], warnings: [String] = [], auto: Bool = true) {
        self.fromTrackID = fromTrackID
        self.toTrackID = toTrackID
        self.startBarA = startBarA
        self.cueBarB = cueBarB
        self.lengthBars = lengthBars
        self.swapBars = swapBars
        self.style = style
        self.label = label
        self.score = score
        self.reasons = reasons
        self.warnings = warnings
        self.auto = auto
    }

    private enum CodingKeys: String, CodingKey {
        case fromTrackID, toTrackID, startBarA, cueBarB, lengthBars, swapBars, style, label, score, reasons, warnings, auto, sync,
             overlapUnsynced
    }

    /// Saved recipes stay readable when fields are added (missing ones take their defaults)
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(fromTrackID: try c.decode(String.self, forKey: .fromTrackID), toTrackID: try c.decode(String.self, forKey: .toTrackID),
                  startBarA: try c.decode(Int.self, forKey: .startBarA), cueBarB: try c.decode(Int.self, forKey: .cueBarB),
                  lengthBars: try c.decode(Int.self, forKey: .lengthBars), swapBars: try c.decode(Int.self, forKey: .swapBars),
                  style: try c.decode(TransitionStyle.self, forKey: .style), label: try c.decodeIfPresent(String.self, forKey: .label),
                  score: try c.decodeIfPresent(Int.self, forKey: .score), reasons: try c.decodeIfPresent([String].self, forKey: .reasons) ?? [],
                  warnings: try c.decodeIfPresent([String].self, forKey: .warnings) ?? [],
                  auto: try c.decodeIfPresent(Bool.self, forKey: .auto) ?? true)
        sync = try c.decodeIfPresent(Bool.self, forKey: .sync) ?? true
        overlapUnsynced = try c.decodeIfPresent(Bool.self, forKey: .overlapUnsynced) ?? false
    }

    /// Bars of the outgoing track the transition plays over from its start (stem techniques and echo-outs ring
    /// one bar more)
    public func barsOnOutgoing(stems: Bool) -> Int {
        lengthBars + ((style.isStem && stems) || style == .echoOut ? 1 : 0)
    }

    /// Shortened (16 → 8 → 4 → 2 bars, the swap moved with it) to end before the outgoing track does (`endBar`,
    /// its last whole bar); nil when it fits as it is, or nothing shorter does
    public func shortened(toEndBy endBar: Int, stems: Bool, swap: (TransitionStyle, Int) -> Int) -> TransitionRecipe? {
        guard startBarA + barsOnOutgoing(stems: stems) > endBar, style != .cut, style != .echoOut else { return nil }
        for L in [16, 8, 4, 2] where L < lengthBars {
            var r = self
            r.lengthBars = L
            r.swapBars = swap(style, L)
            if startBarA + r.barsOnOutgoing(stems: stems) <= endBar { return r }
        }
        return nil
    }

    /// Same transition (whatever the annotations)
    public func same(as o: TransitionRecipe?) -> Bool {
        guard let o else { return false }
        return fromTrackID == o.fromTrackID && toTrackID == o.toTrackID && startBarA == o.startBarA && cueBarB == o.cueBarB
            && lengthBars == o.lengthBars && swapBars == o.swapBars && style == o.style
    }

    /// Default swap point: leave a few bars at the end for the outgoing track to fade
    public static func defaultSwapBars(_ style: TransitionStyle, _ length: Int) -> Int {
        if style == .cut { return length }
        if style == .echoOut { return max(1, length - 2) }
        if style.isStem { return max(1, Int(jsRound(Double(length) / 2))) }
        if length <= 4 { return max(1, length - 1) }
        if length <= 8 { return length - 2 }
        return length - 4
    }
}

public func formatMixTime(_ t: Double) -> String {
    let s = max(0, t)
    return String(format: "%d:%02d", Int(s) / 60, Int(s) % 60)
}

// MARK: - rules

/// How the DJ wants this set mixed (Pulse's rules)
public enum MixMode: String, CaseIterable, Sendable, Codable {
    /// From both tracks' styles: club tracks blend long, songs short
    case auto
    /// Long blends (16–32 bars)
    case club
    /// Quick mixes: short blends, cuts and echo-outs, entering on a strong part
    case party
    /// Whole songs: mixes only in the outro, the next track from its start
    case songs

    public var label: String {
        switch self {
        case .auto: "Auto"
        case .club: "Club"
        case .party: "Party"
        case .songs: "Songs"
        }
    }

    public var help: String {
        switch self {
        case .auto: "Transition length and technique follow both tracks' styles: house blends long, disco / funk medium, songs (80s, chanson, pop, rock) short with cuts and echo-outs"
        case .club: "Long beat-matched blends (16–32 bars)"
        case .party: "Quick mixes: 4–8 bar blends, cuts and echo-outs on the phrase, entering the next track on a strong part"
        case .songs: "Whole songs: mixes only in the outro, the next track from its start"
        }
    }
}

/// Which rules the planner follows: the web app's, unchanged (what `pulse-lab golden` checks), or Pulse's
/// (swaps on both tracks' phrases, style-aware lengths and techniques, grid trust, echo-outs)
public struct PlannerRules: Sendable {
    public var improved: Bool
    public var mode: MixMode

    public static let web = PlannerRules(improved: false, mode: .auto)
    public static func pulse(_ mode: MixMode) -> PlannerRules { PlannerRules(improved: true, mode: mode) }
}

/// How a style mixes: long blends for club music, short ones (or cuts) for songs
enum StyleFamily: Int, Comparable {
    case slow, song, groove, club

    static func of(_ s: StyleInfo?) -> StyleFamily {
        switch s?.id {
        case "house", "nudisco", "dance90": .club
        case "disco", "funk", "tropical": .groove
        case "slow", "lounge": .slow
        default: .song
        }
    }

    static func < (a: StyleFamily, b: StyleFamily) -> Bool { a.rawValue < b.rawValue }

    /// Transition lengths in bars: preferred, allowed
    var lengths: (preferred: Set<Int>, allowed: [Int]) {
        switch self {
        case .club: ([16, 32], [8, 16, 32])
        case .groove: ([8, 16], [4, 8, 16])
        case .song: ([4, 8], [4, 8, 16])
        case .slow: ([4, 8], [4, 8])
        }
    }
}

// MARK: - candidates

/// Transition planner: scores (start in the outgoing track × entry point in the incoming track × length ×
/// technique) with DJ rules and returns the best distinct options. Port of transitionCandidates.ts, plus
/// Pulse's rules (`PlannerRules`).
public enum TransitionCandidates {
    private static func avg(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.reduce(0, +) / Double(xs.count) }

    private static func sectionStartsInBars(_ t: MixTrack) -> [(bar: Int, label: SectionLabel)] {
        t.sections.compactMap { s in t.barAt(s.start).map { (Int(jsRound($0)), s.label) } }
    }

    /// Ordered set (JavaScript Set keeps insertion order)
    private struct Ordered {
        var items: [Int] = []
        var seen = Set<Int>()
        mutating func add(_ v: Int) { if seen.insert(v).inserted { items.append(v) } }
    }

    /// A track's last whole bar: its audio ends there
    public static func endBar(_ t: MixTrack) -> Int { Int((t.barAt(t.duration - 0.3) ?? 0).rounded(.down)) }

    /// Where a track's phrases start: the 8-bar offset most of its sections agree on (0: from bar 0)
    public static func phraseOrigin(_ t: MixTrack) -> Int {
        var votes = [Int](repeating: 0, count: 8)
        for s in sectionStartsInBars(t) where s.bar > 0 { votes[((s.bar % 8) + 8) % 8] += 1 }
        let best = votes.indices.max { votes[$0] < votes[$1] } ?? 0
        return votes[best] >= 2 && votes[best] > votes[0] ? best : 0
    }

    static func onGrid(_ bar: Int, _ origin: Int, _ m: Int) -> Bool { ((bar - origin) % m + m) % m == 0 }

    static func snap(_ bar: Double, _ origin: Int, _ m: Int) -> Int { origin + Int(((bar - Double(origin)) / Double(m)).rounded()) * m }

    /// Everything the scoring needs about the pair, computed once
    struct Context {
        let A: MixTrack, B: MixTrack
        let contentA: TrackContent?, contentB: TrackContent?
        let rules: PlannerRules
        let nowBar: Double
        let firstBarB, lastBarA, lastBarB, outroBarA, introEndBarB, minStart: Int
        let keyRel: Camelot.Relation
        let keysKnown, keysCompatible: Bool
        let aSections, sectionsB: [(bar: Int, label: SectionLabel)]
        let aStarts, bStarts: [Int]
        // Pulse's rules
        let originA, originB: Int
        /// The outgoing track's last whole bar (its audio ends there)
        let endBarA: Int
        let family: StyleFamily
        let minTrust: Double
        let tempoGap: Double

        init?(_ A: MixTrack, _ B: MixTrack, nowA: Double, _ contentA: TrackContent?, _ contentB: TrackContent?, _ rules: PlannerRules) {
            guard A.bpm != nil, B.bpm != nil, let nowBar = A.barAt(nowA) else { return nil }
            self.A = A
            self.B = B
            self.contentA = contentA
            self.contentB = contentB
            self.rules = rules
            self.nowBar = nowBar
            firstBarB = Int((B.barAt(0) ?? 0).rounded(.up))
            lastBarA = Int((A.barAt(A.mix?.mixOutEnd ?? A.duration - 2) ?? 0).rounded(.down))
            lastBarB = Int((B.barAt(B.duration) ?? 0).rounded(.down))
            outroBarA = Int(jsRound(A.barAt(A.mix?.outroStart ?? A.duration * 0.85) ?? Double(lastBarA - 16)))
            introEndBarB = Int(jsRound(B.barAt(B.mix?.introEnd ?? 0) ?? Double(firstBarB)))
            minStart = Int((nowBar + 2.2).rounded(.up))
            keyRel = Camelot.relation(A.key, B.key)
            keysKnown = A.key != nil && B.key != nil
            keysCompatible = keyRel != .none
            aSections = TransitionCandidates.sectionStartsInBars(A)
            sectionsB = TransitionCandidates.sectionStartsInBars(B)
            aStarts = aSections.map(\.bar)
            bStarts = sectionsB.map(\.bar)
            endBarA = TransitionCandidates.endBar(A)
            originA = rules.improved ? TransitionCandidates.phraseOrigin(A) : 0
            originB = rules.improved ? TransitionCandidates.phraseOrigin(B) : 0
            switch rules.mode {
            case .auto: family = Swift.min(StyleFamily.of(A.style), StyleFamily.of(B.style))
            case .club: family = .club
            case .party: family = .song
            case .songs: family = .groove
            }
            minTrust = Swift.min(A.gridTrust, B.gridTrust)
            tempoGap = abs(TempoMatch.change(from: A.bpm ?? 120, to: B.bpm ?? 120))
        }

        func barA(_ k: Int) -> BarContent? { contentA?.at(k) }
        func barB(_ k: Int) -> BarContent? { contentB?.at(k) }
    }

    /// One option scored: its recipe and raw score (nil when it doesn't fit in the tracks)
    static func evaluate(_ c: Context, _ sA: Int, _ cB: Int, _ L: Int, _ style: TransitionStyle, swap: Int? = nil) -> (recipe: TransitionRecipe, score: Double)? {
        let A = c.A, B = c.B
        let lastBarA = c.lastBarA, lastBarB = c.lastBarB, outroBarA = c.outroBarA, introEndBarB = c.introEndBarB
        let keysKnown = c.keysKnown, keysCompatible = c.keysCompatible, firstBarB = c.firstBarB
        let bStarts = c.bStarts, aStarts = c.aStarts
        func barA(_ k: Int) -> BarContent? { c.barA(k) }
        func barB(_ k: Int) -> BarContent? { c.barB(k) }
        if sA + L > lastBarA + 4 || cB + L + 16 > lastBarB { return nil }
        // Pulse's rules: never past the end of the outgoing track's audio (the web app's allow 4 bars past its mix-out)
        if c.rules.improved && sA + L + (style.isStem || style == .echoOut ? 1 : 0) > c.endBarA { return nil }
        let s = swap ?? (c.rules.improved ? TransitionRecipe.phraseSwapBars(style, L) : TransitionRecipe.defaultSwapBars(style, L))
        var reasons: [(w: Double, t: String)] = []
        var warnings: [(w: Double, t: String)] = []
        var score = 50.0
        var known: [(a: BarContent, b: BarContent, k: Int)] = []
        for k in 0..<L { if let a = barA(sA + k), let b = barB(cB + k) { known.append((a, b, k)) } }

        if style == .echoOut {
            // nothing plays together but the echo: judge the exit and the entry
            if let before = barA(sA + s - 1), before.vocals > 0.5 {
                score += 4
                reasons.append((4, "The echo carries the last vocal line"))
            }
            if let at = barB(cB + s), at.beat != .none {
                score += 4
                reasons.append((4, "The next track drops in on its beat"))
            }
            if keysKnown && !keysCompatible {
                score += 8
                reasons.append((7, "No harmony overlaps: fine for \(A.key!)→\(B.key!)"))
            }
        } else if !known.isEmpty && style.isStem {
            // stems: never two voices at once by construction; judge what each technique needs instead
            let firstHalf = known.filter { $0.k < s }
            let secondHalf = known.filter { $0.k >= s }
            score += 8
            if style == .vocalRide {
                let ride = avg(secondHalf.map(\.a.vocals))
                let bVox = avg(known.map(\.b.vocals))
                let bDrums = avg(firstHalf.map(\.b.drums))
                if ride < 0.25 {
                    score -= 25
                    warnings.append((6, "Little voice left to ride over the beat"))
                } else {
                    score += 16 * min(1, ride / 0.6)
                    reasons.append((8, "\(A.artist)'s voice rides \(B.artist)'s beat"))
                }
                if bVox > 0.25 {
                    score -= 30 * bVox
                    warnings.append((6, "Mutes the next track's voice during the blend"))
                }
                if bDrums < 0.3 {
                    score -= 15
                    warnings.append((5, "The next track has little beat to ride on"))
                }
                if keysKnown && !keysCompatible {
                    score -= 40
                    warnings.append((9, "Voice over another key (\(A.key!)→\(B.key!))"))
                } else if keysKnown {
                    reasons.append((4, "Keys agree \(A.key!)→\(B.key!)"))
                }
                if let end = barB(cB + L), let before = barB(cB + L - 1), end.vocals > 0.5 && before.vocals < 0.3 {
                    score += 6
                    reasons.append((5, "Next voice enters right after"))
                }
            } else if style == .stemBlend {
                let bVoxEarly = avg(firstHalf.map(\.b.vocals))
                let aVoxLate = avg(secondHalf.map(\.a.vocals))
                score -= 25 * bVoxEarly + 10 * aVoxLate
                if bVoxEarly > 0.4 {
                    warnings.append((6, "Mutes the next track's first vocal line"))
                } else {
                    reasons.append((6, "Stems: one voice at a time, clean bass swap"))
                }
                if keysKnown && !keysCompatible {
                    let clash = avg(known.map { $0.a.melody * $0.b.melody })
                    score -= 25 * clash
                    if clash > 0.3 { warnings.append((7, "Keys clash (\(A.key!)→\(B.key!)) over melodic parts")) }
                }
            } else {
                // drum bridge: drums on both sides around the swap; no chords overlap
                let aDrums = avg(known.filter { $0.k >= s - 2 && $0.k < s + 2 }.map(\.a.drums))
                let bDrums = avg(known.filter { $0.k >= s && $0.k < s + 4 }.map(\.b.drums))
                if aDrums < 0.4 || bDrums < 0.4 {
                    score -= 25
                    warnings.append((6, "Not enough drums for a drum bridge"))
                } else {
                    reasons.append((5, "Drums carry the change"))
                }
                if keysKnown && !keysCompatible {
                    score += 12
                    reasons.append((7, "No chords overlap: safe for \(A.key!)→\(B.key!)"))
                }
            }
            let n = Double(known.count)
            let bothStraight = Double(known.filter { $0.a.beat == .straight && $0.b.beat == .straight }.count) / n
            let noBeat = Double(known.filter { $0.a.beat == .none && $0.b.beat == .none }.count) / n
            score += 8 * bothStraight - 8 * noBeat
            if noBeat > 0.4 { warnings.append((5, "No beat in either track for part of the blend")) }
            if style == .stemBlend, let before = barB(cB + s - 1), let at = barB(cB + s), at.vocals > 0.5 && before.vocals < 0.3 {
                score += 8
                reasons.append((6, "Vocals enter on the swap"))
            }
        } else if !known.isEmpty {
            // vocals over vocals (the incoming vocals are scooped until the swap, the outgoing after)
            let clashBars = style == .cut ? [] : known.filter { $0.a.vocals > 0.4 && $0.b.vocals > 0.4 }
            let vocalClash = avg(known.map { $0.a.vocals * $0.b.vocals * ($0.k >= s - 1 && $0.k <= s ? 1 : 0.45) })
            score -= 60 * vocalClash
            if clashBars.count >= 2 {
                warnings.append((9, "Vocals overlap \(clashBars.count) bars"))
            } else if style != .cut && avg(known.map(\.a.vocals)) < 0.2 && avg(known.map(\.b.vocals)) < 0.2 {
                reasons.append((6, "No vocals during the blend"))
            } else if clashBars.isEmpty {
                reasons.append((5, "No vocal overlap"))
            }
            // one melody at a time unless the keys agree
            let melodyClash = avg(known.map { $0.a.melody * $0.b.melody })
            if keysKnown && !keysCompatible && style != .cut {
                score -= 30 * melodyClash
                if melodyClash > 0.3 { warnings.append((7, "Keys clash (\(A.key!)→\(B.key!)) over melodic parts")) }
            } else if keysKnown && keysCompatible && melodyClash > 0.2 {
                score += 4
                reasons.append((3, "Keys agree \(A.key!)→\(B.key!)"))
            }
            let n = Double(known.count)
            let bothStraight = Double(known.filter { $0.a.beat == .straight && $0.b.beat == .straight }.count) / n
            let mismatch = Double(known.filter { ($0.a.beat == .broken && $0.b.beat == .straight) || ($0.a.beat == .straight && $0.b.beat == .broken) }.count) / n
            let noBeat = Double(known.filter { $0.a.beat == .none && $0.b.beat == .none }.count) / n
            score += 8 * bothStraight - 10 * mismatch - 8 * noBeat
            if bothStraight > 0.7 { reasons.append((3, "Both beats straight: easy to lock")) }
            if mismatch > 0.4 { warnings.append((5, "Different drum patterns during the blend")) }
            if noBeat > 0.4 { warnings.append((5, "No beat in either track for part of the blend")) }
            // cutting the outgoing vocal line mid-phrase at the swap
            if style != .cut, let before = barA(sA + s - 1), let after = barA(sA + s), before.vocals > 0.5 && after.vocals > 0.5 {
                score -= 10
                warnings.append((6, "Cuts a vocal line at the swap"))
            }
            if let before = barB(cB + s - 1), let at = barB(cB + s), at.vocals > 0.5 && before.vocals < 0.3 {
                score += 8
                reasons.append((6, "Vocals enter on the swap"))
            }
        } else {
            score -= 5
        }

        // energy hand-over: the incoming track should hold or lift the floor
        let eA = avg((0..<4).map { barA(sA + L - 4 + $0)?.energy ?? 0.5 })
        let eB = avg((0..<8).map { barB(cB + L + $0)?.energy ?? 0.5 })
        let dE = eB - eA
        score += dE >= -0.1 ? 6 : -18 * (-dE - 0.1)
        if dE > 0.15 { reasons.append((2, "Energy lifts")) }
        if dE < -0.3 { warnings.append((4, "Energy drops after the swap")) }

        // landing on section changes
        let swapB = cB + s
        let landB = bStarts.first { abs($0 - swapB) <= 1 }
        if let landB, style != .cut {
            score += 10
            let label = B.timeAtBar(Double(landB)).flatMap { B.sectionLabel(at: $0 + 0.5)?.rawValue } ?? "next section"
            reasons.append((5, "Swap lands on the next track's \(label)"))
        }
        if style == .cut && bStarts.contains(where: { abs($0 - swapB) <= 0 }) { score += 8 }
        if aStarts.contains(where: { abs($0 - sA) <= 0 }) { score += 4 }
        if aStarts.contains(where: { abs($0 - (sA + L)) <= 1 }) || abs(sA + L - lastBarA) <= 2 { score += 5 }

        // use the outgoing outro and the incoming intro as intended; leaving early costs a little
        if sA >= outroBarA - 8 {
            score += 8
            if cB <= introEndBarB { reasons.append((4, "Outro over intro")) }
        } else {
            let skipped = outroBarA - sA
            score -= min(16, Double(skipped) / 4)
            if skipped >= 32 { warnings.append((2, "Leaves \(skipped) bars before the outro")) }
        }
        if cB + L <= introEndBarB + 4 { score += 5 }
        // starting the next track deep inside skips most of it: only worth it when everything else fits
        let skippedB = cB - Swift.max(introEndBarB, firstBarB)
        if skippedB > 0 {
            score -= min(24, Double(skippedB) / 3)
            if skippedB >= 16, let t = B.timeAtBar(Double(cB)) { warnings.append((3, "Starts the next track \(formatMixTime(t)) in")) }
        }
        score += style == .cut ? -4 : L >= 16 ? 3 : 0

        if c.rules.improved { pulseRules(c, sA, cB, L, s, style, &score, &reasons, &warnings) }

        let label: String
        if style.isStem || style == .echoOut {
            label = style.label
        } else if style == .cut {
            label = "Cut on the phrase"
        } else if sA >= outroBarA - 8 && cB <= introEndBarB {
            label = "Outro over intro"
        } else if A.sectionLabel(at: A.timeAtBar(Double(sA)) ?? 0) == .breakdown {
            label = "Breakdown swap"
        } else if landB != nil {
            label = "Land on the next section"
        } else if sA < outroBarA - 8 {
            label = "Early mix"
        } else {
            label = "Blend"
        }
        // above 80 the scale is compressed so the best options still read differently (88, 94, 97…)
        let shown = Swift.max(0, Int(jsRound(score <= 80 ? score : 80 + 20 * (1 - exp(-(score - 80) / 40)))))
        let byWeight = { (x: [(w: Double, t: String)]) in x.enumerated().sorted { $0.element.w != $1.element.w ? $0.element.w > $1.element.w : $0.offset < $1.offset }.map(\.element.t) }
        var r = TransitionRecipe(fromTrackID: A.id, toTrackID: B.id, startBarA: sA, cueBarB: cB, lengthBars: L, swapBars: s,
                                 style: style, label: label, score: shown, reasons: byWeight(reasons), warnings: byWeight(warnings), auto: true)
        if style == .echoOut { r.sync = false }
        return (r, score)
    }

    /// Pulse's rules on top of the web app's: phrases, style, grid trust, tempo gap, the DJ's mode
    private static func pulseRules(_ c: Context, _ sA: Int, _ cB: Int, _ L: Int, _ s: Int, _ style: TransitionStyle,
                                   _ score: inout Double, _ reasons: inout [(w: Double, t: String)], _ warnings: inout [(w: Double, t: String)]) {
        let synced = style != .cut && style != .echoOut
        // the swap (or the cut, the exit) on a phrase of the outgoing track, and of the incoming one
        let swapA = sA + s, swapB = cB + s
        if onGrid(swapA, c.originA, 8) {
            score += 6
            reasons.append((3, style == .cut || style == .echoOut ? "On the phrase" : "Swap on the phrase"))
        } else if onGrid(swapA, c.originA, 4) {
            score += 2
        } else {
            score -= 12
            warnings.append((5, "Swap off the phrase"))
        }
        if onGrid(swapB, c.originB, 8) { score += 3 }
        if !onGrid(cB, c.originB, 4) && cB != c.firstBarB { score -= 6 }
        // length for the styles (or the DJ's mode)
        let lengths = c.family.lengths
        if synced && !lengths.preferred.contains(L) {
            score -= 8
            if L >= 16 && c.family <= .song { warnings.append((3, "Long blend for songs")) }
        }
        // an echo out stops the groove for a moment: worth it for a change (keys, tempo, a shaky grid, songs),
        // not between two club tracks that blend
        if style == .echoOut { score -= 12 }
        switch c.family {
        case .club:
            if synced && L >= 16 { score += 3 }
            if style == .echoOut || style == .cut { score -= 8 }
        case .groove:
            if style == .echoOut { score -= 3 }
        case .song, .slow:
            if style == .cut || style == .echoOut { score += 5 }
        }
        // a shaky grid (live drummer, drifting beats): long synced blends drift out of phase
        if synced {
            let risk = (1 - c.minTrust) * Swift.min(1, Double(L) / 16)
            score -= 28 * risk
            if c.minTrust < 0.6 && L >= 16 { warnings.append((7, "Beat grid uncertain (live drums): a shorter mix is safer")) }
        } else {
            score += 8 * (1 - c.minTrust)
        }
        // beyond 5 % of tempo change a long blend is heard; echo-outs and cuts hide it
        if c.tempoGap > 0.05 {
            let over = (c.tempoGap - 0.05) / 0.03
            if synced {
                score -= 4 * over * Double(L) / 8
                if L >= 16 { warnings.append((4, String(format: "Tempo %.0f %% apart: a shorter blend hides it", c.tempoGap * 100))) }
            } else {
                score += 4
            }
        }
        // party: in on the next track's strong part
        if c.rules.mode == .party, c.sectionsB.contains(where: { $0.bar == swapB && ($0.label == .main || $0.label == .peak) }) {
            score += 6
            reasons.append((5, "In on the next track's hook"))
        }
    }

    public static func plan(from A: MixTrack, to B: MixTrack, nowA: Double, contentA: TrackContent?, contentB: TrackContent?,
                            stems: Bool, max: Int = 4, rules: PlannerRules = .web) -> [TransitionRecipe] {
        guard let c = Context(A, B, nowA: nowA, contentA, contentB, rules) else { return [] }
        if c.minStart > c.lastBarA - 2 { return [] }
        var candidates: [(recipe: TransitionRecipe, score: Double, order: Int)] = []
        func add(_ sA: Int, _ cB: Int, _ L: Int, _ style: TransitionStyle, swap: Int? = nil) {
            if let r = evaluate(c, sA, cB, L, style, swap: swap) { candidates.append((r.recipe, r.score, candidates.count)) }
        }
        if rules.improved { pulseOptions(c, stems: stems, add) } else { webOptions(c, stems: stems, add) }

        let sorted = candidates.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        var picked: [TransitionRecipe] = []
        for c in sorted {
            if picked.count >= max { break }
            // distinct options: another start, or another technique for the same moment
            if picked.contains(where: { abs($0.startBarA - c.recipe.startBarA) < 8 && $0.style == c.recipe.style }) { continue }
            // Pulse's rules: at most two of a technique, so the choices differ
            if rules.improved && picked.filter({ $0.style == c.recipe.style }).count >= 2 { continue }
            picked.append(c.recipe)
        }
        return picked
    }

    /// The web app's candidates
    private static func webOptions(_ c: Context, stems: Bool, _ add: (Int, Int, Int, TransitionStyle, Int?) -> Void) {
        var startsA = Ordered()
        var b0 = Int((Double(c.minStart) / 8).rounded(.up)) * 8
        while b0 <= c.lastBarA - 4 {
            startsA.add(b0)
            b0 += 8
        }
        for s in c.aSections where s.bar >= c.minStart && s.bar <= c.lastBarA - 4 { startsA.add(s.bar) }
        if c.outroBarA >= c.minStart { startsA.add(c.outroBarA) }

        var cuesB = Ordered()
        cuesB.add(c.firstBarB)
        if let mix = c.B.mix, let mi = c.B.barAt(mix.mixIn) { cuesB.add(Swift.max(c.firstBarB, Int(jsRound(mi)))) }
        let reach = Double(c.firstBarB) + Swift.max(32, Double(c.lastBarB - c.firstBarB) * 0.4)
        for s in c.sectionsB where s.bar >= c.firstBarB && Double(s.bar) <= reach { cuesB.add(s.bar) }
        // entry points timed so that the swap lands exactly on one of B's section changes
        for s in c.sectionsB {
            for L in [8, 16, 32] {
                let cue = s.bar - TransitionRecipe.defaultSwapBars(.eqSwap, L)
                if cue >= c.firstBarB && s.bar <= c.firstBarB + 96 { cuesB.add(cue) }
            }
        }
        for sA in startsA.items {
            for cB in cuesB.items {
                let startB = c.barB(cB)
                let noDrumsAtStart = startB == nil || startB!.beat == .none
                for L in [8, 16, 32] {
                    add(sA, cB, L, noDrumsAtStart ? .filterBlend : .eqSwap, nil)
                    if stems {
                        add(sA, cB, L, .vocalRide, nil)
                        add(sA, cB, L, .stemBlend, nil)
                        if L <= 16 { add(sA, cB, L, .drumBridge, nil) }
                    }
                }
                add(sA, cB, 2, .cut, nil)
            }
        }
    }

    /// Pulse's candidates: starts, swaps, cuts and exits on phrases; lengths for the styles; echo-outs
    private static func pulseOptions(_ c: Context, stems: Bool, _ add: (Int, Int, Int, TransitionStyle, Int?) -> Void) {
        let songs = c.rules.mode == .songs
        // phrase starts of the outgoing track (and its sections, its outro), on its own phrase grid
        var phrases = Ordered()
        var b0 = snap(Double(c.minStart), c.originA, 8)
        if b0 < c.minStart { b0 += 8 }
        while b0 <= c.lastBarA {
            phrases.add(b0)
            b0 += 8
        }
        for s in c.aSections where s.bar >= c.minStart && s.bar <= c.lastBarA { phrases.add(snap(Double(s.bar), c.originA, 4)) }
        if c.outroBarA >= c.minStart { phrases.add(snap(Double(c.outroBarA), c.originA, 4)) }
        let starts = phrases.items.filter { $0 >= c.minStart && (!songs || $0 >= c.outroBarA - 8) }

        // entry points of the incoming track, on its phrase grid
        let lengths = c.family.lengths.allowed
        var cues = Ordered()
        cues.add(c.firstBarB)
        if let mix = c.B.mix, let mi = c.B.barAt(mix.mixIn) { cues.add(Swift.max(c.firstBarB, snap(mi, c.originB, 4))) }
        if !songs {
            let reach = Double(c.firstBarB) + Swift.max(32, Double(c.lastBarB - c.firstBarB) * 0.4)
            for s in c.sectionsB where s.bar >= c.firstBarB && Double(s.bar) <= reach { cues.add(snap(Double(s.bar), c.originB, 4)) }
            // timed so that the swap lands on one of its section changes
            for s in c.sectionsB where s.bar <= c.firstBarB + 96 {
                for L in lengths {
                    let cue = snap(Double(s.bar), c.originB, 4) - TransitionRecipe.phraseSwapBars(.eqSwap, L)
                    if cue >= c.firstBarB { cues.add(cue) }
                }
            }
        }
        let entries = cues.items.filter { $0 == c.firstBarB || onGrid($0, c.originB, 4) }

        for p in starts {
            for cB in entries {
                let startB = c.barB(cB)
                let noDrumsAtStart = startB == nil || startB!.beat == .none
                for L in lengths {
                    // the swap at half the blend lands on the phrase p: the blend starts half a blend earlier
                    let half = TransitionRecipe.phraseSwapBars(.eqSwap, L)
                    for sA in [p, p - half] where sA >= c.minStart {
                        add(sA, cB, L, noDrumsAtStart ? .filterBlend : .eqSwap, nil)
                        if stems && L >= 8 {
                            add(sA, cB, L, .vocalRide, nil)
                            add(sA, cB, L, .stemBlend, nil)
                            if L <= 16 { add(sA, cB, L, .drumBridge, nil) }
                        }
                    }
                }
                // a cut on the phrase: the next track's entry bar exactly on p
                if p - 1 >= c.minStart { add(p - 1, cB - 1 >= c.firstBarB ? cB - 1 : cB, 1, .cut, 1) }
                // echo out: the last bar thrown into the echo, the next track on p, the echo ringing 2 bars
                if p - 1 >= c.minStart && p >= c.outroBarA - 16 { add(p - 1, cB - 1 >= c.firstBarB ? cB - 1 : cB, 3, .echoOut, 1) }
            }
        }
    }

    /// The score, reasons and warnings of any recipe (a hand-edited one keeps them), with the given rules
    public static func rescore(_ r: TransitionRecipe, from A: MixTrack, to B: MixTrack, nowA: Double, contentA: TrackContent?,
                               contentB: TrackContent?, rules: PlannerRules) -> TransitionRecipe {
        guard let c = Context(A, B, nowA: nowA, contentA, contentB, rules),
              let e = evaluate(c, r.startBarA, r.cueBarB, r.lengthBars, r.style, swap: r.swapBars) else { return r }
        var out = r
        out.score = e.recipe.score
        out.reasons = e.recipe.reasons
        out.warnings = e.recipe.warnings
        return out
    }

    /// "5:11 → from 0:00 · 16 bars · swap 5:34"
    /// Tempos too far apart to beat-match (the incoming track would have to play more than `TempoMatch.reach`
    /// off its own tempo). With Pulse's rules: an echo out on a phrase of A's outro, a cut into B's first full
    /// section, B's beatless intro under A's last bars (unsynced) when it has one, and a plain cut; the web
    /// app's rules: the plain cut only.
    public static func tempoJump(from A: MixTrack, to B: MixTrack, nowA: Double, playingBpm: Double, change: Double,
                                 contentB: TrackContent? = nil, rules: PlannerRules = .web) -> [TransitionRecipe] {
        guard let nowBar = A.barAt(nowA), let bBpm = B.bpm else { return [] }
        let outro = A.barAt(A.mix?.outroStart ?? A.duration * 0.85) ?? nowBar + 16
        let earliest = nowBar + 2
        let originA = rules.improved ? phraseOrigin(A) : 0
        let cutBar = rules.improved ? snap(Swift.max(outro, earliest), originA, 8) + (snap(Swift.max(outro, earliest), originA, 8) < Int(earliest.rounded(.up)) ? 8 : 0)
            : Int((Swift.max(outro, earliest) / 4).rounded(.up)) * 4
        let firstBarB = Swift.max(0, Int((B.barAt(0) ?? 0).rounded(.up)))
        let cue = B.mix.flatMap { B.barAt($0.mixIn) }.map { Swift.max(0, Int($0.rounded())) } ?? firstBarB
        let why = String(format: "%.0f → %.0f BPM: beat-matching would need %+.0f %%", playingBpm, bBpm, change * 100)
        func make(_ start: Int, _ cueB: Int, _ L: Int, _ swap: Int, _ style: TransitionStyle, _ label: String, _ how: String) -> TransitionRecipe {
            var r = TransitionRecipe(fromTrackID: A.id, toTrackID: B.id, startBarA: start, cueBarB: cueB, lengthBars: L, swapBars: swap,
                                     style: style, label: label)
            r.sync = false
            r.reasons = [why, how]
            return r
        }
        let plain = make(cutBar - 1, cue, 1, 1, .cut, "Tempo jump · clean cut", "a cut on the phrase, the new track at its own tempo")
        guard rules.improved else { return [plain] }
        let end = endBar(A)
        var out = [make(cutBar - 1, Swift.max(firstBarB, cue - 1), 3, 1, .echoOut, "Tempo jump · echo out",
                        "the last bar into the echo, the new track on the one at its own tempo")]
        // in on its first full section (drums playing)
        let main = B.sections.first { ($0.label == .main || $0.label == .peak) && (B.barAt($0.start) ?? 0) > Double(cue) }
        if let m = main, let bar = B.barAt(m.start).map({ Int(jsRound($0)) }), bar - firstBarB <= 48 {
            out.append(make(cutBar - 1, bar - 1, 1, 1, .cut, "Tempo jump · cut to the \(m.label.rawValue)", "straight into its \(m.label.rawValue), at its own tempo"))
        }
        // its intro has no beat: it can play under this one's last bars without being beat-matched
        if let content = contentB, (0..<8).allSatisfy({ content.at(firstBarB + $0).map { $0.beat == .none } ?? false }) {
            var r = make(cutBar - 8, firstBarB, 8, 4, .filterBlend, "Tempo jump · beatless intro", "its beatless intro under this track's last bars, no beat-matching needed")
            r.overlapUnsynced = true
            out.append(r)
        }
        // the ones that would run past the end of this track's audio are left out (the plain cut stays)
        out = out.filter { $0.startBarA + $0.barsOnOutgoing(stems: false) <= end }
        out.append(plain)
        return out
    }

    public static func describe(_ r: TransitionRecipe, _ A: MixTrack, _ B: MixTrack) -> String {
        let tA = A.timeAtBar(Double(r.startBarA)), tB = B.timeAtBar(Double(r.cueBarB)), tS = A.timeAtBar(Double(r.startBarA + r.swapBars))
        var s = "\(tA.map(formatMixTime) ?? "?") → from \(tB.map(formatMixTime) ?? "?") · \(r.lengthBars) bars"
        if r.style != .cut, let tS { s += " · swap \(formatMixTime(tS))" }
        return s
    }
}
