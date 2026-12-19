import AppKit
import PulseAudio
import PulseCore
import SwiftUI

struct DeckView: View {
    @Bindable var deck: DeckModel
    @Bindable var app: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            LiveCanvas(background: Theme.panel2, fps: deck.playing ? 30 : 10) { r, size in WaveDraw.overview(deck, &r, size) }
                mouse: { event, p, size in
                    guard let t = deck.track, event.type == .leftMouseDown || event.type == .leftMouseDragged else { return }
                    deck.seek(to: Double(p.x / size.width) * t.duration)
                }
                .frame(height: 50)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay {
                    if deck.loading {
                        Text("Loading…").font(Theme.ui(11, .semibold)).foregroundStyle(Theme.dim.color)
                    } else if deck.track == nil {
                        Text("Drop a track here").font(Theme.ui(11)).foregroundStyle(Theme.faint.color)
                    } else if let e = deck.loadError {
                        Text(e).font(Theme.ui(10)).foregroundStyle(Theme.deckB.color).lineLimit(2)
                    } else if deck.heavy == nil, deck.track?.light == nil {
                        if Setup.shared.ffmpegReady {
                            Text("Analysing… beat grid, key and waveform in a few seconds").font(Theme.ui(11, .semibold)).foregroundStyle(Theme.amber.color)
                        } else {
                            Button("Not analysed: the audio decoder is missing · Set Up…") { app.jobs.openSetup() }
                                .buttonStyle(.plain).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.amber.color)
                        }
                    }
                }
            if app.decksCompact {
                compactControls
            } else {
                cuesAndLoops
                transport
                tempo
                gridAndStems
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.panel.color)
        .overlay(alignment: .top) { Rectangle().fill(deck.color.color).frame(height: 2) }
        .dropDestination(for: String.self) { ids, _ in
            // a drag from the library or Up next (several tracks: the first one)
            guard let id = ids.first?.split(separator: "\n").first.map(String.init), let t = app.library.track(id) else { return false }
            deck.load(t)
            return true
        }
    }

    // MARK: header

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(deck.track?.title ?? "No track")
                    .font(Theme.ui(15, .bold)).foregroundStyle(Theme.text.color).lineLimit(1)
                Text(deck.track?.artist ?? "Load a track from the library")
                    .font(Theme.ui(12)).foregroundStyle(Theme.dim.color).lineLimit(1)
                HStack(spacing: 4) {
                    if let t = deck.track {
                        if let k = t.key { Tag(text: "KEY \(k)\(t.keyDetected ? "*" : "")", color: Theme.text) }
                        if let s = t.style { Tag(text: s.short, color: s.color) }
                        if let e = t.energy { Tag(text: "E\(e)", color: Theme.amber) }
                        if deck.grid?.beatMap != nil { Tag(text: "LIVE GRID", color: Theme.green) }
                        if deck.stemsReady {
                            Tag(text: "STEMS", color: Theme.stemColors[3])
                        } else if app.jobs.waitsForStems(t.id) {
                            if app.jobs.stemCurrent == t.id && !app.jobs.stemsHeld {
                                Tag(text: "STEMS…", color: Theme.stemColors[3])
                            } else {
                                Button("STEMS NOW") { app.jobs.stemsNow(t.id) }
                                    .buttonStyle(PadStyle(color: Theme.stemColors[3], height: 16))
                                    .help("Stems are separated while no deck plays (it makes the waveforms stutter). Separate this track's now (≈ 10 s)")
                            }
                        }
                        if abs(deck.autoGainDb) >= 0.1 { Tag(text: String(format: "AG %+.1f dB", deck.autoGainDb), color: Theme.faint) }
                        if let m = deck.app.mix.marks {
                            if m.outDeck == deck.id { Tag(text: "MIX @ \(formatDuration(m.start))", color: Theme.amber) }
                            if m.inDeck == deck.id { Tag(text: "IN @ \(formatDuration(m.cue))", color: Theme.green) }
                        }
                        if let l = t.light {
                            Tag(text: "intro \(l.mix.introBars) bars · outro \(formatDuration(l.mix.mixOutEnd - l.mix.outroStart))", color: Theme.faint)
                        }
                    }
                }
            }
            Spacer(minLength: 6)
            TimelineView(.animation(minimumInterval: 1 / 12, paused: !deck.playing)) { _ in
                let _ = deck.idleTime // refresh after seeks while paused
                let clock = deck.clock()
                VStack(alignment: .trailing, spacing: 1) {
                    Text(deck.effectiveBpm(at: clock.time).map { String(format: "%.2f", $0) } ?? "---.--")
                        .font(Theme.mono(22, .bold)).foregroundStyle(deck.color.color)
                    HStack(spacing: 4) {
                        if clock.status.synced == 1 { Tag(text: "SYNC", color: Theme.green, filled: true) }
                        if clock.status.stretching == 1 { Tag(text: "KEYLOCK", color: Theme.amber) }
                        Text(String(format: "%+.2f%%", (deck.tempoRate - 1) * 100))
                            .font(Theme.mono(11)).foregroundStyle(Theme.dim.color)
                    }
                }
            }
        }
    }

    // MARK: rows

    private var cuesAndLoops: some View {
        HStack(spacing: 5) {
            ForEach(0..<4, id: \.self) { i in
                let set = deck.hotCues[i] != nil
                Button {
                    if NSEvent.modifierFlags.contains(.shift) { deck.clearHotCue(i) } else { deck.hotCue(i) }
                } label: {
                    Text("\(i + 1)").frame(maxWidth: .infinity)
                }
                .buttonStyle(PadStyle(color: Theme.hotCues[i], active: set, height: 28))
                .contextMenu { Button("Clear hot cue \(i + 1)") { deck.clearHotCue(i) } }
                .help(set ? "Jump to hot cue \(i + 1) (Shift-click: clear)" : "Set hot cue \(i + 1) here")
            }
            Divider().frame(height: 20).overlay(Theme.line.color)
            ForEach([0.5, 1, 2, 4, 8], id: \.self) { b in
                Button(b == 0.5 ? "½" : "\(Int(b))") { deck.toggleLoop(b) }
                    .buttonStyle(PadStyle(color: Theme.green, active: deck.loopActive && deck.loopBeats == b, width: 28, height: 28))
            }
        }
    }

    private var transport: some View {
        HStack(spacing: 6) {
            HoldPad(color: Theme.amber, width: 58, height: 34, down: { deck.cueDown() }, up: { deck.cueUp() }) {
                Text("CUE").font(Theme.ui(12, .heavy))
            }
            Button { deck.togglePlay() } label: {
                Image(systemName: deck.playing ? "pause.fill" : "play.fill").font(.system(size: 14, weight: .bold))
            }
            .buttonStyle(PadStyle(color: Theme.green, active: deck.playing, width: 58, height: 34))
            Button("SYNC") { deck.toggleSync() }
                .buttonStyle(PadStyle(color: deck.color, active: deck.syncOn, width: 58, height: 34))
                .help("Match tempo and beat phase to the other deck (it becomes master)")
            Spacer(minLength: 4)
            Button { deck.nudge(-0.02) } label: { Image(systemName: "backward.fill") }
                .buttonStyle(PadStyle(color: Theme.dim, width: 30, height: 28)).help("Nudge −20 ms")
            Button { deck.nudge(0.02) } label: { Image(systemName: "forward.fill") }
                .buttonStyle(PadStyle(color: Theme.dim, width: 30, height: 28)).help("Nudge +20 ms")
            HoldPad(color: Theme.dim, width: 30, height: 28, down: { deck.setBend(-0.05) }, up: { deck.setBend(0) }) {
                Image(systemName: "minus")
            }.help("Pitch bend −5 % while held")
            HoldPad(color: Theme.dim, width: 30, height: 28, down: { deck.setBend(0.05) }, up: { deck.setBend(0) }) {
                Image(systemName: "plus")
            }.help("Pitch bend +5 % while held")
        }
    }

    private var tempo: some View {
        HStack(spacing: 6) {
            Button("KEY") { deck.keyLock.toggle() }
                .buttonStyle(PadStyle(color: Theme.amber, active: deck.keyLock, width: 38, height: 22))
                .help("Key lock: keeps the pitch beyond ±2 % tempo")
            Button("±\(Int((deck.pitchRange * 100).rounded()))%") { deck.cycleRange() }
                .buttonStyle(PadStyle(color: Theme.dim, width: 46, height: 22))
            HSlider(value: $deck.tempoFader, range: -1...1, color: deck.syncOn ? Theme.faint : deck.color, height: 20)
                .opacity(deck.syncOn ? 0.5 : 1)
                .onChange(of: deck.tempoFader) { _, _ in if deck.syncOn { deck.setSync(false) } }
            Button { deck.resetTempo() } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(PadStyle(color: Theme.dim, width: 28, height: 22)).help("Back to the track's own tempo")
        }
    }

    private var gridAndStems: some View {
        HStack(spacing: 5) {
            Text("GRID").font(Theme.ui(9, .bold)).foregroundStyle(Theme.faint.color)
            Button { deck.shiftGrid(-0.015) } label: { Image(systemName: "chevron.left") }
                .buttonStyle(PadStyle(color: Theme.dim, width: 24, height: 22)).help("Move the grid 15 ms earlier")
            Button { deck.shiftGrid(0.015) } label: { Image(systemName: "chevron.right") }
                .buttonStyle(PadStyle(color: Theme.dim, width: 24, height: 22)).help("Move the grid 15 ms later")
            Button("½×") { deck.halfBpm() }.buttonStyle(PadStyle(color: Theme.dim, width: 30, height: 22))
            Button("2×") { deck.doubleBpm() }.buttonStyle(PadStyle(color: Theme.dim, width: 30, height: 22))
            Button("TAP") { deck.tap() }.buttonStyle(PadStyle(color: Theme.dim, width: 38, height: 22))
            Spacer(minLength: 6)
            Text("STEMS").font(Theme.ui(9, .bold)).foregroundStyle(Theme.faint.color)
            stemButtons
        }
    }

    /// Compact decks: transport, hot cues and stems on one row
    private var compactControls: some View {
        HStack(spacing: 5) {
            HoldPad(color: Theme.amber, width: 50, height: 28, down: { deck.cueDown() }, up: { deck.cueUp() }) {
                Text("CUE").font(Theme.ui(11, .heavy))
            }
            Button { deck.togglePlay() } label: {
                Image(systemName: deck.playing ? "pause.fill" : "play.fill").font(.system(size: 13, weight: .bold))
            }
            .buttonStyle(PadStyle(color: Theme.green, active: deck.playing, width: 50, height: 28))
            Button("SYNC") { deck.toggleSync() }
                .buttonStyle(PadStyle(color: deck.color, active: deck.syncOn, width: 50, height: 28))
            Divider().frame(height: 20).overlay(Theme.line.color)
            ForEach(0..<4, id: \.self) { i in
                Button {
                    if NSEvent.modifierFlags.contains(.shift) { deck.clearHotCue(i) } else { deck.hotCue(i) }
                } label: {
                    Text("\(i + 1)")
                }
                .buttonStyle(PadStyle(color: Theme.hotCues[i], active: deck.hotCues[i] != nil, width: 28, height: 28))
            }
            Spacer(minLength: 4)
            stemButtons
        }
    }

    @ViewBuilder
    private var stemButtons: some View {
            ForEach(Array(["DRM", "BAS", "MEL", "VOX"].enumerated()), id: \.offset) { i, name in
                Button(name) { deck.toggleStem(i) }
                    .buttonStyle(PadStyle(color: Theme.stemColors[i], active: deck.stemGains[i] > 0.5, width: 38, height: 22))
                    .disabled(!deck.stemsReady)
                    .opacity(deck.stemsReady ? 1 : 0.35)
                    .help(deck.stemsReady ? "Mute / unmute the \(["drums", "bass", "melody", "vocals"][i])" : "Stems loading…")
            }
            if deck.stemsReady, deck.stemGains.contains(where: { $0 < 0.99 }) {
                Button("ALL ON") { deck.allStemsOn() }
                    .buttonStyle(PadStyle(color: Theme.amber, width: 50, height: 22))
                    .help("Every stem back on (a transition stopped by hand leaves them where they were)")
            }
    }
}
