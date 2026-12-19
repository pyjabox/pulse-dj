import PulseAudio
import PulseCore
import PulseDSP
import SwiftUI

struct TopBar: View {
    @Bindable var app: AppModel
    @State private var meters = MeterBallistics()

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Circle().fill(Theme.deckA.color).frame(width: 8, height: 8)
                Text("PULSE").font(.system(size: 14, weight: .heavy, design: .rounded)).foregroundStyle(Theme.text.color)
                Circle().fill(Theme.deckB.color).frame(width: 8, height: 8)
            }
            Button { app.showAudioSettings = true } label: { outputLabel }
                .buttonStyle(.plain)
                .help("Audio outputs: main, headphones, buffer")
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let load = app.engine.masterStatus().load
                Tag(text: String(format: "DSP %.1f%%", load * 100), color: load > 0.5 ? Theme.amber : Theme.faint, width: 62)
            }
            Button("AUTO-DJ") { app.mix.autoDJ.toggle() }
                .buttonStyle(PadStyle(color: Theme.green, active: app.mix.autoDJ, height: 22))
            Button("NEXT ⏭") { app.mix.moveOn() }
                .buttonStyle(PadStyle(color: Theme.green, active: app.mix.moveOnPending, height: 22))
                .disabled(!app.mix.outgoing.playing || app.mix.txState == Int32(PULSE_TX_RUNNING))
                .help("Move on to the next track: it comes in on the next phrase, in a short blend (N)")
            Button(app.mix.transitionActive ? "STOP MIX" : "MIX") { mixButton() }
                .buttonStyle(PadStyle(color: app.mix.transitionActive ? Theme.deckB : Theme.amber, active: app.mix.txState == 2, height: 22))
                .disabled(!app.mix.transitionActive && app.mix.selected == nil)
                .help("Plays the planned transition (at its start if it is ahead, else on the next phrase)")
            if !app.library.status.isEmpty { Tag(text: app.library.status, color: Theme.amber) }
            if let s = app.jobs.summary {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Tag(text: s, color: Theme.amber)
                }
                .help(app.jobs.detail)
            }
            if let p = app.jobs.problem {
                if p == LibraryJobs.noFFmpeg {
                    Button("SETUP NEEDED") { app.jobs.openSetup() }
                        .buttonStyle(PadStyle(color: Theme.amber, active: true, height: 22))
                        .help("New tracks can't be analysed without the audio decoder (ffmpeg): the setup assistant installs it in one click")
                } else if p == "Stem separation isn't set up" {
                    Button("SET UP STEMS") { app.jobs.openSetup() }
                        .buttonStyle(PadStyle(color: Theme.amber, height: 22))
                        .help("New tracks need stem separation (MLX on the Mac's GPU): the setup assistant installs it (≈ 450 MB, once)")
                } else {
                    Tag(text: p, color: Theme.amber).help(app.jobs.detail)
                }
            }
            if let n = app.notice { Tag(text: n, color: Theme.green) }
            Spacer()
            LiveCanvas(background: Theme.panel, fps: app.anyPlaying ? 60 : 10) { r, size in PhaseMeter.draw(app, &r, size) }
                .frame(width: 220, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 4))
            Spacer()
            LiveCanvas(background: Theme.panel, fps: app.anyPlaying ? 60 : 15) { r, size in
                let st = app.engine.masterStatus()
                let w = Float(size.width), h = Float(size.height)
                let l = meters.update(0, WaveDraw.meterLevel(st.peakLeft))
                let rr = meters.update(1, WaveDraw.meterLevel(st.peakRight))
                WaveDraw.leds(&r, (0, 0, w, h / 2 - 1), level: l, segments: 18, vertical: false)
                WaveDraw.leds(&r, (0, h / 2 + 1, w, h), level: rr, segments: 18, vertical: false)
                if st.limiterGain < 0.97 { r.add(w - 3, 0, w, h, Theme.deckB) }
            }
            .frame(width: 130, height: 14)
            HStack(spacing: 4) {
                Image(systemName: "speaker.wave.2.fill").font(.system(size: 10)).foregroundStyle(Theme.dim.color)
                HSlider(value: $app.masterVolume, range: 0...1, color: Theme.text, resetValue: 1, height: 14, capWidth: 10)
                    .frame(width: 90)
            }
            recordButton
            Button("MIDI") { app.showMidi = true }
                .buttonStyle(PadStyle(color: app.midi.devices.isEmpty ? Theme.dim : Theme.green, height: 22))
                .help(app.midi.devices.isEmpty ? "MIDI controllers: none connected" : "MIDI: \(app.midi.devices.joined(separator: ", "))")
            Button("?") { app.showShortcuts = true }
                .buttonStyle(PadStyle(color: Theme.dim, width: 24, height: 22))
                .help("Keyboard shortcuts")
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Theme.panel.color)
    }

    @ViewBuilder
    private var recordButton: some View {
        let rec = app.recorder
        if rec.recording {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Button("● REC \(formatDuration(rec.elapsed))") { rec.stop() }
                    .buttonStyle(PadStyle(color: Theme.deckB, active: true, height: 22))
                    .help("Recording the mix (\(rec.tracklist.count) tracks so far) · click to stop and save")
            }
        } else {
            Button("REC") { rec.start() }
                .buttonStyle(PadStyle(color: Theme.deckB, height: 22))
                .help("Record the mix to ~/Music/Pulse Recordings (M4A, with a timed tracklist)")
            if let url = rec.saved {
                Button("Saved · Show") { rec.reveal() }
                    .buttonStyle(PadStyle(color: Theme.green, height: 22))
                    .help(url.lastPathComponent)
            }
            if let e = rec.error { Tag(text: e, color: Theme.amber) }
        }
    }

    private func mixButton() {
        let mix = app.mix
        if mix.transitionActive { return mix.cancel() }
        if let bars = mix.barsToStart, bars >= 2 { mix.arm() } else { mix.mixNow() }
    }

    @ViewBuilder
    private var outputLabel: some View {
        let r = app.router
        HStack(spacing: 4) {
            if let err = r.masterError {
                Tag(text: "AUDIO: \(err)", color: Theme.deckB, filled: true)
            } else {
                Tag(text: "\(r.masterSummary) · \(r.bufferFrames) fr · \(Int((r.masterLatency * 1000).rounded())) ms",
                    color: r.silentDevices.isEmpty ? Theme.dim : Theme.amber)
            }
            if let hp = r.cueSummary {
                Tag(text: "🎧 \(hp)", color: Theme.amber)
            } else if r.cueError != nil {
                Tag(text: "🎧 offline", color: Theme.deckB)
            }
            if !r.silentDevices.isEmpty { Tag(text: "MUTED IN macOS", color: Theme.amber, filled: true) }
            if let n = r.notice { Tag(text: n, color: Theme.amber) }
        }
    }
}

