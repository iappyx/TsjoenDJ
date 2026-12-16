import CoreMIDI
import Foundation

/// Talks to every MIDI controller on this Mac: messages in, lights out. Controllers that are
/// plugged in later are picked up by themselves.
@MainActor
final class MIDIHub {
    struct Device: Equatable, Identifiable {
        var id: MIDIUniqueID
        var name: String
    }

    private var client = MIDIClientRef()
    private var input = MIDIPortRef()
    private var output = MIDIPortRef()
    private var connected: Set<MIDIUniqueID> = []
    /// What the app hears, on the main thread.
    var onMessage: ((MIDIMessage) -> Void)?
    var onDevices: (([Device]) -> Void)?
    private(set) var devices: [Device] = []

    init() {
        MIDIHub.shared = self
        connect(tries: 60)
    }

    /// Sets up the app's MIDI ports. macOS's MIDI service can refuse for a moment, for example just
    /// after it started; then it tries again each second, so a controller still works.
    private func connect(tries: Int) {
        let status = MIDIClientCreateWithBlock("Tsjoen DJ" as CFString, &client, Self.notified)
        guard status == noErr else {
            client = MIDIClientRef()
            guard tries > 1 else { return }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.connect(tries: tries - 1)
            }
            return
        }
        MIDIInputPortCreateWithProtocol(client, "Tsjoen DJ in" as CFString, ._1_0, &input, Self.received)
        MIDIOutputPortCreate(client, "Tsjoen DJ out" as CFString, &output)
        refresh()
    }

    /// Runs on a CoreMIDI thread: sources came or went.
    nonisolated private static func notified(_ notification: UnsafePointer<MIDINotification>) {
        if notification.pointee.messageID == .msgSetupChanged {
            DispatchQueue.main.async { MainActor.assumeIsolated { MIDIHub.shared?.refresh() } }
        }
    }

    /// Runs on CoreMIDI's receiving thread; hands the messages to the main thread.
    nonisolated private static func received(_ list: UnsafePointer<MIDIEventList>, _ source: UnsafeMutableRawPointer?) {
        let device = source.map { Int32(truncatingIfNeeded: Int(bitPattern: $0)) } ?? 0
        let messages = read(list)
        guard !messages.isEmpty else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let hub = MIDIHub.shared, let name = hub.devices.first(where: { $0.id == device })?.name else { return }
                for (channel, kind, number, value) in messages {
                    hub.onMessage?(MIDIMessage(device: name, channel: channel, kind: kind, number: number, value: value))
                }
            }
        }
    }

    /// The one hub, for CoreMIDI's callbacks.
    private(set) static var shared: MIDIHub?

    /// Connects to sources that are new and forgets ones that left.
    func refresh() {
        guard input != 0 else { return }
        var now: [Device] = []
        for i in 0..<MIDIGetNumberOfSources() {
            let source = MIDIGetSource(i)
            var id = MIDIUniqueID()
            MIDIObjectGetIntegerProperty(source, kMIDIPropertyUniqueID, &id)
            now.append(Device(id: id, name: Self.name(of: source)))
            if !connected.contains(id) {
                MIDIPortConnectSource(input, source, UnsafeMutableRawPointer(bitPattern: Int(id)))
                connected.insert(id)
            }
        }
        connected.formIntersection(now.map(\.id))
        if now != devices {
            devices = now
            onDevices?(now)
        }
    }

    /// Lights a button on a controller, or turns it off.
    func light(_ device: String, _ control: Control, _ on: Bool) {
        guard let destination = destination(for: device) else { return }
        let value: UInt8 = on ? 127 : 0
        let word: UInt32 = switch control.kind {
        case .note: MIDI1UPNoteOn(0, control.channel, control.number, value)
        case .control: MIDI1UPControlChange(0, control.channel, control.number, value)
        case .pitchBend: 0
        }
        guard word != 0 else { return }
        var list = MIDIEventList()
        let packet = MIDIEventListInit(&list, ._1_0)
        var w = word
        MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, 0, 1, &w)
        MIDISendEventList(output, destination, &list)
    }

    /// MIDI outputs of this Mac, by name: where a MIDI clock can go.
    func outputNames() -> [String] {
        (0..<MIDIGetNumberOfDestinations()).map { Self.name(of: MIDIGetDestination($0)) }
    }

    /// Sends MIDI 1.0 system real-time bytes (clock, start, stop) at `time` (host time; 0 for now)
    /// to the outputs named, or to every output with `nil`.
    func sendRealTime(_ bytes: [UInt8], at time: MIDITimeStamp, to names: Set<String>?) {
        var list = MIDIEventList()
        var packet = MIDIEventListInit(&list, ._1_0)
        for byte in bytes {
            var word = UInt32(0x1000_0000) | UInt32(byte) << 16
            packet = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, time, 1, &word)
        }
        for i in 0..<MIDIGetNumberOfDestinations() {
            let d = MIDIGetDestination(i)
            if names?.contains(Self.name(of: d)) ?? true { MIDISendEventList(output, d, &list) }
        }
    }

    /// The output that belongs to a controller: in the same entity, or else with the same name.
    private func destination(for device: String) -> MIDIEndpointRef? {
        for i in 0..<MIDIGetNumberOfDestinations() {
            let d = MIDIGetDestination(i)
            if Self.name(of: d) == device { return d }
        }
        return nil
    }

    private static func name(of endpoint: MIDIEndpointRef) -> String {
        var name: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(endpoint, kMIDIPropertyDisplayName, &name)
        return (name?.takeRetainedValue() as String?) ?? "MIDI controller"
    }

    /// MIDI 1.0 channel messages from a list of universal packets.
    nonisolated private static func read(_ list: UnsafePointer<MIDIEventList>) -> [(UInt8, MIDIMessage.Kind, UInt8, UInt16)] {
        var out: [(UInt8, MIDIMessage.Kind, UInt8, UInt16)] = []
        for packet in list.unsafeSequence() {
            let words = MIDIEventPacket.WordCollection(packet)
            for word in words where word >> 28 == 0x2 {
                let status = UInt8(word >> 16 & 0xF0)
                let channel = UInt8(word >> 16 & 0x0F)
                let a = UInt8(word >> 8 & 0x7F)
                let b = UInt8(word & 0x7F)
                switch status {
                case 0x90: out.append((channel, .note, a, UInt16(b)))
                case 0x80: out.append((channel, .note, a, 0))
                case 0xB0: out.append((channel, .control, a, UInt16(b)))
                case 0xE0: out.append((channel, .pitchBend, 0, UInt16(b) << 7 | UInt16(a)))
                default: break
                }
            }
        }
        return out
    }
}
