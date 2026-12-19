import CoreAudio
import Foundation
import Observation
import PulseAudio
import PulseDSP

/// Where the headphone cue goes
enum CueRoute: Codable, Hashable {
    case off
    /// Another stereo pair of the main device (DJ audio interfaces): sample-aligned with the master
    case mainDevice(channel: Int)
    /// Another device (USB / Bluetooth headphones…): through the drift-compensating bridge
    case device(uid: String, channel: Int)
}

/// Audio outputs: main device + headphone cue, remembered by device UID, re-applied when devices come and go
@MainActor
@Observable
final class AudioRouter {
    let engine: DJEngine

    // settings (UserDefaults)
    private(set) var masterUID: String?
    private(set) var masterChannel = 0
    private(set) var cueRoute: CueRoute = .off
    private(set) var bufferSetting: UInt32 = 256
    private(set) var practiceMode = false

    // state
    private(set) var devices: [AudioDeviceInfo] = []
    private(set) var masterDevice: AudioDeviceInfo?
    private(set) var cueDevice: AudioDeviceInfo?
    private(set) var cueChannelInUse = 0
    private(set) var cueActive = false
    private(set) var cueBridged = false
    private(set) var masterLatency: Double = 0
    private(set) var cueLatency: Double = 0
    private(set) var bufferFrames: UInt32 = 0
    private(set) var masterRateNote: String?
    private(set) var masterError: String? { didSet { if let e = masterError, e != oldValue { Activity.log("AUDIO", "main output: \(e)") } } }
    private(set) var cueError: String? { didSet { if let e = cueError, e != oldValue { Activity.log("AUDIO", "headphones: \(e)") } } }
    private(set) var notice: String? { didSet { if let n = notice, n != oldValue { Activity.log("AUDIO", n) } } }
    @ObservationIgnored private var loggedRouting = ""
    private(set) var silentDevices: [AudioDeviceInfo] = []

    @ObservationIgnored private var master: AudioOutput?
    @ObservationIgnored private var cue: AudioOutput?
    @ObservationIgnored private var masterConfig: MasterConfig?
    @ObservationIgnored private var cueConfig: CueConfig?
    @ObservationIgnored private var watcher: AudioDeviceWatcher?
    @ObservationIgnored private var levelTimer: Timer?

    /// What the running outputs were started with: only a change restarts them (plugging headphones in
    /// during a set must not interrupt the room)
    private struct MasterConfig: Equatable {
        var device: AudioDeviceID, channel: Int, inlineCue: Int?, buffer: UInt32
    }

    private struct CueConfig: Equatable {
        var device: AudioDeviceID, channel: Int, buffer: UInt32
    }

    private enum Key {
        static let masterUID = "audio.masterUID", masterName = "audio.masterName", masterChannel = "audio.masterChannel"
        static let cue = "audio.cueRoute", cueName = "audio.cueName", buffer = "audio.buffer", practice = "audio.practice"
    }

    init(engine: DJEngine) {
        self.engine = engine
        let d = UserDefaults.standard
        masterUID = d.string(forKey: Key.masterUID)
        masterChannel = d.integer(forKey: Key.masterChannel)
        if let data = d.data(forKey: Key.cue), let r = try? JSONDecoder().decode(CueRoute.self, from: data) { cueRoute = r }
        if d.object(forKey: Key.buffer) != nil { bufferSetting = UInt32(d.integer(forKey: Key.buffer)) }
        practiceMode = d.bool(forKey: Key.practice)
    }

    /// The device the engine should run at (sample rate chosen at launch)
    static func preferredMasterDevice() -> AudioDeviceInfo? {
        let devices = AudioDevices.outputDevices()
        if let uid = UserDefaults.standard.string(forKey: Key.masterUID), let d = devices.first(where: { $0.uid == uid }) { return d }
        let id = AudioDevices.defaultOutputID()
        return devices.first { $0.id == id }
    }

