import Foundation

/// "Intro over outro" plan from the pre-analysis. Port of web/src/audio/transitionPlanner.ts
/// (it now only weighs the suggestions: transitions themselves come from TransitionCandidates).
public struct TransitionPlan: Sendable {
    public var dropTimeA: Double
    public var swapTimeA: Double
    public var endTimeA: Double
    public var cueTimeB: Double
    public var overlapBars: Int
    public var fadeBars: Int
    public var late: Bool
    public var quality: Double

    public static func plan(_ outgoing: MixTrack, _ incoming: MixTrack, nowA: Double) -> TransitionPlan? {
        guard outgoing.bpm != nil, incoming.bpm != nil, let mixA = outgoing.mix, let mixB = incoming.mix,
              let outStart = outgoing.barAt(mixA.outroStart), let outEnd = outgoing.barAt(mixA.mixOutEnd),
              let nowBar = outgoing.barAt(nowA), let introEndB = incoming.barAt(mixB.introEnd),
              incoming.barAt(mixB.mixIn) != nil, let firstBarB = incoming.barAt(0) else { return nil }
        let startBarA = Int(jsRound(outStart)), endBarA = Int(jsRound(outEnd))
        let introBars = mixB.introBars
        var overlap = introBars >= 16 ? 16 : introBars >= 8 ? 8 : 4
        let outroRoom = endBarA - startBarA - 2
        while overlap > 4 && overlap > outroRoom { overlap /= 2 }
        var dropBar = startBarA
        if dropBar + overlap + 2 > endBarA { dropBar = endBarA - overlap - 2 }
        var late = false
        if Double(dropBar) < nowBar + 1.5 {
            late = true
            let phase = ((startBarA % 4) + 4) % 4
            dropBar = Int(((nowBar + 1.5 - Double(phase)) / 4).rounded(.up)) * 4 + phase
            let room = endBarA - dropBar - 2
            if room < overlap { overlap = max(4, Int((Double(room) / 4).rounded(.down)) * 4) }
        }
        let swapBar = dropBar + overlap
        let fadeBars = max(2, min(4, endBarA + 1 - swapBar))
        let endBar = swapBar + fadeBars
        let minCue = Int((firstBarB - 1e-6).rounded(.up))
        var cueBarB = Int(jsRound(introEndB)) - overlap
        if cueBarB < minCue { cueBarB = minCue }
        guard let drop = outgoing.timeAtBar(Double(dropBar)), let swap = outgoing.timeAtBar(Double(swapBar)),
              let end = outgoing.timeAtBar(Double(endBar)), let cue = incoming.timeAtBar(Double(cueBarB)) else { return nil }
        let pastEnd = drop > outgoing.duration - 4
        let quality = max(0, min(1, 0.4 * mixB.introQuality + 0.3 * mixA.outroQuality
                + (overlap >= 16 ? 0.2 : overlap >= 8 ? 0.15 : 0.05) + (late ? 0 : 0.1) - (pastEnd ? 0.4 : 0)))
        return TransitionPlan(dropTimeA: drop, swapTimeA: swap, endTimeA: min(end, outgoing.duration), cueTimeB: max(0, cue),
                              overlapBars: overlap, fadeBars: fadeBars, late: late, quality: quality)
    }
}

// MARK: - suggestions

/// A candidate next track. Port of web/src/audio/suggestions.ts.
public struct SuggestedTrack: Sendable {
    public var track: MixTrack
    /// 0...100
    public var score: Int
    /// Unclamped, to rank candidates that all score low
    public var rawScore: Double
    public var reasons: [String]
    public var bpmDiff: Double?
    public var keyMatch: Camelot.Relation
    public var energy: Int?
    public var energyDelta: Int?
    public var similarity: Double?
    public var style: StyleInfo?
    /// 0...1 how naturally this style follows the playing one (1 = same style)
    public var styleCompat: Double
    public var plan: TransitionPlan?
}

