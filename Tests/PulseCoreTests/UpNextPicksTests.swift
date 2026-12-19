import Foundation
import Testing
@testable import PulseCore

/// Up next with tracks placed by the DJ: order kept, bridges between hard joins, suggestions after
@Suite struct UpNextPicksTests {
    let house = Styles.style(folder: "House", genre: nil)

    func track(_ id: String, _ bpm: Double, _ key: String, played: Bool = false) -> MixTrack {
        MixTrack(id: id, artist: "Artist \(id)", duration: 300, grid: BeatGrid(bpm: bpm, beatOffset: 0.1, downbeatIndex: 0),
                 key: key, keyDetected: false, sections: [], mix: nil, style: house, played: played)
    }

    func plan(_ library: [MixTrack], anchor: MixTrack, picks: [String], noBridge: Set<String> = []) -> QueueState {
        AutoDJQueue.update(prev: .empty, anchor: anchor, anchorBpm: anchor.bpm, head: nil, deckTrackIDs: [anchor.id], vetoed: [],
                           picks: picks, noBridge: noBridge, tracks: library, profiles: [:], styleMode: .close)
    }

    @Test func picksKeepTheirOrderAndABridgeJoinsAHardStep() {
        let anchor = track("now", 124, "8A")
        let a = track("a", 125, "8A"), b = track("b", 113, "8A"), bridge = track("c", 119, "8A")
        let others = (0..<6).map { track("x\($0)", 124 + Double($0) * 0.2, "8A") }
        let q = plan([anchor, a, b, bridge] + others, anchor: anchor, picks: ["a", "b"])
        let ids = q.entries.map(\.trackID)
        // 125 → 113 is ≈ 10 % apart: the 119 BPM track sits between them, marked as a bridge
        #expect(Array(ids.prefix(3)) == ["a", "c", "b"])
        #expect(q.entries[0].pinned && q.entries[2].pinned && q.entries[1].bridge && !q.entries[1].pinned)
        #expect(q.entries[1].quality != .hard && q.entries[2].quality != .hard)
        // suggestions carry on after the last pick
        #expect(ids.count >= 3 + 4)
        #expect(q.entries.dropFirst(3).allSatisfy { !$0.pinned && !$0.bridge })
    }

    @Test func noBridgeWhereTheDJRemovedOne() {
        let anchor = track("now", 124, "8A")
        let lib = [anchor, track("a", 125, "8A"), track("b", 113, "8A"), track("c", 119, "8A")]
        let q = plan(lib, anchor: anchor, picks: ["a", "b"], noBridge: ["a>b"])
        #expect(Array(q.entries.map(\.trackID).prefix(2)) == ["a", "b"])
        #expect(q.entries[1].quality == .hard)
    }

    @Test func playedPicksAreLeftOut() {
        let anchor = track("now", 124, "8A")
        let lib = [anchor, track("a", 125, "8A", played: true), track("b", 124.5, "8A")]
        let q = plan(lib, anchor: anchor, picks: ["a", "b"])
        #expect(q.entries.first?.trackID == "b")
    }

    @Test func autoDJStaysWithinBeatMatchingReach() {
        // after a 100 BPM track: a 168 BPM one (needs +19 %) loses to a 104 BPM one, the same style both
        let slow = Styles.style(folder: "80s FR", genre: nil)
        func t(_ id: String, _ bpm: Double, _ style: StyleInfo?) -> MixTrack {
            MixTrack(id: id, artist: id, duration: 240, grid: BeatGrid(bpm: bpm, beatOffset: 0.1, downbeatIndex: 0), key: "8A",
                     keyDetected: false, sections: [], mix: nil, style: style, played: false)
        }
        let anchor = t("ella", 100, slow)
        let lib = [anchor, t("takeonme", 168.5, slow), t("near", 104, slow)]
        let q = AutoDJQueue.update(prev: .empty, anchor: anchor, anchorBpm: 100, head: nil, deckTrackIDs: ["ella"], vetoed: [],
                                   replan: false, tracks: lib, profiles: [:], styleMode: .close, length: 1, maxTempoChange: TempoMatch.reach)
        #expect(q.entries.first?.trackID == "near")
        #expect(abs(TempoMatch.change(from: 100, to: 168.5) - 0.187) < 0.001)
    }

    @Test func joinRatings() {
        #expect(JoinQuality.rate(tempoChange: 0.01, keyMatch: .exact, keysKnown: true, styleCompat: 1, energyDelta: 1) == .smooth)
        #expect(JoinQuality.rate(tempoChange: 0.04, keyMatch: .exact, keysKnown: true, styleCompat: 1, energyDelta: 0) == .ok)
        #expect(JoinQuality.rate(tempoChange: 0.01, keyMatch: .none, keysKnown: true, styleCompat: 1, energyDelta: 0) == .ok)
        #expect(JoinQuality.rate(tempoChange: 0.09, keyMatch: .exact, keysKnown: true, styleCompat: 1, energyDelta: 0) == .hard)
        #expect(JoinQuality.rate(tempoChange: 0.0, keyMatch: .exact, keysKnown: true, styleCompat: 1, energyDelta: -4) == .hard)
    }
}
