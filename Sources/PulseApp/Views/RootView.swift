import AppKit
import PulseAudio
import SwiftUI

struct RootView: View {
    @Bindable var app: AppModel
    @State private var keyMonitor: Any?
    @AppStorage("layout.upNextWidth") private var upNextWidth = 310.0

    var body: some View {
        VStack(spacing: 0) {
            TopBar(app: app)
            DualWaveformView(app: app)
            HStack(spacing: 1) {
                DeckView(deck: app.deck(.a), app: app)
                MixerView(app: app)
                DeckView(deck: app.deck(.b), app: app)
            }
            .frame(height: app.decksCompact ? 176 : 330)
            .background(Theme.line.color)
            TransitionPanel(app: app, mix: app.mix)
            HStack(spacing: 0) {
                LibraryView(app: app, library: app.library)
                ResizeHandle(width: $upNextWidth, range: 240...760, defaultWidth: 310)
                UpNextPanel(app: app, mix: app.mix).frame(width: upNextWidth)
            }
            .background(Theme.line.color)
        }
        .background(Theme.bg.color)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $app.showShortcuts) { ShortcutsSheet() }
        .sheet(isPresented: $app.showAudioSettings) { AudioSettingsSheet(app: app) }
        .sheet(isPresented: $app.showMidi) { MidiSheet(midi: app.midi) }
        .task { await app.start() }
        .onAppear {
            keyMonitor = Keyboard.install(app)
            // nothing focused at launch: keyboard shortcuts work right away
            DispatchQueue.main.async { NSApp.keyWindow?.makeFirstResponder(nil) }
        }
        .onDisappear { if let m = keyMonitor { NSEvent.removeMonitor(m) } }
    }
}

struct ShortcutsSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let rows: [(String, String, String)] = [
        ("Q", "P", "Play / pause"),
        ("A (hold)", "L (hold)", "CUE: back to cue / preview / set"),
        ("S", "K", "Sync"),
        ("W", "O", "Headphone cue (PFL)"),
        ("Z / X", ", / .", "Nudge −20 / +20 ms"),
        ("1 2 3 4", "7 8 9 0", "Hot cues (set / jump)"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Keyboard shortcuts").font(Theme.ui(16, .bold))
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                GridRow {
                    Text("Deck 1").foregroundStyle(Theme.deckA.color)
                    Text("Deck 2").foregroundStyle(Theme.deckB.color)
                    Text("")
                }
                .font(Theme.ui(11, .bold))
                ForEach(rows, id: \.2) { r in
                    GridRow {
                        Text(r.0).font(Theme.mono(12))
                        Text(r.1).font(Theme.mono(12))
                        Text(r.2).foregroundStyle(Theme.dim.color)
                    }
                }
                GridRow {
                    Text("N").font(Theme.mono(12))
                    Text("").gridCellUnsizedAxes(.horizontal)
                    Text("Move on to the next track (short blend, next phrase)").foregroundStyle(Theme.dim.color)
                }
                GridRow {
                    Text("← / →").font(Theme.mono(12))
                    Text("").gridCellUnsizedAxes(.horizontal)
                    Text("Crossfader (Shift: auto fade)").foregroundStyle(Theme.dim.color)
                }
            }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// A vertical bar between two panels: dragging it resizes the panel on its right (double-click: default width)
struct ResizeHandle: View {
    @Binding var width: Double
    var range: ClosedRange<Double>
    var defaultWidth: Double
    @State private var start: Double?

    var body: some View {
        Rectangle()
            .fill(Theme.line.color)
            .frame(width: 5)
            .contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { g in
                        let s = start ?? width
                        start = s
                        width = min(range.upperBound, max(range.lowerBound, s - g.translation.width))
                    }
                    .onEnded { _ in start = nil }
            )
            .onTapGesture(count: 2) { width = defaultWidth }
            .help("Drag to resize (double-click: default width)")
    }
}

/// Same key bindings as the web app (characters as typed, digits also by physical key)
@MainActor
enum Keyboard {
    static func install(_ app: AppModel) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            guard handle(event, app) else { return event }
            if event.type == .keyDown && !event.isARepeat {
                let shift = event.modifierFlags.contains(.shift) ? "⇧" : ""
                let key = event.keyCode == 123 ? "←" : event.keyCode == 124 ? "→" : (event.charactersIgnoringModifiers ?? "?")
                Activity.log("KEY", "\(shift)\(key)")
            }
            return nil
        }
    }

    /// Physical digit-row keys (1 2 3 4 / 7 8 9 0) for keyboards where digits need Shift
    private static let digitKeyCodes: [UInt16: Int] = [18: 1, 19: 2, 20: 3, 21: 4, 26: 7, 28: 8, 25: 9, 29: 0]

    private static func handle(_ e: NSEvent, _ app: AppModel) -> Bool {
        if let responder = e.window?.firstResponder, responder is NSText { return false } // typing in a field
        if e.window?.attachedSheet != nil || Setup.shared.shown { return false } // a panel over the decks
        let mods = e.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return false }
        let a = app.deck(.a), b = app.deck(.b)
        let down = e.type == .keyDown

        switch e.keyCode {
        case 123 where down: // ←
            if e.modifierFlags.contains(.shift) { app.autoFade(to: .a) } else { app.nudgeCrossfader(-0.08) }
            return true
        case 124 where down: // →
            if e.modifierFlags.contains(.shift) { app.autoFade(to: .b) } else { app.nudgeCrossfader(0.08) }
            return true
        default: break
        }

        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        // CUE reacts to press and release
        if ch == "a" || ch == "l" {
            let d = ch == "a" ? a : b
            if down { if !e.isARepeat { d.cueDown() } } else { d.cueUp() }
            return true
        }
        guard down else { return false }
        if e.isARepeat { return ["z", "x", ",", "."].contains(ch) ? nudge(ch, a, b) : false }

        switch ch {
        case "q": a.togglePlay()
        case "p": b.togglePlay()
        case "s": a.toggleSync()
        case "k": b.toggleSync()
        case "w": a.pfl.toggle()
        case "o": b.pfl.toggle()
        case "z", "x", ",", ".": return nudge(ch, a, b)
        case "n": app.mix.moveOn()
        default:
            let digit = Int(ch) ?? digitKeyCodes[e.keyCode]
            guard let n = digit else { return false }
            switch n {
            case 1...4: a.hotCue(n - 1)
            case 7, 8, 9: b.hotCue(n - 7)
            case 0: b.hotCue(3)
            default: return false
            }
        }
        return true
    }

    private static func nudge(_ ch: String, _ a: DeckModel, _ b: DeckModel) -> Bool {
        switch ch {
        case "z": a.nudge(-0.02)
        case "x": a.nudge(0.02)
        case ",": b.nudge(-0.02)
        case ".": b.nudge(0.02)
        default: return false
        }
        return true
    }
}
