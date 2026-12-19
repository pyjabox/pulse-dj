import CoreMIDI
import Foundation
import Synchronization

/// Host-clock seconds (the clock of MIDI timestamps)
enum MidiClock {
    private static let secondsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    static func seconds(_ hostTime: UInt64) -> Double { Double(hostTime) * secondsPerTick }
    static var now: Double { seconds(mach_absolute_time()) }
}

/// Messages from CoreMIDI's thread to the main actor: one main-queue hop per batch, never blocking
final class MidiInbox: Sendable {
    struct Item: Sendable {
        var source: Int
        var message: MidiMessage
        var time: Double
    }

    private let state = Mutex<(items: [Item], scheduled: Bool)>(([], false))

    /// Queues messages; true when the caller must schedule a drain
    func post(_ items: [Item]) -> Bool {
        state.withLock { s in
            s.items.append(contentsOf: items)
            defer { s.scheduled = true }
            return !s.scheduled
        }
    }

    func take() -> [Item] {
        state.withLock { s in
            defer { s.items.removeAll(keepingCapacity: true); s.scheduled = false }
            return s.items
        }
    }
}

/// CoreMIDI input from every source, followed as devices come and go (MIDI 1.0 Universal MIDI Packets,
/// parsed on the MIDI thread), plus output to destinations for LED feedback
@MainActor
final class MidiInput {
    struct Endpoint: Hashable, Sendable {
        let id: MIDIUniqueID
        let name: String
    }

    struct Received: Sendable {
        var device: String
        var message: MidiMessage
        /// Host-clock seconds
        var time: Double
    }

    private(set) var sources: [Endpoint] = []
    private(set) var destinations: [Endpoint] = []
    private(set) var error: String?
    /// Incoming messages in arrival order, a batch at a time
    var onReceive: (([Received]) -> Void)?
    /// Sources or destinations changed
    var onChange: (() -> Void)?

    private var client = MIDIClientRef()
    private var inPort = MIDIPortRef()
    private var outPort = MIDIPortRef()
    private var connected: [MIDIUniqueID: (endpoint: MIDIEndpointRef, token: Int)] = [:]
    private var tokenNames: [Int: String] = [:]
    private var nextToken = 1
    private var destinationRefs: [String: MIDIEndpointRef] = [:]
    private var refreshPending = false
    private let inbox = MidiInbox()

    var started: Bool { client != 0 }

    func start() {
        guard client == 0 else { return }
        var c = MIDIClientRef()
        var status = MIDIClientCreateWithBlock("Pulse" as CFString, &c, Self.notifyBlock(self))
        guard status == noErr else { return fail("CoreMIDI client", status) }
        client = c
        var p = MIDIPortRef()
        status = MIDIInputPortCreateWithProtocol(client, "Pulse In" as CFString, ._1_0, &p, Self.receiveBlock(inbox, self))
        guard status == noErr else { return fail("MIDI input port", status) }
        inPort = p
        if MIDIOutputPortCreate(client, "Pulse Out" as CFString, &p) == noErr { outPort = p }
        refresh()
    }

    /// Sends a message to the destination with this name (LED feedback); false when there is none
    @discardableResult
    func send(_ m: MidiMessage, to device: String) -> Bool {
        guard outPort != 0, let dest = destinationRefs[device] else { return false }
        let list = MIDIEventList.Builder(inProtocol: ._1_0, wordSize: MemoryLayout<MIDIEventList>.size / MemoryLayout<UInt32>.size)
        list.append(timestamp: 0, words: [MidiParser.ump(m)])
        return list.withUnsafePointer { MIDISendEventList(outPort, dest, $0) } == noErr
    }

    func hasDestination(_ device: String) -> Bool { destinationRefs[device] != nil }

