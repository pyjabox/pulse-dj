import PulseAudio
import PulseCore
import PulseDSP
import SwiftUI

struct TransitionPanel: View {
    @Bindable var app: AppModel
    @Bindable var mix: MixController
    @AppStorage("transitionPanelCollapsed") private var collapsed = false

    var body: some View {
        Group {
            if collapsed {
                compact
            } else {
                HStack(spacing: 0) {
                    candidateList.frame(width: 270)
                    VStack(spacing: 6) {
                        LiveCanvas(background: Theme.bg, fps: mix.transitionActive || app.anyPlaying ? 30 : 5) { r, size in
                            TimelineDraw.draw(app, &r, size)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        editor
                    }
                    .padding(8)
                    actions.frame(width: 220)
                }
            }
        }
        .frame(height: collapsed ? 34 : 168)
        .background(Theme.panel.color)
        .overlay(alignment: .top) { Rectangle().fill(Theme.line.color).frame(height: 1) }
    }

    // MARK: pieces

    private var title: some View {
        HStack(spacing: 6) {
            Button { collapsed.toggle() } label: { Image(systemName: collapsed ? "chevron.up" : "chevron.down") }
                .buttonStyle(.plain).foregroundStyle(Theme.dim.color)
            Text("TRANSITION \(mix.outgoing.id == .a ? "1 → 2" : "2 → 1")").font(Theme.ui(10, .heavy)).foregroundStyle(Theme.text.color)
            if mix.incomingPlayed && !mix.transitionActive {
                Tag(text: "PLAYED", color: Theme.amber)
                    .help("\(mix.incoming.track?.title ?? "This track") was already played this session (Auto-DJ would load the next track of Up next instead)")
            }
            if let r = mix.selected {
                if r.auto { Tag(text: "AUTO", color: Theme.green) } else if !mix.transitionActive {
                    Button("Auto") { mix.backToAuto() }.buttonStyle(PadStyle(color: Theme.dim, height: 18))
                        .help("Back to the planner's choice (forgets your transition for these two tracks)")
                }
            }
            Menu {
                ForEach(MixMode.allCases, id: \.self) { m in
                    Button { mix.mode = m } label: {
                        if mix.mode == m { Label(m.label, systemImage: "checkmark") } else { Text(m.label) }
                    }
                }
            } label: {
                Text("MODE: \(mix.mode.label.uppercased())").font(Theme.ui(9, .bold))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .foregroundStyle(Theme.dim.color)
            .help(mix.mode.help)
        }
    }

    private var compact: some View {
        HStack(spacing: 10) {
            title
            if let r = mix.selected, let A = mix.outgoing.mixTrack, let B = mix.incoming.mixTrack {
                Text("\(r.label ?? r.style.label) · \(TransitionCandidates.describe(r, A, B))")
                    .font(Theme.ui(11)).foregroundStyle(Theme.dim.color).lineLimit(1)
            } else {
                Text(emptyHint).font(Theme.ui(11)).foregroundStyle(Theme.faint.color)
            }
            Spacer()
            statusLine
            actionButtons(compact: true)
        }
        .padding(.horizontal, 10)
    }

    private var emptyHint: String {
        if mix.outgoing.track == nil { return "Load a track on a deck" }
        if mix.incoming.track == nil { return "Load the next track on the free deck (or switch Auto-DJ on)" }
        return "No transition fits after this point"
    }

    private var candidateList: some View {
        VStack(alignment: .leading, spacing: 4) {
            title
            if mix.transitionActive, let r = mix.running {
                Text(mix.txState == 1 ? "ARMED" : "PLAYING").font(Theme.ui(9, .heavy)).foregroundStyle(Theme.amber.color)
                candidateCard(r, best: false)
                Spacer()
            } else if mix.candidates.isEmpty {
                Text(emptyHint).font(Theme.ui(11)).foregroundStyle(Theme.faint.color).padding(.top, 6)
                Spacer()
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(Array(mix.candidates.enumerated()), id: \.offset) { i, r in candidateCard(r, best: i == 0) }
                    }
                }
            }
        }
        .padding(8)
    }