    func start() {
        watcher = AudioDeviceWatcher { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }
        }
        levelTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkLevels() }
        }
        apply()
    }

    func stop() {
        levelTimer?.invalidate()
        watcher = nil
        cue?.stop()
        master?.stop()
        engine.setCueBridge(deviceRate: nil)
    }

    // MARK: settings

    func selectMaster(uid: String?, channel: Int = 0) {
        masterUID = uid
        masterChannel = channel
        let d = UserDefaults.standard
        d.set(uid, forKey: Key.masterUID)
        d.set(devices.first { $0.uid == uid }?.name, forKey: Key.masterName)
        d.set(channel, forKey: Key.masterChannel)
        apply()
    }

    func selectCue(_ route: CueRoute) {
        cueRoute = route
        let d = UserDefaults.standard
        d.set(try? JSONEncoder().encode(route), forKey: Key.cue)
        if case .device(let uid, _) = route { d.set(devices.first { $0.uid == uid }?.name, forKey: Key.cueName) }
        apply()
    }

    func setBuffer(_ frames: UInt32) {
        bufferSetting = frames
        UserDefaults.standard.set(Int(frames), forKey: Key.buffer)
        apply()
    }

    func setPracticeMode(_ on: Bool) {
        practiceMode = on
        UserDefaults.standard.set(on, forKey: Key.practice)
        applyPractice()
    }

    func unmute(_ device: AudioDeviceInfo) {
        AudioDevices.unmute(device.id)
        checkLevels()
    }

    // MARK: applying

    /// What the settings resolve to with the devices connected now
    private func desired(_ devices: [AudioDeviceInfo]) -> (master: AudioDeviceInfo?, cue: AudioDeviceInfo?) {
        let defaultID = AudioDevices.defaultOutputID()
        let m = masterUID.flatMap { uid in devices.first { $0.uid == uid } } ?? devices.first { $0.id == defaultID }
        var c: AudioDeviceInfo?
        if case .device(let uid, _) = cueRoute { c = devices.first { $0.uid == uid } }
        return (m, c)
    }

    private func devicesChanged() {
        apply()
    }

    func apply() {
        devices = AudioDevices.outputDevices()
        notice = nil
        cueError = nil
        let want = desired(devices)

        // main output
        if masterUID != nil, devices.first(where: { $0.uid == masterUID }) == nil {
            let name = UserDefaults.standard.string(forKey: Key.masterName) ?? "The chosen output"
            notice = "\(name) is not connected — playing on \(want.master?.name ?? "nothing")"
        }
        guard let dev = want.master else {
            stopCue()
            master?.stop()
            master = nil
            masterConfig = nil
            masterDevice = nil
            masterError = "No audio output device"
            return
        }
        let ch = dev.channelPairs.contains(masterChannel) ? masterChannel : 0
        var inlineCue: Int?
        switch cueRoute {
        case .mainDevice(let c) where c != ch && dev.channelPairs.contains(c): inlineCue = c
        case .device(let uid, let c) where uid == dev.uid && c != ch && dev.channelPairs.contains(c): inlineCue = c
        default: break
        }
        let config = MasterConfig(device: dev.id, channel: ch, inlineCue: inlineCue, buffer: bufferSetting)
        if config != masterConfig || master == nil {
            if inlineCue != nil { stopCue() }
            master?.stop()
            master = nil
            let native = AudioDevices.setSampleRate(dev.id, engine.sampleRate)
            masterRateNote = native ? nil : String(format: "device at %.1f kHz: converted", AudioOutput.nominalSampleRate(dev.id) / 1000)
            let out = AudioOutput(engine: engine, deviceID: dev.id, role: .master(cueChannel: inlineCue), channel: ch)
            do {
                try out.start(bufferFrames: bufferSetting)
                master = out
                masterConfig = config
                masterError = nil
                masterLatency = out.latency
                bufferFrames = out.bufferFrames
            } catch {
                masterConfig = nil
                masterError = "\(error)"
            }
            masterDevice = dev
        }

        // headphones
        if let c = inlineCue {
            stopCue()
            cueActive = master != nil
            cueBridged = false
            cueDevice = dev
            cueChannelInUse = c
            cueLatency = masterLatency
        } else if case .device(let uid, let c) = cueRoute, uid != dev.uid {
            if let cd = want.cue {
                applyBridgedCue(cd, channel: cd.channelPairs.contains(c) ? c : 0)
            } else {
                stopCue()
                let name = UserDefaults.standard.string(forKey: Key.cueName) ?? "The headphone output"
                cueError = "\(name) is not connected"
            }
        } else {
            stopCue()
            if case .mainDevice = cueRoute { cueError = "\(dev.name) has no second stereo pair" }
        }
        applyPractice()
        checkLevels()
        let routing = "main output \(master != nil ? masterDevice?.name ?? "?" : "none")"
            + (master != nil ? String(format: " (%.0f Hz, %d frames)", engine.sampleRate, bufferFrames) : "")
            + " · headphones \(cueActive ? (cueDevice?.name ?? "?") + (cueBridged ? " (other device)" : " (same device)") : "off")"
        if routing != loggedRouting {
            loggedRouting = routing
            Activity.log("AUDIO", routing)
        }
    }

    /// Headphones on another device (restarted only if that device / pair / buffer changed)
    private func applyBridgedCue(_ cd: AudioDeviceInfo, channel: Int) {
        let config = CueConfig(device: cd.id, channel: channel, buffer: bufferSetting)
        guard config != cueConfig || cue == nil else { return }
        stopCue()
        let co = AudioOutput(engine: engine, deviceID: cd.id, role: .headphones, channel: channel)
        do {
            try co.start(bufferFrames: bufferSetting) // silent until the bridge exists
            // steady fill: twice the larger IO buffer (in engine frames) + margin
            let cueBufEngine = Double(co.bufferFrames) * engine.sampleRate / co.streamRate
            let target = Int(2 * max(Double(bufferFrames), cueBufEngine)) + 256
            engine.setCueBridge(deviceRate: co.streamRate, targetFrames: target)
            cue = co
            cueConfig = config
            cueDevice = cd
            cueChannelInUse = co.channel
            cueActive = true
            cueBridged = true
            cueLatency = Double(target) / engine.sampleRate + co.latency + Double(co.bufferFrames) / co.streamRate
        } catch {
            cueError = "\(cd.name): \(error)"
        }
    }

    private func stopCue() {
        cue?.stop()
        cue = nil
        cueConfig = nil
        engine.setCueBridge(deviceRate: nil)
        cueActive = false
        cueBridged = false
        cueDevice = nil
    }

    private func applyPractice() {
        engine.setCueToMaster(!cueActive && practiceMode ? 0.45 : 0)
    }

    private func checkLevels() {
        let chosen = [masterDevice, cueDevice].compactMap { $0 }
        var seen = Set<String>()
        let silent = chosen.filter { seen.insert($0.uid).inserted && AudioDevices.outputLevel($0.id).silent }
        if silent != silentDevices { silentDevices = silent }
    }

    // MARK: labels

    static func pairName(_ channel: Int) -> String { "channels \(channel + 1)–\(channel + 2)" }

    var masterSummary: String {
        guard let d = masterDevice else { return "No output" }
        return d.outputChannels > 2 ? "\(d.name) (\(Self.pairName(masterChannel)))" : d.name
    }

    var cueSummary: String? {
        guard cueActive, let d = cueDevice else { return nil }
        return d.uid == masterDevice?.uid ? "\(Self.pairName(cueChannelInUse))" : d.name
    }
}
