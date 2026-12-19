import PulseAudio
import SwiftUI

struct AudioSettingsSheet: View {
    @Bindable var app: AppModel
    @Environment(\.dismiss) private var dismiss

    private var router: AudioRouter { app.router }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Audio outputs").font(Theme.ui(17, .bold))
            ForEach(router.silentDevices) { d in
                HStack {
                    Image(systemName: "speaker.slash.fill").foregroundStyle(Theme.amber.color)
                    Text("macOS has **\(d.name)** muted or at 0 % volume: nothing will be heard there.")
                    Spacer()
                    Button("Unmute") { router.unmute(d) }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.amber.alpha(0.12).color))
            }
            if let n = router.notice {
                Label(n, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.amber.color)
            }

            section("MAIN OUTPUT (room)") {
                HStack {
                    Picker("Device", selection: Binding(get: { router.masterUID ?? "" },
                                                        set: { router.selectMaster(uid: $0.isEmpty ? nil : $0) })) {
                        Text("System default — \(defaultName)").tag("")
                        Divider()
                        ForEach(router.devices) { d in Text(deviceLabel(d)).tag(d.uid) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 380)
                    if let d = router.masterDevice, d.channelPairs.count > 1 {
                        Picker("Channels", selection: Binding(get: { router.masterChannel },
                                                              set: { router.selectMaster(uid: router.masterUID, channel: $0) })) {
                            ForEach(d.channelPairs, id: \.self) { c in Text(AudioRouter.pairName(c)).tag(c) }
                        }
                        .labelsHidden()
                        .frame(width: 140)
                    }
                    Button("Test") { app.engine.testTone(.master) }
                }
                status(router.masterError, ok: router.masterDevice.map { d in
                    String(format: "%@ · %.1f kHz · %d frames · latency %d ms%@", d.name, app.engine.sampleRate / 1000,
                           router.bufferFrames, Int((router.masterLatency * 1000).rounded()),
                           router.masterRateNote.map { " · \($0)" } ?? "")
                })
            }

            section("HEADPHONES (cue / PFL)") {
                HStack {
                    Picker("Headphones", selection: Binding(get: { router.cueRoute }, set: { router.selectCue($0) })) {
                        Text("Off").tag(CueRoute.off)
                        if let m = router.masterDevice, m.channelPairs.count > 1 {
                            Divider()
                            ForEach(m.channelPairs.filter { $0 != router.masterChannel }, id: \.self) { c in
                                Text("\(m.name) — \(AudioRouter.pairName(c))").tag(CueRoute.mainDevice(channel: c))
                            }
                        }
                        Divider()
                        ForEach(router.devices.filter { $0.uid != router.masterDevice?.uid }) { d in
                            Text(deviceLabel(d)).tag(CueRoute.device(uid: d.uid, channel: 0))
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 380)
                    Button("Test") { app.engine.testTone(.headphones) }.disabled(!router.cueActive)
                }
                if router.cueActive {
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        let st = app.engine.cueStatus()
                        let base = String(format: "%@ · latency ≈ %d ms", router.cueDevice?.name ?? "", Int((router.cueLatency * 1000).rounded()))
                        let bridge = router.cueBridged
                            ? String(format: " · clock drift %+.3f %% · dropouts %d", (st.correction - 1) * 100, st.underruns)
                            : " · same device as the main output (sample-aligned)"
                        status(nil, ok: base + bridge)
                    }
                    if router.cueDevice?.isBluetooth == true {
                        Text("Bluetooth headphones add ≈ 150–250 ms: fine for previewing, wired is better for beat-matching by ear.")
                            .font(Theme.ui(11)).foregroundStyle(Theme.dim.color)
                    }
                } else {
                    status(router.cueError, ok: "Off: the 🎧 buttons have no output")
                    Toggle("Practice mode: play what is cued softly in the main output", isOn: Binding(
                        get: { router.practiceMode }, set: { router.setPracticeMode($0) }))
                        .font(Theme.ui(12))
                }
            }

            section("BUFFER") {
                Picker("Buffer", selection: Binding(get: { router.bufferSetting }, set: { router.setBuffer($0) })) {
                    ForEach([UInt32(128), 256, 512, 1024], id: \.self) { f in
                        Text(String(format: "%d (%.1f ms)", f, Double(f) / app.engine.sampleRate * 1000)).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("Smaller = more responsive controls; larger = safer on a busy Mac. The engine uses ≈ 1 % of a core.")
                    .font(Theme.ui(11)).foregroundStyle(Theme.dim.color)
            }

            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
    }

    private var defaultName: String {
        let id = AudioDevices.defaultOutputID()
        return router.devices.first { $0.id == id }?.name ?? "none"
    }

    private func deviceLabel(_ d: AudioDeviceInfo) -> String {
        var parts = [d.name]
        if d.outputChannels > 2 { parts.append("\(d.outputChannels) ch") }
        switch d.transport {
        case .bluetooth: parts.append("Bluetooth")
        case .usb: parts.append("USB")
        case .airPlay: parts.append("AirPlay")
        case .hdmi, .displayPort: parts.append("display")
        default: break
        }
        return parts.joined(separator: " · ")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.ui(10, .bold)).foregroundStyle(Theme.dim.color)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel2.color))
    }

    private func status(_ error: String?, ok: String?) -> some View {
        Group {
            if let error {
                Label(error, systemImage: "xmark.octagon").foregroundStyle(Theme.deckB.color)
            } else if let ok {
                Text(ok).foregroundStyle(Theme.dim.color)
            }
        }
        .font(Theme.ui(11))
    }
}
