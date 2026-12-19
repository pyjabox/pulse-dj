import PulseCore
import PulseDSP
import SwiftUI

struct UpNextPanel: View {
    @Bindable var app: AppModel
    @Bindable var mix: MixController
    @AppStorage("rightPanelTab") private var tab = 0
    @Environment(\.undoManager) private var undoManager
    @State private var selection: Set<String> = []
    @State private var selectionAnchor: Int?
    @State private var drop = DropState()
    @FocusState private var listFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Theme.line.color)
            if tab == 0 { upNext } else { suggested }
        }
        .background(Theme.panel.color)
    }

    private var header: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Picker("", selection: $tab) {
                    Text("UP NEXT").tag(0)
                    Text("SUGGESTED").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button("AUTO-DJ") { mix.autoDJ.toggle() }
                    .buttonStyle(PadStyle(color: Theme.green, active: mix.autoDJ, height: 22))
                    .help("Auto-DJ loads the next track of Up next on the free deck and plays the planned transition")
            }
            HStack(spacing: 6) {
                Text("STYLE").font(Theme.ui(9, .bold)).foregroundStyle(Theme.faint.color)
                Picker("", selection: $mix.styleMode) {
                    ForEach(StyleMode.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help(mix.styleMode.help)
            }
        }
        .padding(8)
    }

    // MARK: Up next

    private var upNext: some View {
        let etas = mix.queueETAs()
        let playing = mix.outgoing.playing
        let entries = mix.queue.entries
        return VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.trackID) { i, e in
                        if let t = app.library.track(e.trackID) {
                            // one drop target per join line + row (no gaps for the pointer to fall into)
                            VStack(spacing: 0) {
                                if drop.index == i { insertionLine(at: i) }
                                joinLine(e, first: i == 0)
                                queueRow(i, e, t, eta: i < etas.count ? etas[i] : nil, playing: playing)
                            }
                            .onDrop(of: [.plainText], delegate: QueueDrop(row: i, end: false, state: drop, mix: mix, undo: undoManager))
                        }
                    }
                    if drop.index == entries.count { insertionLine(at: entries.count) }
                    if mix.queue.exhausted {
                        Text("No more fresh tracks in this style").font(Theme.ui(11)).foregroundStyle(Theme.amber.color).padding(6)
                    }
                    if entries.isEmpty {
                        Text("Play a track: Up next plans what follows it. Drag tracks here to plan your own.")
                            .font(Theme.ui(11)).foregroundStyle(Theme.faint.color).padding(10)
                    }
                    // the space below: a drop there goes after everything
                    Color.clear.frame(height: 90).contentShape(Rectangle())
                        .onDrop(of: [.plainText], delegate: QueueDrop(row: entries.count, end: true, state: drop, mix: mix, undo: undoManager))
                }
                .padding(6)
            }
            .focusable()
            .focusEffectDisabled()
            .focused($listFocused)
            .onDeleteCommand { removeSelected() }
            .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
                guard press.modifiers.contains(.command), !selection.isEmpty else { return .ignored }
                moveSelected(press.key == .upArrow ? -1 : 1)
                return .handled
            }
            footer(etas: etas)
        }
    }

    /// The selected rows in list order (or this row when it isn't selected)
    private func rows(for id: String) -> [String] {
        guard selection.contains(id) else { return [id] }
        return mix.queue.entries.map(\.trackID).filter { selection.contains($0) }
    }

    private func removeSelected() {
        let ids = mix.queue.entries.map(\.trackID).filter { selection.contains($0) }
        mix.removeFromUpNext(ids, undo: undoManager)
        selection = []
    }

    private func moveSelected(_ step: Int) {
        let all = mix.queue.entries.map(\.trackID)
        let ids = all.filter { selection.contains($0) }
        guard let first = ids.first.flatMap({ all.firstIndex(of: $0) }), let last = ids.last.flatMap({ all.firstIndex(of: $0) }) else { return }
        let to = step < 0 ? max(0, first - 1) : min(all.count, last + 2)
        mix.place(ids, at: to, undo: undoManager)
    }

    private func select(_ i: Int, _ id: String) {
        listFocused = true
        let mods = NSEvent.modifierFlags
        let all = mix.queue.entries.map(\.trackID)
        if mods.contains(.shift), let a = selectionAnchor, a < all.count {
            selection = Set(all[min(a, i)...max(a, i)])
        } else if mods.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            selectionAnchor = i
        } else {
            selection = selection == [id] ? [] : [id]
            selectionAnchor = i
        }
    }

    private func queueRow(_ i: Int, _ e: QueueEntry, _ t: LibraryTrack, eta: Double?, playing: Bool) -> some View {
        let selected = selection.contains(e.trackID)
        return HStack(alignment: .top, spacing: 5) {
            Image(systemName: "line.3.horizontal").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.faint.color)
                .frame(width: 10).padding(.top, 2)
                .help("Drag to move (several selected rows move together)")
            VStack(alignment: .leading, spacing: 3) {
                Text(i == 0 ? "NEXT" : "\(i + 1)").font(Theme.ui(9, .heavy)).foregroundStyle((i == 0 ? Theme.green : Theme.faint).color)
                if e.pinned || e.manual {
                    Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(Theme.amber.color)
                        .help(e.manual ? "On the free deck (loaded by hand)" : "Your pick: the planner keeps it here")
                } else if e.bridge {
                    Image(systemName: "point.3.connected.trianglepath.dotted").font(.system(size: 8)).foregroundStyle(Theme.deckA.color)
                        .help("Bridge: the planner's way between two of your picks that don't mix well together")
                } else {
                    Image(systemName: "sparkles").font(.system(size: 8)).foregroundStyle(Theme.faint.color)
                        .help("The planner's suggestion (drag or pin it to keep it)")
                }
            }
            .frame(width: 30, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(t.title).font(Theme.ui(11, .semibold)).lineLimit(1)
                    if e.bridge { Tag(text: "BRIDGE", color: Theme.deckA) }
                    Spacer()
                    if let eta { Text(etaText(eta, playing)).font(Theme.mono(10)).foregroundStyle(Theme.dim.color) }
                }
                Text(t.artist).font(Theme.ui(10)).foregroundStyle(Theme.dim.color).lineLimit(1)
                HStack(spacing: 4) {
                    if let s = t.style { Tag(text: s.short, color: s.color) }
                    if let b = t.bpm { Tag(text: String(format: "%.1f", b), color: Theme.text) }
                    if let k = t.key { Tag(text: k, color: e.keyMatch == .none ? Theme.dim : Theme.green) }
                    Spacer()
                    ListenButton(app: app, track: t)
                    if i == 0 {
                        Button("Load \(mix.incoming.id == .a ? 1 : 2)") { mix.incoming.load(t) }
                            .buttonStyle(PadStyle(color: mix.incoming.color, height: 18))
                            .disabled(mix.incoming.playing)
                        Button("Now ⏭") { mix.moveOn() }
                            .buttonStyle(PadStyle(color: Theme.green, active: mix.moveOnPending, height: 18))
                            .disabled(!mix.outgoing.playing || mix.txState == Int32(PULSE_TX_RUNNING))
                            .help("Move on to this track: on the next phrase, in a short blend (N)")
                    }
                    Button { mix.skip(i, undo: undoManager) } label: { Image(systemName: "xmark") }
                        .buttonStyle(PadStyle(color: Theme.faint, width: 20, height: 18)).help("Remove from Up next (⌫; ⌘Z brings it back)")
                }
                Text(e.manual ? "Loaded by hand" : e.reasons.joined(separator: " · ")).font(Theme.ui(9)).foregroundStyle(Theme.faint.color).lineLimit(1)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5).fill((i == 0 ? Theme.panel2 : Theme.bg).color))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(selected ? Theme.text.alpha(0.7).color : .clear, lineWidth: 1.5))
        .contentShape(Rectangle())
        .draggable({ () -> String in
            let ids = rows(for: e.trackID)
            mix.dragging = ids
            return ids.joined(separator: "\n")
        }())
        .onTapGesture(count: 2) { if !mix.incoming.playing { mix.incoming.load(t) } }
        .onTapGesture { select(i, e.trackID) }
        .contextMenu {
            let ids = rows(for: e.trackID)
            Button("Play Next") { mix.playNext(ids, undo: undoManager) }
            Button("Move After My Picks") { mix.addToUpNext(ids, undo: undoManager) }
            if !e.pinned && !e.manual { Button("Keep It Here") { mix.place(ids, at: i, undo: undoManager) } }
            Divider()
            Button("Listen in Headphones") { app.listen.start(t) }.disabled(!app.listen.ready)
            Button("Listen to the Intro") { app.listen.start(t, part: .intro) }.disabled(!app.listen.ready)
            Divider()
            Button("Load on Deck 1") { app.deck(.a).load(t) }.disabled(app.deck(.a).playing)
            Button("Load on Deck 2") { app.deck(.b).load(t) }.disabled(app.deck(.b).playing)
            Divider()
            Button(ids.count > 1 ? "Remove \(ids.count) Tracks" : "Remove") { mix.removeFromUpNext(ids, undo: undoManager) }
        }
    }

    /// The join with the track before (the one playing, for the first row): tempo, key, energy
    private func joinLine(_ e: QueueEntry, first: Bool) -> some View {
        let color: RGBA = e.quality == .hard ? Theme.deckB : e.quality == .ok ? Theme.amber : Theme.green
        return HStack(spacing: 5) {
            Image(systemName: "arrow.turn.down.right").font(.system(size: 8, weight: .bold))
            Text(joinText(e)).font(Theme.mono(9, .semibold))
            if first { Text("after the track playing").font(Theme.ui(9)).foregroundStyle(Theme.faint.color) }
            Spacer()
        }
        .foregroundStyle(color.alpha(e.quality == .smooth ? 0.75 : 1).color)
        .padding(.leading, 18)
        .padding(.vertical, 3)
        .help(e.quality == .hard ? "Hard to mix: far apart in tempo, style or energy" : e.quality == .ok ? "Mixable with care" : "Smooth join")
    }

    private func joinText(_ e: QueueEntry) -> String {
        var parts: [String] = []
        if let t = e.tempoChange { parts.append(String(format: "%@%.1f %%", t >= 0 ? "+" : "−", abs(t) * 100)) }
        switch e.keyMatch {
        case .exact: parts.append("key =")
        case .harmonic: parts.append("key ±1")
        case .relative: parts.append("key A/B")
        case .none: parts.append("key ✕")
        }
        if let d = e.energyDelta, d != 0 { parts.append("E\(d > 0 ? "+" : "−")\(abs(d))") }
        return parts.joined(separator: " · ")
    }

    /// Where a drop lands, with how the dragged tracks would fit there
    private func insertionLine(at i: Int) -> some View {
        let f = mix.fit(mix.dragging, at: i)
        let worst = [f.after?.quality, f.before?.quality].compactMap { $0 }
        let color: RGBA = worst.contains(.hard) ? Theme.deckB : worst.contains(.ok) ? Theme.amber : Theme.green
        return VStack(alignment: .leading, spacing: 2) {
            Rectangle().fill(color.color).frame(height: 2.5)
            HStack(spacing: 8) {
                if let a = f.after { Text("after: \(joinText(a))") }
                if let b = f.before { Text("then: \(joinText(b))") }
            }
            .font(Theme.mono(9, .semibold))
            .foregroundStyle(color.color)
        }
        .padding(.vertical, 2)
    }

    private func etaText(_ secs: Double, _ playing: Bool) -> String {
        if playing {
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            return "~" + f.string(from: Date().addingTimeInterval(secs))
        }
        return "+" + formatDuration(secs)
    }

    private func footer(etas: [Double]) -> some View {
        HStack {
            let total = (etas.last ?? 0) + (mix.queue.entries.last.flatMap { app.library.track($0.trackID) }.map { AutoDJQueue.mixPlaySeconds(app.library.mixTrack($0)) } ?? 0)
            Text("\(mix.queue.entries.count) planned · ≈ \(Int(total / 60)) min").font(Theme.ui(10)).foregroundStyle(Theme.dim.color)
            Spacer()
            if !mix.picks.isEmpty {
                Button("\(mix.picks.count) picked · clear") { mix.clearPicks(undo: undoManager) }
                    .buttonStyle(.plain).font(Theme.ui(10)).foregroundStyle(Theme.dim.color)
                    .help("Hand Up next back to the planner (⌘Z to undo)")
            }
            if !mix.vetoed.isEmpty {
                Button("\(mix.vetoed.count) skipped · reset") { mix.resetSkips() }.buttonStyle(.plain).font(Theme.ui(10)).foregroundStyle(Theme.amber.color)
            }
        }
        .padding(8)
    }

    // MARK: Suggested

    private var suggested: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(mix.suggestions, id: \.track.id) { s in
                        if let t = app.library.track(s.track.id) { suggestionRow(s, t) }
                    }
                    if mix.suggestions.isEmpty {
                        Text("Load a track: suggestions follow it").font(Theme.ui(11)).foregroundStyle(Theme.faint.color).padding(10)
                    }
                }
                .padding(6)
            }
            HStack {
                Text("for deck \(mix.incoming.id == .a ? 1 : 2), after \(mix.outgoing.track?.title ?? "—")")
                    .font(Theme.ui(10)).foregroundStyle(Theme.dim.color).lineLimit(1)
                Spacer()
                Button("More") { mix.suggestOffset += 6 }.buttonStyle(PadStyle(color: Theme.dim, height: 20))
            }
            .padding(8)
        }
    }

    private func suggestionRow(_ s: SuggestedTrack, _ t: LibraryTrack) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Cover(url: t.coverURL, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(t.title).font(Theme.ui(11, .semibold)).lineLimit(1)
                    Spacer()
                    Text("\(s.score)%").font(Theme.mono(11, .bold)).foregroundStyle(Theme.green.color)
                }
                Text(t.artist).font(Theme.ui(10)).foregroundStyle(Theme.dim.color).lineLimit(1)
                HStack(spacing: 4) {
                    if let st = s.style { Tag(text: (s.styleCompat < 1 ? "→" : "") + st.short, color: st.color) }
                    if let b = t.bpm { Tag(text: String(format: "%.1f", b), color: abs(s.bpmDiff ?? 99) < 2 ? Theme.green : Theme.text) }
                    if let k = t.key { Tag(text: k, color: s.keyMatch == .none ? Theme.dim : Theme.green) }
                    if let e = s.energy { Tag(text: "E\(e)\(s.energyDelta.map { $0 > 0 ? "↑" : $0 < 0 ? "↓" : "" } ?? "")", color: Theme.amber) }
                    Spacer()
                    ListenButton(app: app, track: t)
                    Button { mix.playNext([t.id], undo: undoManager) } label: { Image(systemName: "arrow.up.to.line") }
                        .buttonStyle(PadStyle(color: Theme.green, width: 22, height: 18)).help("Play next (top of Up next)")
                    Button { mix.addToUpNext([t.id], undo: undoManager) } label: { Image(systemName: "plus") }
                        .buttonStyle(PadStyle(color: Theme.green, width: 22, height: 18)).help("Add to Up next, after your picks")
                    Button("1") { app.deck(.a).load(t) }.buttonStyle(PadStyle(color: Theme.deckA, width: 20, height: 18)).disabled(app.deck(.a).playing)
                    Button("2") { app.deck(.b).load(t) }.buttonStyle(PadStyle(color: Theme.deckB, width: 20, height: 18)).disabled(app.deck(.b).playing)
                }
                Text(s.reasons.joined(separator: " · ")).font(Theme.ui(9)).foregroundStyle(Theme.faint.color).lineLimit(1)
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.bg.color))
        .onTapGesture(count: 2) { if !mix.incoming.playing { mix.incoming.load(t) } }
    }
}

