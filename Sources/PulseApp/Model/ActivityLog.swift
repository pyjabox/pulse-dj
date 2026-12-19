import AppKit
import Foundation

/// Everything the DJ and the app do, one line each, for debugging after the fact: `~/Library/Logs/Pulse/Pulse
/// <date>.log` (one file per day, 14 kept; Help ▸ Show Activity Log). Continuous controls (knobs, faders,
/// crossfader, seeks) are written once they settle, as "from → to". Developer checks write to a temp folder
/// (or PULSE_LOG_DIR).
enum Activity {
    static let directory: URL = {
        let env = ProcessInfo.processInfo.environment
        if let d = env["PULSE_LOG_DIR"] { return URL(fileURLWithPath: d) }
        if env["PULSE_SELFTEST"] != nil { return FileManager.default.temporaryDirectory.appendingPathComponent("pulse-selftest-logs") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Pulse")
    }()

    private static let queue = DispatchQueue(label: "pulse.activity-log")
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var day = ""

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    /// Today's file
    static var currentFile: URL { directory.appendingPathComponent("Pulse \(dayFormat.string(from: Date())).log") }

    /// One line: `16:35:04.123  DECK 1    load "Night Fever" …`
    static func log(_ area: String, _ text: String) {
        let now = Date()
        queue.async {
            let d = dayFormat.string(from: now)
            if d != day || handle == nil { open(d) }
            let line = timeFormat.string(from: now) + "  " + area.padding(toLength: 8, withPad: " ", startingAt: 0) + "  " + text + "\n"
            handle?.write(Data(line.utf8))
        }
    }

    private static func open(_ d: String) {
        try? handle?.close()
        handle = nil
        day = d
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("Pulse \(d).log")
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        // two weeks kept
        let old = Date().addingTimeInterval(-14 * 86400)
        for f in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where f.pathExtension == "log" {
            if let m = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m < old { try? fm.removeItem(at: f) }
        }
    }

    // MARK: continuous controls

    private struct Pending {
        var area: String
        var name: String
        var from: Double
        var to: Double
        var format: (Double) -> String
        var work: DispatchWorkItem?
    }

    @MainActor private static var pending: [String: Pending] = [:]

    /// A value that moves continuously: one line when it has settled for 0.6 s
    @MainActor static func change(_ key: String, _ area: String, _ name: String, from: Double, to: Double,
                                  format: @escaping (Double) -> String = { String(format: "%+.2f", $0) }) {
        var p = pending[key] ?? Pending(area: area, name: name, from: from, to: to, format: format)
        p.to = to
        p.work?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { settle(key) } }
        p.work = work
        pending[key] = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// Small steps added up (nudges): one line with the total once they stop
    @MainActor static func add(_ key: String, _ area: String, _ name: String, _ delta: Double, format: @escaping (Double) -> String) {
        let total = (pending[key]?.to ?? 0) + delta
        change(key, area, name, from: 0, to: total, format: format)
    }

    @MainActor private static func settle(_ key: String) {
        guard let p = pending.removeValue(forKey: key) else { return }
        if abs(p.to - p.from) > 1e-9 { log(p.area, "\(p.name) \(p.format(p.from)) → \(p.format(p.to))") }
    }

    /// Writes what is still settling (at quit)
    @MainActor static func flush() {
        for k in Array(pending.keys) { settle(k) }
        queue.sync { try? handle?.synchronize() }
    }

    @MainActor static func reveal() {
        let url = currentFile
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(directory)
        }
    }

    // MARK: formatting

    static func time(_ t: Double) -> String {
        guard t.isFinite else { return "—" }
        let s = max(0, t)
        return String(format: "%d:%04.1f", Int(s) / 60, s.truncatingRemainder(dividingBy: 60))
    }

    static func percent(_ v: Double) -> String { String(format: "%+.2f %%", v * 100) }
}
