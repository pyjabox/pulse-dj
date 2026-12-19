import Foundation
import PulseAudio
import PulseCore
import PulseDSP

/// The planned transition rendered offline for the headphones (the web app's "preview in headphones"): a
/// private engine plays the same tracks with the same grids, gains and tempo through the same transition
/// program, from 4 bars before its start to 4 bars after its end.
struct TransitionPreview: Sendable {
    var left: [Float]
    var right: [Float]
    /// Outgoing track time at the clip's start, its speed, its grid: clip seconds → bars from the start
    var startTimeA: Double
    var rateA: Double
    var gridA: BeatGrid
    var startBarA: Int

    static let preBars = 4
    static let postBars = 4

    /// Bars relative to the transition start at `seconds` into the clip
    func bars(at seconds: Double) -> Double? {
        guard let b = gridA.beatPosition(at: startTimeA + seconds * rateA) else { return nil }
        return (b - Double(gridA.downbeatIndex)) / 4 - Double(startBarA)
    }

    struct DeckSetup: Sendable {
        var file: LibraryFile
        var grid: BeatGrid
        var keyLock: Bool
        var trim: Float
        var fader: Float
        var tempo: Double
    }

    enum PreviewError: Error, CustomStringConvertible {
        case noGrid
        case tooLong

        var description: String {
            switch self {
            case .noGrid: "a beat grid is missing"
            case .tooLong: "the transition is too long to preview"
            }
        }
    }

    @MainActor
    static func render(app: AppModel, recipe r: TransitionRecipe, outgoing o: DeckModel, incoming i: DeckModel,
                       useStems: Bool) async throws -> TransitionPreview {
        guard let ot = o.track, let it = i.track, let og = o.grid, let ig = i.grid, let B = i.mixTrack else { throw PreviewError.noGrid }
        let A = DeckSetup(file: ot.file, grid: og, keyLock: o.keyLock, trim: o.trimLevel, fader: Float(o.volume), tempo: o.tempoRate)
        let Bs = DeckSetup(file: it.file, grid: ig, keyLock: i.keyLock, trim: i.trimLevel, fader: Float(i.volume), tempo: 1)
        let firstBarB = B.barAt(0).map { Int($0.rounded(.up)) } ?? 0
        let pre = r.sync ? Double(min(1, max(0, r.cueBarB - firstBarB))) : 0
        let style = r.style.engineCode, curve = app.curve
        let rate = app.engine.sampleRate, root = app.musicRoot, offsets = app.offsets, cache = app.cache
        return try await Task.detached(priority: .userInitiated) {
            let engine = DJEngine(sampleRate: rate)
            for (deck, s) in [(DeckID.a, A), (DeckID.b, Bs)] {
                let (audio, _) = try TrackAudioLoader.loadOriginal(s.file, root: root, offsets: offsets, rate: rate)
                let token = engine.load(deck, audio: audio)
                if useStems, let urls = cache.stemAudioURLs(s.file.relPath) {
                    try TrackAudioLoader.loadStems(urls, frames: audio.frameCount, rate: rate)?.attach(to: engine, deck: deck, token: token)
                }
                engine.setGrid(deck, s.grid)
                engine.setKeyLock(deck, s.keyLock)
                engine.setTrim(deck, s.trim)
                engine.setFader(deck, s.fader)
                engine.setTempo(deck, s.tempo)
            }
            engine.setCrossfaderCurve(curve)
            engine.setCrossfader(-1)
            engine.setMaster(1)
            func timeA(_ bar: Int) -> Double? { A.grid.time(atBeat: Double(bar * 4 + A.grid.downbeatIndex)) }
            guard let t0 = timeA(r.startBarA - preBars), let t1 = timeA(r.startBarA + r.lengthBars + postBars) else { throw PreviewError.noGrid }
            let start = max(0, t0)
            let frames = Int((t1 - start) / max(0.25, A.tempo) * rate)
            guard frames > 0, frames < Int(rate * 300) else { throw PreviewError.tooLong }
            engine.seek(.a, to: start)
            engine.startTransition(PulseTransition(style: style, outgoing: 0, startBarA: Double(r.startBarA), cueBarB: Double(r.cueBarB),
                                                   lengthBars: Double(r.lengthBars), swapBars: Double(r.swapBars), preBars: pre,
                                                   useStems: useStems ? 1 : 0, noSync: r.engineNoSync))
            var block = [Float](repeating: 0, count: 256), blockR = block
            pulse_engine_render(engine.raw, &block, &blockR, nil, nil, 256, 0) // settings land
            engine.setPlaying(.a, true)
            var left: [Float] = [], right: [Float] = []
            left.reserveCapacity(frames + 256)
            right.reserveCapacity(frames + 256)
            while left.count < frames {
                try Task.checkCancellation()
                pulse_engine_render(engine.raw, &block, &blockR, nil, nil, 256, 0)
                left += block
                right += blockR
            }
            // short fades at both ends
            let fade = min(frames / 4, Int(rate * 0.25))
            for k in 0..<fade {
                let g = Float(k) / Float(fade)
                left[k] *= g
                right[k] *= g
                left[frames - 1 - k] *= g
                right[frames - 1 - k] *= g
            }
            return TransitionPreview(left: Array(left.prefix(frames)), right: Array(right.prefix(frames)), startTimeA: start,
                                     rateA: A.tempo, gridA: A.grid, startBarA: r.startBarA)
        }.value
    }
}
