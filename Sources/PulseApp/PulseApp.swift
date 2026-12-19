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
                    // first launch: the setup assistant, starting with the music folder
                    SetupView(holder: holder, setup: Setup.shared, app: nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Theme.bg.color)
                }
            }
            // the setup assistant over the window (not a sheet: macOS won't quit an app while a sheet is open)
            .overlay {
                if Setup.shared.shown, holder.app != nil {
                    ZStack {
                        Color.black.opacity(0.6).ignoresSafeArea().contentShape(Rectangle()).onTapGesture {}
                        SetupView(holder: holder, setup: Setup.shared, app: holder.app)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .shadow(color: .black.opacity(0.5), radius: 30)
                    }
                }
            }
            .frame(minWidth: 1280, minHeight: 820)
            .onAppear { delegate.holder = holder }
        }
        .defaultSize(width: 1600, height: 1000)
        .windowStyle(.hiddenTitleBar)
        // the one window always opens at launch (restored as "closed", the app would run without a window)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Choose Music Folder…") { holder.choose() }
                Divider()
                Button("Reset Played Tracks") { holder.app?.library.setPlayed(false, undo: NSApp.keyWindow?.undoManager) }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Audio Outputs…") { holder.app?.showAudioSettings = true }.keyboardShortcut(",")
                Button("MIDI Controllers…") { holder.app?.showMidi = true }
                Button("Setup Assistant…") {
                    Setup.shared.check()
                    Setup.shared.shown = true
                }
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
        Setup.shared.check()
        if app != nil && Setup.shared.shouldShowAtLaunch { Setup.shared.shown = true }
    }

    func choose() {
        guard let url = AppModel.chooseMusicFolder() else { return }
        Activity.log("APP", "music folder: \(url.path)")
        app?.shutdown()
        app = AppModel(musicRoot: url)
        // the assistant carries on with the next steps
        Setup.shared.check()
        if Setup.shared.shouldShowAtLaunch || Setup.shared.shown { Setup.shared.shown = true }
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
