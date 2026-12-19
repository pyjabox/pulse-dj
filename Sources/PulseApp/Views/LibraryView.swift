import AppKit
import PulseAudio
import PulseCore
import SwiftUI

struct LibraryView: View {
    @Bindable var app: AppModel
    @Bindable var library: LibraryModel
    @State private var selection: Set<String> = []
    @Environment(\.undoManager) private var undoManager

    /// The selected rows in list order when `id` is one of them, else just `id`
    private func dragged(_ id: String) -> [String] {
        guard selection.contains(id), selection.count > 1 else { return [id] }
        return library.visible.map(\.id).filter { selection.contains($0) }
    }

    /// The deck the next track should match: the one playing (on air), else deck 1
    private var masterDeck: DeckModel? {
        let a = app.deck(.a), b = app.deck(.b)
        if a.isPlaying && !b.isPlaying { return a }
        if b.isPlaying && !a.isPlaying { return b }
        let x = app.crossfader
        return x <= 0 ? (a.track != nil ? a : b) : (b.track != nil ? b : a)
    }

    var body: some View {
        let master = masterDeck
        let masterBpm = master?.effectiveBpm()
        let masterKey = master?.track?.key
        VStack(spacing: 0) {
            toolbar(masterBpm: masterBpm)
            table(masterBpm: masterBpm, masterKey: masterKey)
        }
    }

