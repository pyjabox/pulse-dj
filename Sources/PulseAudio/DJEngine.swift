import Foundation
import PulseCore
import PulseDSP

public enum DeckID: Int, CaseIterable, Sendable, Identifiable {
    case a = 0, b = 1
    public var id: Int { rawValue }
    public var other: DeckID { self == .a ? .b : .a }
    var c: Int32 { Int32(rawValue) }
}

public enum CrossfaderCurve: Int32, CaseIterable, Sendable {
    case smooth = 0, linear = 1, cut = 2
}

/// Swift face of the C++ engine. Every call is safe from the main thread while audio renders.
public final class DJEngine: @unchecked Sendable {
    public let raw: OpaquePointer
    public let sampleRate: Double

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        raw = pulse_engine_create(sampleRate, 8192)
    }

    deinit { pulse_engine_destroy(raw) }

    // MARK: loading

    /// Copies a stereo track at the engine rate. Returns the load token (for stems).
    @discardableResult
    public func load(_ deck: DeckID, audio: DecodedAudio) -> UInt64 {
        precondition(audio.sampleRate == sampleRate)
        let l = audio.channels[0]
        let r = audio.channels.count > 1 ? audio.channels[1] : audio.channels[0]
        return l.withUnsafeBufferPointer { lp in
            r.withUnsafeBufferPointer { rp in
                pulse_deck_load(raw, deck.c, lp.baseAddress, rp.baseAddress, Int64(audio.frameCount))
            }
        }
    }

    public func unload(_ deck: DeckID) { pulse_deck_unload(raw, deck.c) }

    public func setGrid(_ deck: DeckID, _ grid: BeatGrid) {
        if let map = grid.beatMap, map.count >= 8 {
            map.withUnsafeBufferPointer {
                pulse_deck_set_grid(raw, deck.c, grid.bpm ?? 0, grid.beatOffset, Int32(grid.downbeatIndex), $0.baseAddress, Int32(map.count))
            }
        } else {
            pulse_deck_set_grid(raw, deck.c, grid.bpm ?? 0, grid.beatOffset, Int32(grid.downbeatIndex), nil, 0)
        }
    }

    // MARK: transport

    public func setPlaying(_ deck: DeckID, _ on: Bool) { pulse_deck_set_playing(raw, deck.c, on ? 1 : 0) }
    public func seek(_ deck: DeckID, to seconds: Double) { pulse_deck_seek(raw, deck.c, seconds) }
    public func nudge(_ deck: DeckID, by seconds: Double) { pulse_deck_nudge(raw, deck.c, seconds) }
    public func setTempo(_ deck: DeckID, _ rate: Double) { pulse_deck_set_tempo(raw, deck.c, rate) }
    public func setBend(_ deck: DeckID, _ delta: Double) { pulse_deck_set_bend(raw, deck.c, delta) }
    public func setKeyLock(_ deck: DeckID, _ on: Bool) { pulse_deck_set_keylock(raw, deck.c, on ? 1 : 0) }
    public func setSync(_ deck: DeckID, _ on: Bool) { pulse_deck_set_sync(raw, deck.c, on ? 1 : 0) }
    public func setLoop(_ deck: DeckID, start: Double, end: Double) { pulse_deck_set_loop(raw, deck.c, 1, start, end) }
    public func clearLoop(_ deck: DeckID) { pulse_deck_set_loop(raw, deck.c, 0, 0, 0) }

    // MARK: channel strip

    public func setStemGains(_ deck: DeckID, _ gains: [Float]) {
        var g = gains
        pulse_deck_set_stem_gains(raw, deck.c, &g)
    }

    public func setEQ(_ deck: DeckID, low: Float, mid: Float, high: Float) { pulse_deck_set_eq(raw, deck.c, low, mid, high) }
    public func setFilter(_ deck: DeckID, _ v: Float) { pulse_deck_set_filter(raw, deck.c, v) }
    public func setTrim(_ deck: DeckID, _ gain: Float) { pulse_deck_set_trim(raw, deck.c, gain) }
    public func setFader(_ deck: DeckID, _ v: Float) { pulse_deck_set_fader(raw, deck.c, v) }
    public func setPFL(_ deck: DeckID, _ on: Bool) { pulse_deck_set_pfl(raw, deck.c, on ? 1 : 0) }

    // MARK: mixer

    public func setCrossfader(_ v: Float) { pulse_engine_set_crossfader(raw, v) }
    public func setCrossfaderCurve(_ c: CrossfaderCurve) { pulse_engine_set_crossfader_curve(raw, c.rawValue) }
    public func autoFade(to target: Float, seconds: Double) { pulse_engine_auto_fade(raw, target, seconds) }
    public func setMaster(_ v: Float) { pulse_engine_set_master(raw, v) }
    public func setHeadphones(mix: Float, volume: Float) { pulse_engine_set_headphones(raw, mix, volume) }
    public func setCueToMaster(_ amount: Float) { pulse_engine_set_cue_to_master(raw, amount) }

    public enum ToneOutput: Int32 { case master = 0, headphones = 1 }
    public func testTone(_ output: ToneOutput, seconds: Double = 1.2) { pulse_engine_test_tone(raw, output.rawValue, seconds) }

    /// Headphones on another device (nil = off): the cue goes through the drift-compensating bridge
    public func setCueBridge(deviceRate: Double?, targetFrames: Int = 2048) {
        pulse_engine_cue_bridge(raw, deviceRate == nil ? 0 : 1, deviceRate ?? 0, Int32(targetFrames))
    }

    public func cueStatus() -> PulseCueStatus {
        var s = PulseCueStatus()
        pulse_cue_status(raw, &s)
        return s
    }

    // MARK: transitions

    public func startTransition(_ t: PulseTransition) {
        var t = t
        pulse_engine_transition_start(raw, &t)
    }

    public func cancelTransition() { pulse_engine_transition_cancel(raw) }

    public func transitionStatus() -> PulseTransitionStatus {
        var s = PulseTransitionStatus()
        pulse_transition_status(raw, &s)
        return s
    }

    /// Mixer state of a transition `bars` after its start (same curves as the engine)
    public static func automation(_ t: PulseTransition, at bars: Double) -> PulseMixPoint {
        var t = t
        var m = PulseMixPoint()
        pulse_transition_automation(&t, bars, &m)
        return m
    }

    // MARK: status

    public func status(_ deck: DeckID) -> PulseDeckStatus {
        var s = PulseDeckStatus()
        pulse_deck_status(raw, deck.c, &s)
        return s
    }

    /// Headphone preview clip (stereo, engine rate); `playPreview(true)` starts it
    public func loadPreview(left: [Float], right: [Float]) {
        left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in pulse_engine_preview_load(raw, l.baseAddress, r.baseAddress, Int64(min(left.count, right.count))) }
        }
    }

    public func playPreview(_ on: Bool) { pulse_engine_preview_play(raw, on ? 1 : 0) }

    public func masterStatus() -> PulseMasterStatus {
        var s = PulseMasterStatus()
        pulse_master_status(raw, &s)
        return s
    }
}

/// Stems handed to the engine one by one as they decode (memory stays at one float stem at a time).
public final class StemsBuilder: @unchecked Sendable {
    let raw: OpaquePointer
    private var consumed = false

    public init(frames: Int) { raw = pulse_stems_create(Int64(frames)) }

    public func set(_ index: Int, _ audio: DecodedAudio) {
        let l = audio.channels[0]
        let r = audio.channels.count > 1 ? audio.channels[1] : audio.channels[0]
        l.withUnsafeBufferPointer { lp in
            r.withUnsafeBufferPointer { rp in
                pulse_stems_set(raw, Int32(index), lp.baseAddress, rp.baseAddress, Int64(audio.frameCount))
            }
        }
    }

    /// Gives the stems to the engine (ignored if the deck holds another track by now)
    public func attach(to engine: DJEngine, deck: DeckID, token: UInt64) {
        consumed = true
        pulse_deck_attach_stems(engine.raw, deck.c, token, raw)
    }

    deinit {
        if !consumed { pulse_deck_attach_stems(nil, 0, 0, raw) } // frees it
    }
}
