import Foundation
import Testing
import PulseDSP

@Suite struct EngineTests {
    let rate = 48000.0
    let block: Int32 = 256

    /// Deterministic test signal below the limiter threshold
    func signal(_ n: Int, seed: UInt64) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Float(Int64(bitPattern: s >> 11) % 1000) / 2000
        }
    }

    @discardableResult
    func load(_ e: OpaquePointer, deck: Int32 = 0, _ l: [Float], _ r: [Float]? = nil) -> UInt64 {
        let r = r ?? l
        let token = l.withUnsafeBufferPointer { lp in
            r.withUnsafeBufferPointer { rp in pulse_deck_load(e, deck, lp.baseAddress, rp.baseAddress, Int64(l.count)) }
        }
        pulse_deck_set_trim(e, deck, 1)
        pulse_deck_set_fader(e, deck, 1)
        pulse_deck_set_keylock(e, deck, 0)
        return token
    }

    func makeEngine(_ l: [Float], _ r: [Float]? = nil) -> OpaquePointer {
        let e = pulse_engine_create(rate, 4096)!
        load(e, l, r)
        pulse_engine_set_crossfader(e, -1)
        return e
    }

    func render(_ e: OpaquePointer, frames: Int) -> ([Float], [Float]) {
        var L = [Float](), R = [Float]()
        var bl = [Float](repeating: 0, count: Int(block)), br = bl
        while L.count < frames {
            pulse_engine_render(e, &bl, &br, nil, nil, block, 0)
            L += bl
            R += br
        }
        return (Array(L.prefix(frames)), Array(R.prefix(frames)))
    }

    func status(_ e: OpaquePointer, _ deck: Int32 = 0) -> PulseDeckStatus {
        var s = PulseDeckStatus()
        pulse_deck_status(e, deck, &s)
        return s
    }

    /// Starting from silence fades in over 32 frames; everything after is exact
    let startFade = 32

    @Test func silentWhenStopped() {
        let x = signal(10_000, seed: 1)
        let e = makeEngine(x)
        defer { pulse_engine_destroy(e) }
        let (L, _) = render(e, frames: 2048)
        #expect(L.allSatisfy { $0 == 0 })
    }

    @Test func rateOnePlaysBitExact() {
        let l = signal(20_000, seed: 2), r = signal(20_000, seed: 3)
        let e = makeEngine(l, r)
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_playing(e, 0, 1)
        let (L, R) = render(e, frames: 8192)
        #expect(Array(L[startFade...]) == Array(l[startFade..<8192]))
        #expect(Array(R[startFade...]) == Array(r[startFade..<8192]))
        #expect(status(e).position * rate == 8192 - Double(block))
    }

    @Test func seekIsSampleExact() {
        let l = signal(50_000, seed: 4)
        let e = makeEngine(l)
        defer { pulse_engine_destroy(e) }
        pulse_deck_seek(e, 0, 12345 / rate)
        pulse_deck_set_playing(e, 0, 1)
        let (L, _) = render(e, frames: 1000)
        #expect(Array(L[startFade...]) == Array(l[(12345 + startFade)..<13345]))
    }

    func stems(_ e: OpaquePointer, deck: Int32 = 0, token: UInt64, _ parts: [[Float]]) {
        let s = pulse_stems_create(Int64(parts[0].count))!
        for (i, p) in parts.enumerated() {
            p.withUnsafeBufferPointer { pulse_stems_set(s, Int32(i), $0.baseAddress, $0.baseAddress, Int64(p.count)) }
        }
        pulse_deck_attach_stems(e, deck, token, s)
    }

    @Test func equalStemGainsPlayTheOriginal() {
        let n = 20_000
        let parts = (0..<4).map { signal(n, seed: 10 + UInt64($0)).map { $0 / 4 } }
        let mix = (0..<n).map { i in parts.reduce(Float(0)) { $0 + $1[i] } }
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        let token = load(e, mix)
        stems(e, token: token, parts)
        var half: [Float] = [0.5, 0.5, 0.5, 0.5]
        pulse_deck_set_stem_gains(e, 0, &half)
        pulse_deck_set_playing(e, 0, 1)
        let (L, _) = render(e, frames: 4096)
        // all stems at 0.5 = the original at 0.5, without the stems' 16-bit quantisation
        #expect((startFade..<4096).allSatisfy { abs(L[$0] - mix[$0] * 0.5) < 1e-6 })
    }

    @Test func mutedVocalsRemoveTheVocalStem() {
        let n = 20_000
        let parts = (0..<4).map { signal(n, seed: 20 + UInt64($0)).map { $0 / 4 } }
        let mix = (0..<n).map { i in parts.reduce(Float(0)) { $0 + $1[i] } }
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        let token = load(e, mix)
        stems(e, token: token, parts)
        var noVocals: [Float] = [1, 1, 1, 0]
        pulse_deck_set_stem_gains(e, 0, &noVocals)
        pulse_deck_set_playing(e, 0, 1)
        let (L, _) = render(e, frames: 4096)
        let worst = (startFade..<4096).map { abs(L[$0] - (parts[0][$0] + parts[1][$0] + parts[2][$0])) }.max()!
        #expect(worst < 1e-4) // 16-bit stems
        #expect(status(e).hasStems == 1)
    }

    @Test func stemsOfAnotherTrackAreRefused() {
        let x = signal(10_000, seed: 30)
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        let old = load(e, x)
        load(e, x)
        stems(e, token: old, [x, x, x, x])
        _ = render(e, frames: 256)
        #expect(status(e).hasStems == 0)
    }

    @Test func resampledPlaybackAdvancesAtRate() {
        let l = signal(100_000, seed: 5)
        let e = makeEngine(l)
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_tempo(e, 0, 1.05)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 256 * 64)
        // position reported for the start of the last 256-frame call
        #expect(abs(status(e).position * rate - 256 * 63 * 1.05) < 1e-6)
        #expect(abs(status(e).rate - 1.05) < 1e-9)
    }

    @Test func loopRepeatsExactly() {
        let l = signal(40_000, seed: 6)
        let e = makeEngine(l)
        defer { pulse_engine_destroy(e) }
        let (ls, le) = (1000, 5800) // 4800-frame loop, seam crossfade = last 256 frames
        pulse_deck_set_loop(e, 0, 1, Double(ls) / rate, Double(le) / rate)
        pulse_deck_set_playing(e, 0, 1)
        let (L, _) = render(e, frames: 20_000)
        let len = le - ls
        for j in stride(from: le, to: 20_000, by: 7) {
            let v = ls + (j - ls) % len
            if v >= le - 256 { continue } // inside the seam crossfade
            #expect(L[j] == l[v], "frame \(j)")
        }
        let st = status(e)
        #expect(st.looping == 1)
        #expect(st.position * rate >= Double(ls) && st.position * rate < Double(le))
    }

    @Test func pauseFadesOutAndStays() {
        let l = signal(40_000, seed: 7)
        let e = makeEngine(l)
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 2048)
        pulse_deck_set_playing(e, 0, 0)
        let (L, _) = render(e, frames: 1024)
        #expect(abs(L[255]) < 0.01) // faded within the first block
        #expect(L[256...].allSatisfy { $0 == 0 })
        let p1 = status(e).position
        _ = render(e, frames: 1024)
        #expect(status(e).position == p1)
        #expect(status(e).playing == 0)
    }

    @Test func keyLockStretchesAndKeepsPosition() {
        let l = signal(480_000, seed: 8)
        let e = makeEngine(l)
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_keylock(e, 0, 1)
        pulse_deck_set_tempo(e, 0, 1.08)
        pulse_deck_seek(e, 0, 1.0)
        pulse_deck_set_playing(e, 0, 1)
        let (L, _) = render(e, frames: 48_000)
        let st = status(e)
        #expect(st.stretching == 1)
        #expect(L.contains { abs($0) > 0.01 })
        // heard position at the start of the last 256-frame call (± a frame of rounding)
        let lastStart = Double((48_000 + 255) / 256 - 1) * 256
        #expect(abs(st.position - (1.0 + lastStart * 1.08 / rate)) < 2 / rate)
    }

    @Test func reportedSpeedIsSteadyUnderKeyLock() {
        // the heard position advances by whole input samples under the stretcher (261, 262, 261… per
        // 256 frames at 1.02); the reported speed must not follow that, or the waveforms tremble
        let l = signal(480_000, seed: 9)
        let e = makeEngine(l)
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_keylock(e, 0, 1)
        pulse_deck_set_tempo(e, 0, 1.02)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 4096)
        var rates = Set<Double>()
        for _ in 0..<100 {
            _ = render(e, frames: 256)
            let st = status(e)
            #expect(st.stretching == 1)
            rates.insert(st.rate)
            #expect(st.tempo == 1.02)
        }
        #expect(rates == [1.02])
    }

    @Test func headphoneBridgeFollowsClockDrift() {
        // master device at 48 kHz whose clock runs 0.2 % fast, headphones at 44.1 kHz, 60 s
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        pulse_engine_set_headphones(e, 0, 1)
        pulse_engine_cue_bridge(e, 1, 44100, 1024)
        pulse_engine_test_tone(e, 1, 120)
        var ml = [Float](repeating: 0, count: 256), mr = ml
        var hl = [Float](repeating: 0, count: 512), hr = hl
        var out: [Float] = []
        var tm = 0.0, tc = 0.0
        let dtM = 256 / (rate * 1.002), dtC = 512 / 44100.0
        while tc < 60 {
            if tm <= tc {
                pulse_engine_render(e, &ml, &mr, nil, nil, 256, 0)
                tm += dtM
            } else {
                pulse_engine_render_cue(e, &hl, &hr, 512)
                out += hl
                tc += dtC
            }
        }
        var st = PulseCueStatus()
        pulse_cue_status(e, &st)
        #expect(st.active == 1)
        #expect(st.underruns == 0)
        #expect(st.overruns == 0)
        #expect(st.fill > 1024 * 0.7 && st.fill < 1024 * 1.3, "fill \(st.fill)")
        #expect(abs(st.correction - 1.002) < 0.001, "correction \(st.correction)")
        // the tone keeps its pitch: 1 kHz on the master clock = 1002 Hz in real time
        let tail = Array(out.suffix(44100 * 10))
        var crossings = 0
        for i in 1..<tail.count where tail[i - 1] < 0 && tail[i] >= 0 { crossings += 1 }
        #expect(abs(Double(crossings) / 10 - 1002) < 2, "\(Double(crossings) / 10) Hz")
    }

    @Test func headphonePreviewReplacesTheHeadphoneMixOnly() {
        let x = signal(48_000, seed: 41)
        let e = makeEngine(x)
        defer { pulse_engine_destroy(e) }
        pulse_engine_set_headphones(e, 1, 1) // headphones = master mix, full volume
        pulse_deck_set_playing(e, 0, 1)
        let clip = (0..<24_000).map { Float(sin(Double($0) * 0.05) * 0.3) }
        pulse_engine_preview_load(e, clip, clip, Int64(clip.count))
        pulse_engine_preview_play(e, 1)
        var ml = [Float](repeating: 0, count: 256), mr = ml, cl = ml, cr = ml
        var cue: [Float] = [], master: [Float] = []
        for _ in 0..<40 {
            pulse_engine_render(e, &ml, &mr, &cl, &cr, 256, 0)
            cue += cl
            master += ml
        }
        // the room still hears the deck, the headphones the clip (after a ≈ 20 ms fade-in)
        #expect(abs(master[5000] - x[5000]) < 1e-5)
        #expect(abs(cue[5000] - clip[5000]) < 1e-3, "\(cue[5000]) vs \(clip[5000])")
        var m = PulseMasterStatus()
        pulse_master_status(e, &m)
        #expect(m.previewPlaying == 1 && abs(m.previewPosition - 40 * 256 / rate) < 1e-9)
        // the clip ends by itself, the headphone mix comes back
        for _ in 0..<70 { pulse_engine_render(e, &ml, &mr, &cl, &cr, 256, 0) }
        pulse_master_status(e, &m)
        #expect(m.previewPlaying == 0)
        #expect(abs(cl[100] - ml[100]) < 1e-4)
    }

    @Test func recordingCapturesTheMixBeforeMasterVolume() {
        let x = signal(48_000, seed: 42)
        let e = makeEngine(x)
        defer { pulse_engine_destroy(e) }
        pulse_engine_set_master(e, 0.3) // the room turned down: the recording keeps the full mix
        pulse_engine_record_start(e, 8192)
        pulse_deck_set_playing(e, 0, 1)
        var got: [Float] = []
        var l = [Float](repeating: 0, count: 8192), r = l
        for _ in 0..<40 {
            _ = render(e, frames: 512)
            let n = Int(pulse_engine_record_read(e, &l, &r, 8192))
            got += l.prefix(n)
        }
        #expect(got.count == 40 * 512)
        #expect(pulse_engine_record_dropped(e) == 0)
        // what the deck played (trim / fader 1), sample-exact after the start fade
        #expect(zip(got[64..<got.count], x[64..<got.count]).allSatisfy { abs($0 - $1) < 1e-5 })
        // a reader that stops reading loses frames, never blocks the audio
        _ = render(e, frames: 48_00 * 4)
        #expect(pulse_engine_record_dropped(e) > 0)
        pulse_engine_record_stop(e)
        #expect(pulse_engine_record_read(e, &l, &r, 8192) == 0)
    }

    @Test func practiceModeSendsCueToMaster() {
        let x = signal(40_000, seed: 40)
        let e = makeEngine(x)
        defer { pulse_engine_destroy(e) }
        pulse_engine_set_crossfader(e, 1) // deck A off the master
        pulse_deck_set_pfl(e, 0, 1)
        pulse_deck_set_playing(e, 0, 1)
        let (settled, _) = render(e, frames: 9728) // 38 blocks: crossfader smoothing (10 ms) settles
        #expect(settled.suffix(2048).allSatisfy { abs($0) < 1e-6 })
        pulse_engine_set_cue_to_master(e, 0.45)
        let (L, _) = render(e, frames: 2048)
        #expect(abs(L[1000] - x[9728 + 1000] * 0.45) < 1e-5)
    }

    // MARK: transitions

    func transitionStatus(_ e: OpaquePointer) -> PulseTransitionStatus {
        var s = PulseTransitionStatus()
        pulse_transition_status(e, &s)
        return s
    }

    /// Deck A at 124 BPM playing, deck B (120 BPM) loaded and stopped; both grids: downbeat on beat 0
    func transitionPair(stems: Bool = false) -> OpaquePointer {
        let e = pulse_engine_create(rate, 4096)!
        let a = clickTrack(bpm: 124, offset: 0.1, seconds: 90)
        let b = clickTrack(bpm: 120, offset: 0.37, seconds: 90)
        let ta = load(e, deck: 0, a)
        let tb = load(e, deck: 1, b)
        if stems {
            self.stems(e, deck: 0, token: ta, [a.map { $0 / 4 }, a.map { $0 / 4 }, a.map { $0 / 4 }, a.map { $0 / 4 }])
            self.stems(e, deck: 1, token: tb, [b.map { $0 / 4 }, b.map { $0 / 4 }, b.map { $0 / 4 }, b.map { $0 / 4 }])
        }
        setGrid(e, 0, bpm: 124, offset: 0.1)
        setGrid(e, 1, bpm: 120, offset: 0.37)
        pulse_engine_set_crossfader(e, -1)
        pulse_deck_set_playing(e, 0, 1)
        return e
    }

    /// Renders until `bars` of deck A have played past `startBar` (124 BPM: 1.935 s per bar)
    func renderBars(_ e: OpaquePointer, until bar: Double, startBar: Double) {
        let barSec = 4 * 60 / 124.0
        var frames = Int(((0.1 + (startBar + bar) * barSec) - status(e, 0).position) * rate)
        frames = max(256, (frames + 255) / 256 * 256)
        _ = render(e, frames: frames)
    }

    func tx(_ style: Int32, start: Double, cue: Double, length: Double, swap: Double, pre: Double = 1, stems: Bool = false) -> PulseTransition {
        PulseTransition(style: style, outgoing: 0, startBarA: start, cueBarB: cue, lengthBars: length, swapBars: swap, preBars: pre, useStems: stems ? 1 : 0, noSync: 0)
    }

    @Test func whenTheOutgoingTrackRunsOutTheIncomingOneTakesTheAir() {
        // a 16-bar vocal ride started 6.5 bars before the end of the outgoing track (it ran out before the swap):
        // the incoming deck gets the air, all its stems, out of sync; not the crossfader on the silent deck
        let e = transitionPair(stems: true)
        defer { pulse_engine_destroy(e) }
        let barSec = 4 * 60 / 124.0
        pulse_deck_seek(e, 0, 0.1 + 38 * barSec)
        _ = render(e, frames: 4800)
        var t = tx(Int32(PULSE_TX_VOCAL_RIDE), start: 40, cue: 8, length: 16, swap: 8, stems: true)
        t.preBars = 0
        pulse_engine_transition_start(e, &t)
        _ = render(e, frames: Int(12 * barSec * rate))
        let st = transitionStatus(e)
        #expect(st.state == Int32(PULSE_TX_DONE))
        #expect(st.endReason == Int32(PULSE_TX_END_OUTGOING_ENDED))
        let b = status(e, 1)
        #expect(status(e, 0).playing == 0 && b.playing == 1)
        #expect(b.synced == 0)
        #expect(b.stems.0 == 1 && b.stems.1 == 1 && b.stems.2 == 1 && b.stems.3 == 1, "stems \(b.stems)")
        var m = PulseMasterStatus()
        pulse_master_status(e, &m)
        #expect(m.crossfader > 0.99, "crossfader \(m.crossfader)")
    }

    @Test func theCrossfaderShownFollowsTheTransition() {
        for (style, stems) in [(Int32(PULSE_TX_STEM_BLEND), true), (Int32(PULSE_TX_EQ_SWAP), false)] {
            let e = transitionPair(stems: stems)
            defer { pulse_engine_destroy(e) }
            var t = tx(style, start: 4, cue: 8, length: 8, swap: 4, stems: stems)
            pulse_engine_transition_start(e, &t)
            var m = PulseMasterStatus()
            renderBars(e, until: -2, startBar: 4)
            pulse_master_status(e, &m)
            #expect(m.crossfaderAuto == 0 && m.crossfaderShown < -0.99)
            renderBars(e, until: 4, startBar: 4)
            pulse_master_status(e, &m)
            #expect(m.crossfaderAuto == 1, "style \(style)")
            #expect(m.crossfaderShown > -0.6 && m.crossfaderShown < 0.6, "style \(style): halfway shown at \(m.crossfaderShown)")
            #expect(m.crossfaderSet < -0.99, "style \(style): the crossfader itself rests where the hand left it until the end")
            if stems { #expect(m.crossfader < -0.99) } // stems mix: the crossfader doesn't move
            renderBars(e, until: 10, startBar: 4)
            pulse_master_status(e, &m)
            #expect(transitionStatus(e).state == Int32(PULSE_TX_DONE))
            #expect(m.crossfaderAuto == 0 && m.crossfaderShown > 0.99 && m.crossfaderSet > 0.99, "style \(style): ends at \(m.crossfaderShown) / \(m.crossfaderSet)")
        }
    }

    @Test func eqSwapTransitionRunsOnTheBeat() {
        let e = transitionPair()
        defer { pulse_engine_destroy(e) }
        var t = tx(Int32(PULSE_TX_EQ_SWAP), start: 4, cue: 2, length: 8, swap: 6)
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: -2, startBar: 4)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_ARMED))
        #expect(status(e, 1).playing == 0)

        renderBars(e, until: 0.5, startBar: 4)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_RUNNING))
        let b = status(e, 1)
        #expect(b.playing == 1 && b.synced == 1)
        // bar-for-bar: B's bar = cueBarB + (A's bar − startBarA), beats within a millisecond
        let barA = (status(e, 0).position - 0.1) / (4 * 60 / 124.0)
        let barB = (b.position - 0.37) / (4 * 60 / 120.0)
        #expect(abs((barB - 2) - (barA - 4)) * (4 * 60 / 124.0) < 0.001, "bar offset \((barB - 2) - (barA - 4))")
        // in: no bass yet
        #expect(b.eq.0 < -0.9)

        renderBars(e, until: 7, startBar: 4)
        // after the swap: bass handed over
        #expect(status(e, 0).eq.0 < -0.9)
        #expect(abs(status(e, 1).eq.0) < 0.05)

        renderBars(e, until: 8.6, startBar: 4)
        let st = transitionStatus(e)
        #expect(st.state == Int32(PULSE_TX_DONE))
        let a2 = status(e, 0), b2 = status(e, 1)
        #expect(a2.playing == 0)
        #expect(b2.playing == 1 && b2.synced == 0)
        #expect(b2.eq.0 == 0 && b2.eq.3 == 0)
        var m = PulseMasterStatus()
        pulse_master_status(e, &m)
        #expect(m.crossfader == 1)
        // B now leads at A's tempo and glides back to its own
        #expect(b2.tempo > 1 && b2.tempo <= 124.0 / 120.0 + 1e-9)
        _ = render(e, frames: 48_000 * 2)
        #expect(status(e, 1).tempo < b2.tempo)
    }

    @Test func stemBlendCrossesStemByStem() {
        let e = transitionPair(stems: true)
        defer { pulse_engine_destroy(e) }
        var t = tx(Int32(PULSE_TX_STEM_BLEND), start: 4, cue: 0, length: 8, swap: 4, pre: 0, stems: true)
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: -0.5, startBar: 4)
        #expect(status(e, 1).stems.0 == 0 && status(e, 1).stems.3 == 0)
        renderBars(e, until: 2, startBar: 4)
        // drums come first; the voice waits for the swap
        let b = status(e, 1)
        #expect(b.stems.0 > 0.4 && b.stems.3 == 0)
        #expect(status(e, 0).stems.3 > 0.9)
        renderBars(e, until: 7.9, startBar: 4)
        #expect(status(e, 1).stems.3 > 0.99 && status(e, 0).stems.3 < 0.01)
        renderBars(e, until: 9.2, startBar: 4)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_DONE))
        #expect(status(e, 0).playing == 0)
    }

    @Test func cancelHoldsTheMixerWhereItIs() {
        let e = transitionPair()
        defer { pulse_engine_destroy(e) }
        var t = tx(Int32(PULSE_TX_EQ_SWAP), start: 4, cue: 2, length: 16, swap: 12)
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: 3, startBar: 4)
        var before = PulseMasterStatus()
        pulse_master_status(e, &before)
        pulse_engine_transition_cancel(e)
        _ = render(e, frames: 4096)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_CANCELLED))
        var after = PulseMasterStatus()
        pulse_master_status(e, &after)
        #expect(abs(after.crossfader - before.crossfader) < 0.02) // no jump
        #expect(status(e, 0).playing == 1 && status(e, 1).playing == 1)
        #expect(status(e, 1).eq.0 < -0.9) // still without bass, now as its knob value
    }

    /// Stem blend whose outgoing voice is a click track (the other stems silent, the incoming track silent):
    /// once the voice is faded out, what is left is its echo
    func echoTail(keylock: Bool) -> Float {
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        let a = clickTrack(bpm: 124, offset: 0.1, seconds: 60), silent = [Float](repeating: 0, count: a.count)
        let ta = load(e, deck: 0, a)
        let tb = load(e, deck: 1, silent)
        stems(e, deck: 0, token: ta, [silent, silent, silent, a])
        stems(e, deck: 1, token: tb, [silent, silent, silent, silent])
        setGrid(e, 0, bpm: 124, offset: 0.1)
        setGrid(e, 1, bpm: 120, offset: 0.37)
        pulse_deck_set_keylock(e, 0, keylock ? 1 : 0)
        pulse_deck_set_tempo(e, 0, 1.04)
        pulse_engine_set_crossfader(e, -1)
        pulse_deck_set_playing(e, 0, 1)
        var t = tx(Int32(PULSE_TX_STEM_BLEND), start: 4, cue: 0, length: 8, swap: 4, pre: 0, stems: true)
        pulse_engine_transition_start(e, &t)
        let bar = 4 * 60 / 124.0
        func until(_ b: Double) -> [Float] {
            var out: [Float] = []
            while status(e, 0).position < 0.1 + b * bar { out += render(e, frames: 256).0 }
            return out
        }
        _ = until(4 + 4) // from the swap on, the voice is muted: only its echo is left
        #expect(status(e, 0).stretching == (keylock ? 1 : 0))
        let tail = until(4 + 5)
        return (tail.map { $0 * $0 }.reduce(0, +) / Float(max(1, tail.count))).squareRoot()
    }

    @Test func voiceEchoAlsoWhenTimeStretched() {
        let resampled = echoTail(keylock: false), stretched = echoTail(keylock: true)
        // the dry voice is exactly silent there: what remains is the echo, as loud in both modes
        #expect(resampled > 1e-4, "echo rms \(resampled)")
        #expect(stretched > resampled * 0.5 && stretched < resampled * 2, "stretched echo rms \(stretched) vs \(resampled)")
    }

    @Test func aHandOnTheCrossfaderKeepsItWhenCancelling() {
        // a stem transition (unity crossfader) stopped by moving the crossfader: the crossfader stays there
        let e = transitionPair(stems: true)
        defer { pulse_engine_destroy(e) }
        var t = tx(Int32(PULSE_TX_STEM_BLEND), start: 4, cue: 0, length: 8, swap: 4, pre: 0, stems: true)
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: 5, startBar: 4)
        pulse_engine_set_crossfader(e, -0.2)
        pulse_engine_transition_cancel(e)
        _ = render(e, frames: 4096)
        var m = PulseMasterStatus()
        pulse_master_status(e, &m)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_CANCELLED))
        #expect(abs(m.crossfader + 0.2) < 0.01, "crossfader \(m.crossfader)")
    }

    @Test func tempoJumpCutsInAtTheIncomingTracksOwnTempo() {
        // 124 → 120 BPM here, but as if too far apart: the incoming deck must not be synced nor pre-rolled
        let e = transitionPair()
        defer { pulse_engine_destroy(e) }
        var t = tx(Int32(PULSE_TX_CUT), start: 4, cue: 8, length: 1, swap: 1, pre: 0)
        t.noSync = 1
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: 0.9, startBar: 4)
        #expect(status(e, 1).playing == 0) // nothing before the cut
        renderBars(e, until: 1.25, startBar: 4)
        let b = status(e, 1)
        #expect(b.playing == 1 && b.synced == 0 && b.tempo == 1)
        // on its cue bar (8) when the cut happened, a quarter bar of A ago, at its own tempo
        let barB = (b.position - 0.37) / (4 * 60 / 120.0)
        #expect(abs(barB - 8) < 0.3, "B at bar \(barB)")
    }

    @Test func echoOutLeavesOnlyTheEchoThenTheNextTrackDropsIn() {
        let e = transitionPair()
        defer { pulse_engine_destroy(e) }
        var t = tx(Int32(PULSE_TX_ECHO_OUT), start: 4, cue: 8, length: 3, swap: 1, pre: 0)
        t.noSync = 1
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: -0.5, startBar: 4)
        var dryPeak: Float = 0
        for _ in 0..<120 { _ = render(e, frames: 256); dryPeak = max(dryPeak, status(e, 0).peak) } // a beat and more, dry
        renderBars(e, until: 0.6, startBar: 4)
        #expect(status(e, 1).playing == 0) // nothing before the exit
        renderBars(e, until: 1.3, startBar: 4)
        let b = status(e, 1)
        #expect(b.playing == 1 && b.synced == 0 && b.tempo == 1)
        // the outgoing deck still runs: only its echo, quieter than its dry clicks
        var echoPeak: Float = 0
        for _ in 0..<120 { _ = render(e, frames: 256); echoPeak = max(echoPeak, status(e, 0).peak) }
        #expect(status(e, 0).playing == 1)
        #expect(echoPeak > 0.01 && echoPeak < dryPeak * 0.8, "echo \(echoPeak) vs dry \(dryPeak)")
        renderBars(e, until: 4.5, startBar: 4)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_DONE))
        #expect(status(e, 0).playing == 0 && status(e, 1).playing == 1)
    }

    @Test func syncKeepsItsSpeedWhenALiveGridTurnsHalfTime() {
        // the synced deck's beat map counts every beat for 30 s, then every other beat (a tracker's octave
        // error): the speed must not double
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        load(e, deck: 0, clickTrack(bpm: 100, offset: 0.1, seconds: 80))
        load(e, deck: 1, clickTrack(bpm: 196, offset: 0.2, seconds: 80))
        setGrid(e, 0, bpm: 100, offset: 0.1)
        var map: [Float] = []
        var tb = 0.2
        while tb < 80 {
            map.append(Float(tb))
            tb += tb < 30 ? 60 / 196.0 : 120 / 196.0
        }
        map.withUnsafeBufferPointer { pulse_deck_set_grid(e, 1, 196, 0.2, 0, $0.baseAddress, Int32(map.count)) }
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000)
        pulse_deck_seek(e, 1, 4.0)
        pulse_deck_set_sync(e, 1, 1)
        pulse_deck_set_playing(e, 1, 1)
        _ = render(e, frames: 48_000 * 4)
        let before = status(e, 1).rate // 2 × 100 = 200 BPM: ×1.02
        #expect(abs(before - 200.0 / 196) < 0.01, "rate \(before)")
        var worst = 0.0
        for _ in 0..<32 * 4 { // past the switch at 30 s of B
            _ = render(e, frames: 12_000)
            worst = max(worst, abs(status(e, 1).rate - before))
        }
        #expect(worst < 0.05, "speed moved by \(worst * 100) % at the switch")
        let after = status(e, 1).rate
        #expect(abs(after - before) < 0.02, "rate \(before) → \(after)")
    }

    @Test func armingLateKeepsBarsAligned() {
        let e = transitionPair()
        defer { pulse_engine_destroy(e) }
        renderBars(e, until: 1.3, startBar: 4) // already past the start
        var t = tx(Int32(PULSE_TX_CUT), start: 4, cue: 8, length: 2, swap: 2)
        pulse_engine_transition_start(e, &t)
        _ = render(e, frames: 4096)
        let barA = (status(e, 0).position - 0.1) / (4 * 60 / 124.0)
        let barB = (status(e, 1).position - 0.37) / (4 * 60 / 120.0)
        #expect(abs((barB - 8) - (barA - 4)) * (4 * 60 / 124.0) < 0.001)
    }

    /// Clicks: one impulse per beat at `bpm` from `offset`
    func clickTrack(bpm: Double, offset: Double, seconds: Double) -> [Float] {
        var x = [Float](repeating: 0, count: Int(seconds * rate))
        var t = offset
        while t < seconds {
            let i = Int(t * rate)
            for j in 0..<64 where i + j < x.count { x[i + j] = 0.5 * Float(64 - j) / 64 }
            t += 60 / bpm
        }
        return x
    }

    func setGrid(_ e: OpaquePointer, _ deck: Int32, bpm: Double, offset: Double) {
        pulse_deck_set_grid(e, deck, bpm, offset, 0, nil, 0)
    }

    @Test(arguments: [false, true]) func syncLocksPhaseAcrossTempos(keylock: Bool) {
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        load(e, deck: 0, clickTrack(bpm: 124, offset: 0.1, seconds: 60))
        load(e, deck: 1, clickTrack(bpm: 120, offset: 0.37, seconds: 60))
        setGrid(e, 0, bpm: 124, offset: 0.1)
        setGrid(e, 1, bpm: 120, offset: 0.37)
        pulse_deck_set_keylock(e, 1, keylock ? 1 : 0)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000)
        pulse_deck_seek(e, 1, 5.0)
        pulse_deck_set_sync(e, 1, 1)
        pulse_deck_set_playing(e, 1, 1)
        _ = render(e, frames: 48_000 * 4)
        let a = status(e, 0), b = status(e, 1)
        #expect(b.synced == 1)
        #expect(b.stretching == (keylock ? 1 : 0)) // 124 / 120 = +3.3 %
        #expect(abs(b.rate - 124.0 / 120.0) < 0.002)
        // beat phase of both heard positions
        let pa = (a.position - 0.1) / (60 / 124.0), pb = (b.position - 0.37) / (60 / 120.0)
        var d = (pa - pb).truncatingRemainder(dividingBy: 1)
        if d > 0.5 { d -= 1 }
        if d < -0.5 { d += 1 }
        #expect(abs(d) * (60 / 124.0) < 0.001, "phase error \(d * 60 / 124 * 1000) ms")
    }

    func phaseErrorMs(_ e: OpaquePointer, bpmA: Double, offA: Double, bpmB: Double, offB: Double) -> Double {
        let a = status(e, 0), b = status(e, 1)
        let pa = (a.position - offA) / (60 / bpmA), pb = (b.position - offB) / (60 / bpmB)
        var d = (pa - pb).truncatingRemainder(dividingBy: 1)
        if d > 0.5 { d -= 1 }
        if d < -0.5 { d += 1 }
        return d * (60 / bpmA) * 1000
    }

    func syncedPair() -> OpaquePointer {
        let e = pulse_engine_create(rate, 4096)!
        load(e, deck: 0, clickTrack(bpm: 124, offset: 0.1, seconds: 90))
        load(e, deck: 1, clickTrack(bpm: 120, offset: 0.37, seconds: 90))
        setGrid(e, 0, bpm: 124, offset: 0.1)
        setGrid(e, 1, bpm: 120, offset: 0.37)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000)
        pulse_deck_seek(e, 1, 5.0)
        pulse_deck_set_sync(e, 1, 1)
        pulse_deck_set_playing(e, 1, 1)
        _ = render(e, frames: 48_000)
        return e
    }

    @Test func syncSurvivesMasterLoop() {
        let e = syncedPair()
        defer { pulse_engine_destroy(e) }
        // 4-beat loop on the master starting at its next beat: the synced deck must play on, in phase
        let beat = 60 / 124.0
        let a = status(e, 0).position
        let start = 0.1 + (((a - 0.1) / beat).rounded(.up)) * beat
        pulse_deck_set_loop(e, 0, 1, start, start + 4 * beat)
        var lastB = status(e, 1).position
        var backwards = false
        for _ in 0..<40 {
            _ = render(e, frames: 4800)
            let b = status(e, 1).position
            if b < lastB { backwards = true }
            lastB = b
        }
        #expect(status(e, 0).looping == 1)
        #expect(!backwards) // the synced deck never jumped back with the master's loop
        #expect(abs(phaseErrorMs(e, bpmA: 124, offA: 0.1, bpmB: 120, offB: 0.37)) < 1)
    }

    @Test func syncFollowsMasterJump() {
        let e = syncedPair()
        defer { pulse_engine_destroy(e) }
        // the master jumps by 10.3 beats: the synced deck realigns the 0.3-beat fraction
        let beat = 60 / 124.0
        pulse_deck_seek(e, 0, status(e, 0).position + 10.3 * beat)
        _ = render(e, frames: 48_000)
        #expect(abs(phaseErrorMs(e, bpmA: 124, offA: 0.1, bpmB: 120, offB: 0.37)) < 1)
    }

    /// A live drummer: beats around a tempo drifting from 122 to 125 BPM, each off by up to ±8 ms
    func liveBeats(seconds: Double) -> [Double] {
        var s: UInt64 = 77
        var t = 0.1, out: [Double] = []
        while t < seconds {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            let jitter = (Double(s >> 11 % 1000) / 1000 - 0.5) * 0.016
            out.append(t + jitter)
            t += 60 / (122 + 3 * t / seconds)
        }
        return out
    }

    func beatAt(_ map: [Double], _ t: Double) -> Double {
        guard let i = map.lastIndex(where: { $0 <= t }), i + 1 < map.count else { return 0 }
        return Double(i) + (t - map[i]) / (map[i + 1] - map[i])
    }

    @Test func syncFollowsALivePlayedTrackSmoothly() {
        // master: live-played (beat map); synced deck without key lock, so any speed step is a pitch step
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        let map = liveBeats(seconds: 60)
        var a = [Float](repeating: 0, count: Int(60 * rate))
        for t in map { for j in 0..<64 where Int(t * rate) + j < a.count { a[Int(t * rate) + j] = 0.5 * Float(64 - j) / 64 } }
        load(e, deck: 0, a)
        load(e, deck: 1, clickTrack(bpm: 120, offset: 0.37, seconds: 60))
        let fmap = map.map { Float($0) }
        fmap.withUnsafeBufferPointer { pulse_deck_set_grid(e, 0, 123.5, map[0], 0, $0.baseAddress, Int32(map.count)) }
        setGrid(e, 1, bpm: 120, offset: 0.37)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000)
        pulse_deck_seek(e, 1, 5.0)
        pulse_deck_set_sync(e, 1, 1)
        pulse_deck_set_playing(e, 1, 1)
        _ = render(e, frames: 48_000 * 3)
        var last = status(e, 1).rate, worstStep = 0.0, worstPhase = 0.0, sumPhase = 0.0, count = 0.0
        for _ in 0..<(48_000 * 20 / 256) {
            _ = render(e, frames: 256)
            let b = status(e, 1)
            worstStep = max(worstStep, abs(b.rate - last))
            last = b.rate
            var d = (beatAt(map, status(e, 0).position) - (b.position - 0.37) / 0.5).truncatingRemainder(dividingBy: 1)
            if d > 0.5 { d -= 1 }
            if d < -0.5 { d += 1 }
            let ms = abs(d) * 60 / 123.5 * 1000
            worstPhase = max(worstPhase, ms)
            sumPhase += ms
            count += 1
        }
        // no speed step from beat to beat (was up to several % per beat)
        #expect(worstStep < 0.0005, "speed step \(worstStep * 100) %")
        // beats together within the drummer's own wobble
        #expect(worstPhase < 14, "worst phase \(worstPhase) ms")
        #expect(sumPhase / count < 5, "mean phase \(sumPhase / count) ms")
    }

    /// Frequency (zero crossings, interpolated) and RMS of a window
    func tone(_ x: ArraySlice<Float>) -> (hz: Double, rms: Double) {
        var first = -1.0, lastC = -1.0, n = 0, sq = 0.0
        var prev = x.first ?? 0
        for (k, v) in x.enumerated() {
            sq += Double(v * v)
            if k > 0, prev < 0, v >= 0 {
                let c = Double(k - 1) + Double(-prev / (v - prev))
                if first < 0 { first = c } else { n += 1 }
                lastC = c
            }
            prev = v
        }
        return (n > 0 ? Double(n) / ((lastC - first) / rate) : 0, (sq / Double(x.count)).squareRoot())
    }

    /// 50 ms windows of a rendered tone: frequency and level
    func toneWindows(_ L: [Float]) -> [(hz: Double, rms: Double)] {
        let w = 2400
        return stride(from: 0, to: L.count - w, by: w).map { tone(L[$0..<($0 + w)]) }
    }

    func worstPitchStep(_ w: [(hz: Double, rms: Double)]) -> Double {
        (1..<w.count).map { abs(w[$0].hz - w[$0 - 1].hz) }.max() ?? 0
    }

    @Test func keyLockSwitchesGlideWithoutPitchJump() {
        let sine = (0..<Int(rate * 20)).map { Float(0.25 * sin(2 * Double.pi * 4000 * Double($0) / rate)) }
        let e = makeEngine(sine)
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_tempo(e, 0, 1.03)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000)
        // key lock on at +3 %: from the resampled pitch (4120 Hz) to the original, gliding
        pulse_deck_set_keylock(e, 0, 1)
        var w = toneWindows(render(e, frames: 48_000 * 2).0)
        #expect(status(e, 0).stretching == 1)
        #expect(abs(w.first!.hz - 4120) < 3 && abs(w.last!.hz - 4000) < 3, "\(w.first!.hz) → \(w.last!.hz) Hz")
        #expect(worstPitchStep(w) < 14, "pitch step \(worstPitchStep(w)) Hz") // 120 Hz at once without the glide
        // back to +1 %: the key lock stays (no pitch move at all)
        pulse_deck_set_tempo(e, 0, 1.01)
        w = toneWindows(render(e, frames: 48_000 * 2).0)
        #expect(status(e, 0).stretching == 1)
        #expect(w.allSatisfy { abs($0.hz - 4000) < 3 }, "\(w.map(\.hz).min()!)…\(w.map(\.hz).max()!) Hz")
        // key lock off at +1 %: glides up to the resampled pitch (4040 Hz), then resampling takes over
        pulse_deck_set_keylock(e, 0, 0)
        w = toneWindows(render(e, frames: 48_000 * 2).0)
        #expect(status(e, 0).stretching == 0)
        #expect(abs(w.last!.hz - 4040) < 3, "end \(w.last!.hz) Hz")
        #expect(worstPitchStep(w) < 8, "pitch step \(worstPitchStep(w)) Hz")
        let ref = w.last!.rms
        #expect(w.allSatisfy { abs(20 * log10($0.rms / ref)) < 1.5 }, "level \(w.map { 20 * log10($0.rms / ref) }.min()!) dB")
    }

    @Test func keyLockStaysOnWhileGlidingBackToTempo() {
        let e = transitionPair()
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_keylock(e, 1, 1)
        var t = tx(Int32(PULSE_TX_EQ_SWAP), start: 4, cue: 2, length: 8, swap: 6)
        pulse_engine_transition_start(e, &t)
        renderBars(e, until: 8.6, startBar: 4)
        #expect(transitionStatus(e).state == Int32(PULSE_TX_DONE))
        var crossedOff = false
        for _ in 0..<(61 * 4) {
            _ = render(e, frames: 12_000)
            let b = status(e, 1)
            if b.tempo > 1 + 1e-9 && b.stretching == 0 { crossedOff = true }
        }
        #expect(!crossedOff) // key lock kept all the way (it used to drop at 1.6 %, with a pitch jump)
        #expect(status(e, 1).tempo == 1)
        _ = render(e, frames: 48_000 * 2)
        #expect(status(e, 1).stretching == 0) // released at the track's own tempo
    }

    /// Real beats apart (ms): deck 1 clicks at 124 BPM from 0.1 s, deck 2 at 120 BPM from 0.37 s
    func clickPhase(_ e: OpaquePointer) -> Double {
        var d = ((status(e, 0).position - 0.1) / (60 / 124.0) - (status(e, 1).position - 0.37) / 0.5).truncatingRemainder(dividingBy: 1)
        if d > 0.5 { d -= 1 }
        if d < -0.5 { d += 1 }
        return abs(d) * 60 / 124 * 1000
    }

    @Test func aStretchOfALiveMapOnTheOffBeatDoesNotDragTheBeatsApart() {
        // deck 2's beat map puts 14 beats on the off-beat (a beat tracker's slip in a live intro): the sync must
        // keep the real beats together, not chase the map (it used to pull up to 4 % and land 200 ms off)
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        load(e, deck: 0, clickTrack(bpm: 124, offset: 0.1, seconds: 60))
        load(e, deck: 1, clickTrack(bpm: 120, offset: 0.37, seconds: 60))
        setGrid(e, 0, bpm: 124, offset: 0.1)
        var map = (0..<118).map { 0.37 + Double($0) * 0.5 }
        for i in 20...33 { map[i] -= 0.25 }
        let fmap = map.map { Float($0) }
        fmap.withUnsafeBufferPointer { pulse_deck_set_grid(e, 1, 120, map[0], 0, $0.baseAddress, Int32(map.count)) }
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000)
        pulse_deck_seek(e, 1, 6.0)
        pulse_deck_set_sync(e, 1, 1)
        pulse_deck_set_playing(e, 1, 1)
        var worst = 0.0, lo = 9.0, hi = 0.0
        for _ in 0..<(48_000 * 16 / 256) {
            _ = render(e, frames: 256)
            guard status(e, 1).position > 5.9 else { continue } // the start is applied in the first block
            worst = max(worst, clickPhase(e))
            lo = min(lo, status(e, 1).rate)
            hi = max(hi, status(e, 1).rate)
        }
        #expect(worst < 75, "real beats \(worst) ms apart")
        #expect(lo > 1.033 - 0.012 && hi < 1.033 + 0.012, "speed ×\(lo)…×\(hi)")
    }

    @Test func theMasterStartingUnderAPlayingDeckPullsItInQuickly() {
        // deck 1 (master) stops, deck 2 plays on alone, then deck 1 starts again: deck 2 locks back within seconds
        let e = syncedPair()
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_playing(e, 0, 0)
        _ = render(e, frames: 48_000 * 2 + 9_000)
        pulse_deck_set_playing(e, 0, 1)
        _ = render(e, frames: 48_000 * 7)
        var worst = 0.0
        for _ in 0..<(48_000 * 2 / 256) {
            _ = render(e, frames: 256)
            worst = max(worst, clickPhase(e))
        }
        #expect(worst < 15, "still \(worst) ms apart 7 s after the master started")
    }

    @Test func aTrackLoadedOnTheStoppedDeckDoesNotMoveTheOneOnAir() {
        // deck 2 plays synced to deck 1, which stops; a 130 BPM track loaded on deck 1 must not change deck 2
        let e = syncedPair()
        defer { pulse_engine_destroy(e) }
        pulse_deck_set_playing(e, 0, 0)
        _ = render(e, frames: 4800)
        let before = status(e, 1).rate
        load(e, deck: 0, clickTrack(bpm: 130, offset: 0.05, seconds: 60))
        setGrid(e, 0, bpm: 130, offset: 0.05)
        _ = render(e, frames: 48_000)
        #expect(status(e, 1).playing == 1)
        #expect(abs(status(e, 1).rate - before) < 1e-6, "\(before) → \(status(e, 1).rate)")
    }

    @Test func pausedSyncedDeckOnlyMatchesTempo() {
        let e = pulse_engine_create(rate, 4096)!
        defer { pulse_engine_destroy(e) }
        load(e, deck: 0, clickTrack(bpm: 124, offset: 0, seconds: 30))
        load(e, deck: 1, clickTrack(bpm: 120, offset: 0, seconds: 30))
        setGrid(e, 0, bpm: 124, offset: 0)
        setGrid(e, 1, bpm: 120, offset: 0)
        pulse_deck_set_playing(e, 0, 1)
        pulse_deck_seek(e, 1, 2.0)
        pulse_deck_set_sync(e, 1, 1)
        _ = render(e, frames: 48_000)
        #expect(status(e, 1).position == 2.0) // still waiting on its cue point
    }
}
