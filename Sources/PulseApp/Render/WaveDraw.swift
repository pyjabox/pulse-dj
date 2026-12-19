import Foundation
import PulseAudio
import PulseCore
import PulseDSP

/// Per-frame drawing of the waveforms and meters into RectLists (Metal draws them in one call).
@MainActor
enum WaveDraw {
    static func color(_ deck: DeckID, low: Float, high: Float, alpha: Float) -> RGBA {
        deck == .a
            ? RGBA((low * 45 + high * 110) / 255, (165 + low * 55 + high * 35) / 255, 1, alpha)
            : RGBA(1, (38 + low * 30 + high * 105) / 255, (58 + high * 90) / 255, alpha)
    }

    // MARK: scrolling dual waveform

    /// Both lanes share one clock: points per *real* second, so beats of synced decks line up
    static func dual(_ app: AppModel, _ r: inout RectList, _ size: CGSize) {
        let w = Float(size.width), h = Float(size.height)
        let mid = h / 2
        let center = w / 2
        r.add(0, mid - 0.5, w, mid + 0.5, Theme.line)
        var phases: [Double?] = [nil, nil]
        var playing = [false, false]
        for deck in app.decks {
            let lane: (y0: Float, y1: Float) = deck.id == .a ? (0, mid - 1) : (mid + 1, h)
            let laneH = lane.y1 - lane.y0
            guard let track = deck.track else { continue }
            let clock = deck.clock()
            playing[deck.id.rawValue] = clock.status.playing == 1
            let pps = Float(app.zoom / deck.displayScaleRate(clock)) // points per track second
            let t = clock.time
            JitterProbe.shared?.record(deck: deck.id.rawValue, time: t, pps: Double(pps))
            let t0 = t - Double(center / pps), t1 = t + Double(center / pps)
            let up = deck.id == .a
            func x(_ time: Double) -> Float { center + Float(time - t) * pps }

            // loop region
            if deck.loopActive {
                let a = max(0, x(deck.loopStart)), b = min(w, x(deck.loopEnd))
                r.add(a, lane.y0, b, lane.y1, Theme.green.alpha(0.13))
            }
            // waveform
            if let wave = deck.heavy?.detail, wave.length > 0 {
                let rateHz = deck.heavy?.detailRate ?? 60
                let bucketW = pps / Float(rateHz)
                let group = max(1, Int((1.6 / bucketW).rounded(.up)))
                var b = max(0, Int(t0 * rateHz) / group * group)
                let bEnd = min(wave.length, Int(t1 * rateHz) + group)
                while b < bEnd {
                    var pk: UInt8 = 0, lo: UInt8 = 0, hi: UInt8 = 0
                    for j in b..<min(bEnd, b + group) {
                        pk = max(pk, wave.peak[j])
                        lo = max(lo, wave.low[j])
                        hi = max(hi, wave.high[j])
                    }
                    let xa = x(Double(b) / rateHz), xb = x(Double(b + group) / rateHz) - (bucketW * Float(group) > 3 ? 0.6 : 0)
                    let p = Float(pk) / 255, low = Float(lo) / 255, high = Float(hi) / 255
                    let played = xb <= center
                    let c = color(deck.id, low: low, high: high, alpha: played ? 0.45 : 0.96)
                    let bh = p * laneH * 0.94
                    if up { r.add(xa, lane.y1 - bh, xb, lane.y1, c) } else { r.add(xa, lane.y0, xb, lane.y0 + bh, c) }
                    if low > 0.42 {
                        let kh = laneH * low * 0.52
                        let kc = RGBA(1, 1, 1, played ? 0.12 : 0.28)
                        if up { r.add(xa, lane.y1 - kh, xb, lane.y1, kc) } else { r.add(xa, lane.y0, xb, lane.y0 + kh, kc) }
                    }
                    b += group
                }
            }
            // beat grid (follows per-beat maps)
            if let g = deck.grid, let p0 = g.beatPosition(at: t0), let p1 = g.beatPosition(at: t1), p1 - p0 < 600 {
                var k = Int(p0.rounded(.up))
                while Double(k) <= p1 {
                    if let bt = g.time(atBeat: Double(k)) {
                        let bx = x(bt)
                        if g.isDownbeat(k) {
                            r.vline(bx, lane.y0, lane.y1, 1.6, RGBA(1, 1, 1, 0.55))
                            let ty = up ? lane.y0 : lane.y1 - 4
                            r.add(bx - 2, ty, bx + 2, ty + 4, deck.color)
                        } else {
                            r.vline(bx, lane.y0, lane.y1, 0.9, RGBA(1, 1, 1, 0.2))
                        }
                    }
                    k += 1
                }
                if clock.status.playing == 1, let pos = g.beatPosition(at: t) {
                    phases[deck.id.rawValue] = pos - floor(pos)
                }
            }
            // sections along the outer edge
            if let sections = track.light?.sections {
                let ey: (Float, Float) = up ? (lane.y0, lane.y0 + 3) : (lane.y1 - 3, lane.y1)
                for s in sections where s.end >= t0 && s.start <= t1 {
                    r.add(max(0, x(s.start)) + 1, ey.0, min(w, x(s.end)) - 1, ey.1, Theme.section(s.label).alpha(0.8))
                }
                // each section named as it scrolls in (like the web app), hanging from the centre line
                for s in sections where s.start >= 0.5 && s.start <= t1 {
                    sectionMark(&r, x(s.start), lane, up, Theme.section(s.label), s.label.rawValue.uppercased(), w)
                }
            }
            // cue + hot cues
            flag(&r, x(deck.cuePoint), lane, up, RGBA(1, 1, 1, 0.95), w)
            for (i, c) in deck.hotCues.enumerated() {
                if let c { flag(&r, x(c), lane, up, Theme.hotCues[i], w) }
            }
            // the planned transition: where it starts on the track on air, where the other one comes in
            if let m = app.mix.marks {
                if deck.id == m.outDeck {
                    r.add(max(0, x(m.start)), lane.y0, min(w, x(m.end)), lane.y1, Theme.amber.alpha(0.08))
                    if let s = m.swap { mixMark(&r, x(s), lane, up, Theme.orange, "SWAP", w, strong: false) }
                    mixMark(&r, x(m.end), lane, up, Theme.amber, "OUT", w, strong: false)
                    mixMark(&r, x(m.start), lane, up, Theme.amber, "MIX IN", w, strong: true)
                } else if deck.id == m.inDeck {
                    r.add(max(0, x(m.cue)), lane.y0, min(w, x(m.cueEnd)), lane.y1, Theme.green.alpha(0.08))
                    mixMark(&r, x(m.cue), lane, up, Theme.green, "START HERE", w, strong: true)
                }
            }
        }
        // playhead: green when both decks play in phase
        var aligned = false
        if playing[0], playing[1], let a = phases[0], let b = phases[1] {
            var d = a - b
            if d > 0.5 { d -= 1 }
            if d < -0.5 { d += 1 }
            aligned = abs(d) < 0.045
        }
        let ph = aligned ? Theme.green : RGBA(1, 1, 1, 1)
        r.vline(center, 0, h, 6, ph.alpha(0.12))
        r.vline(center, 0, h, 2, ph)
    }

