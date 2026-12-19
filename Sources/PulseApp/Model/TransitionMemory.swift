import Foundation
import PulseCore

/// The DJ's own transitions, per pair of tracks (`<music>/.pulse/native/transitions.json`: an edited transition
/// comes back the next time the same two tracks meet), and a log of what was played, picked, edited, cancelled
/// or skipped (`transition-log.jsonl`): the data to tune the planner on this very library.
final class TransitionMemory {
    private let url: URL
    private let logURL: URL
    private var saved: [String: TransitionRecipe] = [:]

    init(cache: PulseCache) {
        // developer checks keep theirs apart (PULSE_TRANSITIONS_DIR, else a temp folder)
        let env = ProcessInfo.processInfo.environment
        let dir = env["PULSE_TRANSITIONS_DIR"].map { URL(fileURLWithPath: $0) }
            ?? (env["PULSE_SELFTEST"] != nil ? FileManager.default.temporaryDirectory.appendingPathComponent("pulse-selftest-transitions")
                                              : cache.nativeDir)
        url = dir.appendingPathComponent("transitions.json")
        logURL = dir.appendingPathComponent("transition-log.jsonl")
        if let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode([String: TransitionRecipe].self, from: data) {
            saved = s
        }
    }

    private static func key(_ from: String, _ to: String) -> String { "\(from) → \(to)" }

    func recipe(from: String, to: String) -> TransitionRecipe? { saved[Self.key(from, to)] }

    func remember(_ r: TransitionRecipe) {
        saved[Self.key(r.fromTrackID, r.toTrackID)] = r
        save()
    }

    func forget(from: String, to: String) {
        guard saved.removeValue(forKey: Self.key(from, to)) != nil else { return }
        save()
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(saved) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// One line per event: what happened, to which transition
    func log(_ event: String, _ r: TransitionRecipe? = nil, _ extra: [String: Any] = [:]) {
        var line: [String: Any] = ["time": ISO8601DateFormatter().string(from: Date()), "event": event]
        if let r {
            line["from"] = r.fromTrackID
            line["to"] = r.toTrackID
            line["style"] = r.style.rawValue
            line["startBarA"] = r.startBarA
            line["cueBarB"] = r.cueBarB
            line["lengthBars"] = r.lengthBars
            line["swapBars"] = r.swapBars
            line["sync"] = r.sync
            line["auto"] = r.auto
            if let s = r.score { line["score"] = s }
            if let l = r.label { line["label"] = l }
        }
        for (k, v) in extra { line[k] = v }
        guard var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: logURL)
        }
    }
}
