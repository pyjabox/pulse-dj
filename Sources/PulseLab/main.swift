import AVFoundation
import PulseAudio
import Foundation
import PulseCore
import PulseDSP

// pulse-lab: Phase 0 checks for the native app (read-only on the music folder).
//
//   pulse-lab verify-cache                 every track ↔ its analysis / stem curves / stem audio
//   pulse-lab calibrate [--all] [--jobs N]  Core Audio vs ffmpeg start offsets (MP3s by default)
//   pulse-lab resample-check <relPath>     load path (decode + resample to 48 kHz) stays on ffmpeg's timeline
//   pulse-lab bench-engine [--seconds S] [--block N]   engine CPU with 2 decks on stems
//   pulse-lab play <relPathA> <relPathB>   listen: both decks on stems through the default output
//   pulse-lab sync-check [<relPathA> <relPathB>] [--seconds S] [--trace]   offline: B synced to A, how smooth
//   pulse-lab glide-check <relPathA> <relPathB>   offline: transition A → B, then B's glide back to its tempo
//   pulse-lab stems-check [<relPath>]     MLX stems of one track into a temp cache, compared with the web app's
//   pulse-lab plan-compare [--mode M]     the planner's proposals for real pairs, web rules vs Pulse's
//   pulse-lab render-set <set.json> [--out f.mp3]   a set replayed offline by the engine, to MP3 + tracklist
//   pulse-lab analyze-golden [--all | --only <s>] [--beats] [--e2e]   native analysis vs the cached web analyses

let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
var args = Array(CommandLine.arguments.dropFirst())

@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
}

@MainActor func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

let musicRoot = URL(fileURLWithPath: option("--music") ?? repoRoot.appendingPathComponent("music").path)
let reportsDir = repoRoot.appendingPathComponent("native/reports")
let cache = PulseCache(musicRoot: musicRoot)

func ms(since t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }

@MainActor func writeReport<T: Encodable>(_ value: T, name: String) throws {
    try FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    let url = reportsDir.appendingPathComponent(name)
    try enc.encode(value).write(to: url)
    print("report: \(url.path)")
}

final class Collector<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var items: [T] = []
    func add(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
}

// MARK: - verify-cache

@MainActor func verifyCache() {
    var t = DispatchTime.now()
    let files = LibraryScanner.scan(root: musicRoot)
    print("scan: \(files.count) audio files in \(String(format: "%.0f", ms(since: t))) ms")

    var nonNFC = 0
    for f in files where f.relPath.precomposedStringWithCanonicalMapping.utf8.elementsEqual(f.relPath.utf8) == false {
        nonNFC += 1
    }
    print("paths not in NFC form: \(nonNFC)")

    t = DispatchTime.now()
    var light = 0, heavy = 0, curves = 0, stemAudio = 0
    var missing: [String] = []
    var heavyBytes = 0
    for f in files {
        if cache.analysis(for: f, heavy: false) != nil { light += 1 } else { missing.append("analysis: \(f.relPath)") }
        if cache.stemCurves(for: f) != nil { curves += 1 } else { missing.append("stem curves: \(f.relPath)") }
        if cache.stemAudioURLs(f.relPath) != nil { stemAudio += 1 } else { missing.append("stem audio: \(f.relPath)") }
    }
    let lightMs = ms(since: t)
    t = DispatchTime.now()
    for f in files {
        guard let a = cache.analysis(for: f, heavy: true), let h = a.heavy else { continue }
        heavy += 1
        heavyBytes += (h.detail?.length ?? 0) * 4 + (h.overview?.length ?? 0) * 4 + (h.beatMap?.count ?? 0) * 4 + (h.bars?.count ?? 0) * 7
    }
    let heavyMs = ms(since: t)
    print("analysis (light): \(light)/\(files.count) in \(String(format: "%.0f", lightMs)) ms (incl. stem checks)")
    print("analysis (heavy): \(heavy)/\(files.count) in \(String(format: "%.0f", heavyMs)) ms, \(heavyBytes / 1024) KB decoded")
    print("stem curves: \(curves)/\(files.count)   stem audio: \(stemAudio)/\(files.count)")
    print("former keys: \(cache.formerKeys().count)")
    // Orphans: cache files whose track is gone
    let known = Set(files.map(\.hash))
    for sub in ["analysis", "stems"] {
        let dir = cache.pulseDir.appendingPathComponent(sub)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let orphans = names.filter { $0.hasSuffix(".json") && !known.contains(String($0.dropLast(5))) }
        print("orphan \(sub) files: \(orphans.count)")
    }
    for m in missing.prefix(20) { print("  MISSING \(m)") }
    print(missing.isEmpty ? "RESULT: all \(files.count) tracks reuse their cached analysis, stem curves and stem audio" : "RESULT: \(missing.count) problems")
}