    /// A section start: a light line across the lane, its name on the centre-line side
    private static func sectionMark(_ r: inout RectList, _ x: Float, _ lane: (y0: Float, y1: Float), _ up: Bool, _ c: RGBA,
                                    _ label: String, _ w: Float) {
        guard x > -90, x < w + 4 else { return }
        r.vline(x, lane.y0, lane.y1, 1.5, c.alpha(0.55))
        guard let size = TextCache.shared.entry(label, 8.5)?.size else { return }
        let fw = size.x + 8, fh = size.y + 1
        let y = up ? lane.y1 - fh - 1 : lane.y0 + 1
        r.add(x, y, x + fw, y + fh, c.alpha(0.75))
        r.text(label, x + 4, y + 0.5, size: 8.5, RGBA(hex: 0x090B0F))
    }

    /// A labelled line across the lane; the label hangs off the outer edge, away from the waveform's base
    private static func mixMark(_ r: inout RectList, _ x: Float, _ lane: (y0: Float, y1: Float), _ up: Bool, _ c: RGBA,
                                _ label: String, _ w: Float, strong: Bool) {
        guard x > -120, x < w + 4 else { return }
        r.vline(x, lane.y0, lane.y1, strong ? 2.5 : 1.5, c.alpha(strong ? 0.95 : 0.7))
        guard let size = TextCache.shared.entry(label, 9)?.size else { return }
        let fw = size.x + 8, fh = size.y + 1
        let y = up ? lane.y0 + 5 : lane.y1 - 5 - fh
        r.add(x, y, x + fw, y + fh, c.alpha(strong ? 0.95 : 0.75))
        r.text(label, x + 4, y + 0.5, size: 9, RGBA(hex: 0x090B0F))
    }

    private static func flag(_ r: inout RectList, _ x: Float, _ lane: (y0: Float, y1: Float), _ up: Bool, _ c: RGBA, _ w: Float) {
        guard x > -10, x < w + 10 else { return }
        r.vline(x, lane.y0, lane.y1, 1.4, c.alpha(0.9))
        let y = up ? lane.y0 : lane.y1 - 7
        r.add(x, y, x + 7, y + 7, c)
    }

    // MARK: overview