public enum Suggestions {
    /// Every candidate scored against the source track, best first (no score floor, no style filter)
    public static func score(tracks: [MixTrack], source: MixTrack, effectiveSourceBpm: Double?, exclude: Set<String>,
                             profiles: [String: TrackProfile], sourceTime: Double, styleMode: StyleMode = .close,
                             planTop: Int = 24) -> [SuggestedTrack] {
        let refBpm = effectiveSourceBpm ?? source.bpm
        let refKey = source.key
        let refStyle = source.style
        let refArtist = source.artist.trimmingCharacters(in: .whitespaces).lowercased()
        let srcProfile = profiles[source.id]
        var scored: [(s: SuggestedTrack, order: Int)] = []

        for cand in tracks {
            if exclude.contains(cand.id) || cand.id == source.id { continue }
            var score = 0.0
            var reasons: [(w: Double, t: String)] = []

            // 1. tempo (max 27): within ±2 % plays with clean resampling, no time-stretch
            var bpmDiff: Double?
            if let ref = refBpm, let bpm = cand.bpm {
                let direct = abs(bpm - ref) / ref
                let octave = min(abs(bpm * 2 - ref), abs(bpm / 2 - ref)) / ref
                bpmDiff = jsRound((bpm - ref) * 10) / 10
                if direct <= 0.005 {
                    score += 27
                    reasons.append((6, "Same tempo"))
                } else if direct <= 0.02 {
                    score += 25 - (direct - 0.005) / 0.015 * 3.5
                    reasons.append((4, "Tempo \(bpmDiff! > 0 ? "+" : "")\(String(format: "%.1f", direct * 100))%"))
                } else if direct <= 0.04 {
                    score += 20 - (direct - 0.02) / 0.02 * 5.5
                } else if direct <= 0.06 {
                    score += 11
                } else if octave <= 0.03 {
                    score += 15
                    reasons.append((2, "Half/double tempo"))
                } else {
                    score -= 14
                }
            } else {
                score += 7
            }

            // 2. harmonic key (max 20; estimated keys count a bit less)
            let keyMatch = Camelot.relation(refKey, cand.key)
            let keyTrust = source.keyDetected || cand.keyDetected ? 0.85 : 1
            switch keyMatch {
            case .exact:
                score += 20 * keyTrust
                reasons.append((5, "Same key \(cand.key ?? "")"))
            case .harmonic:
                score += 18 * keyTrust
                reasons.append((4, "Harmonic \(refKey ?? "")→\(cand.key ?? "")"))
            case .relative:
                score += 15 * keyTrust
                reasons.append((3, "Relative key \(cand.key ?? "")"))
            case .none:
                if refKey == nil || cand.key == nil { score += 8 } else if !source.keyDetected && !cand.keyDetected { score -= 5 }
            }

            // 3. musical style (max 20): same style > a style that flows naturally > a clash
            let candStyle = cand.style
            let compat = Styles.compatibility(refStyle, candStyle)
            score += (styleMode == .any ? 8 : 20) * pow(compat, 1.5)
            if styleMode != .any && compat < 0.3 { score -= 10 }
            if let rs = refStyle, let cs = candStyle {
                if compat >= 1 {
                    reasons.append((1, "Same style"))
                } else if compat >= 0.6 {
                    reasons.append((3, "Style \(rs.short)→\(cs.short)"))
                } else {
                    reasons.append((2, "Style change →\(cs.short)"))
                }
            }

            // 4. sound & groove similarity (max 16)
            let candProfile = profiles[cand.id]
            let sim = LibraryProfiles.similarity(srcProfile, candProfile)
            if let sim {
                score += 16 * min(1, max(0, (sim - 0.35) / 0.55))
                if sim >= 0.72 { reasons.append((4 + sim, "Similar sound \(Int(jsRound(sim * 100)))%")) }
            }

            // 5. energy flow (max 9): hold or lift the dancefloor, avoid big drops
            var energyDelta: Int?
            if let sp = srcProfile, let cp = candProfile {
                let d = cp.energy - sp.energy
                energyDelta = d
                score += [-2: 3.5, -1: 6.5, 0: 8, 1: 9, 2: 4.5][d] ?? 1
                if d == 1 { reasons.append((2, "Energy +1")) }
                if d <= -3 { reasons.append((1, "Energy \(d)")) }
            }

            // 6. mixability: a DJ-friendly intro
            if let mix = cand.mix {
                score += 7 * mix.introQuality
                if mix.beatlessIntroBars >= 16 { score -= 4 }
                if mix.introBars >= 16 { reasons.append((2.5, "\(mix.introBars)-bar intro")) }
            }

            // 7. freshness
            if cand.played { score -= 45 }
            if cand.artist.trimmingCharacters(in: .whitespaces).lowercased() == refArtist { score -= 6 }

            let topReasons = reasons.enumerated()
                .sorted { $0.element.w != $1.element.w ? $0.element.w > $1.element.w : $0.offset < $1.offset }
                .prefix(3).map(\.element.t)
            scored.append((SuggestedTrack(track: cand, score: max(0, min(100, Int(jsRound(score)))), rawScore: score,
                                          reasons: Array(topReasons), bpmDiff: bpmDiff, keyMatch: keyMatch,
                                          energy: candProfile?.energy, energyDelta: energyDelta, similarity: sim,
                                          style: candStyle, styleCompat: compat, plan: nil), scored.count))
        }

        func byScore(_ a: (s: SuggestedTrack, order: Int), _ b: (s: SuggestedTrack, order: Int)) -> Bool {
            if a.s.rawScore != b.s.rawScore { return a.s.rawScore > b.s.rawScore }
            let da = abs(a.s.bpmDiff ?? 99), db = abs(b.s.bpmDiff ?? 99)
            if da != db { return da < db }
            return a.order < b.order
        }
        scored.sort(by: byScore)
        // planned transition quality, for the front runners only (≤ 5 points)
        for i in 0..<min(scored.count, planTop) where scored[i].s.track.mix != nil {
            if let plan = TransitionPlan.plan(source, scored[i].s.track, nowA: sourceTime) {
                scored[i].s.plan = plan
                scored[i].s.rawScore += 5 * plan.quality
                scored[i].s.score = max(0, min(100, Int(jsRound(scored[i].s.rawScore))))
            }
        }
        // re-rank (JavaScript's sort is stable: ties keep the order they had)
        scored = scored.enumerated().map { (s: $0.element.s, order: $0.offset) }
        scored.sort(by: byScore)
        return scored.map(\.s)
    }

