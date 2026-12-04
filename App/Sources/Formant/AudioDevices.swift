import CoreAudio
import Foundation
import IOKit

/// Picks the microphone so dictation never degrades Bluetooth headphones.
///
/// Opening a Bluetooth headset's mic forces it from high-quality A2DP playback into the low-quality
/// "call" profile (and many headsets pause music when that happens). So in Automatic mode, when the
/// system's default input is a Bluetooth device we record from the Mac's built-in mic instead, which
/// also transcribes better (the Bluetooth call profile is 16 kHz). With the lid closed the built-in
/// mic is disabled, so we fall back to the default device.
enum AudioDevices {
    enum Mode: String { case automatic, systemDefault }
    static var mode: Mode {
        get { Mode(rawValue: UserDefaults.standard.string(forKey: "micMode") ?? "") ?? .automatic }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "micMode") }
    }

    struct Choice: Equatable { let id: AudioDeviceID; let name: String; let isBluetooth: Bool }

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static var defaultInput: AudioDeviceID? {
        var a = address(kAudioHardwarePropertyDefaultInputDevice)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &id) == noErr, id != 0 else { return nil }
        return id
    }

    static func transport(_ id: AudioDeviceID) -> UInt32 {
        var a = address(kAudioDevicePropertyTransportType)
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &t)
        return t
    }

    static func isBluetooth(_ id: AudioDeviceID) -> Bool {
        let t = transport(id)
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    static func name(_ id: AudioDeviceID) -> String {
        var a = address(kAudioObjectPropertyName)
        var n: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &n) == noErr, let n else { return "Microphone" }
        return n.takeRetainedValue() as String
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var a = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
    }

    static var builtInInput: AudioDeviceID? {
        var a = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasInput($0) }
    }

    /// MacBook lid closed (clamshell): the built-in mic is hardware-disconnected.
    static var lidClosed: Bool {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard svc != 0 else { return false }
        defer { IOObjectRelease(svc) }
        let v = IORegistryEntryCreateCFProperty(svc, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? Bool) ?? false
    }

    static func choose() -> Choice? {
        guard let def = defaultInput else { return builtInInput.map { Choice(id: $0, name: name($0), isBluetooth: false) } }
        if mode == .automatic, isBluetooth(def), !lidClosed, let b = builtInInput {
            return Choice(id: b, name: name(b), isBluetooth: false)
        }
        return Choice(id: def, name: name(def), isBluetooth: isBluetooth(def))
    }

    /// Calls `handler` (on an arbitrary queue) when the default input device or the device list changes.
    static func observeChanges(_ handler: @escaping () -> Void) {
        for sel in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDevices] {
            var a = address(sel)
            AudioObjectAddPropertyListenerBlock(system, &a, DispatchQueue.global(qos: .utility)) { _, _ in handler() }
        }
    }
}
