import Foundation
import PulseCore

/// Decodes a track for a deck: Core Audio decode → shift onto ffmpeg's timeline → resample to the engine rate.
public enum TrackAudioLoader {
    public struct Timing: Sendable {
        public var decodeMs: Double = 0
        public var resampleMs: Double = 0
    }

    public static func loadOriginal(_ file: LibraryFile, root: URL, offsets: DecoderOffsetStore, rate: Double) throws -> (DecodedAudio, Timing) {
        var timing = Timing()
        var t = DispatchTime.now()
        var audio = try AudioDecoder.decode(root.appendingPathComponent(file.relPath))
        timing.decodeMs = elapsedMs(t)
        // measured against ffmpeg's timeline; without ffmpeg (or if measuring fails) the track plays from its own
        let offset = (try? offsets.offsetMeasuringIfNeeded(file, root: root)) ?? 0
        audio = audio.shifted(byFrames: offset)
        t = DispatchTime.now()
        audio = try AudioResampler.resample(audio, to: rate)
        timing.resampleMs = elapsedMs(t)
        return (audio, timing)
    }

    /// Decodes the 4 stems in parallel straight into an engine stems object. Returns nil if any is missing.
    public static func loadStems(_ urls: [String: URL], frames: Int, rate: Double) throws -> StemsBuilder? {
        let names = StemCurves.stemNames
        guard names.allSatisfy({ urls[$0] != nil }) else { return nil }
        let builder = StemsBuilder(frames: frames)
        let errors = ErrorBox()
        DispatchQueue.concurrentPerform(iterations: names.count) { i in
            do {
                let stem = try AudioResampler.resample(AudioDecoder.decode(urls[names[i]]!), to: rate)
                builder.set(i, stem) // each stem goes to its own buffer: safe in parallel
            } catch {
                errors.set(error)
            }
        }
        if let e = errors.error { throw e }
        return builder
    }

    static func elapsedMs(_ t: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1e6 }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var error: Error?
    func set(_ e: Error) { lock.withLock { error = error ?? e } }
}