/// Beat in bar per deck (4 cells, beat 1 brighter) and the phase difference dot
@MainActor
enum PhaseMeter {
    static func draw(_ app: AppModel, _ r: inout RectList, _ size: CGSize) {
        let w = Float(size.width), h = Float(size.height)
        let cellsW = w * 0.42
        var phases: [Double?] = [nil, nil]
        for deck in app.decks {
            let row = deck.id == .a ? Float(0) : h / 2
            guard let g = deck.grid, deck.track != nil else { continue }
            let c = deck.clock()
            guard let pos = g.beatPosition(at: c.time) else { continue }
            let beat = Int(floor(pos))
            let inBar = (((beat - g.downbeatIndex) % 4) + 4) % 4
            phases[deck.id.rawValue] = c.status.playing == 1 ? pos - floor(pos) : nil
            for i in 0..<4 {
                let x0 = 4 + Float(i) * (cellsW / 4)
                let lit = i == inBar
                let col = deck.color.alpha(lit ? (i == 0 ? 1 : 0.7) : 0.12)
                r.add(x0, row + 3, x0 + cellsW / 4 - 3, row + h / 2 - 3, col)
            }
        }
        // phase difference: centre line, dot offset by A − B (±½ beat)
        let x0 = cellsW + 14, x1 = w - 6
        let cx = (x0 + x1) / 2
        r.hline(x0, x1, h / 2, 1, Theme.line)
        r.vline(cx, 3, h - 3, 1, Theme.faint)
        if let a = phases[0], let b = phases[1] {
            var d = a - b
            if d > 0.5 { d -= 1 }
            if d < -0.5 { d += 1 }
            let x = cx + Float(d) * (x1 - x0)
            let col = abs(d) < 0.04 ? Theme.green : Theme.amber
            r.add(x - 4, h / 2 - 4, x + 4, h / 2 + 4, col)
        }
    }
}
