import Foundation
import PulseCore

/// plan-compare [--mode club|party|songs|auto]: the planner's proposals for real pairs of the library (same
/// crate, close tempo), the web app's rules next to Pulse's (start → swap bar, phrase, length, score, warnings)
@MainActor func planCompare() throws {
    let mode = MixMode(rawValue: option("--mode") ?? "auto") ?? .auto
    let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: cache.nativeDir.appendingPathComponent("metadata.json")))) as? [String: [String: Any]] ?? [:]
    func mixTrack(_ f: LibraryFile) -> (MixTrack, TrackContent?)? {
        guard let a = cache.analysis(for: f, heavy: true) else { return nil }
        let l = a.light
        let genre = meta[f.cacheKey]?["genre"] as? String
        var t = MixTrack(id: f.relPath, artist: (meta[f.cacheKey]?["artist"] as? String) ?? f.fileName, duration: l.duration,
                         grid: BeatGrid(bpm: l.bpm, beatOffset: l.beatOffset, downbeatIndex: l.downbeatIndex, beatMap: a.heavy?.beatMap),
                         key: l.musicalKey, keyDetected: l.keyDetected, sections: l.sections, mix: l.mix,
                         style: Styles.style(folder: f.folder, genre: genre), played: false, loudnessDb: l.loudnessDb, styleFeatures: l.style,
                         gridTrust: GridTrust.score(source: l.gridSource, driftMs: l.driftMs, bpmConfidence: l.bpmConfidence))
        t.grid.beatMap = a.heavy?.beatMap
        let content = cache.stemCurves(for: f).flatMap { TrackContent.fromStems(t, $0) } ?? a.heavy?.bars.flatMap { TrackContent.fromAnalysis(t, $0) }
        return (t, content)
    }
    let files = LibraryScanner.scan(root: musicRoot)
    let crates = ["House", "Disco Edits", "Disco", "Funk & Soul", "80s FR", "80s International", "Chansons FR", "Zouk & Latino", "Pop", "Rock"]
    if flag("--stats") {
        // per crate: neighbouring tracks by tempo (within reach), the top proposal of each rule set
        print("crate               rules  pairs  top techniques                                   avg L  swap on phrase  techniques in top 4")
        for crate in crates {
            let pool = files.filter { $0.folder == crate }.compactMap(mixTrack).sorted { ($0.0.bpm ?? 0) < ($1.0.bpm ?? 0) }
            let pairs = zip(pool, pool.dropFirst()).filter { abs(TempoMatch.change(from: $0.0.0.bpm ?? 0, to: $0.1.0.bpm ?? 0)) <= TempoMatch.reach }
            for (name, rules) in [("web  ", PlannerRules.web), ("pulse", PlannerRules.pulse(mode))] {
                var styles: [String: Int] = [:]
                var lengths = 0.0, onPhrase = 0, n = 0, variety = 0.0
                for ((A, cA), (B, cB)) in pairs {
                    let now = (A.mix?.outroStart ?? A.duration * 0.8) - 60
                    let list = TransitionCandidates.plan(from: A, to: B, nowA: now, contentA: cA, contentB: cB, stems: cA != nil && cB != nil, rules: rules)
                    guard let top = list.first else { continue }
                    n += 1
                    styles[top.style.rawValue, default: 0] += 1
                    lengths += Double(top.lengthBars)
                    if (top.startBarA + top.swapBars - TransitionCandidates.phraseOrigin(A)) % 8 == 0 { onPhrase += 1 }
                    variety += Double(Set(list.map(\.style)).count)
                }
                guard n > 0 else { continue }
                let tops = styles.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
                print(String(format: "%-19@ %@  %5d  %-48@ %5.1f  %13.0f%%  %.1f", crate as NSString, name, n, tops as NSString,
                             lengths / Double(n), 100 * Double(onPhrase) / Double(n), variety / Double(n)))
            }
        }
        return
    }
    for crate in crates {
        let pool = files.filter { $0.folder == crate }.compactMap(mixTrack)
        guard let pair = pool.enumerated().lazy.compactMap({ i, a -> ((MixTrack, TrackContent?), (MixTrack, TrackContent?))? in
            pool.dropFirst(i + 1).first { b in abs(TempoMatch.change(from: a.0.bpm ?? 0, to: b.0.bpm ?? 0)) < 0.04 }.map { (a, $0) }
        }).first else { continue }
        let (A, cA) = pair.0, (B, cB) = pair.1
        let now = (A.mix?.outroStart ?? A.duration * 0.8) - 60
        print("\n== \(crate): \(A.id.split(separator: "/").last!) (\(String(format: "%.1f", A.bpm ?? 0)) BPM, grid trust \(String(format: "%.2f", A.gridTrust))) → \(B.id.split(separator: "/").last!) (\(String(format: "%.1f", B.bpm ?? 0)))")
        let originA = TransitionCandidates.phraseOrigin(A)
        for (name, rules) in [("web  ", PlannerRules.web), ("pulse", PlannerRules.pulse(mode))] {
            let list = TransitionCandidates.plan(from: A, to: B, nowA: now, contentA: cA, contentB: cB, stems: cA != nil && cB != nil, max: 3, rules: rules)
            for r in list {
                let swap = r.startBarA + r.swapBars
                let phrase = (swap - originA) % 8 == 0 ? "phrase" : (swap - originA) % 4 == 0 ? "half  " : "OFF   "
                print(String(format: "  %@ %-14@ L%-2d start %3d swap %3d %@ cue %3d  %3d  %@", name, r.style.rawValue as NSString, r.lengthBars,
                             r.startBarA, swap, phrase, r.cueBarB, r.score ?? 0, (r.warnings.first ?? "") as NSString))
            }
        }
    }
}