    /// Connects new sources, drops the ones gone or offline
    func refresh() {
        refreshPending = false
        guard inPort != 0 else { return }
        var list: [Endpoint] = []
        var seen = Set<MIDIUniqueID>()
        for i in 0..<MIDIGetNumberOfSources() {
            let src = MIDIGetSource(i)
            guard src != 0, !Self.offline(src) else { continue }
            let e = Endpoint(id: Self.uniqueID(src), name: Self.name(src))
            guard seen.insert(e.id).inserted else { continue }
            list.append(e)
            if let c = connected[e.id], c.endpoint == src {
                tokenNames[c.token] = e.name
                continue
            }
            if let old = connected[e.id] { MIDIPortDisconnectSource(inPort, old.endpoint) }
            let token = nextToken
            nextToken += 1
            if MIDIPortConnectSource(inPort, src, UnsafeMutableRawPointer(bitPattern: token)) == noErr {
                connected[e.id] = (src, token)
                tokenNames[token] = e.name
            }
        }
        for (id, c) in connected where !seen.contains(id) {
            MIDIPortDisconnectSource(inPort, c.endpoint)
            connected[id] = nil
            tokenNames[c.token] = nil
        }

        var dests: [Endpoint] = []
        destinationRefs.removeAll()
        for i in 0..<MIDIGetNumberOfDestinations() {
            let d = MIDIGetDestination(i)
            guard d != 0, !Self.offline(d) else { continue }
            let e = Endpoint(id: Self.uniqueID(d), name: Self.name(d))
            dests.append(e)
            if destinationRefs[e.name] == nil { destinationRefs[e.name] = d }
        }
        let changed = list != sources || dests != destinations
        sources = list
        destinations = dests
        if changed { onChange?() }
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func drain() {
        let items = inbox.take()
        guard !items.isEmpty else { return }
        let batch = items.compactMap { i in tokenNames[i.source].map { Received(device: $0, message: i.message, time: i.time) } }
        if !batch.isEmpty { onReceive?(batch) }
    }

    private func fail(_ what: String, _ status: OSStatus) {
        error = "\(what) failed (\(status))"
    }

    // MARK: CoreMIDI callbacks (built outside the main actor: they run on CoreMIDI's threads)

    private nonisolated static func notifyBlock(_ input: MidiInput) -> MIDINotifyBlock {
        { [weak input] note in
            switch note.pointee.messageID {
            case .msgSetupChanged, .msgObjectAdded, .msgObjectRemoved, .msgPropertyChanged:
                DispatchQueue.main.async { MainActor.assumeIsolated { input?.scheduleRefresh() } }
            default: break
            }
        }
    }

    private nonisolated static func receiveBlock(_ inbox: MidiInbox, _ input: MidiInput) -> MIDIReceiveBlock {
        { [weak input] list, refCon in
            let source = Int(bitPattern: refCon)
            var items: [MidiInbox.Item] = []
            for packet in list.unsafeSequence() {
                let stamp = packet.pointee.timeStamp
                let time = MidiClock.seconds(stamp == 0 ? mach_absolute_time() : stamp)
                let words = packet.words()
                var i = words.startIndex
                while i < words.endIndex {
                    if let m = MidiParser.parse(ump: words[i]) { items.append(.init(source: source, message: m, time: time)) }
                    i += MidiParser.wordCount(words[i])
                }
            }
            guard !items.isEmpty, inbox.post(items) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { input?.drain() } }
        }
    }

    // MARK: properties

    private static func name(_ e: MIDIEndpointRef) -> String {
        string(e, kMIDIPropertyDisplayName) ?? string(e, kMIDIPropertyName) ?? "MIDI \(uniqueID(e))"
    }

    private static func string(_ obj: MIDIObjectRef, _ property: CFString) -> String? {
        var s: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(obj, property, &s) == noErr, let v = s?.takeRetainedValue() else { return nil }
        return v as String
    }

    private static func uniqueID(_ obj: MIDIObjectRef) -> MIDIUniqueID {
        var id: MIDIUniqueID = 0
        MIDIObjectGetIntegerProperty(obj, kMIDIPropertyUniqueID, &id)
        return id
    }

    private static func offline(_ obj: MIDIObjectRef) -> Bool {
        var v: Int32 = 0
        return MIDIObjectGetIntegerProperty(obj, kMIDIPropertyOffline, &v) == noErr && v != 0
    }
}
