import Foundation
import PulseCore
import PulseDSP

/// Compares the Swift / C++ port of the web app's mix planning with fixtures produced by the web app's
/// own TypeScript (tests-golden/make-fixtures.mjs → reports/golden-planner.json).
@MainActor
func goldenCheck(musicRoot: URL, cache: PulseCache, fixture: URL) throws {
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as! [String: Any]
    let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: cache.nativeDir.appendingPathComponent("metadata.json")))) as? [String: [String: Any]] ?? [:]

    // same inputs as the fixture: light grids for the library, full grids for the pairs
    var light: [MixTrack] = []
    var files: [String: LibraryFile] = [:]
    for f in LibraryScanner.scan(root: musicRoot) {
        guard let a = cache.analysis(for: f, heavy: false)?.light else { continue }
        files[f.relPath] = f
        let m = meta[f.cacheKey]
        let names = LibraryFile.names(fromFileName: f.fileName)
        light.append(MixTrack(id: f.relPath, artist: m?["artist"] as? String ?? names.artist, duration: a.duration,
                              grid: BeatGrid(bpm: a.bpm, beatOffset: a.beatOffset, downbeatIndex: a.downbeatIndex),
                              key: a.musicalKey, keyDetected: a.keyDetected, sections: a.sections, mix: a.mix,
                              style: Styles.style(folder: f.folder, genre: m?["genre"] as? String), played: false,
                              loudnessDb: a.loudnessDb, styleFeatures: a.style))
    }
    light.sort { $0.id < $1.id } // JavaScript's < on strings (UTF-16 order)
    let byID = Dictionary(uniqueKeysWithValues: light.map { ($0.id, $0) })
    func fullTrack(_ id: String) -> (MixTrack, HeavyAnalysis?) {
        var t = byID[id]!
        let heavy = cache.analysis(for: files[id]!, heavy: true)?.heavy
        t.grid.beatMap = heavy?.beatMap
        return (t, heavy)
    }
    func content(_ t: MixTrack, _ h: HeavyAnalysis?) -> TrackContent? {
        if let st = cache.stemCurves(for: files[t.id]!), let c = TrackContent.fromStems(t, st) { return c }
        return h?.bars.flatMap { TrackContent.fromAnalysis(t, $0) }
    }

    var checks = 0, failures: [String] = []
    func expect(_ ok: Bool, _ what: @autoclosure () -> String) {
        checks += 1
        if !ok { failures.append(what()) }
    }
    func close(_ a: Double, _ b: Double, _ tol: Double = 1e-9) -> Bool { abs(a - b) <= tol * max(1, abs(b)) }

    // 1. per-bar content + transition candidates
    for pair in root["pairs"] as! [[String: Any]] {
        let (A, hA) = fullTrack(pair["from"] as! String)
        let (B, hB) = fullTrack(pair["to"] as! String)
        let cA = content(A, hA), cB = content(B, hB)
        let label = "\(A.id) → \(B.id)"
        let srcs = pair["contentSource"] as! [Any]
        expect(cA?.source.rawValue == srcs[0] as? String, "\(label): content source \(cA?.source.rawValue ?? "nil") vs \(srcs[0])")
        expect(cA?.firstBar == pair["contentFirstBar"] as? Int, "\(label): first bar \(cA?.firstBar ?? -1) vs \(pair["contentFirstBar"]!)")
        for (i, bar) in (pair["contentA"] as! [[String: Any]]).enumerated() {
            guard let c = cA?.bars[safe: i] else {
                expect(false, "\(label): missing content bar \(i)")
                continue
            }
            let ok = close(c.vocals, bar["vocals"] as! Double) && close(c.drums, bar["drums"] as! Double)
                && close(c.bass, bar["bass"] as! Double) && close(c.melody, bar["melody"] as! Double)
                && close(c.energy, bar["energy"] as! Double, 1e-6) && c.beat.rawValue == bar["beat"] as! String
                && close(c.repetition, bar["repeat"] as! Double, 1e-9)
            expect(ok, "\(label): bar \(i) \(c) vs \(bar)")
        }
        for (key, stems) in [("withStems", true), ("withoutStems", false)] {
            let mine = TransitionCandidates.plan(from: A, to: B, nowA: 0, contentA: cA, contentB: cB, stems: stems)
            let theirs = pair[key] as! [[String: Any]]
            expect(mine.count == theirs.count, "\(label) \(key): \(mine.count) vs \(theirs.count) candidates")
            for (r, t) in zip(mine, theirs) {
                let ok = r.startBarA == t["startBarA"] as! Int && r.cueBarB == t["cueBarB"] as! Int
                    && r.lengthBars == t["lengthBars"] as! Int && r.swapBars == t["swapBars"] as! Int
                    && r.style.rawValue == t["style"] as! String && r.score == t["score"] as? Int && r.label == t["label"] as? String
                expect(ok, "\(label) \(key): \(r.startBarA)/\(r.cueBarB)/\(r.lengthBars)/\(r.style.rawValue) \(r.score ?? -1) \(r.label ?? "") vs \(t["startBarA"]!)/\(t["cueBarB"]!)/\(t["lengthBars"]!)/\(t["style"]!) \(t["score"]!) \(t["label"]!)")
                expect(r.reasons == t["reasons"] as! [String] && r.warnings == t["warnings"] as! [String],
                       "\(label) \(key) texts: \(r.reasons) \(r.warnings) vs \(t["reasons"]!) \(t["warnings"]!)")
            }
        }
    }

    // 2. library energy
    let profiles = LibraryProfiles.build(light)
    for (id, e) in root["energies"] as! [String: Int] {
        expect(profiles[id]?.energy == e, "energy \(id): \(profiles[id]?.energy ?? -1) vs \(e)")
    }

    // 3. suggestions
    for s in root["suggestions"] as! [[String: Any]] {
        let src = byID[s["source"] as! String]!
        let mine = Suggestions.score(tracks: light, source: src, effectiveSourceBpm: nil, exclude: [], profiles: profiles, sourceTime: 0)
        for (i, t) in (s["top"] as! [[String: Any]]).enumerated() {
            let m = mine[i]
            expect(m.track.id == t["id"] as! String && m.score == t["score"] as! Int && close(m.rawScore, t["rawScore"] as! Double, 1e-9),
                   "suggestion \(src.id) #\(i): \(m.track.id) \(m.score) \(m.rawScore) vs \(t["id"]!) \(t["score"]!) \(t["rawScore"]!)")
            expect(m.reasons == t["reasons"] as! [String], "suggestion \(src.id) #\(i) reasons: \(m.reasons) vs \(t["reasons"]!)")
        }
    }

    // 4. Auto-DJ queues
    for q in root["queues"] as! [[String: Any]] {
        let anchor = byID[q["anchor"] as! String]!
        let mine = AutoDJQueue.update(prev: .empty, anchor: anchor, anchorBpm: anchor.bpm, head: nil, deckTrackIDs: [anchor.id],
                                      vetoed: [], replan: false, tracks: light, profiles: profiles, styleMode: .close)
        expect(mine.entries.map(\.trackID) == q["entries"] as! [String] && mine.exhausted == q["exhausted"] as! Bool,
               "queue \(anchor.id): \(mine.entries.map(\.trackID)) vs \(q["entries"]!)")
    }

    // 5. automation curves (C++, shared by the engine and the UI)
    let codes = ["eq-swap": 0, "filter-blend": 1, "cut": 2, "vocal-ride": 3, "stem-blend": 4, "drum-bridge": 5]
    for a in root["automation"] as! [[String: Any]] {
        let style = a["style"] as! String
        let p = a["p"] as! Double
        let mix = a["mix"] as! [String: Double]
        for useStems in [0, 1] {
            if useStems == 1 && a["stems"] is NSNull { continue }
            var t = PulseTransition(style: Int32(codes[style]!), outgoing: 0, startBarA: 0, cueBarB: 0,
                                    lengthBars: Double(a["L"] as! Int), swapBars: Double(a["s"] as! Int), preBars: 0, useStems: Int32(useStems), noSync: 0)
            var m = PulseMixPoint()
            pulse_transition_automation(&t, p, &m)
            let where_ = "\(style) L\(a["L"]!) p\(p)\(useStems == 1 ? " stems" : "")"
            if useStems == 0 {
                let ok = [(m.x, "x"), (m.outLow, "outLow"), (m.outMid, "outMid"), (m.outHigh, "outHigh"), (m.outFilter, "outFilter"),
                          (m.inLow, "inLow"), (m.inMid, "inMid"), (m.inHigh, "inHigh"), (m.inFilter, "inFilter")]
                    .allSatisfy { abs(Double($0.0) - mix[$0.1]!) < 1e-6 }
                expect(ok, "automation \(where_): \(m) vs \(mix)")
            } else {
                let st = a["stems"] as! [String: Any]
                let A = st["A"] as! [String: Double], B = st["B"] as! [String: Double]
                let names = ["drums", "bass", "other", "vocals"]
                let o = [m.stemsOut.0, m.stemsOut.1, m.stemsOut.2, m.stemsOut.3], i = [m.stemsIn.0, m.stemsIn.1, m.stemsIn.2, m.stemsIn.3]
                let ok = names.enumerated().allSatisfy { k, n in abs(Double(o[k]) - A[n]!) < 1e-6 && abs(Double(i[k]) - B[n]!) < 1e-6 }
                    && abs(Double(m.echoOut) - (st["echoA"] as! Double)) < 1e-6
                expect(ok, "stems \(where_): out \(o) in \(i) echo \(m.echoOut) vs \(A) \(B) \(st["echoA"]!)")
            }
        }
    }

    print("golden: \(checks) checks, \(failures.count) differences")
    for f in failures.prefix(25) { print("  ✘ \(f)") }
    if failures.isEmpty { print("RESULT: the native planner matches the web app's on this library") }
}

extension Array {
    subscript(safe i: Int) -> Element? { i >= 0 && i < count ? self[i] : nil }
}