    private func table(masterBpm: Double?, masterKey: String?) -> some View {
            Table(of: LibraryTrack.self, selection: $selection, sortOrder: $library.sortOrder) {
                TableColumn("") { t in rowMark(t) }.width(34)
                TableColumn("Title", value: \.sortTitle) { t in
                    HStack(spacing: 6) {
                        Cover(url: t.coverURL, size: 20)
                        Text(t.title).foregroundStyle((t.played ? Theme.dim : Theme.text).color).lineLimit(1)
                    }
                }
                .width(min: 160, ideal: 320)
                TableColumn("Artist", value: \.sortArtist) { t in Text(t.artist).foregroundStyle(Theme.dim.color).lineLimit(1) }
                    .width(min: 100, ideal: 200)
                TableColumn("Crate", value: \.sortCrate) { t in
                    if let s = t.style { Tag(text: s.short, color: s.color) } else { Text(t.folder) }
                }
                .width(min: 50, ideal: 70)
                TableColumn("BPM", value: \.sortBpm) { t in
                    Text(t.bpm.map { String(format: "%.1f", $0) } ?? "—")
                        .font(Theme.mono(11))
                        .foregroundStyle((bpmCompatible(t.bpm, masterBpm) ? Theme.green : Theme.text).color)
                }
                .width(54)
                TableColumn("Key", value: \.sortKey) { t in
                    Text(t.key ?? "—").font(Theme.mono(11))
                        .foregroundStyle((harmonic(t.key, masterKey) ? Theme.green : Theme.text).color)
                }
                .width(40)
                TableColumn("NRG", value: \.sortEnergy) { t in
                    Text(t.energy.map(String.init) ?? "—").font(Theme.mono(11)).foregroundStyle(Theme.amber.color)
                }
                .width(36)
                TableColumn("Time", value: \.duration) { t in
                    Text(formatDuration(t.duration)).font(Theme.mono(11)).foregroundStyle(Theme.dim.color)
                }
                .width(48)
                TableColumn("") { t in
                    HStack(spacing: 3) {
                        ListenButton(app: app, track: t)
                        Button("1") { app.deck(.a).load(t) }.buttonStyle(PadStyle(color: Theme.deckA, width: 22, height: 18))
                        Button("2") { app.deck(.b).load(t) }.buttonStyle(PadStyle(color: Theme.deckB, width: 22, height: 18))
                    }
                }
                .width(80)
            } rows: {
                ForEach(library.visible) { t in
                    // the selected rows go together when the dragged one is among them
                    TableRow(t).draggable({ () -> String in
                        let ids = dragged(t.id)
                        app.mix.dragging = ids
                        return ids.joined(separator: "\n")
                    }())
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let t = library.track(id) {
                    let ordered = library.visible.map(\.id).filter { ids.contains($0) }
                    Button("Play Next") { app.mix.playNext(ordered, undo: undoManager) }
                    Button("Add to Up Next") { app.mix.addToUpNext(ordered, undo: undoManager) }
                    Divider()
                    Button("Listen in Headphones") { app.listen.start(t) }.disabled(!app.listen.ready)
                    Button("Listen to the Intro") { app.listen.start(t, part: .intro) }.disabled(!app.listen.ready)
                    Divider()
                    if ordered.contains(where: { library.track($0)?.played == true }) {
                        Button("Mark as Not Played") { library.setPlayed(false, ordered, undo: undoManager) }
                    }
                    if ordered.contains(where: { library.track($0)?.played == false }) {
                        Button("Mark as Played") { library.setPlayed(true, ordered, undo: undoManager) }
                    }
                    Divider()
                    Button("Load on Deck 1") { app.deck(.a).load(t) }
                    Button("Load on Deck 2") { app.deck(.b).load(t) }
                }
            } primaryAction: { ids in
                if let id = ids.first, let t = library.track(id) { app.smartLoad(t) }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg.color)
    }

    private func toolbar(masterBpm: Double?) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.dim.color)
                TextField("Search title, artist, crate, BPM…", text: $library.search)
                    .textFieldStyle(.plain)
                    .font(Theme.ui(12))
                    .autocorrectionDisabled()
                    .onSubmit { NSApp.keyWindow?.makeFirstResponder(nil) }
                    .onExitCommand {
                        library.search = ""
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
            }
            .padding(.horizontal, 8)
            .frame(width: 260, height: 26)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.panel2.color))
            HorizontalWheelScroll {
                HStack(spacing: 4) {
                    crateChip(nil, "All", library.tracks.count, Theme.text)
                    ForEach(library.crates) { c in crateChip(c.name, c.name, c.count, c.color) }
                }
                .padding(.horizontal, 1)
            }
            .frame(height: 28)
            Button {
                library.bpmMatch = library.bpmMatch == nil ? masterBpm : nil
            } label: {
                Text(library.bpmMatch.map { String(format: "BPM ≈ %.0f", $0) } ?? "BPM MATCH")
            }
            .buttonStyle(PadStyle(color: Theme.green, active: library.bpmMatch != nil, height: 24))
            .disabled(library.bpmMatch == nil && masterBpm == nil)
            .help("Only tracks within ±6.5 % of the master deck's tempo (half / double included)")
            if library.playedCount > 0 {
                Button("✓ \(library.playedCount) played · reset") { library.setPlayed(false, undo: undoManager) }
                    .buttonStyle(.plain).font(Theme.ui(10)).foregroundStyle(Theme.dim.color)
                    .help("Clear every played mark: Auto-DJ and suggestions may pick these tracks again (⌘Z to undo)")
            }
            Text("\(library.visible.count) / \(library.tracks.count)")
                .font(Theme.mono(11)).foregroundStyle(Theme.dim.color)
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(Theme.panel.color)
    }

    private func crateChip(_ id: String?, _ name: String, _ count: Int, _ color: RGBA) -> some View {
        let active = library.crate == id
        return Button {
            library.crate = id
        } label: {
            HStack(spacing: 4) {
                Circle().fill(color.color).frame(width: 6, height: 6)
                Text(name).lineLimit(1)
                Text("\(count)").foregroundStyle(Theme.faint.color)
            }
        }
        .buttonStyle(PadStyle(color: active ? Theme.text : Theme.dim, active: false, height: 24))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(active ? Theme.text.color : .clear, lineWidth: 1))
    }

    @ViewBuilder
    private func rowMark(_ t: LibraryTrack) -> some View {
        let onA = app.deck(.a).track?.id == t.id, onB = app.deck(.b).track?.id == t.id
        if onA || onB {
            Tag(text: onA && onB ? "1+2" : onA ? "1" : "2", color: onA ? Theme.deckA : Theme.deckB, filled: true)
        } else if app.jobs.analysing.contains(t.id) {
            Tag(text: "NEW", color: Theme.amber).help("Analysing: beat grid, key, sections, waveform")
        } else if app.jobs.stemCurrent == t.id {
            ProgressView().controlSize(.mini).help("Separating stems")
        } else if t.played {
            Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.faint.color)
        } else if !t.hasStems {
            Circle().fill(Theme.faint.color).frame(width: 4, height: 4).help("No stems yet")
        }
    }

    private func bpmCompatible(_ bpm: Double?, _ master: Double?) -> Bool {
        guard let bpm, let master else { return false }
        return [bpm, bpm * 2, bpm / 2].contains { abs($0 / master - 1) <= 0.065 }
    }

    /// Same number, ±1 with the same letter, or the relative key (same number)
    private func harmonic(_ k: String?, _ m: String?) -> Bool {
        guard let k, let m, let kn = Int(k.dropLast()), let mn = Int(m.dropLast()) else { return false }
        if kn == mn { return true }
        let d = (kn - mn + 12) % 12
        return k.last == m.last && (d == 1 || d == 11)
    }
}
