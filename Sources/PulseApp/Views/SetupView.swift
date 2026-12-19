import AppKit
import PulseCore
import SwiftUI

/// The setup assistant: what Pulse needs, each with its status, why, and one button that does it
struct SetupView: View {
    let holder: AppHolder
    @Bindable var setup: Setup
    /// nil until a music folder is chosen
    var app: AppModel?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(app == nil ? "Welcome to Pulse" : "Set up Pulse").font(Theme.ui(22, .heavy))
                Text("A few things to get ready. Everything installs into Pulse's own folder: no admin password, no Terminal.")
                    .font(Theme.ui(12)).foregroundStyle(Theme.dim.color)
            }
            .padding(.bottom, 4)
            musicStep
            ffmpegStep
            stemsStep
            if let app {
                headphonesStep(app)
                libraryStep(app)
            }
            footer
        }
        .padding(24)
        .frame(width: 660)
        .background(Theme.bg.color)
        .onAppear { setup.check() }
    }

    // MARK: steps

    private var musicStep: some View {
        let path = app.map { ($0.musicRoot.path as NSString).abbreviatingWithTildeInPath }
        return step(n: 1, "Your music", need: "Required", ok: app != nil,
                    why: "The folder with your tracks. Each subfolder becomes a crate (House, Disco, 80s…). Pulse keeps its analysis in a hidden .pulse folder inside it.",
                    status: app.map { "\(path ?? "") · \($0.library.tracks.count) tracks" } ?? "Not chosen yet") {
            Button(app == nil ? "Choose Music Folder…" : "Change…") { holder.choose() }
                .buttonStyle(PadStyle(color: app == nil ? Theme.green : Theme.dim, active: app == nil, height: 26))
        }
    }

    private var ffmpegStep: some View {
        let status: String = setup.ffmpegReady
            ? (setup.ffmpegSource == "Homebrew" ? "Ready (Homebrew's)" : "Ready")
            : "Not installed: new tracks can't be analysed"
        return step(n: 2, "Audio decoder (ffmpeg)", need: "Required", ok: setup.ffmpegReady,
                    why: "Reads your music files so Pulse can analyse them: tempo, beats, key, sections. A 55 MB download, checked before it's installed.",
                    status: status, job: setup.ffmpegJob) {
            if !setup.ffmpegReady && !running(setup.ffmpegJob) {
                Button(failed(setup.ffmpegJob) ? "Try Again" : "Install") { setup.installFFmpeg() }
                    .buttonStyle(PadStyle(color: Theme.green, active: true, height: 26))
            }
        }
    }

    private var stemsStep: some View {
        step(n: 3, "Stem separation", need: "Recommended", ok: setup.stemsReady,
             why: "Splits each track into drums, bass, melody and vocals on the Mac's graphics chip: the stem buttons and the stem transitions. Without it, transitions use EQ. About 450 MB, a few minutes, once.",
             status: setup.stemsReady ? "Ready" : setup.ffmpegReady ? "Not installed" : "Needs the audio decoder first",
             job: setup.stemsJob, stepCount: Setup.stemSteps) {
            if !setup.stemsReady && !running(setup.stemsJob) {
                Button(failed(setup.stemsJob) ? "Try Again" : "Install") { setup.installStems() }
                    .buttonStyle(PadStyle(color: Theme.green, active: setup.ffmpegReady, height: 26))
                    .disabled(!setup.ffmpegReady)
            }
        }
    }

    private func headphonesStep(_ app: AppModel) -> some View {
        let r = app.router
        return step(n: 4, "Headphones", need: "Optional", ok: r.cueActive,
                    why: "A second output (headphones, or another pair of your audio interface's outputs) to cue and preview the next track without the room hearing it.",
                    status: r.cueActive ? (r.cueDevice?.name ?? "On") : "Not set: everything plays in the room") {
            Button(r.cueActive ? "Change…" : "Choose…") {
                setup.close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { app.showAudioSettings = true }
            }
            .buttonStyle(PadStyle(color: Theme.dim, height: 26))
        }
    }

    private func libraryStep(_ app: AppModel) -> some View {
        let tracks = app.library.tracks
        let analysed = tracks.filter { $0.light != nil }.count, stems = tracks.filter(\.hasStems).count
        let done = !tracks.isEmpty && analysed == tracks.count && (stems == tracks.count || !setup.stemsReady)
        return step(n: 5, "Your library", need: nil, ok: done,
                    why: "Each track is analysed once (a few seconds) and, with stem separation, split once (about 10 s, paused while a deck plays). You can start playing meanwhile.",
                    status: tracks.isEmpty ? "No tracks found in this folder"
                        : "\(analysed) of \(tracks.count) analysed" + (setup.stemsReady ? " · \(stems) with stems" : "")
                        + (app.jobs.summary != nil && setup.ffmpegReady ? " · in progress…" : "")) { EmptyView() }
    }

    private var footer: some View {
        HStack {
            Button("Show Activity Log") { Activity.reveal() }.buttonStyle(.plain).font(Theme.ui(11)).foregroundStyle(Theme.dim.color)
            Spacer()
            if app == nil {
                Text("Choose your music folder to start").font(Theme.ui(12)).foregroundStyle(Theme.dim.color)
            } else {
                Button(setup.ffmpegReady ? "Start" : "Continue Without It") { setup.close() }
                    .buttonStyle(PadStyle(color: setup.ffmpegReady ? Theme.green : Theme.dim, active: setup.ffmpegReady, height: 30))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.top, 6)
    }

    // MARK: layout

    private func running(_ j: Setup.Job) -> Bool { if case .running = j { true } else { false } }
    private func failed(_ j: Setup.Job) -> Bool { if case .failed = j { true } else { false } }

    private func step<B: View>(n: Int, _ title: String, need: String?, ok: Bool, why: String, status: String,
                               job: Setup.Job = .idle, stepCount: Int? = nil, @ViewBuilder button: () -> B) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill((ok ? Theme.green : Theme.panel2).color).frame(width: 26, height: 26)
                if ok {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .heavy)).foregroundStyle(Theme.bg.color)
                } else {
                    Text("\(n)").font(Theme.ui(12, .heavy)).foregroundStyle(Theme.text.color)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(title).font(Theme.ui(14, .bold))
                    if let need, !ok { Tag(text: need.uppercased(), color: need == "Required" ? Theme.amber : Theme.dim) }
                }
                Text(why).font(Theme.ui(11)).foregroundStyle(Theme.dim.color).fixedSize(horizontal: false, vertical: true)
                switch job {
                case .running(let what, let progress):
                    VStack(alignment: .leading, spacing: 3) {
                        if let progress { ProgressView(value: progress).tint(Theme.green.color) } else { ProgressView().controlSize(.small) }
                        Text(stepCount.map { _ in what } ?? what).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.green.color)
                    }
                case .failed(let why):
                    Text(why).font(Theme.ui(11, .semibold)).foregroundStyle(Theme.amber.color).fixedSize(horizontal: false, vertical: true)
                case .idle:
                    Text(status).font(Theme.ui(11, .semibold)).foregroundStyle((ok ? Theme.green : Theme.text).color)
                }
            }
            Spacer(minLength: 12)
            button()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.panel.color))
    }
}
