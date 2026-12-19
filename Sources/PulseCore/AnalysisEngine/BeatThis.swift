import Foundation
import PulseORT

// Beat This! (Foscarin, Schlüter & Widmer, ISMIR 2024, checkpoint `final0`, MIT) without Node: port of
// web/scripts/beat-this/dsp.js (log-mel features, peak picking; from @jgorset/beat-this, MIT) and the chunked
// inference of web/scripts/beat-this/tracker.mjs, on ONNX Runtime's C API (PulseORT).

public enum NativeAnalysisError: Error, CustomStringConvertible {
    case onnxRuntime(String)
    case decode(String)
    case tool(String)

    public var description: String {
        switch self {
        case .onnxRuntime(let m): "ONNX Runtime: \(m)"
        case .decode(let m): "decode: \(m)"
        case .tool(let m): m
        }
    }
}

/// An ONNX Runtime CPU session (the library is loaded once per process from `dylib`)
public final class OnnxSession: @unchecked Sendable {
    private let session: OpaquePointer

    public init(model: String, dylib: String, threads: Int = 0) throws {
        var err = [CChar](repeating: 0, count: 1024)
        if pulse_ort_load(dylib, &err, err.count) != 0 { throw NativeAnalysisError.onnxRuntime(Self.message(err)) }
        guard let s = pulse_ort_session_create(model, Int32(threads), &err, err.count) else {
            throw NativeAnalysisError.onnxRuntime(Self.message(err))
        }
        session = s
    }

    deinit { pulse_ort_session_release(session) }

    private static func message(_ buf: [CChar]) -> String {
        String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The loaded runtime's version
    public static var runtimeVersion: String? { pulse_ort_version().map { String(cString: $0) } }

    /// Runs the model on one float32 input; returns the named outputs (`capacity` values at most each)
    public func run(input name: String, _ data: [Float], shape: [Int64], outputs: [String], capacity: Int) throws -> [[Float]] {
        let buffers = outputs.map { _ in UnsafeMutablePointer<Float>.allocate(capacity: capacity) }
        let names = outputs.map { UnsafePointer<CChar>(strdup($0)) }
        defer {
            buffers.forEach { $0.deallocate() }
            names.forEach { free(UnsafeMutablePointer(mutating: $0)) }
        }
        var counts = [Int](repeating: 0, count: outputs.count)
        var err = [CChar](repeating: 0, count: 1024)
        let caps = [Int](repeating: capacity, count: outputs.count)
        let outPtrs: [UnsafeMutablePointer<Float>?] = buffers
        let namePtrs: [UnsafePointer<CChar>?] = names
        let rc = pulse_ort_run(session, name, data, shape, shape.count, namePtrs, outputs.count, outPtrs, caps, &counts, &err, err.count)
        if rc != 0 { throw NativeAnalysisError.onnxRuntime(Self.message(err)) }
        return buffers.indices.map { Array(UnsafeBufferPointer(start: buffers[$0], count: Swift.min(counts[$0], capacity))) }
    }
}

public final class BeatThisTracker: @unchecked Sendable {
    public static let sampleRate = 22050.0
    static let hopSize = 441
    static let bands = 128
    static let fftSize = 1024
    static let chunk = 1500
    static let border = 6

    private let session: OnnxSession
    /// Model windows run at the same time (each with the session's intra-op threads)
    let parallelWindows: Int

    /// Fastest on an M4 Pro: 4 windows at a time with 2 threads each (the scores are identical for any setting)
    public static let defaultParallelWindows = Swift.max(1, Swift.min(4, ProcessInfo.processInfo.activeProcessorCount / 3))

    /// `model`: web/models/beat-this.onnx; `ortDylib`: libonnxruntime (1.31.x); `threads`: intra-op threads per
    /// window (0 = ONNX Runtime's default, all cores); `parallelWindows`: 30-s model windows run at the same time
    public init(model: String, ortDylib: String, threads: Int = 2, parallelWindows: Int = BeatThisTracker.defaultParallelWindows) throws {
        session = try OnnxSession(model: model, dylib: ortDylib, threads: threads)
        self.parallelWindows = Swift.max(1, parallelWindows)
    }

