import CoreAudio
import Foundation

/// An audio output device as macOS sees it
public struct AudioDeviceInfo: Identifiable, Hashable, Sendable {
    public enum Transport: Sendable {
        case builtIn, usb, bluetooth, hdmi, displayPort, airPlay, thunderbolt, aggregate, virtual, other
    }

    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let outputChannels: Int
    public let sampleRate: Double
    public let transport: Transport

    public var isBluetooth: Bool { transport == .bluetooth }

    /// Stereo pairs this device offers: [0, 2, 4…] (first channel index of each pair)
    public var channelPairs: [Int] { stride(from: 0, to: max(0, outputChannels - 1), by: 2).map { $0 } }
}

public enum AudioDevices {
    private static func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: element)
    }

    private static func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ addr: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var a = addr
        guard AudioObjectHasProperty(id, &a) else { return nil }
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = address(sel)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &cf) == noErr, let v = cf else { return nil }
        return v.takeRetainedValue() as String
    }

    static func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func transport(_ id: AudioDeviceID) -> AudioDeviceInfo.Transport {
        switch get(id, address(kAudioDevicePropertyTransportType), UInt32(0)) ?? 0 {
        case kAudioDeviceTransportTypeBuiltIn: .builtIn
        case kAudioDeviceTransportTypeUSB: .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: .bluetooth
        case kAudioDeviceTransportTypeHDMI: .hdmi
        case kAudioDeviceTransportTypeDisplayPort: .displayPort
        case kAudioDeviceTransportTypeAirPlay: .airPlay
        case kAudioDeviceTransportTypeThunderbolt: .thunderbolt
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: .aggregate
        case kAudioDeviceTransportTypeVirtual: .virtual
        default: .other
        }
    }

    public static func outputDevices() -> [AudioDeviceInfo] {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            let ch = outputChannelCount(id)
            guard ch > 0, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
            return AudioDeviceInfo(id: id, uid: uid, name: string(id, kAudioObjectPropertyName) ?? "Output", outputChannels: ch,
                                   sampleRate: AudioOutput.nominalSampleRate(id), transport: transport(id))
        }
    }

    public static func defaultOutputID() -> AudioDeviceID? { AudioOutput.defaultOutputDevice() }

    /// Asks the device to run at `rate` if it supports it (no conversion then); true if it does now
    @discardableResult
    public static func setSampleRate(_ id: AudioDeviceID, _ rate: Double) -> Bool {
        if AudioOutput.nominalSampleRate(id) == rate { return true }
        var a = address(kAudioDevicePropertyAvailableNominalSampleRates)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr else { return false }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: Int(size) / MemoryLayout<AudioValueRange>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ranges) == noErr,
              ranges.contains(where: { rate >= $0.mMinimum && rate <= $0.mMaximum }) else { return false }
        var r = Float64(rate)
        var sa = address(kAudioDevicePropertyNominalSampleRate)
        guard AudioObjectSetPropertyData(id, &sa, 0, nil, UInt32(MemoryLayout<Float64>.size), &r) == noErr else { return false }
        for _ in 0..<50 where AudioOutput.nominalSampleRate(id) != rate { usleep(10_000) } // the change is asynchronous
        return AudioOutput.nominalSampleRate(id) == rate
    }

    // MARK: macOS mute / volume (a non-default Bluetooth headset can sit muted at 0 %)

    public struct OutputLevel: Sendable, Equatable {
        public var muted: Bool
        public var volume: Float?
        public var silent: Bool { muted || (volume ?? 1) < 0.05 }
    }

    public static func outputLevel(_ id: AudioDeviceID) -> OutputLevel {
        var muted = false
        for el: UInt32 in [0, 1, 2] {
            if let m = get(id, address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, el), UInt32(0)), m != 0 { muted = true }
        }
        var vols: [Float32] = []
        if let v = get(id, address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, 0), Float32(0)) {
            vols.append(v)
        } else {
            for el: UInt32 in [1, 2] {
                if let v = get(id, address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el), Float32(0)) { vols.append(v) }
            }
        }
        return OutputLevel(muted: muted, volume: vols.isEmpty ? nil : vols.reduce(0, +) / Float32(vols.count))
    }

    /// Unmutes the device's output and raises a near-zero volume to 50 % (same fix as the web app's helper)
    public static func unmute(_ id: AudioDeviceID) {
        for el: UInt32 in [0, 1, 2] {
            var m = address(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput, el)
            if AudioObjectHasProperty(id, &m) {
                var zero: UInt32 = 0
                AudioObjectSetPropertyData(id, &m, 0, nil, UInt32(MemoryLayout<UInt32>.size), &zero)
            }
            var v = address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el)
            if AudioObjectHasProperty(id, &v), let cur = get(id, v, Float32(0)), cur < 0.3 {
                var half: Float32 = 0.5
                AudioObjectSetPropertyData(id, &v, 0, nil, UInt32(MemoryLayout<Float32>.size), &half)
            }
        }
    }
}

/// Calls `onChange` (main queue) when outputs appear / disappear or macOS changes its default output
public final class AudioDeviceWatcher: @unchecked Sendable {
    private var addresses: [AudioObjectPropertyAddress] = []
    private let block: AudioObjectPropertyListenerBlock

    public init(onChange: @escaping @Sendable () -> Void) {
        block = { _, _ in onChange() }
        for sel in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main, block)
            addresses.append(a)
        }
    }

    deinit {
        for var a in addresses {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, DispatchQueue.main, block)
        }
    }
}
