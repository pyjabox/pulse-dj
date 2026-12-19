import SwiftUI

/// MIDI controllers: devices, the last message, and every action with its binding (learn / clear)
struct MidiSheet: View {
    let midi: MidiController
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("MIDI controllers").font(Theme.ui(17, .bold))
                Spacer()
                if midi.shift { Tag(text: "SHIFT", color: Theme.amber, filled: true) }
            }
            if let e = midi.error {
                Label(e, systemImage: "xmark.octagon").font(Theme.ui(11)).foregroundStyle(Theme.deckB.color)
            }
            HStack(alignment: .top, spacing: 12) {
                section("DEVICES") { devices }
                section("LAST MESSAGE") { MidiActivityLine(midi: midi) }
            }
            .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(spacing: 12) {
                    HStack(alignment: .top, spacing: 12) {
                        group("DECK 1", color: Theme.deckA, MidiAction.deckActions(0))
                        group("DECK 2", color: Theme.deckB, MidiAction.deckActions(1))
                    }
                    HStack(alignment: .top, spacing: 12) {
                        group("MIXER", color: Theme.text, MidiAction.actions(.mixer))
                        group("GLOBAL", color: Theme.green, MidiAction.actions(.global))
                    }
                }
            }
            .frame(height: 500)

            HStack {
                Button("Clear all") { confirmClear = true }.disabled(midi.map.bindings.isEmpty)
                Text("Learn, then move or press a control. Faders pick up the app's value before they move it.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.dim.color)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 960)
        .onDisappear { midi.cancelLearn() }
        .confirmationDialog("Remove every MIDI binding?", isPresented: $confirmClear) {
            Button("Clear all", role: .destructive) { midi.clearAll() }
        }
    }

    @ViewBuilder
    private var devices: some View {
        if midi.devices.isEmpty {
            Text("No controller connected: plug one in, it is picked up right away.")
                .font(Theme.ui(11)).foregroundStyle(Theme.dim.color)
        } else {
            ForEach(midi.devices, id: \.self) { name in
                HStack(spacing: 6) {
                    Circle().fill(Theme.green.color).frame(width: 6, height: 6)
                    Text(name).font(Theme.ui(12, .semibold))
                    if midi.feedbackDevices.contains(name) { Tag(text: "LEDs", color: Theme.dim) }
                }
            }
        }
    }

    private func group(_ title: String, color: RGBA, _ actions: [MidiAction]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(Theme.ui(10, .bold)).foregroundStyle(color.color)
            ForEach(actions) { a in MidiActionRow(midi: midi, action: a) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel2.color))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.ui(10, .bold)).foregroundStyle(Theme.dim.color)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel2.color))
    }
}

/// Its own view: only this line redraws on every message
private struct MidiActivityLine: View {
    let midi: MidiController

    var body: some View {
        if let a = midi.activity {
            VStack(alignment: .leading, spacing: 3) {
                Text(a.message.label).font(Theme.mono(12)).foregroundStyle(Theme.text.color)
                HStack(spacing: 4) {
                    Text(a.device).foregroundStyle(Theme.dim.color)
                    Text("→").foregroundStyle(Theme.faint.color)
                    Text(a.action?.title ?? "not mapped").foregroundStyle((a.action == nil ? Theme.faint : Theme.green).color)
                }
                .font(Theme.ui(11))
            }
        } else {
            Text("Nothing received yet").font(Theme.ui(11)).foregroundStyle(Theme.dim.color)
        }
    }
}

private struct MidiActionRow: View {
    let midi: MidiController
    let action: MidiAction

    var body: some View {
        let learning = midi.learning == action
        let text = midi.bindingText(action)
        HStack(spacing: 6) {
            Text(action.control.label)
                .font(Theme.ui(11))
                .foregroundStyle(Theme.text.color)
                .lineLimit(1)
                .frame(width: 168, alignment: .leading)
            Text(learning ? (midi.learnAdds ? "Another control…" : "Move or press a control…") : text ?? "—")
                .font(Theme.mono(10, .medium))
                .foregroundStyle((learning ? Theme.amber : text == nil ? Theme.faint : Theme.dim).color)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(text ?? "")
            if text != nil { options }
            Button(learning ? "CANCEL" : "LEARN") { if learning { midi.cancelLearn() } else { midi.learn(action) } }
                .buttonStyle(PadStyle(color: Theme.amber, active: learning, width: 54, height: 20))
            Button { midi.clear(action) } label: { Image(systemName: "xmark") }
                .buttonStyle(PadStyle(color: Theme.dim, width: 22, height: 20))
                .disabled(text == nil)
                .opacity(text == nil ? 0.35 : 1)
                .help("Clear")
        }
        .frame(height: 22)
    }

    private var binding: MidiBinding? { midi.map.bindings(of: action).first }

    private var options: some View {
        Menu {
            let b = binding
            Toggle("Invert", isOn: Binding(get: { b?.invert ?? false }, set: { v in midi.update(action) { $0.invert = v } }))
            switch action.control.kind {
            case .absolute:
                Toggle("Pick up (soft takeover)", isOn: Binding(get: { b?.takesOver ?? true },
                                                               set: { v in midi.update(action) { $0.pickup = v } }))
                Picker("Mode", selection: Binding(get: { b?.encoding }, set: { v in midi.update(action) { $0.encoding = v } })) {
                    Text("Absolute").tag(MidiEncoding?.none)
                    ForEach(MidiEncoding.allCases, id: \.self) { e in Text(e.label).tag(MidiEncoding?.some(e)) }
                }
                if b?.encoding != nil { sensitivity(b) }
            case .jog:
                Picker("Encoding", selection: Binding(get: { b?.encoding ?? .twosComplement },
                                                      set: { v in midi.update(action) { $0.encoding = v } })) {
                    ForEach(MidiEncoding.allCases, id: \.self) { e in Text(e.label).tag(e) }
                }
                sensitivity(b)
            case .button, .hold:
                EmptyView()
            }
            Divider()
            Button("Learn another control") { midi.learn(action, adding: true) }
        } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 22)
        .help("Options")
    }

    private func sensitivity(_ b: MidiBinding?) -> some View {
        Picker("Sensitivity", selection: Binding(get: { b?.sensitivity ?? 1 }, set: { v in midi.update(action) { $0.sensitivity = v == 1 ? nil : v } })) {
            ForEach([0.25, 0.5, 1, 2, 4], id: \.self) { s in Text(s == 1 ? "Normal" : String(format: "×%g", s)).tag(s) }
        }
    }
}