    /// Beats and downbeats (seconds) of mono PCM sampled at 22,050 Hz (tracker.mjs `track`)
    public func track(_ pcm: [Float]) throws -> ReferenceBeats {
        let frames = pcm.count / Self.hopSize + 1
        let feats = Self.extractFeatures(pcm)
        let (beat, downbeat) = try logits(feats, frames: frames)
        return Self.postprocess(beat: beat, downbeat: downbeat)
    }

    /// Model scores per frame (chunks of 1500 frames with 6-frame borders, like tracker.mjs)
    func logits(_ feats: [Float], frames: Int) throws -> (beat: [Float], downbeat: [Float]) {
        let chunk = Self.chunk, border = Self.border, bands = Self.bands
        var starts: [Int] = []
        var s = -border
        while s < frames - border {
            starts.append(s)
            s += chunk - 2 * border
        }
        if frames > chunk - 2 * border { starts[starts.count - 1] = frames - (chunk - border) }

        // The frames each window writes depend only on the window order: fixed before running them concurrently
        struct Job { var start: Int, first: Int, stop: Int, left: Int, count: Int, writeFrom: Int }
        var jobList: [Job] = []
        var writtenUntil = 0
        for start in starts {
            let first = Swift.max(0, start)
            let stop = Swift.min(start + chunk, frames)
            let left = Swift.max(0, -start)
            let right = Swift.max(0, Swift.min(border, start + chunk - frames))
            let count = stop - first + left + right
            jobList.append(Job(start: start, first: first, stop: stop, left: left, count: count, writeFrom: Swift.max(border, writtenUntil - start)))
            writtenUntil = Swift.max(writtenUntil, start + count - border)
        }

        let jobs = jobList
        let beat = Box<[Float]>(), downbeat = Box<[Float]>()
        beat.value = [Float](repeating: -1000, count: frames)
        downbeat.value = [Float](repeating: -1000, count: frames)
        let failure = Box<Error>()
        let lock = NSLock()
        let session = self.session
        let lanes = Swift.min(parallelWindows, jobs.count)
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
          for j in stride(from: lane, to: jobs.count, by: lanes) {
            let job = jobs[j]
            var window = [Float](repeating: 0, count: job.count * bands)
            if job.stop > job.first {
                for i in 0..<((job.stop - job.first) * bands) { window[job.left * bands + i] = feats[job.first * bands + i] }
            }
            do {
                let out = try session.run(input: "spect", window, shape: [1, Int64(job.count), Int64(bands)], outputs: ["beat", "downbeat"],
                                          capacity: job.count)
                lock.withLock {
                    if job.writeFrom < job.count - border {
                        for i in job.writeFrom..<(job.count - border) {
                            beat.value![job.start + i] = out[0][i]
                            downbeat.value![job.start + i] = out[1][i]
                        }
                    }
                }
            } catch {
                lock.withLock { failure.value = error }
            }
          }
        }
        if let e = failure.value { throw e }
        return (beat.value!, downbeat.value!)
    }

    // MARK: dsp.js

    private static let window: [Double] = BeatThisConstants.windowBits.map { Double(Float(bitPattern: $0)) }
    private static let filterBins: [[Int]] = BeatThisConstants.filters.map { $0.map(\.bin) }
    private static let filterWeights: [[Double]] = BeatThisConstants.filters.map { $0.map { Double(bitPattern: $0.weightBits) } }
    private static let fft = RealFFT4(size: fftSize)

