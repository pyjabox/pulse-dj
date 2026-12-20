import Foundation
import PulseAudio
import PulseCore
import PulseDSP

/// render-set <set.json> [--out <file.mp3>]: a set replayed offline by the engine — the same tracks, grids, stems,
/// levels and transition programs as when it was played — encoded to MP3 (320 kbps) with chapters, plus a
/// tracklist (.txt, .cue). Silent: nothing goes to the audio outputs.
///
/// The set file: { "title", "first": relPath, "firstDeck": 0|1, "firstPosition": s or null (its cue point),
///   "faders": [deck 1, deck 2], "keyLock", "curve", "transitions": [{ from, to, style, startBarA, cueBarB,
///   lengthBars, swapBars, sync }], "endPosition": s on the last track, or null if it played to its end }
struct SetScript: Decodable {
    struct Transition: Decodable {
        var from: String
        var to: String
        var style: String
        var startBarA: Int
        var cueBarB: Int
        var lengthBars: Int
        var swapBars: Int
        var sync: Bool
    }

    var title: String
    var first: String
    var firstDeck: Int
    var firstPosition: Double?
    var faders: [Double]
    var keyLock: Bool
    var curve: String?
    var transitions: [Transition]
    /// Where the last track was stopped (nil: it played to its end)
    var endPosition: Double?
}

