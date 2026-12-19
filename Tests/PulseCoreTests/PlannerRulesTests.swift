import Foundation
import Testing
@testable import PulseCore

/// Pulse's planning rules (on top of the web app's, which `pulse-lab golden` keeps identical)
@Suite struct PlannerRulesTests {
    let bar = 4 * 60 / 124.0

    func shape(_ list: [TransitionRecipe]) -> String {
        list.map { r -> String in "\(r.style.rawValue)/\(r.lengthBars)" }.joined(separator: " ")
    }

    func track(_ id: String, style: String, key: String = "8A", sections: [(Int, SectionLabel)], outro: Int, bars: Int = 200,
               trust: Double = 1, bpm: Double = 124) -> MixTrack {
        let barSec = 4 * 60 / bpm
        let secs = sections.enumerated().map { i, s in
            TrackSection(start: Double(s.0) * barSec, end: Double(i + 1 < sections.count ? sections[i + 1].0 : bars) * barSec,
                         startBar: s.0, bars: (i + 1 < sections.count ? sections[i + 1].0 : bars) - s.0, label: s.1, energy: 0.6,
                         vocal: 0.3, drums: 0.8)
        }
        let mix = MixPoints(mixIn: 0, introEnd: 16 * barSec, introBars: 16, outroStart: Double(outro) * barSec,
                            mixOutEnd: Double(bars - 1) * barSec, outroBars: bars - outro, beatlessIntroBars: 0, beatlessOutroBars: 0,
                            introQuality: 0.8, outroQuality: 0.8)
        return MixTrack(id: id, artist: id, duration: Double(bars) * barSec, grid: BeatGrid(bpm: bpm, beatOffset: 0, downbeatIndex: 0),
                        key: key, keyDetected: false, sections: secs, mix: mix, style: Styles.style(folder: style, genre: nil),
                        played: false, gridTrust: trust)
    }

    var houseA: MixTrack { track("a", style: "House", sections: [(0, .intro), (32, .main), (96, .peak), (160, .outro)], outro: 160) }
    var houseB: MixTrack { track("b", style: "House", sections: [(0, .intro), (16, .main), (48, .peak)], outro: 160) }

    @Test func swapsAndExitsLandOnTheOutgoingPhrases() {
        let list = TransitionCandidates.plan(from: houseA, to: houseB, nowA: 100 * bar, contentA: nil, contentB: nil, stems: false,
                                             max: 8, rules: .pulse(.auto))
        #expect(!list.isEmpty)
        for r in list {
            let at = r.startBarA + r.swapBars
            #expect(at % 4 == 0, "\(r.style.rawValue) start \(r.startBarA) swap \(r.swapBars)")
        }
        // the web app's rules swap 2–4 bars before the phrase
        let web = TransitionCandidates.plan(from: houseA, to: houseB, nowA: 100 * bar, contentA: nil, contentB: nil, stems: false, max: 8)
        let offPhrase = web.contains { r -> Bool in r.style != .cut && (r.startBarA + r.swapBars) % 8 != 0 }
        #expect(offPhrase)
    }

    @Test func songsMixShortAndClubTracksLong() {
        let songA = track("sa", style: "80s FR", sections: [(0, .intro), (8, .main), (40, .peak), (72, .outro)], outro: 72, bars: 96)
        let songB = track("sb", style: "Chansons FR", sections: [(0, .intro), (8, .main), (40, .peak)], outro: 72, bars: 96)
        let songs = TransitionCandidates.plan(from: songA, to: songB, nowA: 40 * bar, contentA: nil, contentB: nil, stems: false,
                                              rules: .pulse(.auto))
        let club = TransitionCandidates.plan(from: houseA, to: houseB, nowA: 100 * bar, contentA: nil, contentB: nil, stems: false,
                                             rules: .pulse(.auto))
        let songTop = songs.first, clubTop = club.first
        let songShort = songTop.map { r -> Bool in r.style == .cut || r.style == .echoOut || r.lengthBars <= 8 } ?? false
        #expect(songShort, "\(shape(songs))")
        #expect((clubTop?.lengthBars ?? 0) >= 16, "\(shape(club))")
    }

    @Test func aShakyGridAvoidsLongBlends() {
        var shaky = houseA
        shaky.gridTrust = 0.35
        let list = TransitionCandidates.plan(from: shaky, to: houseB, nowA: 100 * bar, contentA: nil, contentB: nil, stems: false,
                                             max: 8, rules: .pulse(.auto))
        let top = list.first
        let short = top.map { r -> Bool in r.style == .cut || r.style == .echoOut || r.lengthBars <= 8 } ?? false
        #expect(short, "\(shape(list))")
        let long = list.filter { r -> Bool in r.lengthBars >= 16 && r.style != .cut }
        #expect(long.allSatisfy { r -> Bool in r.warnings.contains { w -> Bool in w.contains("Beat grid uncertain") } })
    }

