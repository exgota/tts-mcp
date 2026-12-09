import AgentHooks
import CoreAudio
import Darwin
import Foundation

/// Reads what the silence guards need, only when an alert is about to play. Each read is a few
/// Core Audio property queries or one small file, well under a millisecond once Core Audio is up.
enum ListeningProbe {
    /// The parts of the context that the enabled guards need. The client's Focus reading comes
    /// first: under launchd the daemon itself is usually refused the file.
    static func context(for settings: NotificationSettings, reportedFocus: Bool?) -> ListeningContext {
        var context = ListeningContext()
        if settings.respectFocus { context.focusActive = reportedFocus ?? FocusState.isActive() }
        if settings.microphoneGuard { context.microphoneUsers = microphoneUsers() }
        let microphoneCounts = !SilenceGuards.countedMicrophoneUsers(
            context.microphoneUsers, exemptions: settings.microphoneGuardExemptions).isEmpty
        if settings.headphonesOnly || microphoneCounts { context.headphones = outputIsHeadphones() }
        return context
    }

    /// Core Audio's first process list takes tens of milliseconds; the daemon pays it at start.
    static func warmUp() {
        _ = objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        _ = inputDeviceIsRunning()
        _ = outputIsHeadphones()
    }

    static func snapshot(reportedFocus: Bool?) -> ListeningSnapshot {
        let focus = reportedFocus ?? FocusState.isActive()
        return ListeningSnapshot(
            focus: focus.map { $0 ? "on" : "off" } ?? "unknown", microphoneInUseBy: microphoneUsers(),
            headphones: outputIsHeadphones())
    }

    /// Apps recording from any input device, by bundle identifier, else process name. Core Audio has
    /// listed audio clients and what each is doing since macOS 14.2; this asks whether a client is
    /// recording, so music on a headset that also has a microphone does not count. Asking every client
    /// takes about 2 ms, so it is done only when a device with inputs is running at all (0.04 ms).
    static func microphoneUsers() -> [String] {
        guard inputDeviceIsRunning() else { return [] }
        var users: [String] = []
        for process in objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            guard number(process, kAudioProcessPropertyIsRunningInput) == 1 else { continue }
            var identifier = pid_t(0)
            guard read(process, kAudioProcessPropertyPID, &identifier), identifier != getpid() else { continue }
            let name = string(process, kAudioProcessPropertyBundleID).flatMap { $0.isEmpty ? nil : $0 }
                ?? processName(identifier) ?? "process \(identifier)"
            if !users.contains(name) { users.append(name) }
        }
        return users
    }

    /// Whether any device with input streams is running for some process. A device runs for output
    /// too, so this is only the necessary condition for a recording.
    private static func inputDeviceIsRunning() -> Bool {
        objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).contains { device in
            var property = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
            var size = UInt32(0)
            guard AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr, size > 0 else { return false }
            return (number(device, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0) != 0
        }
    }

    /// Bluetooth devices, and the built-in output while it plays to the headphone jack. Everything
    /// else (built-in speakers, USB, HDMI, AirPlay) counts as speakers; a Bluetooth speaker cannot be
    /// told from headphones. Nil when there is no default output.
    static func outputIsHeadphones() -> Bool? {
        var device = AudioDeviceID(0)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &device),
              device != 0
        else { return nil }
        switch number(device, kAudioDevicePropertyTransportType) {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return true
        case kAudioDeviceTransportTypeBuiltIn:
            // The jack's data source is 'hdpn'; the internal speakers' is 'ispk'.
            return number(device, kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput) == 0x6864_706E
        default:
            return false
        }
    }

    private static func address(
        _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<Value: BitwiseCopyable>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout Value,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> Bool {
        var property = address(selector, scope)
        var size = UInt32(MemoryLayout<Value>.size)
        return AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr
    }

    private static func number(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var value = UInt32(0)
        return read(object, selector, &value, scope: scope) ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var property = address(selector, kAudioObjectPropertyScopeGlobal)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var property = address(selector, kAudioObjectPropertyScopeGlobal)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr, size > 0 else { return [] }
        var identifiers = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &property, 0, nil, &size, &identifiers) == noErr else { return [] }
        return Array(identifiers.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func processName(_ identifier: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(identifier, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
