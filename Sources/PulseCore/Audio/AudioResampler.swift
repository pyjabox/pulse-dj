import AVFoundation
import Foundation

public enum AudioResampler {
    /// Offline high-quality sample-rate conversion of a whole file's PCM (done once at load time).
    public static func resample(_ audio: DecodedAudio, to rate: Double) throws -> DecodedAudio {
        if audio.sampleRate == rate { return audio }
        let nch = AVAudioChannelCount(audio.channels.count)
        guard let inFmt = AVAudioFormat(standardFormatWithSampleRate: audio.sampleRate, channels: nch),
              let outFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: nch),
              let conv = AVAudioConverter(from: inFmt, to: outFmt),
              let input = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(audio.frameCount))
        else { throw AudioDecodeError.ffmpegFailed("converter setup") }
        // "Normal" at max quality: ~0.1 s for a 4-minute track ("Mastering" takes ~2 s for no audible gain)
        conv.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        conv.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
        conv.primeMethod = .normal
        input.frameLength = AVAudioFrameCount(audio.frameCount)
        for c in 0..<Int(nch) {
            audio.channels[c].withUnsafeBufferPointer {
                input.floatChannelData![c].update(from: $0.baseAddress!, count: audio.frameCount)
            }
        }
        let expected = Int((Double(audio.frameCount) * rate / audio.sampleRate).rounded())
        let chunk: AVAudioFrameCount = 1 << 16
        guard let output = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: chunk) else {
            throw AudioDecodeError.ffmpegFailed("converter output")
        }
        var channels = [[Float]](repeating: [], count: Int(nch))
        for c in 0..<Int(nch) { channels[c].reserveCapacity(expected + Int(chunk)) }
        nonisolated(unsafe) var fed = false
        while true {
            var error: NSError?
            output.frameLength = 0
            let status = conv.convert(to: output, error: &error) { _, outStatus in
                if fed {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                fed = true
                outStatus.pointee = .haveData
                return input
            }
            if status == .error { throw AudioDecodeError.ffmpegFailed(error?.localizedDescription ?? "convert") }
            let n = Int(output.frameLength)
            for c in 0..<Int(nch) {
                channels[c].append(contentsOf: UnsafeBufferPointer(start: output.floatChannelData![c], count: n))
            }
            if status == .endOfStream || status == .inputRanDry || n == 0 { break }
        }
        for c in 0..<Int(nch) where channels[c].count > expected { channels[c].removeLast(channels[c].count - expected) }
        return DecodedAudio(sampleRate: rate, channels: channels)
    }
}