    @Test func clashingKeysBringAnEchoOutOrACut() {
        let a = track("a", style: "80s FR", key: "8A", sections: [(0, .intro), (8, .main), (40, .peak), (72, .outro)], outro: 72, bars: 96)
        let b = track("b", style: "Pop", key: "3B", sections: [(0, .intro), (8, .main), (40, .peak)], outro: 72, bars: 96)
        let list = TransitionCandidates.plan(from: a, to: b, nowA: 40 * bar, contentA: nil, contentB: nil, stems: false, rules: .pulse(.auto))
        let echoes = list.filter { r -> Bool in r.style == TransitionStyle.echoOut }
        #expect(!echoes.isEmpty, "\(shape(list))")
        #expect(echoes.allSatisfy { r -> Bool in !r.sync && r.engineNoSync == 1 && r.lengthBars == 3 && r.swapBars == 1 })
    }

    @Test func aBigTempoJumpOffersAnEchoOutFirst() {
        let a = track("ella", style: "80s FR", sections: [(0, .intro), (8, .main), (40, .peak), (72, .outro)], outro: 72, bars: 96, bpm: 100)
        let b = track("toM", style: "80s International", sections: [(0, .intro), (8, .main), (40, .peak)], outro: 72, bars: 96, bpm: 168.5)
        let jumps = TransitionCandidates.tempoJump(from: a, to: b, nowA: 30 * 2.4, playingBpm: 100, change: 0.187, rules: .pulse(.auto))
        #expect(jumps.first?.style == TransitionStyle.echoOut)
        #expect(jumps.allSatisfy { r -> Bool in !r.sync })
        #expect(jumps.contains { r -> Bool in r.style == TransitionStyle.cut })
        #expect(TransitionCandidates.tempoJump(from: a, to: b, nowA: 30 * 2.4, playingBpm: 100, change: 0.187).count == 1) // web: the cut
    }

    @Test func nothingRunsPastTheEndOfTheOutgoingTrack() {
        // mix-out right at the end of the audio (the web app's rules allow 4 bars past it)
        var a = track("a", style: "Disco", sections: [(0, .intro), (8, .main), (40, .outro)], outro: 40, bars: 64)
        a.mix?.mixOutEnd = a.duration - 1
        let b = track("b", style: "Funk & Soul", sections: [(0, .intro), (16, .main), (48, .peak)], outro: 80, bars: 96)
        let end = TransitionCandidates.endBar(a)
        for now in stride(from: 30.0, through: 54, by: 4) {
            let list = TransitionCandidates.plan(from: a, to: b, nowA: now * bar, contentA: nil, contentB: nil, stems: true, max: 8,
                                                 rules: .pulse(.auto))
            let over = list.filter { r -> Bool in r.startBarA + r.barsOnOutgoing(stems: true) > end }
            #expect(over.isEmpty, "from bar \(now): \(shape(over))")
        }
        let web = TransitionCandidates.plan(from: a, to: b, nowA: 44 * bar, contentA: nil, contentB: nil, stems: true, max: 8)
        let webOver = web.contains { r -> Bool in r.startBarA + r.lengthBars > end }
        #expect(webOver) // what happened: kept for the golden check, not used by the app
    }

    @Test func aTransitionStartedTooLateIsShortened() {
        let r = TransitionRecipe(fromTrackID: "a", toTrackID: "b", startBarA: 87, cueBarB: 19, lengthBars: 16, swapBars: 8, style: .vocalRide)
        let s = r.shortened(toEndBy: 94, stems: true) { _, L in L / 2 }
        #expect(s?.lengthBars == 4 && s?.swapBars == 2)
        #expect(r.shortened(toEndBy: 120, stems: true) { _, L in L / 2 } == nil) // it fits
    }

    @Test func anEditedTransitionKeepsItsScoreAndWarnings() {
        guard var r = TransitionCandidates.plan(from: houseA, to: houseB, nowA: 100 * bar, contentA: nil, contentB: nil, stems: false,
                                                rules: .pulse(.auto)).first else { Issue.record("no plan"); return }
        r.lengthBars = 32
        r.swapBars = 13 // off the phrase on purpose
        let s = TransitionCandidates.rescore(r, from: houseA, to: houseB, nowA: 100 * bar, contentA: nil, contentB: nil, rules: .pulse(.auto))
        #expect(s.score != nil)
        #expect(s.warnings.contains("Swap off the phrase"))
    }
}