    static func overview(_ deck: DeckModel, _ r: inout RectList, _ size: CGSize) {
        let w = Float(size.width), h = Float(size.height)
        guard let track = deck.track, track.duration > 0 else { return }
        let dur = track.duration
        func x(_ t: Double) -> Float { Float(t / dur) * w }
        let waveH = h * 0.84
        let mid = waveH / 2
        let clock = deck.clock()
        let playX = x(clock.time)
        if let ov = deck.heavy?.overview, ov.length > 0 {
            let bw = w / Float(ov.length)
            for i in 0..<ov.length {
                let p = Float(ov.peak[i]) / 255, lo = Float(ov.low[i]) / 255, hi = Float(ov.high[i]) / 255
                let xa = Float(i) * bw
                let c = color(deck.id, low: lo, high: hi, alpha: xa + bw <= playX ? 0.34 : 0.92)
                let bh = max(1, p * mid * 0.96)
                r.add(xa, mid - bh, xa + max(1, bw - 0.25), mid + bh, c)
            }
        } else {
            r.add(0, mid - 0.5, w, mid + 0.5, Theme.faint)
        }
        // mix zones and sections strip
        if let l = track.light {
            r.add(x(l.mix.mixIn), waveH, x(l.mix.introEnd), waveH + 2, Theme.green.alpha(0.8))
            r.add(x(l.mix.outroStart), waveH, x(l.mix.mixOutEnd), waveH + 2, Theme.amber.alpha(0.8))
            for s in l.sections {
                r.add(x(s.start) + 0.5, waveH + 3, x(s.end) - 0.5, h, Theme.section(s.label).alpha(0.75))
            }
        }
        if deck.loopActive { r.add(x(deck.loopStart), 0, max(x(deck.loopEnd), x(deck.loopStart) + 1), waveH, Theme.green.alpha(0.25)) }
        // the planned transition
        if let m = deck.app.mix.marks {
            func mark(_ t: Double, _ c: RGBA, _ label: String) {
                let mx = x(t)
                r.vline(mx, 0, waveH, 2, c)
                guard let size = TextCache.shared.entry(label, 8)?.size else { return }
                let lx = min(w - size.x - 4, mx + 3)
                r.add(lx - 2, 1, lx + size.x + 2, 1 + size.y, Theme.panel2.alpha(0.85))
                r.text(label, lx, 1, size: 8, c)
            }
            if deck.id == m.outDeck {
                r.add(x(m.start), 0, max(x(m.end), x(m.start) + 1), waveH, Theme.amber.alpha(0.16))
                if let s = m.swap { r.vline(x(s), 0, waveH, 1.2, Theme.orange) }
                mark(m.start, Theme.amber, "MIX")
            } else if deck.id == m.inDeck {
                r.add(x(m.cue), 0, max(x(m.cueEnd), x(m.cue) + 1), waveH, Theme.green.alpha(0.16))
                mark(m.cue, Theme.green, "IN")
            }
        }
        r.vline(x(deck.cuePoint), 0, waveH, 1.2, RGBA(1, 1, 1, 0.85))
        for (i, c) in deck.hotCues.enumerated() { if let c { r.vline(x(c), 0, waveH, 1.2, Theme.hotCues[i]) } }
        r.vline(playX, 0, h, 2, RGBA(1, 1, 1, 1))
    }

    // MARK: meters

    /// LED meter (vertical or horizontal), `level` 0...1 on a -45...0 dB scale
    static func leds(_ r: inout RectList, _ rect: (x0: Float, y0: Float, x1: Float, y1: Float), level: Float, segments: Int, vertical: Bool) {
        let gap: Float = 1.5
        let len = vertical ? rect.y1 - rect.y0 : rect.x1 - rect.x0
        let seg = (len - gap * Float(segments - 1)) / Float(segments)
        let lit = Int((level * Float(segments)).rounded())
        for i in 0..<segments {
            let c: RGBA = i >= segments - 3 ? RGBA(hex: 0xFF3B3B) : i >= segments - 7 ? Theme.amber : Theme.green
            let on = i < lit
            let col = on ? c : c.alpha(0.12)
            if vertical {
                let y1 = rect.y1 - Float(i) * (seg + gap)
                r.add(rect.x0, y1 - seg, rect.x1, y1, col)
            } else {
                let x0 = rect.x0 + Float(i) * (seg + gap)
                r.add(x0, rect.y0, x0 + seg, rect.y1, col)
            }
        }
    }

    static func meterLevel(_ peak: Float) -> Float {
        guard peak > 0.0001 else { return 0 }
        return min(1, max(0, (20 * log10(peak) + 45) / 45))
    }
}

/// Peak-hold with a fall-back (≈ 24 dB/s) so meters read like the web app's
@MainActor
final class MeterBallistics {
    private var values: [Float] = [0, 0, 0, 0]
    private var times: [Date] = Array(repeating: Date(), count: 4)

    func update(_ i: Int, _ level: Float) -> Float {
        let now = Date()
        let dt = Float(now.timeIntervalSince(times[i]))
        times[i] = now
        values[i] = max(level, values[i] - dt * 0.55)
        return values[i]
    }
}