    /// The best next tracks for the free deck, relaxing the style rule step by step when it runs dry
    public static func next(tracks: [MixTrack], source: MixTrack, effectiveSourceBpm: Double?, exclude: Set<String>,
                            profiles: [String: TrackProfile], sourceTime: Double, styleMode: StyleMode,
                            limit: Int = 4, offset: Int = 0) -> [SuggestedTrack] {
        let scored = score(tracks: tracks, source: source, effectiveSourceBpm: effectiveSourceBpm, exclude: exclude,
                           profiles: profiles, sourceTime: sourceTime, styleMode: styleMode).filter { $0.score >= 20 }
        let ladder: [StyleMode] = styleMode == .same ? [.same, .close, .any] : styleMode == .close ? [.close, .any] : [.any]
        var pool = scored
        for mode in ladder {
            let allowed = scored.filter { $0.styleCompat >= mode.minCompat }
            if allowed.contains(where: { !$0.track.played }) {
                pool = allowed
                break
            }
        }
        guard !pool.isEmpty else { return [] }
        let start = offset % pool.count
        return (0..<min(limit, pool.count)).map { pool[(start + $0) % pool.count] }
    }
}

// MARK: - Auto-DJ queue

/// Auto-DJ "Up next": a chain of tracks, each the best match for the one before it, never wider than
/// Close and always close to the style playing now; sticky (kept entries never re-order).
/// Port of web/src/audio/autoDjQueue.ts.
public struct QueueEntry: Sendable, Equatable {
    public var trackID: String
    public var score: Int
    public var reasons: [String]
    public var bpmDiff: Double?
    public var keyMatch: Camelot.Relation
    public var styleCompat: Double
    /// Loaded by hand on the free deck (not chosen by Auto-DJ)
    public var manual = false
    /// Placed by the DJ in Up next (the planner keeps it, in order)
    public var pinned = false
    /// Chosen by the planner to join two of the DJ's picks that don't mix well together
    public var bridge = false
    /// The join with the previous track: tempo change (fraction, half / double folded), energy step, rating
    public var tempoChange: Double?
    public var energyDelta: Int?
    public var quality: JoinQuality = .ok
}

