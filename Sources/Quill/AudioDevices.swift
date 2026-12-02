import CoreAudio
import Foundation

/// The Mac's audio inputs. Quill uses the built-in microphone unless one is chosen in Settings
/// (Eric 12/2: Bluetooth and the system default kept moving the input under it), and falls back to
/// the system default only when there's no built-in mic (a desktop Mac, or a closed lid).
enum AudioDevices {
    struct Input: Identifiable, Hashable {
        let id: AudioDeviceID
        let uid: String
        let name: String
        let builtIn: Bool
    }

    /// The UID chosen in Settings; empty means the built-in mic.
    static var chosenUID: String {
        get { UserDefaults.standard.string(forKey: "micDeviceUID") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "micDeviceUID") }
    }

    /// The device to record from: the chosen one if it's present, else the built-in mic, else nil
    /// (leave the system default in place).
    static func preferredInput() -> Input? {
        let inputs = allInputs()
        let uid = chosenUID
        if !uid.isEmpty, let chosen = inputs.first(where: { $0.uid == uid }) { return chosen }
        return inputs.first(where: \.builtIn)
    }

    static func allInputs() -> [Input] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasInput(id), let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            // Aggregate and virtual devices (Zoom, Teams, test aggregates) aren't microphones.
            let transport = uint(id, kAudioDevicePropertyTransportType)
            if transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeVirtual { return nil }
            return Input(id: id, uid: uid, name: name, builtIn: transport == kAudioDeviceTransportTypeBuiltIn)
        }
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uint(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        return value
    }
}