/// Where a drag over Up next would land (row index; set by the row under the pointer)
@Observable
final class DropState {
    var index: Int?
    var owner: Int?
}

/// A row of Up next (with the join line above it) as a drop target: its top half drops before it, its
/// bottom half after it
struct QueueDrop: DropDelegate {
    let row: Int
    /// The space below the list: always after everything
    let end: Bool
    let state: DropState
    let mix: MixController
    let undo: UndoManager?

    private func target(_ info: DropInfo) -> Int { end ? row : (info.location.y < 50 ? row : row + 1) }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.plainText]) }

    func dropEntered(info: DropInfo) {
        state.index = target(info)
        state.owner = row
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let t = target(info)
        if state.index != t { state.index = t }
        state.owner = row
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if state.owner == row {
            state.index = nil
            state.owner = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let at = target(info)
        state.index = nil
        state.owner = nil
        if !mix.dragging.isEmpty {
            mix.place(mix.dragging, at: at, undo: undo)
            mix.dragging = []
            return true
        }
        guard let p = info.itemProviders(for: [.plainText]).first else { return false }
        _ = p.loadObject(ofClass: NSString.self) { obj, _ in
            guard let text = obj as? String else { return }
            let ids = text.split(separator: "\n").map(String.init)
            Task { @MainActor in mix.place(ids, at: at, undo: undo) }
        }
        return true
    }
}