/// The speed change a track needs to beat-match another one
public enum TempoMatch {
    /// Further than this, a mix isn't beat-matched (Auto-DJ avoids such steps)
    public static let reach = 0.08

    /// Rate − 1 for `incoming` to play at `playing` BPM, half / double tempo folded in (the nearest)
    public static func change(from playing: Double, to incoming: Double) -> Double {
        guard playing > 0, incoming > 0 else { return 0 }
        return [1.0, 2, 0.5].map { playing / (incoming * $0) - 1 }.min { abs($0) < abs($1) }!
    }
}

/// How easily a track follows the previous one
public enum JoinQuality: String, Sendable {
    case smooth, ok, hard

    /// Hard: more than 6 % apart in tempo (half / double aside), clashing styles or a 4-step energy jump;
    /// ok: 2–6 % apart, clashing keys, a 3-step energy change or a style change; smooth otherwise
    public static func rate(tempoChange: Double?, keyMatch: Camelot.Relation, keysKnown: Bool, styleCompat: Double,
                            energyDelta: Int?) -> JoinQuality {
        let tempo = abs(tempoChange ?? 0), energy = abs(energyDelta ?? 0)
        if tempo > 0.06 || styleCompat < 0.3 || energy >= 4 { return .hard }
        if tempo > 0.02 || (keyMatch == .none && keysKnown) || energy >= 3 || styleCompat < 0.6 { return .ok }
        return .smooth
    }
}

public struct QueueState: Sendable, Equatable {
    public var fromID: String?
    public var entries: [QueueEntry]
    /// No more fresh tracks within the style rule
    public var exhausted: Bool
    public static let empty = QueueState(fromID: nil, entries: [], exhausted: false)
}

public enum AutoDJQueue {
    public static let length = 8
    /// Extra weight for staying in the previous track's style
    public static let sameStyleBonus = 12.0

    static func mode(_ m: StyleMode) -> StyleMode { m == .same ? .same : .close }

    private static func entry(_ s: SuggestedTrack, manual: Bool = false, refBpm: Double? = nil, refKeyKnown: Bool = true) -> QueueEntry {
        var e = QueueEntry(trackID: s.track.id, score: s.score, reasons: s.reasons, bpmDiff: s.bpmDiff, keyMatch: s.keyMatch,
                           styleCompat: s.styleCompat, manual: manual)
        // tempo step as the decks will play it: half / double folded in
        if let ref = refBpm, ref > 0, let bpm = s.track.bpm {
            e.tempoChange = [bpm, bpm * 2, bpm / 2].map { $0 / ref - 1 }.min { abs($0) < abs($1) }
        }
        e.energyDelta = s.energyDelta
        e.quality = JoinQuality.rate(tempoChange: e.tempoChange, keyMatch: s.keyMatch, keysKnown: refKeyKnown && s.track.key != nil,
                                     styleCompat: s.styleCompat, energyDelta: s.energyDelta)
        return e
    }