@MainActor func renderSet() throws {
    guard let path = args.first else { print("usage: pulse-lab render-set <set.json> [--out file.mp3]"); return }
    let script = try JSONDecoder().decode(SetScript.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    let rate = 48000.0, blockFrames = 256
    let out = URL(fileURLWithPath: option("--out") ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Music/Pulse Recordings/\(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent).mp3").path)
    try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
    let files = Dictionary(LibraryScanner.scan(root: musicRoot).map { ($0.relPath, $0) }, uniquingKeysWith: { a, _ in a })
    let meta = (try? JSONSerialization.jsonObject(with: Data(contentsOf: cache.nativeDir.appendingPathComponent("metadata.json")))) as? [String: [String: Any]] ?? [:]
    func name(_ rel: String) -> (artist: String, title: String) {
        let m = files[rel].flatMap { meta[$0.cacheKey] }
        return ((m?["artist"] as? String) ?? "", (m?["title"] as? String) ?? URL(fileURLWithPath: rel).deletingPathExtension().lastPathComponent)
    }

    let engine = DJEngine(sampleRate: rate)
    engine.setCrossfaderCurve(script.curve == "linear" ? .linear : script.curve == "cut" ? .cut : .smooth)
    engine.setMaster(1)
    var grids: [DeckID: BeatGrid] = [:], hasStems: [DeckID: Bool] = [:]

    /// A track on a deck as the app sets it up: grid, stems, the analysis' loudness match, fader, key lock, tempo 1
    func put(_ rel: String, on deck: DeckID) throws {
        guard let file = files[rel], let a = cache.analysis(for: file, heavy: false) else { throw AudioDecodeError.ffmpegFailed("no analysis: \(rel)") }
        let audio = try loadDeckAudio(rel, rate: rate)
        load(engine, deck: deck, audio)
        let gain = (min(12, max(-10, min(-17 - a.light.loudnessDb, 5 - a.light.peakDb))) * 10).rounded() / 10
        engine.setTrim(deck, Float(0.72 * pow(10, gain / 20))) // the app's channel headroom × auto gain
        engine.setFader(deck, Float(script.faders[deck.rawValue]))
        engine.setEQ(deck, low: 0, mid: 0, high: 0)
        engine.setFilter(deck, 0)
        engine.setKeyLock(deck, script.keyLock)
        engine.setTempo(deck, 1)
        grids[deck] = audio.grid
        hasStems[deck] = audio.stems != nil
        print(String(format: "  deck %d: %@ — %@ (gain %+.1f dB%@)", deck.rawValue + 1, name(rel).artist, name(rel).title, gain,
                     audio.stems == nil ? ", no stems" : ""))
    }

    // the encoder reads the mix as it is rendered
    signal(SIGPIPE, SIG_IGN)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-set-\(UUID().uuidString).mp3")
    let enc = Process()
    enc.executableURL = URL(fileURLWithPath: FFmpeg.path)
    // a look-ahead limiter at -1 dBFS for the file: the engine's (no look-ahead) lets the sharpest transients of a
    // stem transition (both decks at full level) through by a few dB; it touches only those (no auto level, its
    // delay compensated so the chapters stay in place)
    enc.arguments = ["-v", "error", "-nostdin", "-f", "f32le", "-ar", "48000", "-ac", "2", "-i", "pipe:0",
                     "-af", "alimiter=limit=0.891:attack=2:release=60:level=false:latency=true",
                     "-c:a", "libmp3lame", "-b:a", "320k", tmp.path]
    let pipe = Pipe()
    enc.standardInput = pipe
    try enc.run()
    let sink = pipe.fileHandleForWriting

    var L = [Float](repeating: 0, count: blockFrames), R = L
    var chunk = [Float]()
    chunk.reserveCapacity(Int(rate) * 2)
    var frames = 0, peak: Float = 0
    func block() {
        pulse_engine_render(engine.raw, &L, &R, nil, nil, Int32(blockFrames), 0)
        for i in 0..<blockFrames {
            chunk.append(L[i])
            chunk.append(R[i])
            peak = max(peak, abs(L[i]), abs(R[i]))
        }
        frames += blockFrames
        if chunk.count >= Int(rate) * 2 { flush() }
    }
    func flush() {
        chunk.withUnsafeBufferPointer { sink.write(Data(buffer: $0)) }
        chunk.removeAll(keepingCapacity: true)
    }
    var seconds: Double { Double(frames) / rate }

    // the first track, from its cue point (where the deck sat when play was pressed)
    var onAir = DeckID(rawValue: script.firstDeck) ?? .a
    try put(script.first, on: onAir)
    let start = script.firstPosition ?? grids[onAir]?.firstDownbeat(atOrAfter: 0).flatMap { $0 < 30 ? $0 : nil } ?? 0
    engine.seek(onAir, to: start)
    engine.setCrossfader(onAir == .a ? -1 : 1)
    block()
    engine.setPlaying(onAir, true)
    var chapters: [(seconds: Double, rel: String)] = [(0, script.first)]
    print(String(format: "start: %@ from %.2f s", name(script.first).title, start))

    for (n, t) in script.transitions.enumerated() {
        let incoming = onAir.other
        try put(t.to, on: incoming)
        guard let style = TransitionStyle(rawValue: t.style), let gB = grids[incoming] else { throw AudioDecodeError.ffmpegFailed("bad transition \(n + 1)") }
        let firstBarB = Int((((gB.beatPosition(at: 0) ?? 0) - Double(gB.downbeatIndex)) / 4).rounded(.up))
        let pre = t.sync ? Double(min(1, max(0, t.cueBarB - firstBarB))) : 0
        let stems = style.isStem && hasStems[onAir] == true && hasStems[incoming] == true
        engine.startTransition(PulseTransition(style: style.engineCode, outgoing: Int32(onAir.rawValue), startBarA: Double(t.startBarA),
                                               cueBarB: Double(t.cueBarB), lengthBars: Double(t.lengthBars), swapBars: Double(t.swapBars),
                                               preBars: pre, useStems: stems ? 1 : 0, noSync: t.sync ? 0 : 1))
        block()
        let serial = engine.transitionStatus().serial
        var swapped = false, began: Double?
        let limit = seconds + 20 * 60
        while seconds < limit {
            block()
            let st = engine.transitionStatus()
            guard st.serial == serial else { continue }
            if st.state == Int32(PULSE_TX_RUNNING), began == nil { began = seconds }
            if !swapped, st.state == Int32(PULSE_TX_RUNNING) || st.state == Int32(PULSE_TX_DONE), st.bars >= Double(t.swapBars) {
                swapped = true
                chapters.append((seconds, t.to))
            }
            if st.state == Int32(PULSE_TX_DONE) { break }
            if st.state == Int32(PULSE_TX_CANCELLED) {
                print("transition \(n + 1) was cancelled by the engine (reason \(st.endReason)): stopping")
                flush()
                try? sink.close()
                enc.waitUntilExit()
                return
            }
        }
        onAir = incoming
        let s = engine.status(onAir)
        print(String(format: "%2d. %@ %@ → %@: in at %@, swap at %@, done at %@ (deck %d at %.1f s, ×%.4f)", n + 1, style.label,
                     t.sync ? "synced" : "own tempo", name(t.to).title, fmt(began ?? 0), fmt(chapters.last?.seconds ?? 0), fmt(seconds),
                     onAir.rawValue + 1, s.position, s.rate))
    }

    // where the set stopped (or the last track's end)
    while engine.status(onAir).position < (script.endPosition ?? .infinity) && engine.status(onAir).playing == 1 { block() }
    engine.setPlaying(onAir, false)
    for _ in 0..<Int(0.5 * rate) / blockFrames { block() }
    flush()
    try sink.close()
    enc.waitUntilExit()
    guard enc.terminationStatus == 0 else { print("the MP3 encoder failed (\(enc.terminationStatus))"); return }

    // chapters and tags (a copy, no re-encoding), then the tracklist
    let total = seconds
    var ff = ";FFMETADATA1\ntitle=\(script.title)\nartist=Pulse\ngenre=DJ Mix\ncomment=Replayed by Pulse from the set's log\n"
    for (i, c) in chapters.enumerated() {
        let end = i + 1 < chapters.count ? chapters[i + 1].seconds : total
        let nm = name(c.rel)
        ff += "\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(Int(c.seconds * 1000))\nEND=\(Int(end * 1000))\ntitle=\(nm.artist) – \(nm.title)\n"
    }
    let metaFile = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-set-meta.txt")
    try ff.write(to: metaFile, atomically: true, encoding: .utf8)
    try? FileManager.default.removeItem(at: out)
    let tag = Process()
    tag.executableURL = URL(fileURLWithPath: FFmpeg.path)
    tag.arguments = ["-v", "error", "-nostdin", "-i", tmp.path, "-i", metaFile.path, "-map", "0:a", "-map_metadata", "1", "-map_chapters", "1",
                     "-c", "copy", "-id3v2_version", "3", out.path]
    try tag.run()
    tag.waitUntilExit()
    try? FileManager.default.removeItem(at: tmp)
    try? FileManager.default.removeItem(at: metaFile)

    var txt = "\(script.title)\n\n"
    var cue = "PERFORMER \"Pulse\"\nTITLE \"\(script.title)\"\nFILE \"\(out.lastPathComponent)\" MP3\n"
    for (i, c) in chapters.enumerated() {
        let nm = name(c.rel)
        txt += "\(fmt(c.seconds))  \(nm.artist) – \(nm.title)\n"
        let f = Int((c.seconds * 75).rounded())
        cue += String(format: "  TRACK %02d AUDIO\n    TITLE \"%@\"\n    PERFORMER \"%@\"\n    INDEX 01 %02d:%02d:%02d\n", i + 1, nm.title, nm.artist,
                      f / 75 / 60, f / 75 % 60, f % 75)
    }
    try txt.write(to: out.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
    try cue.write(to: out.deletingPathExtension().appendingPathExtension("cue"), atomically: true, encoding: .utf8)
    print(String(format: "wrote %@ (%@, peak %.2f dBFS) + .txt + .cue", out.path, fmt(total), 20 * log10(max(1e-9, Double(peak)))))
}

private func fmt(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }
