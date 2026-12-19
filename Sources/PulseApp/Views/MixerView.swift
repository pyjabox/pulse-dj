import PulseAudio
import SwiftUI

struct MixerView: View {
    @Bindable var app: AppModel
    @State private var meters = MeterBallistics()

    var body: some View {
        let faderH: CGFloat = app.decksCompact ? 52 : 96
        return VStack(spacing: 6) {
            if !app.decksCompact {
                HStack(alignment: .top, spacing: 0) {
                    knobs(app.deck(.a))
                    Spacer(minLength: 0)
                    headphones
                    Spacer(minLength: 0)
                    knobs(app.deck(.b))
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                pfl(app.deck(.a))
                VFader(value: Bindable(app.deck(.a)).volume, color: Theme.deckA, height: faderH)
                LiveCanvas(background: Theme.panel, fps: app.anyPlaying ? 60 : 15) { r, size in
                    let w = Float(size.width), h = Float(size.height)
                    for d in app.decks {
                        let lvl = meters.update(d.id.rawValue, WaveDraw.meterLevel(app.engine.status(d.id).peak))
                        let x0: Float = d.id == .a ? 0 : w / 2 + 2
                        WaveDraw.leds(&r, (x0, 0, x0 + w / 2 - 2, h), level: lvl, segments: 18, vertical: true)
                    }
                }
                .frame(width: 18, height: faderH)
                VFader(value: Bindable(app.deck(.b)).volume, color: Theme.deckB, height: faderH)
                pfl(app.deck(.b))
            }
            crossfader
            Spacer(minLength: 0)
            Button { app.decksCompact.toggle() } label: {
                Image(systemName: app.decksCompact ? "chevron.down" : "chevron.up")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 46, height: 14)
                    .background(Capsule().fill(Theme.panel.color))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.dim.color)
            .help(app.decksCompact ? "Full decks and mixer" : "Compact decks and mixer (loops, tempo slider and EQ hidden): more room below")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(width: 300)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.panel2.color)
    }

    private func knobs(_ deck: DeckModel) -> some View {
        let b = Bindable(deck)
        let eq = VStack(spacing: 4) {
            Knob(value: b.eqHigh, label: "HIGH", color: deck.color, size: 30)
            Knob(value: b.eqMid, label: "MID", color: deck.color, size: 30)
            Knob(value: b.eqLow, label: "LOW", color: deck.color, size: 30)
        }
        let trim = VStack(spacing: 4) {
            Knob(value: b.gainDb, range: -12...12, label: "GAIN", color: Theme.text, size: 30) { String(format: "%+.1f dB", $0) }
            Knob(value: b.filter, label: "FILTER", color: Theme.amber, size: 30)
        }
        // EQ columns on the outside, gain / filter towards the centre
        return HStack(alignment: .top, spacing: 10) {
            if deck.id == .a {
                eq
                trim
            } else {
                trim
                eq
            }
        }
    }

    /// Headphone mix (cue ↔ master) and volume, with the headphone route
    private var headphones: some View {
        VStack(spacing: 4) {
            Image(systemName: "headphones")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle((app.router.cueActive ? Theme.amber : Theme.faint).color)
                .frame(height: 18)
                .help(app.router.cueSummary.map { "Headphones: \($0)" } ?? "No headphone output — Audio Outputs… (⌘,)")
                .onTapGesture { app.showAudioSettings = true }
            Knob(value: $app.headphoneMix, range: 0...1, defaultValue: 0, label: "CUE↔MST", color: Theme.amber, size: 30) {
                $0 < 0.02 ? "cue only" : $0 > 0.98 ? "master" : "\(Int(($0 * 100).rounded())) % master"
            }
            Knob(value: $app.headphoneVolume, range: 0...1, defaultValue: 0.85, label: "HP VOL", color: Theme.amber, size: 30) {
                "\(Int(($0 * 100).rounded())) %"
            }
        }
    }

    private func pfl(_ deck: DeckModel) -> some View {
        Button { deck.pfl.toggle() } label: { Image(systemName: "headphones") }
            .buttonStyle(PadStyle(color: Theme.amber, active: deck.pfl, width: 30, height: 24))
            .help("Headphone cue (PFL)")
    }

    private var crossfader: some View {
        VStack(spacing: 5) {
            // follows the engine while it moves the crossfader (auto fade, transition: for a stem transition, its
            // progress); else where the hand left it
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !(app.autoFading || app.mix.transitionActive))) { _ in
                let m = app.engine.masterStatus()
                let shown = m.crossfaderAuto == 1 ? Double(m.crossfaderShown) : app.crossfaderShown
                HSlider(value: Binding(get: { shown }, set: { app.crossfader = $0 }), range: -1...1,
                        color: Theme.text, resetValue: 0, height: 26, capWidth: 22)
            }
            HStack(spacing: 5) {
                Button("◀ FADE") { app.autoFade(to: .a) }.buttonStyle(PadStyle(color: Theme.deckA, height: 22))
                Button("\(Int(app.fadeSeconds))s") { app.cycleFadeSeconds() }.buttonStyle(PadStyle(color: Theme.dim, width: 34, height: 22))
                Button(curveName) { app.cycleCurve() }.buttonStyle(PadStyle(color: Theme.dim, width: 58, height: 22))
                    .help("Crossfader curve")
                Button("FADE ▶") { app.autoFade(to: .b) }.buttonStyle(PadStyle(color: Theme.deckB, height: 22))
            }
        }
    }

    private var curveName: String {
        switch app.curve {
        case .smooth: "SMOOTH"
        case .linear: "LINEAR"
        case .cut: "CUT"
        }
    }
}