    struct Context {
        var tracks: [MixTrack]
        var profiles: [String: TrackProfile]
        var styleMode: StyleMode
        var anchorStyle: StyleInfo?
        /// Only tracks the previous one can be beat-matched with (nil: the web app's rule, no limit)
        var maxTempoChange: Double?

        func fitsAnchor(_ style: StyleInfo?) -> Bool {
            anchorStyle == nil || Styles.compatibility(anchorStyle, style) >= StyleMode.close.minCompat
        }
    }

    /// Best fresh track after `prev` within the Auto-DJ style rule, or nil when the style has run out
    static func pickNext(_ ctx: Context, _ prev: MixTrack, _ prevBpm: Double?, exclude: Set<String>) -> QueueEntry? {
        let m = mode(ctx.styleMode)
        let scored = Suggestions.score(tracks: ctx.tracks, source: prev, effectiveSourceBpm: prevBpm, exclude: exclude,
                                       profiles: ctx.profiles, sourceTime: 0, styleMode: m)
            .filter { !$0.track.played && $0.track.bpm != nil && ctx.fitsAnchor($0.style) }
        let prevStyle = prev.style?.id
        let prevArtist = prev.artist.trimmingCharacters(in: .whitespaces).lowercased()
        func rank(_ s: SuggestedTrack) -> Double {
            s.rawScore + (s.style?.id == prevStyle ? sameStyleBonus : 0)
                - (!prevArtist.isEmpty && s.track.artist.trimmingCharacters(in: .whitespaces).lowercased() == prevArtist ? 15 : 0)
        }
        let tiers = m == .same ? [StyleMode.same.minCompat, StyleMode.close.minCompat] : [StyleMode.close.minCompat]
        // within beat-matching reach first (any allowed style), then anything (the transition becomes a cut)
        let ref = prevBpm ?? prev.bpm
        func reachable(_ s: SuggestedTrack) -> Bool {
            guard let max = ctx.maxTempoChange, let ref, let bpm = s.track.bpm else { return true }
            return abs(TempoMatch.change(from: ref, to: bpm)) <= max
        }
        for limit in ctx.maxTempoChange == nil ? [false] : [true, false] {
            for min in tiers {
                var best: SuggestedTrack?
                for s in scored where s.styleCompat >= min && (!limit || reachable(s)) && (best == nil || rank(s) > rank(best!)) { best = s }
                if let best { return entry(best, refBpm: ref, refKeyKnown: prev.key != nil) }
            }
        }
        return nil
    }

    /// How a given track follows `prev` (for a track loaded by hand)
    static func describe(_ ctx: Context, _ prev: MixTrack, _ prevBpm: Double?, _ track: MixTrack) -> QueueEntry {
        if let s = Suggestions.score(tracks: [track], source: prev, effectiveSourceBpm: prevBpm, exclude: [], profiles: ctx.profiles,
                                     sourceTime: 0, styleMode: mode(ctx.styleMode)).first {
            return entry(s, manual: true, refBpm: prevBpm ?? prev.bpm, refKeyKnown: prev.key != nil)
        }
        return QueueEntry(trackID: track.id, score: 0, reasons: [], bpmDiff: nil, keyMatch: .none, styleCompat: 1, manual: true)
    }

