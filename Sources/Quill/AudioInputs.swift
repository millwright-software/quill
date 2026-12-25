import CoreAudio
import Foundation

struct AudioDevice: Identifiable, Hashable {   // an input or an output
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// The Mac's input devices, and the microphone the user locked Quill to. A lock is saved by the device's
/// UID, which stays the same when a USB or Bluetooth mic reconnects. While the locked mic is absent,
/// Quill uses the system default and switches back when it returns.
enum AudioInputs {
    private static let uidKey = "micDeviceUID"
    private static let nameKey = "micDeviceName"

    /// The locked microphone's UID, or nil to follow the system default.
    static var lockedUID: String? {
        UserDefaults.standard.string(forKey: uidKey)
    }
    /// The locked microphone's name, remembered for when it isn't connected.
    static var lockedName: String? {
        UserDefaults.standard.string(forKey: nameKey)
    }

    static func lock(_ input: AudioDevice?) {
        if let input {
            UserDefaults.standard.set(input.uid, forKey: uidKey)
            UserDefaults.standard.set(input.name, forKey: nameKey)
        } else {
            UserDefaults.standard.removeObject(forKey: uidKey)
            UserDefaults.standard.removeObject(forKey: nameKey)
        }
    }

    /// Every device with an input stream.
    static func all() -> [AudioDevice] { devices(kAudioObjectPropertyScopeInput) }

    /// Every device with an output stream: the Speaker menu.
    static func outputs() -> [AudioDevice] { devices(kAudioObjectPropertyScopeOutput) }

    /// The Mac's sound output (what Control Center's Sound shows).
    static func systemOutput() -> AudioDeviceID? { defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) }

    /// Sets the Mac's sound output. Only ever on a click in the Speaker menu.
    @discardableResult
    static func setSystemOutput(_ id: AudioDeviceID) -> Bool {
        var device = id
        var address = address(kAudioHardwarePropertyDefaultOutputDevice)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                          UInt32(MemoryLayout<AudioDeviceID>.size), &device) == noErr
    }

    private static func devices(_ scope: AudioObjectPropertyScope) -> [AudioDevice] {
        var address = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasStreams(id, scope), let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioDevice(id: id, uid: uid, name: name)
        }
    }

    static func systemDefault() -> AudioDeviceID? { defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = address(selector)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    /// The device Quill should record from: the locked mic if it's connected, else the system default.
    static func wanted() -> AudioDeviceID? {
        if let uid = lockedUID, let locked = all().first(where: { $0.uid == uid }) { return locked.id }
        return systemDefault()
    }

    static func name(of id: AudioDeviceID) -> String? {
        string(id, kAudioObjectPropertyName)
    }

    private static func hasStreams(_ id: AudioDeviceID, _ scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: scope,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