    /// Reference log-mel features (frames × 128, float32) of mono 22,050 Hz PCM
    public static func extractFeatures(_ pcm: [Float]) -> [Float] {
        let total = pcm.count
        let count = total / hopSize + 1
        if total == 0 { return [Float](repeating: 0, count: count * bands) }
        let half = fftSize >> 1
        let bins = half + 1
        let invSqrtFFT = 1000 / Double(fftSize).squareRoot()
        let maxReflectBase = 2 * total - 2
        let output = UnsafeMutableBufferPointer<Float>.allocate(capacity: count * bands)
        defer { output.deallocate() }
        let out = SharedPointer(output.baseAddress!)
        let chunks = Swift.max(1, Swift.min(16, count / 256))
        let window = self.window, filterBins = self.filterBins, filterWeights = self.filterWeights, fft = self.fft
        pcm.withUnsafeBufferPointer { pcmBuf in
            let x = SharedPointer(pcmBuf.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                let samples = UnsafeMutablePointer<Double>.allocate(capacity: fftSize)
                let spectrum = UnsafeMutablePointer<Double>.allocate(capacity: fftSize * 2)
                var magnitudes = [Float](repeating: 0, count: bins)
                defer {
                    samples.deallocate()
                    spectrum.deallocate()
                }
                for frame in (c * count / chunks)..<((c + 1) * count / chunks) {
                    let frameStart = frame * hopSize - half
                    let frameEnd = frameStart + fftSize
                    if frameStart >= 0 && frameEnd <= total {
                        for i in 0..<fftSize { samples[i] = Double(x[frameStart + i]) * window[i] }
                    } else {
                        for i in 0..<fftSize {
                            var index = frameStart + i
                            if index < 0 { index = -index }
                            if index >= total { index = maxReflectBase - index }
                            samples[i] = index >= 0 && index < total ? Double(x[index]) * window[i] : 0
                        }
                    }
                    fft.realTransform(spectrum, samples)
                    for bin in 0..<bins {
                        let re = spectrum[bin << 1], im = spectrum[(bin << 1) + 1]
                        magnitudes[bin] = Float((re * re + im * im).squareRoot())
                    }
                    let base = frame * bands
                    for band in 0..<bands {
                        var value = 0.0
                        let fb = filterBins[band], fw = filterWeights[band]
                        for p in 0..<fb.count { value += Double(magnitudes[fb[p]]) * fw[p] }
                        out[base + band] = Float(JS.log1p(value * invSqrtFFT))
                    }
                }
            }
        }
        return Array(output)
    }

    /// Positive seven-frame local maxima, with the upstream plateau deduplication
    static func peakTimes(_ logits: [Float]) -> [Double] {
        let n = logits.count
        var peaks: [Int] = []
        for i in 0..<n {
            let v = logits[i]
            if v <= 0 { continue }
            let lo = i > 3 ? i - 3 : 0
            let hi = i + 3 < n ? i + 3 : n - 1
            var maximum = true
            for j in lo...hi where logits[j] > v {
                maximum = false
                break
            }
            if maximum { peaks.append(i) }
        }
        var result: [Double] = []
        var i = 0
        while i < peaks.count {
            var j = i + 1
            var sum = Double(peaks[i]), mean = Double(peaks[i])
            while j < peaks.count && Double(peaks[j]) - mean <= 1 {
                sum += Double(peaks[j])
                mean += (Double(peaks[j]) - mean) / Double(j - i + 1)
                j += 1
            }
            result.append(sum / Double(j - i) / 50)
            i = j
        }
        return result
    }

    /// Beat and downbeat times in seconds; downbeats snap to the nearest beat
    public static func postprocess(beat: [Float], downbeat: [Float]) -> ReferenceBeats {
        let beats = peakTimes(beat), downbeats = peakTimes(downbeat)
        if beats.isEmpty || downbeats.isEmpty { return ReferenceBeats(beats: beats, downbeats: downbeats) }
        var snapped: [Double] = []
        let n = beats.count
        var cursor = 0
        for time in downbeats {
            while cursor + 1 < n && abs(beats[cursor + 1] - time) < abs(beats[cursor] - time) { cursor += 1 }
            let best = beats[cursor]
            if snapped.isEmpty || snapped[snapped.count - 1] != best { snapped.append(best) }
        }
        return ReferenceBeats(beats: beats, downbeats: snapped)
    }
}