    /// Re-validates the previous queue against what is on the decks now and extends it.
    /// `anchor` = track playing now, `head` = unplayed track waiting on the free deck.
    public static func update(prev: QueueState, anchor: MixTrack, anchorBpm: Double?, head: MixTrack?, deckTrackIDs: [String],
                              vetoed: Set<String>, replan: Bool, tracks: [MixTrack], profiles: [String: TrackProfile],
                              styleMode: StyleMode, length: Int = AutoDJQueue.length, maxTempoChange: Double? = nil) -> QueueState {
        let ctx = Context(tracks: tracks, profiles: profiles, styleMode: styleMode, anchorStyle: anchor.style, maxTempoChange: maxTempoChange)
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var used = Set([anchor.id] + deckTrackIDs)
        // previous plan as a sequence: [followed track, entry 1, entry 2, …]
        let seq: [String?] = [prev.fromID] + prev.entries.map(\.trackID)
        func pos(_ id: String) -> Int { seq.firstIndex(of: id) ?? -1 }
        let reached = max(-1, ([anchor.id] + deckTrackIDs).map(pos).max() ?? -1)
        let headPos = head.map { pos($0.id) } ?? -1
        let keepPlan = !replan && reached >= 0 && (head == nil || headPos > 0)

        var entries: [QueueEntry] = []
        var last = reached > 0 ? (seq[reached].flatMap { byID[$0] } ?? anchor) : anchor
        var lastBpm = last.id == anchor.id ? anchorBpm : last.bpm
        if let head {
            entries.append(headPos > 0 && !replan ? prev.entries[headPos - 1] : describe(ctx, anchor, anchorBpm, head))
            last = head
            lastBpm = head.bpm
        }
        // keep the rest of the previous plan while it still fits
        if keepPlan {
            for e in prev.entries.dropFirst(reached) {
                guard let t = byID[e.trackID], !t.played, !used.contains(t.id), !vetoed.contains(t.id) else { break }
                if Styles.compatibility(last.style, t.style) < StyleMode.close.minCompat || !ctx.fitsAnchor(t.style) { break }
                entries.append(e)
                used.insert(t.id)
                last = t
                lastBpm = t.bpm
            }
        }
        // extend with the best match for the last track, one by one
        var exhausted = false
        while entries.count < length {
            guard let next = pickNext(ctx, last, lastBpm, exclude: used.union(vetoed)), let t = byID[next.trackID] else {
                exhausted = true
                break
            }
            entries.append(next)
            used.insert(t.id)
            last = t
            lastBpm = t.bpm
        }
        return QueueState(fromID: anchor.id, entries: entries, exhausted: exhausted)
    }

    // MARK: the DJ's picks

    /// How `track` would follow `prev` (fit previews, joins between the DJ's picks)
    public static func join(from prev: MixTrack, bpm prevBpm: Double?, to track: MixTrack, profiles: [String: TrackProfile],
                            styleMode: StyleMode) -> QueueEntry {
        describe(Context(tracks: [], profiles: profiles, styleMode: styleMode, anchorStyle: nil), prev, prevBpm, track)
    }