// MARK: - calibrate

@MainActor func calibrate() throws {
    let all = flag("--all")
    let storeResults = flag("--store")
    let jobs = Int(option("--jobs") ?? "") ?? 6
    let files = LibraryScanner.scan(root: musicRoot).filter { all || $0.fileExtension == "mp3" }
    print("calibrating \(files.count) files (\(all ? "all formats" : "mp3"), \(jobs) jobs)…")
    let results = Collector<DecoderOffset>()
    let failures = Collector<String>()
    let t = DispatchTime.now()
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = jobs
    let root = musicRoot
    for f in files {
        queue.addOperation {
            do { results.add(try DecoderCalibration.measure(f, root: root)) } catch { failures.add("\(f.relPath): \(error)") }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    let items = results.items.sorted { $0.relPath < $1.relPath }
    print(String(format: "done in %.1f s", ms(since: t) / 1000))
    var histogram: [Int: Int] = [:]
    for r in items { histogram[r.offsetFrames, default: 0] += 1 }
    for (k, v) in histogram.sorted(by: { $0.key < $1.key }) {
        print(String(format: "  offset %+5d frames: %3d files", k, v))
    }
    let unreliable = items.filter { !$0.isReliable }
    print("unreliable: \(unreliable.count)")
    // Length difference once aligned (end padding handled differently by the decoders)
    var tails: [Int: Int] = [:]
    for r in items { tails[r.ffmpegFrames - (r.nativeFrames + r.offsetFrames), default: 0] += 1 }
    print("length difference at the end (ffmpeg − aligned native), frames: " +
          tails.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", "))
    for u in unreliable.prefix(20) {
        print(String(format: "  %@ early %+d (%.3f) late %+d (%.3f)", u.relPath, u.offsetFrames, u.correlation, u.lateOffsetFrames, u.lateCorrelation))
    }
    for f in failures.items { print("  FAILED \(f)") }
    try writeReport(items, name: all ? "decoder-offsets-all.json" : "decoder-offsets.json")
    if storeResults {
        DecoderOffsetStore(cache: cache).store(items)
        print("stored in \(cache.nativeDir.appendingPathComponent("decoder-offsets.json").path)")
    }
}

// MARK: - resample-check

@MainActor func resampleCheck(_ rel: String) throws {
    guard let file = LibraryScanner.scan(root: musicRoot).first(where: { $0.relPath == rel }) else {
        print("not found: \(rel)"); return
    }
    let url = musicRoot.appendingPathComponent(rel)
    var t = DispatchTime.now()
    let native = try AudioDecoder.decode(url)
    let decodeMs = ms(since: t)
    t = DispatchTime.now()
    let at48 = try AudioResampler.resample(native, to: 48000)
    let resampleMs = ms(since: t)
    let ff = try AudioDecoder.decodeWithFFmpeg(url, sampleRate: 48000)
    let offset = try DecoderCalibration.measure(file, root: musicRoot)
    let a = at48.mono()
    let win = 96000
    let start = DecoderCalibration.loudestWindow(ff, from: 48000, to: 40 * 48000, length: win, step: 48000)
    let lag = DecoderCalibration.bestLag(native: a, ffmpeg: ff, windowStart: start, length: win)
    print(String(format: "decode %.0f ms, resample %.0f→48000 %.0f ms (%.1f s of audio)", decodeMs, native.sampleRate, resampleMs, native.duration))
    print("native-rate offset: \(offset.offsetFrames) frames @ \(Int(offset.sampleRate)) Hz")
    print(String(format: "after resampling: native[i%+d] ~ ffmpeg48k[i], corr %.4f (expected %+.1f)", lag.lag, lag.corr, -Double(offset.offsetFrames) * 48000 / offset.sampleRate))
}

// MARK: - engine helpers

struct DeckAudio {
    var original: DecodedAudio
    var stems: StemsBuilder?
    var grid: BeatGrid?
}

@MainActor func loadDeckAudio(_ rel: String, rate: Double) throws -> DeckAudio {
    guard let file = LibraryScanner.scan(root: musicRoot).first(where: { $0.relPath == rel }) else {
        throw AudioDecodeError.ffmpegFailed("not in the library: \(rel)")
    }
    let offsets = DecoderOffsetStore(cache: cache)
    let (original, timing) = try TrackAudioLoader.loadOriginal(file, root: musicRoot, offsets: offsets, rate: rate)
    let t = DispatchTime.now()
    let stems = try cache.stemAudioURLs(rel).flatMap { try TrackAudioLoader.loadStems($0, frames: original.frameCount, rate: rate) }
    print(String(format: "  %@: decode %.0f ms, resample %.0f ms, 4 stems %.0f ms (%.0f s, offset %d)", rel, timing.decodeMs,
                 timing.resampleMs, ms(since: t), original.duration, offsets.offset(for: file) ?? 0))
    let grid = cache.analysis(for: file, heavy: true).map {
        BeatGrid(bpm: $0.light.bpm, beatOffset: $0.light.beatOffset, downbeatIndex: $0.light.downbeatIndex, beatMap: $0.heavy?.beatMap)
    }
    return DeckAudio(original: original, stems: stems, grid: grid)
}

func load(_ engine: DJEngine, deck: DeckID, _ audio: DeckAudio) {
    let token = engine.load(deck, audio: audio.original)
    audio.stems?.attach(to: engine, deck: deck, token: token)
    if let g = audio.grid { engine.setGrid(deck, g) }
    engine.setFader(deck, 1)
}

// MARK: - bench-engine

@MainActor func benchEngine() throws {
    let seconds = Double(option("--seconds") ?? "") ?? 300
    let block = Int32(option("--block") ?? "") ?? 256
    let rate = 48000.0
    let relA = args.first ?? "Disco/ABBA - Dancing Queen.m4a"
    let relB = args.dropFirst().first ?? "Funk & Soul/Earth, Wind & Fire - September.mp3"
    print("loading at \(Int(rate)) Hz:")
    let engine = DJEngine(sampleRate: rate)
    load(engine, deck: .a, try loadDeckAudio(relA, rate: rate))
    load(engine, deck: .b, try loadDeckAudio(relB, rate: rate))

    var outL = [Float](repeating: 0, count: Int(block))
    var outR = [Float](repeating: 0, count: Int(block))
    let blocks = Int(seconds * rate) / Int(block)
    let budgetUs = Double(block) / rate * 1e6

    func run(_ name: String, keylock: Bool, rates: (Double, Double), stems: Bool, automate: Bool, sync: Bool = false) {
        for d in DeckID.allCases {
            engine.setPlaying(d, false)
            engine.seek(d, to: 20)
            engine.setKeyLock(d, keylock)
            engine.setTempo(d, d == .a ? rates.0 : rates.1)
            engine.setStemGains(d, stems ? (d == .a ? [1, 0.5, 1, 0] : [0.3, 1, 0.8, 1]) : [1, 1, 1, 1])
            engine.setSync(d, false)
        }
        for _ in 0..<2 { pulse_engine_render(engine.raw, &outL, &outR, nil, nil, block, 0) }
        if sync { engine.setSync(.b, true) }
        for d in DeckID.allCases { engine.setPlaying(d, true) }
        engine.setCrossfader(0)
        // warm up (first stretcher blocks, page faults)
        for _ in 0..<200 { pulse_engine_render(engine.raw, &outL, &outR, nil, nil, block, 0) }
        var worst = 0.0
        var total = 0.0
        var times = [Double]()
        times.reserveCapacity(blocks)
        for i in 0..<blocks {
            if automate {
                // knobs moving every block: worst case for coefficient updates
                let ph = Float(i % 4000) / 4000
                engine.setEQ(.a, low: -ph, mid: sinf(ph * 6.28) * 0.5, high: ph - 0.5)
                engine.setFilter(.b, sinf(ph * 6.28))
                engine.setStemGains(.b, [1, 1 - ph, ph, 1])
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            pulse_engine_render(engine.raw, &outL, &outR, nil, nil, block, 0)
            let us = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000
            total += us
            worst = max(worst, us)
            times.append(us)
        }
        times.sort()
        let mean = total / Double(blocks)
        print(String(format: "  %-44@ mean %6.1f µs  p99.9 %6.1f µs  max %6.1f µs  of %4.0f µs budget  → %5.2f %% of one core",
                     name as NSString, mean, times[Int(Double(blocks) * 0.999)], worst, budgetUs, mean / budgetUs * 100))
    }

    print("rendering \(Int(seconds)) s per case, \(block)-frame blocks (\(String(format: "%.2f", Double(block) / rate * 1000)) ms):")
    run("rate 1, originals only", keylock: false, rates: (1, 1), stems: false, automate: false)
    run("rate 1.03 / 0.97, resample, stems", keylock: false, rates: (1.03, 0.97), stems: true, automate: false)
    run("rate 1.03 / 0.97, key lock, stems", keylock: true, rates: (1.03, 0.97), stems: true, automate: false)
    run("key lock, stems, all knobs moving", keylock: true, rates: (1.03, 0.97), stems: true, automate: true)
    run("B synced to A, key lock, stems, knobs", keylock: true, rates: (1.03, 1), stems: true, automate: true, sync: true)
}

// MARK: - sync-check

/// Offline, silent: deck B synced to deck A (both live-played: beat maps), key lock on, then the numbers
/// behind "smooth": speed steps from one 5 ms block to the next, key lock switches, beat alignment
@MainActor func syncCheck() throws {
    let rate = 48000.0
    let seconds = Double(option("--seconds") ?? "") ?? 120
    let trace = flag("--trace")
    var relA = args.first, relB = args.dropFirst().first
    if relA == nil || relB == nil {
        // live-played pairs about 2 % apart: the synced deck sits on the key lock threshold (worst case)
        let live = LibraryScanner.scan(root: musicRoot).compactMap { f -> (String, Double)? in
            guard let a = cache.analysis(for: f, heavy: true), (a.heavy?.beatMap?.count ?? 0) > 64 else { return nil }
            return (f.relPath, a.light.bpm)
        }
        print("\(live.count) tracks with a live grid")
        var best: (String, String, Double)?
        for (i, x) in live.enumerated() {
            for y in live[(i + 1)...] {
                let d = abs(x.1 / y.1 - 1)
                if d > 0.016 && d < 0.024 && (best == nil || abs(d - 0.02) < abs(best!.2 - 0.02)) { best = (x.0, y.0, d) }
            }
        }
        guard let best else { print("no live pair 1.6–2.4 % apart"); return }
        relA = best.0
        relB = best.1
    }
    let engine = DJEngine(sampleRate: rate)
    let a = try loadDeckAudio(relA!, rate: rate), b = try loadDeckAudio(relB!, rate: rate)
    load(engine, deck: .a, a)
    load(engine, deck: .b, b)
    guard let ga = a.grid, let gb = b.grid else { print("no grid"); return }
    print(String(format: "A %.2f BPM%@, B %.2f BPM%@: B runs at ×%.4f", ga.bpm ?? 0, ga.beatMap != nil ? " (live)" : "",
                 gb.bpm ?? 0, gb.beatMap != nil ? " (live)" : "", (ga.bpm ?? 1) / (gb.bpm ?? 1)))
    let atA = Double(option("--at-a") ?? "") ?? 30, atB = Double(option("--at-b") ?? "") ?? 30
    for d in DeckID.allCases {
        engine.setKeyLock(d, true)
        engine.seek(d, to: d == .a ? atA : atB)
    }
    var L = [Float](repeating: 0, count: 256), R = L
    func block() { pulse_engine_render(engine.raw, &L, &R, nil, nil, 256, 0) }
    block()
    engine.setPlaying(.a, true)
    for _ in 0..<200 { block() }
    engine.setSync(.b, true)
    engine.setPlaying(.b, true)
    for _ in 0..<Int(3 * rate / 256) { block() }
    var steps: [Double] = [], phases: [Double] = [], constPhases: [Double] = []
    // the tracks' constant grids (bpm + offset): a second view of where the beats are, independent of the maps
    let ca = BeatGrid(bpm: ga.bpm, beatOffset: ga.beatOffset, downbeatIndex: 0), cb = BeatGrid(bpm: gb.bpm, beatOffset: gb.beatOffset, downbeatIndex: 0)
    func cphase(_ sa: PulseDeckStatus, _ sb: PulseDeckStatus) -> Double {
        var d = ((ca.beatPosition(at: sa.position) ?? 0) - (cb.beatPosition(at: sb.position) ?? 0)).truncatingRemainder(dividingBy: 1)
        if d > 0.5 { d -= 1 }
        if d < -0.5 { d += 1 }
        return d * 60 / (ca.bpm ?? 120) * 1000
    }
    var cphase0: Double?
    var last = engine.status(.b).rate, lastStretch = engine.status(.b).stretching, switches = 0
    var minRate = 9.0, maxRate = 0.0
    for _ in 0..<Int(seconds * rate / 256) {
        block()
        let sa = engine.status(.a), sb = engine.status(.b)
        guard sa.playing == 1, sb.playing == 1 else { break }
        steps.append(abs(sb.rate - last))
        last = sb.rate
        minRate = min(minRate, sb.rate)
        maxRate = max(maxRate, sb.rate)
        if sb.stretching != lastStretch { switches += 1 }
        if trace, steps.count % Int(2 * rate / 256) == 0 {
            let la = ga.localBpm(at: sa.position) ?? 0, lb = gb.localBpm(at: sb.position) ?? 0
            var d = ((ga.beatPosition(at: sa.position) ?? 0) - (gb.beatPosition(at: sb.position) ?? 0)).truncatingRemainder(dividingBy: 1)
            if d > 0.5 { d -= 1 }
            if d < -0.5 { d += 1 }
            print(String(format: "  %5.1f s  A %6.1f s %6.2f BPM | B %6.1f s %6.2f BPM ×%.4f → %6.2f | map phase %+5.0f ms, const grids %+5.0f ms", Double(steps.count) * 256 / rate,
                         sa.position, la, sb.position, lb, sb.rate, lb * sb.rate, d * 60 / max(1, la) * 1000, cphase(sa, sb) - (cphase0 ?? 0)))
        }
        lastStretch = sb.stretching
        if let pa = ga.beatPosition(at: sa.position), let pb = gb.beatPosition(at: sb.position) {
            var d = (pa - pb).truncatingRemainder(dividingBy: 1)
            if d > 0.5 { d -= 1 }
            if d < -0.5 { d += 1 }
            phases.append(abs(d) * 60 / (ga.localBpm(at: sa.position) ?? 120) * 1000)
        }
        if cphase0 == nil { cphase0 = cphase(sa, sb) } // the constant grids' own offset at the start
        constPhases.append(abs(cphase(sa, sb) - cphase0!))
    }
    steps.sort()
    phases.sort()
    func pct(_ x: [Double], _ p: Double) -> Double { x.isEmpty ? 0 : x[min(x.count - 1, Int(Double(x.count) * p))] }
    print(String(format: "%.0f s synced: speed ×%.4f…×%.4f; step per 5 ms block: p99 %.4f %%, max %.4f %%; key lock switches %d",
                 Double(steps.count) * 256 / rate, minRate, maxRate, pct(steps, 0.99) * 100, (steps.last ?? 0) * 100, switches))
    constPhases.sort()
    print(String(format: "beats apart: median %.1f ms, p95 %.1f ms, max %.1f ms; on the constant grids: median %.1f ms, p95 %.1f ms, max %.1f ms",
                 pct(phases, 0.5), pct(phases, 0.95), phases.last ?? 0, pct(constPhases, 0.5), pct(constPhases, 0.95), constPhases.last ?? 0))
}

// MARK: - glide-check

/// Offline, silent: a 16-bar transition from A to B (key lock on), then B's glide back to its own tempo:
/// speed steps, key lock switches, B's tempo along the way
@MainActor func glideCheck() throws {
    let rate = 48000.0
    guard args.count >= 2 else { print("usage: pulse-lab glide-check <relPathA> <relPathB>"); return }
    let engine = DJEngine(sampleRate: rate)
    let a = try loadDeckAudio(args[0], rate: rate), b = try loadDeckAudio(args[1], rate: rate)
    load(engine, deck: .a, a)
    load(engine, deck: .b, b)
    guard let ga = a.grid, let gb = b.grid else { print("no grid"); return }
    print(String(format: "A %.2f BPM, B %.2f BPM: B starts at ×%.4f", ga.bpm ?? 0, gb.bpm ?? 0, (ga.bpm ?? 1) / (gb.bpm ?? 1)))
    for d in DeckID.allCases { engine.setKeyLock(d, true) }
    engine.seek(.a, to: 60)
    engine.setCrossfader(-1)
    var L = [Float](repeating: 0, count: 256), R = L
    func block() { pulse_engine_render(engine.raw, &L, &R, nil, nil, 256, 0) }
    block()
    engine.setPlaying(.a, true)
    for _ in 0..<100 { block() }
    let barA = ((ga.beatPosition(at: engine.status(.a).position) ?? 0) - Double(ga.downbeatIndex)) / 4
    engine.startTransition(PulseTransition(style: 0, outgoing: 0, startBarA: (barA + 2).rounded(.up), cueBarB: 8,
                                           lengthBars: 16, swapBars: 12, preBars: 1, useStems: 0, noSync: 0))
    var steps: [Double] = [], switches = 0, lastStretch: Int32 = -1, last = 0.0, t = 0.0, doneAt: Double?
    while t < 200 {
        block()
        t += 256 / rate
        let tx = engine.transitionStatus(), sb = engine.status(.b)
        if tx.state == Int32(PULSE_TX_DONE) && doneAt == nil {
            doneAt = t
            print(String(format: "  %5.1f s  transition done, B at ×%.4f (key lock %@)", t, sb.rate, sb.stretching == 1 ? "on" : "off"))
        }
        guard sb.playing == 1 else { continue }
        if last > 0 { steps.append(abs(sb.rate - last)) }
        last = sb.rate
        if lastStretch >= 0, sb.stretching != lastStretch {
            switches += 1
            print(String(format: "  %5.1f s  key lock %@ at ×%.4f", t, sb.stretching == 1 ? "on" : "off", sb.tempo))
        }
        lastStretch = sb.stretching
        if let d = doneAt, sb.tempo == 1, sb.stretching == 0, t > d + 2 { break }
        if steps.count % Int(10 * rate / 256) == 0 {
            print(String(format: "  %5.1f s  tx %d  B ×%.4f  %@", t, tx.state, sb.rate, sb.stretching == 1 ? "key lock" : "resample"))
        }
    }
    steps.sort()
    print(String(format: "B: step per 5 ms block p99 %.4f %%, max %.4f %%; key lock switches %d; ends at ×%.4f",
                 (steps.isEmpty ? 0 : steps[Int(Double(steps.count) * 0.99)]) * 100, (steps.last ?? 0) * 100, switches, engine.status(.b).tempo))
}

// MARK: - play

@MainActor func play() throws {
    guard args.count >= 2 else { print("usage: pulse-lab play <relPathA> <relPathB> [--seconds S]"); return }
    let seconds = Double(option("--seconds") ?? "") ?? 40
    guard let device = AudioOutput.defaultOutputDevice() else { print("no output device"); return }
    let rate = AudioOutput.nominalSampleRate(device)
    print("output: \(AudioOutput.deviceName(device)) at \(Int(rate)) Hz; loading:")
    let engine = DJEngine(sampleRate: rate)
    load(engine, deck: .a, try loadDeckAudio(args[0], rate: rate))
    load(engine, deck: .b, try loadDeckAudio(args[1], rate: rate))
    let output = AudioOutput(engine: engine, deviceID: device)
    try output.start()
    print(String(format: "buffer %d frames, output latency %.1f ms", output.bufferFrames, output.latency * 1000))
    // A plays; B comes in synced on its drums only, then takes over; A's vocals leave last (a "vocal ride")
    engine.seek(.a, to: 60)
    engine.seek(.b, to: 30)
    engine.setCrossfader(0)
    engine.setStemGains(.b, [0, 0, 0, 0])
    engine.setPlaying(.a, true)
    Thread.sleep(forTimeInterval: 0.2)
    engine.setSync(.b, true)
    engine.setPlaying(.b, true)
    let t0 = Date()
    while Date().timeIntervalSince(t0) < seconds {
        let p = Float(Date().timeIntervalSince(t0) / seconds)
        func ramp(_ a: Float, _ b: Float) -> Float { min(1, max(0, (p - a) / (b - a))) }
        let gB: [Float] = [ramp(0, 0.2), ramp(0.35, 0.45), ramp(0.4, 0.6), ramp(0.6, 0.8)]
        let gA: [Float] = [1 - ramp(0.3, 0.4), 1 - ramp(0.35, 0.45), 1 - ramp(0.4, 0.6), 1 - ramp(0.75, 0.95)]
        engine.setStemGains(.a, gA)
        engine.setStemGains(.b, gB)
        let a = engine.status(.a), b = engine.status(.b), m = engine.masterStatus()
        print(String(format: "\r  A %6.2f s ×%.3f  B %6.2f s ×%.3f %@%@  load %.1f %%", a.position, a.rate, b.position, b.rate,
                     b.synced == 1 ? "SYNC " : "", b.stretching == 1 ? "KEYLOCK" : "", m.load * 100), terminator: "")
        fflush(stdout)
        Thread.sleep(forTimeInterval: 0.05)
    }
    print()
    output.stop()
}

// MARK: - devices

@MainActor func listDevices() {
    let defaultID = AudioDevices.defaultOutputID()
    for d in AudioDevices.outputDevices() {
        let level = AudioDevices.outputLevel(d.id)
        print(String(format: "%@ %-40@ %2d ch  %6.0f Hz  %@  %@%@", d.id == defaultID ? "*" : " ", d.name as NSString, d.outputChannels,
                     d.sampleRate, "\(d.transport)", level.muted ? "MUTED " : "", level.volume.map { String(format: "vol %.0f%%", $0 * 100) } ?? ""))
    }
}

// MARK: - bridge-test

/// Main output on one device, headphones on another, both silent: measures the real clock drift
/// and the bridge's behaviour (fill, correction, dropouts) on this Mac's hardware
@MainActor func bridgeTest() throws {
    let seconds = Int(option("--seconds") ?? "") ?? 30
    let devices = AudioDevices.outputDevices().filter { $0.transport != .virtual }
    guard devices.count >= 2 else { print("needs two output devices"); return }
    let main = devices.first { $0.id == AudioDevices.defaultOutputID() } ?? devices[0]
    guard let hp = devices.first(where: { $0.uid != main.uid }) else { return }
    let engine = DJEngine(sampleRate: main.sampleRate)
    engine.setMaster(0)
    engine.setHeadphones(mix: 0, volume: 0)
    let master = AudioOutput(engine: engine, deviceID: main.id, role: .master(cueChannel: nil))
    try master.start(bufferFrames: 256)
    let cue = AudioOutput(engine: engine, deviceID: hp.id, role: .headphones)
    try cue.start(bufferFrames: 256)
    let target = Int(2 * max(Double(master.bufferFrames), Double(cue.bufferFrames) * engine.sampleRate / cue.streamRate)) + 256
    engine.setCueBridge(deviceRate: cue.streamRate, targetFrames: target)
    print("main: \(main.name) \(Int(main.sampleRate)) Hz, \(master.bufferFrames) fr | headphones: \(hp.name) \(Int(cue.streamRate)) Hz, \(cue.bufferFrames) fr | target fill \(target)")
    for s in 1...seconds {
        Thread.sleep(forTimeInterval: 1)
        let st = engine.cueStatus()
        print(String(format: "  %2d s  fill %6.0f  drift correction %+.4f %%  dropouts %u  overruns %u", s, st.fill, (st.correction - 1) * 100, st.underruns, st.overruns))
    }
    cue.stop()
    master.stop()
}

// MARK: - main

let command = args.isEmpty ? "help" : args.removeFirst()
do {
    switch command {
    case "bridge-test": try bridgeTest()
    case "analyze-golden": try analyzeGolden(args: args, musicRoot: musicRoot, repoRoot: repoRoot)
    case "golden": try goldenCheck(musicRoot: musicRoot, cache: cache, fixture: repoRoot.appendingPathComponent("native/reports/golden-planner.json"))
    case "devices": listDevices()
    case "verify-cache": verifyCache()
    case "calibrate": try calibrate()
    case "resample-check": try resampleCheck(args.first ?? "House/BRG006.1_B.mp3")
    case "bench-engine": try benchEngine()
    case "sync-check": try syncCheck()
    case "glide-check": try glideCheck()
    case "stems-check": try stemsCheck()
    case "plan-compare": try planCompare()
    case "render-set": try renderSet()
    case "play": try play()
    default:
        print("commands: verify-cache | calibrate [--all] [--jobs N] | resample-check <relPath> | bench-engine [--seconds S] [--block N] [relA relB] | play <relA> <relB> [--seconds S]")
    }
} catch {
    print("error: \(error)")
    exit(1)
}
