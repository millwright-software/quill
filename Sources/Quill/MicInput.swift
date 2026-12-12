import AudioToolbox
import AVFoundation
import CoreAudio

/// The microphone, input only: a HAL audio unit on the default input device. AVAudioEngine, which Quill
/// used before 0.4.6, ties its input to the default output, so every speaker change (a Bluetooth speaker
/// connecting, say) left the mic with a stale format, and its rebuilt engine could loop stopping and
/// starting many times a second. This unit never touches the output, so speakers can't reach the mic.
final class MicInput {
    private var unit: AudioUnit?
    private var format: AVAudioFormat?
    private var device = AudioDeviceID(0)
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    /// Each buffer of audio, mono Float32 at the device's own rate, on the audio thread.
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// On the main queue: the default input changed, or the open device changed rate or went away.
    var onChange: ((String) -> Void)?

    var isRunning: Bool { unit != nil }

    func open() throws {
        close()
        let device = try Self.defaultInput()
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw MicError.failed("no HAL audio unit", -1) }
        var made: AudioUnit?
        try check(AudioComponentInstanceNew(component, &made), "create the audio unit")
        guard let made else { throw MicError.failed("create the audio unit", -1) }
        do {
            var on: UInt32 = 1, off: UInt32 = 0
            let u32 = UInt32(MemoryLayout<UInt32>.size)
            try check(AudioUnitSetProperty(made, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32), "enable input")
            try check(AudioUnitSetProperty(made, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32), "disable output")
            var id = device
            try check(AudioUnitSetProperty(made, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                           &id, UInt32(MemoryLayout<AudioDeviceID>.size)), "select the input device")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try check(AudioUnitGetProperty(made, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "read the input format")
            // Mid-change a device can report no channels or no rate.
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else { throw RecorderError.noInput }
            guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hardware.mSampleRate,
                                           channels: 1, interleaved: false) else { throw RecorderError.noInput }
            var client = mono.streamDescription.pointee
            try check(AudioUnitSetProperty(made, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size), "set the capture format")
            var callback = AURenderCallbackStruct(inputProc: micInputCallback,
                                                  inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
            try check(AudioUnitSetProperty(made, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                           &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set the input callback")
            try check(AudioUnitInitialize(made), "initialize the audio unit")
            unit = made
            format = mono
            self.device = device
            try check(AudioOutputUnitStart(made), "start the microphone")
        } catch {
            AudioOutputUnitStop(made)
            AudioUnitUninitialize(made)
            AudioComponentInstanceDispose(made)
            unit = nil
            format = nil
            throw error
        }
        watch(device)
    }

    /// Stops the mic. Returns once the audio thread has stopped calling back.
    func close() {
        for (object, address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
        }
        listeners.removeAll()
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        format = nil
        device = 0
    }

    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                            _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return noErr }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, time, bus, frames, buffer.mutableAudioBufferList)
        if status == noErr { onBuffer?(buffer) }
        return status
    }

    private func watch(_ device: AudioDeviceID) {
        // Speaker changes can nudge these properties without changing the mic; report only real changes.
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, let why = self.inputChanged() else { return }
            self.onChange?(why)
        }
        let watched: [(AudioObjectID, AudioObjectPropertySelector)] = [
            (AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice),
            (device, kAudioDevicePropertyNominalSampleRate),
            (device, kAudioDevicePropertyDeviceIsAlive),
        ]
        for (object, selector) in watched {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr {
                listeners.append((object, address, block))
            }
        }
    }

    /// The default input is another device, or the open one has a new rate or is gone.
    private func inputChanged() -> String? {
        guard unit != nil, let format else { return nil }
        guard let now = try? Self.defaultInput(), now == device else { return "the default input is another device" }
        var alive: UInt32 = 1, rate: Float64 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive)
        if alive == 0 { return "the input device went away" }
        size = UInt32(MemoryLayout<Float64>.size)
        address.mSelector = kAudioDevicePropertyNominalSampleRate
        if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0, rate != format.sampleRate {
            return "the input rate is now \(Int(rate)) Hz"
        }
        return nil
    }

    private static func defaultInput() throws -> AudioDeviceID {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { throw RecorderError.noInput }
        return device
    }

    private func check(_ status: OSStatus, _ step: String) throws {
        if status != noErr { throw MicError.failed(step, status) }
    }
}

private func micInputCallback(_ refCon: UnsafeMutableRawPointer,
                              _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                              _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                              _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    Unmanaged<MicInput>.fromOpaque(refCon).takeUnretainedValue().render(flags, time, bus, frames)
}

enum MicError: LocalizedError {
    case failed(String, OSStatus)
    var errorDescription: String? {
        switch self { case .failed(let step, let status): "couldn't \(step) (\(status))" }
    }
}