    private func candidateCard(_ r: TransitionRecipe, best: Bool) -> some View {
        let chosen = mix.selected?.same(as: r) ?? false
        return Button { mix.pick(r) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("\(best ? "✨ " : "")\(r.label ?? r.style.label)").font(Theme.ui(11, .bold)).lineLimit(1)
                    Spacer()
                    if let score = r.score {
                        Text("\(score)").font(Theme.mono(11, .bold)).foregroundStyle(Theme.green.color)
                    }
                }
                if let A = mix.outgoing.mixTrack, let B = mix.incoming.mixTrack {
                    Text("\(TransitionCandidates.describe(r, A, B)) · \(r.style.label)").font(Theme.ui(10)).foregroundStyle(Theme.dim.color).lineLimit(1)
                }
                Text(r.warnings.first.map { "⚠︎ \($0)" } ?? r.reasons.prefix(2).joined(separator: " · "))
                    .font(Theme.ui(10)).foregroundStyle((r.warnings.isEmpty ? Theme.faint : Theme.amber).color).lineLimit(1)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 5).fill((chosen ? Theme.panel2 : Theme.bg).color))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke((chosen ? Theme.green : Theme.line).color, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(mix.transitionActive)
    }

    private var editor: some View {
        let r = mix.selected
        let off = r == nil || mix.transitionActive
        return HStack(spacing: 10) {
            group("START") {
                ForEach([-4, -1, 1, 4], id: \.self) { d in small(d > 0 ? "+\(d)" : "\(d)") { mix.moveStart(d) } }
            }
            group("FROM") {
                ForEach([-4, -1, 1, 4], id: \.self) { d in small(d > 0 ? "+\(d)" : "\(d)") { mix.moveCue(d) } }
            }
            group("LENGTH") {
                ForEach([4, 8, 16, 32], id: \.self) { L in
                    Button("\(L)") { mix.setLength(L) }
                        .buttonStyle(PadStyle(color: Theme.dim, active: r?.lengthBars == L && r?.style != .cut && r?.style != .echoOut, width: 26, height: 20))
                }
            }
            .disabled(r?.style == .cut || r?.style == .echoOut)
            group("SWAP") {
                small("−") { mix.moveSwap(-1) }
                small("+") { mix.moveSwap(1) }
            }
            .disabled(r?.style == .cut || r?.style == .echoOut)
            Spacer(minLength: 4)
            HStack(spacing: 3) {
                ForEach(TransitionStyle.allCases, id: \.self) { s in
                    Button(short(s)) { mix.setStyle(s) }
                        .buttonStyle(PadStyle(color: s.isStem ? Theme.stemColors[3] : Theme.dim, active: r?.style == s, height: 20))
                        .disabled((s.isStem && !mix.stemsReady) || (mix.tempoJumpPair && s != .cut && s != .echoOut))
                        .help(mix.tempoJumpPair && s != .cut && s != .echoOut ? "Too far apart in tempo to beat-match: a cut or an echo out"
                              : s.isStem && !mix.stemsReady ? "\(s.label): needs both decks' stems" : s.hint)
                }
            }
        }
        .disabled(off)
        .opacity(off ? 0.45 : 1)
    }

    private func short(_ s: TransitionStyle) -> String {
        switch s {
        case .eqSwap: "SWAP"
        case .filterBlend: "FILTER"
        case .cut: "CUT"
        case .vocalRide: "VOICE/BEAT"
        case .stemBlend: "STEMS"
        case .drumBridge: "DRUMS"
        case .echoOut: "ECHO"
        }
    }

    private func group<C: View>(_ label: String, @ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 3) {
            Text(label).font(Theme.ui(9, .bold)).foregroundStyle(Theme.faint.color)
            c()
        }
    }

    private func small(_ t: String, _ action: @escaping () -> Void) -> some View {
        Button(t, action: action).buttonStyle(PadStyle(color: Theme.dim, width: 26, height: 20))
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            actionButtons(compact: false)
            statusLine
            if let r = mix.selected, !mix.transitionActive {
                Text(r.style.hint).font(Theme.ui(10)).foregroundStyle(Theme.faint.color).lineLimit(4)
            }
            Spacer()
        }
        .padding(8)
    }

    @ViewBuilder
    private func actionButtons(compact: Bool) -> some View {
        let layout = compact ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        layout {
            if mix.transitionActive {
                Button(mix.txState == Int32(PULSE_TX_ARMED) ? "Cancel" : "Stop · back to manual") { mix.cancel() }
                    .buttonStyle(PadStyle(color: Theme.deckB, height: 26))
            } else {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    let bars = mix.barsToStart
                    let secs = bars.map { $0 * 4 * 60 / max(1, mix.outgoing.effectiveBpm() ?? 120) }
                    Button(secs.map { $0 > 0 ? "Arm · \(formatDuration($0))" : "Start has passed" } ?? "Arm") { mix.arm() }
                        .buttonStyle(PadStyle(color: Theme.green, height: 26))
                        .disabled(mix.selected == nil || (bars ?? 0) < 1)
                        .help("Plays the transition at its start bar")
                }
                Button("Mix now (next phrase)") { mix.mixNow() }
                    .buttonStyle(PadStyle(color: Theme.amber, height: 26))
                    .disabled(mix.selected == nil || !mix.outgoing.playing)
                previewButton(compact: compact)
            }
        }
    }

    @ViewBuilder
    private func previewButton(compact: Bool) -> some View {
        switch mix.preview {
        case .rendering:
            Button(compact ? "Preparing…" : "Preparing preview…") { mix.stopPreview() }
                .buttonStyle(PadStyle(color: Theme.deckA, active: true, height: 26))
        case .playing:
            Button(compact ? "Stop 🎧" : "Stop preview") { mix.stopPreview() }
                .buttonStyle(PadStyle(color: Theme.deckA, active: true, height: 26))
        default:
            if mix.headphonesReady {
                Button(compact ? "Preview 🎧" : "Preview in headphones") { mix.startPreview() }
                    .buttonStyle(PadStyle(color: Theme.deckA, height: 26))
                    .disabled(mix.selected == nil)
                    .help("Hear this transition in your headphones only (4 bars before to 4 bars after): the room keeps hearing the current track")
            } else {
                Button(compact ? "Set up 🎧" : "Set up headphones to preview") { app.showAudioSettings = true }
                    .buttonStyle(PadStyle(color: Theme.faint, height: 26))
                    .help("Choose a headphone output (another device, or another pair of outputs) to preview transitions privately")
            }
        }
    }

    private var statusLine: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            Group {
                if mix.txState == Int32(PULSE_TX_ARMED) {
                    Text(String(format: "Armed · starts in %.1f bars", max(0, -mix.txBars)))
                } else if mix.txState == Int32(PULSE_TX_RUNNING), let r = mix.running {
                    Text(String(format: "%@ · bar %.1f / %d", r.style.label, max(0, mix.txBars), r.lengthBars))
                } else if case .failed(let message) = mix.preview {
                    Text(message)
                } else if mix.preview == .playing {
                    Text("Preview in the headphones · the room hears the current track")
                } else {
                    Text(mix.status)
                }
            }
            .font(Theme.ui(11, .semibold))
            .foregroundStyle(Theme.amber.color)
            .lineLimit(2)
        }
    }
}