    /// Up next with tracks placed by the DJ (`picks`, in order): they stay where they are; a hard join between
    /// two of them gets the best bridge track (fitting both, better than the direct join; not between pairs
    /// listed in `noBridge` as "a>b"); after the last pick the planner carries on (its earlier suggestions kept
    /// while they still fit), at least `tail` tracks.
    public static func update(prev: QueueState, anchor: MixTrack, anchorBpm: Double?, head: MixTrack?, deckTrackIDs: [String],
                              vetoed: Set<String>, picks: [String], noBridge: Set<String> = [], tracks: [MixTrack],
                              profiles: [String: TrackProfile], styleMode: StyleMode, tail: Int = 4,
                              maxTempoChange: Double? = nil) -> QueueState {
        let ctx = Context(tracks: tracks, profiles: profiles, styleMode: styleMode, anchorStyle: anchor.style, maxTempoChange: maxTempoChange)
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var used = Set([anchor.id] + deckTrackIDs)
        var entries: [QueueEntry] = []
        var last = anchor, lastBpm = anchorBpm
        if let head {
            var e = describe(ctx, anchor, anchorBpm, head)
            e.manual = !picks.contains(head.id)
            e.pinned = picks.contains(head.id)
            entries.append(e)
            used.insert(head.id)
            last = head
            lastBpm = head.bpm
        }
        let mine = picks.filter { id in byID[id].map { !$0.played } ?? false && !used.contains(id) }
        let mineSet = Set(mine)
        for id in mine {
            guard let t = byID[id], !used.contains(id) else { continue }
            var e = describe(ctx, last, lastBpm, t)
            if e.quality == .hard, !noBridge.contains("\(last.id)>\(t.id)"),
               let b = bridge(ctx, last, lastBpm, t, direct: e.score, exclude: used.union(vetoed).union(mineSet)), let bt = byID[b.trackID] {
                var be = b
                be.bridge = true
                entries.append(be)
                used.insert(bt.id)
                last = bt
                lastBpm = bt.bpm
                e = describe(ctx, last, lastBpm, t)
            }
            e.manual = false
            e.pinned = true
            entries.append(e)
            used.insert(id)
            last = t
            lastBpm = t.bpm
        }
        // after the last pick: the earlier suggestions while they still fit, then new ones
        let lastPinned = prev.entries.lastIndex { $0.pinned }
        let earlier = prev.entries[(lastPinned.map { $0 + 1 } ?? 0)...].filter { !$0.pinned && !$0.bridge }
        var added = 0
        for e in earlier {
            guard let t = byID[e.trackID], !t.played, !used.contains(t.id), !vetoed.contains(t.id),
                  Styles.compatibility(last.style, t.style) >= StyleMode.close.minCompat, ctx.fitsAnchor(t.style) else { break }
            entries.append(describe(ctx, last, lastBpm, t).withAuto())
            used.insert(t.id)
            last = t
            lastBpm = t.bpm
            added += 1
        }
        var exhausted = false
        while added < tail {
            guard let next = pickNext(ctx, last, lastBpm, exclude: used.union(vetoed)), let t = byID[next.trackID] else {
                exhausted = true
                break
            }
            entries.append(next)
            used.insert(t.id)
            last = t
            lastBpm = t.bpm
            added += 1
        }
        return QueueState(fromID: anchor.id, entries: entries, exhausted: exhausted)
    }

    /// The fresh track that best joins `from` to `to`: both joins scored, the weaker one counts, and it must
    /// beat the direct join by a clear margin
    static func bridge(_ ctx: Context, _ from: MixTrack, _ fromBpm: Double?, _ to: MixTrack, direct: Int, exclude: Set<String>) -> QueueEntry? {
        let candidates = Suggestions.score(tracks: ctx.tracks, source: from, effectiveSourceBpm: fromBpm, exclude: exclude.union([to.id]),
                                           profiles: ctx.profiles, sourceTime: 0, styleMode: mode(ctx.styleMode), planTop: 0)
            .filter { !$0.track.played && $0.track.bpm != nil }
            .prefix(40)
        var best: (entry: QueueEntry, weakest: Int)?
        for c in candidates {
            let first = entry(c, refBpm: fromBpm ?? from.bpm, refKeyKnown: from.key != nil)
            guard first.quality != .hard else { continue }
            let second = describe(ctx, c.track, c.track.bpm, to)
            guard second.quality != .hard else { continue }
            let weakest = min(first.score, second.score)
            if best == nil || weakest > best!.weakest { best = (first, weakest) }
        }
        guard let best, best.weakest >= direct + 10 else { return nil }
        return best.entry
    }

    /// Rough playing time of a track in a mix: from where it comes in to where it hands over
    public static func mixPlaySeconds(_ t: MixTrack) -> Double {
        let dur = t.duration > 0 ? t.duration : 240
        let start = t.mix?.mixIn ?? 0
        let handover = t.mix?.outroStart ?? dur * 0.85
        return max(30, handover - min(start, handover - 30))
    }
}

extension QueueEntry {
    /// The planner's own suggestion (not placed by the DJ)
    func withAuto() -> QueueEntry {
        var e = self
        e.manual = false
        e.pinned = false
        e.bridge = false
        return e
    }
}
