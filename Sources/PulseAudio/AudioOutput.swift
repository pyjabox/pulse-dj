import AudioToolbox
import CoreAudio
import Foundation
import PulseDSP

/// Plays engine output on a Core Audio device (AUHAL, no AVAudioEngine graph in between).
///
/// - `.master(cueChannel:)`: the master on a stereo pair; optionally the headphone cue on another pair of
///   the same device (one callback, sample-aligned: the usual DJ audio interface set-up).
/// - `.headphones`: the cue on another device, drained from the engine's drift-compensating bridge.
public final class AudioOutput: @unchecked Sendable {
    public enum Role: Sendable, Equatable {
        case master(cueChannel: Int?)
        case headphones
    }

    public enum OutputError: Error, CustomStringConvertible {
        case noDevice
        case osStatus(String, OSStatus)
        public var description: String {
            switch self {
            case .noDevice: "no audio output device"
            case .osStatus(let what, let s): "\(what) failed (\(s))"
            }
        }
    }

    public let engine: DJEngine
    public let deviceID: AudioDeviceID
    public let role: Role
    /// First channel (0-based) of the stereo pair this output plays on
    public let channel: Int
    /// Output latency after the render timestamp (device + safety offset + stream), seconds
    public private(set) var latency: Double = 0
    public private(set) var bufferFrames: UInt32 = 0
    /// Rate of the stream handed to the device
    public private(set) var streamRate: Double = 0
    private var unit: AudioUnit?

    public init(engine: DJEngine, deviceID: AudioDeviceID, role: Role = .master(cueChannel: nil), channel: Int = 0) {
        self.engine = engine
        self.deviceID = deviceID
        self.role = role
        self.channel = channel
    }

    deinit { stop() }

    // MARK: device helpers

    public static func defaultOutputDevice() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return st == noErr && id != 0 ? id : nil
    }

    public static func nominalSampleRate(_ device: AudioDeviceID) -> Double {
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &rate) == noErr && rate > 0 ? rate : 48000
    }

    public static func deviceName(_ device: AudioDeviceID) -> String {
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &name) == noErr, let n = name else { return "Output" }
        return n.takeRetainedValue() as String
    }

    static func uint32(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> UInt32 {
        var v = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &v) == noErr ? v : 0
    }

    /// Device latency + safety offset + first output stream's latency, in frames
    static func outputLatencyFrames(_ device: AudioDeviceID) -> UInt32 {
        var total = uint32(device, kAudioDevicePropertyLatency, scope: kAudioObjectPropertyScopeOutput)
        total += uint32(device, kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        if AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size >= UInt32(MemoryLayout<AudioStreamID>.size) {
            var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &streams) == noErr, let s = streams.first {
                total += uint32(s, kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal)
            }
        }
        return total
    }

    // MARK: start / stop

    /// Starts rendering. `bufferFrames`: requested IO buffer (256 = 5.3 ms at 48 kHz).
    public func start(bufferFrames requested: UInt32 = 256) throws {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw OutputError.noDevice }
        var au: AudioUnit?
        try check(AudioComponentInstanceNew(comp, &au), "AudioComponentInstanceNew")
        guard let au else { throw OutputError.noDevice }
        do {
            try configure(au, requested)
        } catch {
            AudioComponentInstanceDispose(au)
            throw error
        }
        unit = au
        let deviceRate = Self.nominalSampleRate(deviceID)
        latency = Double(Self.outputLatencyFrames(deviceID)) / deviceRate
    }

    private func configure(_ au: AudioUnit, _ requested: UInt32) throws {
        var dev = deviceID
        try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev,
                                       UInt32(MemoryLayout<AudioDeviceID>.size)), "set device")

        var frames = requested
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(deviceID, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
        bufferFrames = Self.uint32(deviceID, kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal)

        // The master is rendered at the engine rate (AUHAL converts if the device runs at another rate);
        // the headphone bridge resamples itself, so that stream runs at the device's own rate.
        let clientChannels: UInt32
        switch role {
        case .master(let cue): clientChannels = cue == nil ? 2 : 4
        case .headphones: clientChannels = 2
        }
        streamRate = role == .headphones ? Self.nominalSampleRate(deviceID) : engine.sampleRate
        var fmt = AudioStreamBasicDescription(
            mSampleRate: streamRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: clientChannels, mBitsPerChannel: 32, mReserved: 0)
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt,
                                       UInt32(MemoryLayout<AudioStreamBasicDescription>.size)), "stream format")

        // Channel map: device channel → client channel (-1 = silent)
        let deviceChannels = AudioDevices.outputChannelCount(deviceID)
        if deviceChannels > 2 || channel != 0 {
            var map = [Int32](repeating: -1, count: max(deviceChannels, channel + 2))
            map[channel] = 0
            map[channel + 1] = 1
            if case .master(let cue?) = role, cue + 1 < map.count {
                map[cue] = 2
                map[cue + 1] = 3
            }
            try check(AudioUnitSetProperty(au, kAudioOutputUnitProperty_ChannelMap, kAudioUnitScope_Output, 0, &map,
                                           UInt32(map.count * MemoryLayout<Int32>.size)), "channel map")
        }

        var maxFrames: UInt32 = 8192
        AudioUnitSetProperty(au, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames,
                             UInt32(MemoryLayout<UInt32>.size))

        // The engine pointer itself is the callback context: no Swift object is touched on the audio thread
        let proc: AURenderCallback
        switch role {
        case .master(let cue): proc = cue == nil ? masterCallback : masterWithCueCallback
        case .headphones: proc = headphonesCallback
        }
        var cb = AURenderCallbackStruct(inputProc: proc, inputProcRefCon: UnsafeMutableRawPointer(engine.raw))
        try check(AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb,
                                       UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "render callback")
        try check(AudioUnitInitialize(au), "AudioUnitInitialize")
        try check(AudioOutputUnitStart(au), "AudioOutputUnitStart")
    }

    public func stop() {
        guard let au = unit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        unit = nil
    }

    private func check(_ st: OSStatus, _ what: String) throws {
        if st != noErr { throw OutputError.osStatus(what, st) }
    }
}

private func masterCallback(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ timeStamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                            _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let ioData else { return noErr }
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    guard abl.count >= 2, let l = abl[0].mData, let r = abl[1].mData else { return noErr }
    pulse_engine_render(OpaquePointer(refCon), l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self),
                        nil, nil, Int32(frames), timeStamp.pointee.mHostTime)
    return noErr
}

private func masterWithCueCallback(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                   _ timeStamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                                   _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let ioData else { return noErr }
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    guard abl.count >= 4, let l = abl[0].mData, let r = abl[1].mData, let cl = abl[2].mData, let cr = abl[3].mData else { return noErr }
    pulse_engine_render(OpaquePointer(refCon), l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self),
                        cl.assumingMemoryBound(to: Float.self), cr.assumingMemoryBound(to: Float.self), Int32(frames),
                        timeStamp.pointee.mHostTime)
    return noErr
}

private func headphonesCallback(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                _ timeStamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                                _ ioData: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    guard let ioData else { return noErr }
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    guard abl.count >= 2, let l = abl[0].mData, let r = abl[1].mData else { return noErr }
    pulse_engine_render_cue(OpaquePointer(refCon), l.assumingMemoryBound(to: Float.self), r.assumingMemoryBound(to: Float.self), Int32(frames))
    return noErr
}