/// The transition timeline: both tracks bar by bar as they will play together, content, sections, the
/// chosen technique's curves and the playhead
@MainActor
enum TimelineDraw {
    static func draw(_ app: AppModel, _ r: inout RectList, _ size: CGSize) {
        let mix = app.mix
        guard let rec = mix.selected, let A = mix.outgoing.mixTrack, let B = mix.incoming.mixTrack else { return }
        let w = Float(size.width), h = Float(size.height)
        let bar0 = Double(rec.startBarA - 8), bars = Double(rec.lengthBars + 16)
        let bw = w / Float(bars)
        func x(_ barA: Double) -> Float { Float(barA - bar0) * bw }
        let laneH = (h - 6) / 2
        let lanes: [(track: MixTrack, content: TrackContent?, y: Float, shift: Int, color: RGBA)] = [
            (A, mix.outgoing.content, 0, 0, mix.outgoing.color),
            (B, mix.incoming.content, laneH + 6, rec.startBarA - rec.cueBarB, mix.incoming.color),
        ]
        // blend window
        r.add(x(Double(rec.startBarA)), 0, x(Double(rec.startBarA + rec.lengthBars)), h, RGBA(1, 1, 1, 0.05))
        for lane in lanes {
            let y0 = lane.y
            for k in Int(bar0)..<Int(bar0 + bars) {
                let own = k - lane.shift
                let x0 = x(Double(k)) + 0.5, x1 = x(Double(k + 1)) - 0.5
                if let t = lane.track.timeAtBar(Double(own) + 0.5), let s = lane.track.sectionLabel(at: t) {
                    r.add(x0, y0, x1, y0 + 3, Theme.section(s).alpha(0.8))
                }
                guard let c = lane.content?.at(own) else { continue }
                let rowH = (laneH - 6) / 4
                let rows: [(Double, RGBA)] = [
                    (c.drums, c.beat == .broken ? RGBA(hex: 0x818CF8) : Theme.stemColors[0]),
                    (c.bass, Theme.stemColors[1]),
                    (c.melody, Theme.stemColors[2]),
                    (c.vocals, Theme.stemColors[3]),
                ]
                for (i, (v, col)) in rows.enumerated() {
                    let ry = y0 + 5 + Float(i) * rowH
                    r.add(x0, ry + rowH * (1 - Float(v)), x1, ry + rowH - 1, col.alpha(0.25 + 0.6 * Float(v)))
                }
            }
        }
        // phrase ticks every 4 bars (brighter every 16) and the swap
        var k = Int((bar0 / 4).rounded(.up)) * 4
        while Double(k) <= bar0 + bars {
            r.vline(x(Double(k)), 0, h, 1, RGBA(1, 1, 1, (k - rec.startBarA) % 16 == 0 ? 0.25 : 0.1))
            k += 4
        }
        r.vline(x(Double(rec.startBarA + rec.swapBars)), 0, h, 2, Theme.orange)
        // the technique's curves (same function as the engine)
        let t = PulseTransition(style: rec.style.engineCode, outgoing: 0, startBarA: 0, cueBarB: 0, lengthBars: Double(rec.lengthBars),
                                swapBars: Double(rec.swapBars), preBars: 0, useStems: rec.style.isStem && mix.stemsReady ? 1 : 0, noSync: 0)
        var p = -2.0
        while p <= Double(rec.lengthBars) + 2 {
            let m = DJEngine.automation(t, at: p)
            let px = x(Double(rec.startBarA) + p)
            let (a, b): (Float, Float)
            if m.stemMix == 1 {
                a = (max(m.stemsOut.0, m.stemsOut.1) * 0.5 + m.stemsOut.3 * 0.5) * m.dryOut
                b = max(m.stemsIn.0, m.stemsIn.1) * 0.5 + m.stemsIn.3 * 0.5
            } else {
                a = cos(m.x * .pi / 2)
                b = sin(m.x * .pi / 2)
            }
            // not beat-matched: the incoming track starts at the swap (cut, echo out)
            let silentB = !rec.sync && !rec.overlapUnsynced && p < Double(rec.swapBars)
            let (a2, b2) = (a, silentB ? 0 : b)
            r.add(px - 1, laneH * (1 - a2) - 1, px + 1, laneH * (1 - a2) + 1, lanes[0].color)
            r.add(px - 1, lanes[1].y + laneH * (1 - b2) - 1, px + 1, lanes[1].y + laneH * (1 - b2) + 1, lanes[1].color)
            p += 0.125
        }
        // now, and the preview's playhead
        if let now = A.barAt(mix.outgoing.clock().time) {
            r.vline(x(now), 0, h, 2, RGBA(1, 1, 1, 0.95))
        }
        if let pb = mix.previewBars {
            r.vline(x(Double(rec.startBarA) + pb), 0, h, 2.5, Theme.deckA)
        }
    }
}
