import AppKit
import SwiftUI

@main
struct PulseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var holder = AppHolder()

    var body: some Scene {
        Window("Pulse", id: "main") {
            Group {
                if let app = holder.app {
                    RootView(app: app)
                } else {
                    ChooseFolderView(holder: holder)
                }
            }
            .frame(minWidth: 1280, minHeight: 820)
            .onAppear { delegate.holder = holder }
        }
        .defaultSize(width: 1600, height: 1000)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Choose Music Folder…") { holder.choose() }
                Divider()
                Button("Reset Played Tracks") { holder.app?.library.setPlayed(false, undo: NSApp.keyWindow?.undoManager) }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Audio Outputs…") { holder.app?.showAudioSettings = true }.keyboardShortcut(",")
                Button("MIDI Controllers…") { holder.app?.showMidi = true }
            }
            CommandGroup(replacing: .help) {
                Button("Keyboard Shortcuts") { holder.app?.showShortcuts = true }
                Button("Show Activity Log") { Activity.reveal() }
            }
        }
    }
}

@MainActor
@Observable
final class AppHolder {
    var app: AppModel?

    init() {
        if let root = AppModel.findMusicRoot() { app = AppModel(musicRoot: root) }
    }

    func choose() {
        guard let url = AppModel.chooseMusicFolder() else { return }
        app?.shutdown()
        app = AppModel(musicRoot: url)
    }
}

struct ChooseFolderView: View {
    let holder: AppHolder

    var body: some View {
        VStack(spacing: 14) {
            Text("PULSE").font(.system(size: 28, weight: .heavy, design: .rounded))
            Text("Choose the music folder used by the web app (it holds the .pulse analysis folder).")
                .foregroundStyle(Theme.dim.color)
            Button("Choose Music Folder…") { holder.choose() }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg.color)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor var holder: AppHolder?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // also when started from the terminal (swift run): a regular app with a Dock icon and focus
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { holder?.app?.shutdown() }
    }
}
