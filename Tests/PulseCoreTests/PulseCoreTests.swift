import Foundation
import Testing
@testable import PulseCore

@Suite struct CacheKeyTests {
    @Test func hashMatchesWebApp() {
        // music/.pulse/analysis/00d551d0cffd0017.json holds this track (written by the Node analysis job)
        #expect(CacheKeys.hash("80s International/Kenny Loggins - Footloose.m4a") == "00d551d0cffd0017")
    }

    @Test func cacheKeyFormat() {
        #expect(CacheKeys.cacheKey(relPath: "a/b.mp3", size: 123, mtimeMs: 456) == "a/b.mp3::123::456")
    }

    @Test func hashUsesStoredUnicodeForm() {
        // Files are NFC on disk; the hash must be taken over those exact bytes
        let nfc = "Noël/Wham! - Last Christmas.m4a".precomposedStringWithCanonicalMapping
        let nfd = nfc.decomposedStringWithCanonicalMapping
        #expect(CacheKeys.hash(nfc) != CacheKeys.hash(nfd))
    }
}

@Suite struct BeatGridTests {
    let constant = BeatGrid(bpm: 120, beatOffset: 0.1, downbeatIndex: 1)

    @Test func constantGridRoundTrip() throws {
        let pos = try #require(constant.beatPosition(at: 10.1))
        #expect(abs(pos - 20) < 1e-9)
        let t = try #require(constant.time(atBeat: 20.5))
        #expect(abs(t - 10.35) < 1e-9)
    }

    @Test func downbeats() throws {
        #expect(constant.isDownbeat(1))
        #expect(constant.isDownbeat(5))
        #expect(!constant.isDownbeat(4))
        #expect(constant.isDownbeat(-3))
        // beat 1 = 0.6 s, beat 5 = 2.6 s
        #expect(abs(try #require(constant.firstDownbeat(atOrAfter: 0)) - 0.6) < 1e-9)
        #expect(abs(try #require(constant.firstDownbeat(atOrAfter: 0.7)) - 2.6) < 1e-9)
        #expect(abs(try #require(constant.nearestDownbeatTime(2.0)) - 2.6) < 1e-9)
    }

    @Test func beatMapInterpolatesAndExtrapolates() throws {
        let map: [Float] = (0..<16).map { Float($0) * 0.5 + ($0 >= 8 ? Float($0 - 8) * 0.01 : 0) }
        let g = BeatGrid(bpm: 120, beatOffset: 0, downbeatIndex: 0, beatMap: map)
        #expect(abs(try #require(g.beatPosition(at: 1.25)) - 2.5) < 1e-6)
        #expect(abs(try #require(g.time(atBeat: 2.5)) - 1.25) < 1e-6)
        // before the first beat: first interval's tempo
        #expect(abs(try #require(g.beatPosition(at: -0.5)) + 1) < 1e-6)
        // after the last beat: last interval (0.51 s)
        let last = Double(map[15])
        #expect(abs(try #require(g.beatPosition(at: last + 0.51)) - 16) < 1e-4)
        // local tempo slows down where the beats spread
        let early = try #require(g.localBpm(at: 1))
        let late = try #require(g.localBpm(at: 7.5))
        #expect(early > late)
    }

    @Test func shortMapFallsBackToConstantGrid() throws {
        let g = BeatGrid(bpm: 100, beatOffset: 0, downbeatIndex: 0, beatMap: [0, 0.6, 1.2])
        #expect(abs(try #require(g.time(atBeat: 1)) - 0.6) < 1e-9)
    }

    @Test func shiftWrapsOffset() {
        let g = constant.shifted(by: -0.2)
        #expect(abs(g.beatOffset - 0.4) < 1e-9)
    }
}

@Suite struct DecodedAudioTests {
    @Test func shiftPrependsOrDrops() {
        let a = DecodedAudio(sampleRate: 10, channels: [[1, 2, 3], [4, 5, 6]])
        #expect(a.shifted(byFrames: 2).channels == [[0, 0, 1, 2, 3], [0, 0, 4, 5, 6]])
        #expect(a.shifted(byFrames: -1).channels == [[2, 3], [5, 6]])
    }
}
