import AppKit
import AVFoundation
import AudioToolbox
import ObjCGuard
import FluidAudio

/// The microphone is open only while it's needed: while the key is held, while a meeting records, and
/// for a short while after a dictation (`keepWarmSeconds`, Eric 11/15), so the next one starts instantly
/// with the half second before the press. While warm it keeps only that rolling half second, in memory,
/// and nothing is transcribed. A cold start takes 150–700 ms to deliver audio; `onFirstBuffer` tells the
/// bubble when Quill is actually listening. Dictation never writes to disk. A meeting can also tee the same
/// tap into numbered CAF segments (`startFile` / `stopFile`) without disturbing dictation.
final class Recorder {
    static let sampleRate: Double = 16_000
    private static let preRollSeconds: Double = 0.5

    // Replaced on every open: a reused engine keeps the last device's format, and after a Bluetooth
    // or sleep change every restart failed with "Input HW format and tap format not matching"
    // until Quill was relaunched (70 tries on 12/2).
    private var engine = AVAudioEngine()
    private let lock = NSLock()
    private var preRoll: [Float] = []
    private var samples: [Float] = []
    private var capturing = false
    private var inputRate: Double = 48_000
    private let converter = AudioConverter(sampleRate: Recorder.sampleRate)
    private var configObserver: NSObjectProtocol?
    private var rms: Float = 0

    /// How loud the mic is right now, 0…1 (about -55 dB to -20 dB), for the bubble's glow.
    var level: Float {
        lock.lock(); let r = rms; lock.unlock()
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 55) / 35))   // -55 dB to -20 dB: ordinary speech reaches the top
    }
    // Meeting file: written from the tap thread, guarded by its own lock so dictation is never held up.
    private let fileLock = NSLock()
    private var segmentSource: (() -> URL)?     // non-nil while a meeting is recording
    private var segment: SegmentWriter?         // nil until the next buffer opens one
    private var segmentFailed = false

    /// Called on the main queue when the engine starts restarting after a device change (true) and
    /// when it is back (false). The meeting menu shows "recovering microphone" between the two.
    var onRecovery: ((Bool) -> Void)?

    /// Called on the main queue when the first audio of a capture arrives: Quill is listening now.
    var onFirstBuffer: (() -> Void)?
    private var awaitingFirstBuffer = false

    /// All engine work happens on this queue, never the main thread: opening the mic took 1.2 s cold
    /// (12/2), and on the main thread it froze the app until after the key had been released.
    private let audioQueue = DispatchQueue(label: "quill.mic", qos: .userInteractive)

    /// Called on the main queue when the mic couldn't be opened for a dictation.
    var onOpenFailed: ((Error) -> Void)?

    /// The mic has a reason to be open: a dictation, a meeting, or the warm time after a dictation.
    private var needed: Bool {
        lock.lock(); let c = capturing, w = warm; lock.unlock()
        fileLock.lock(); let m = segmentSource != nil; fileLock.unlock()
        return c || m || w
    }

    /// How long the mic stays open after a dictation (Settings; 0 = close on release).
    static var keepWarmSeconds: Double {
        UserDefaults.standard.object(forKey: "micWarmSeconds") as? Double ?? 300
    }
    private var warm = false                    // under `lock`
    private var coolWork: DispatchWorkItem?     // main queue

    /// Keeps the mic open for `keepWarmSeconds` more, then closes it if nothing else needs it.
    private func stayWarm() {
        coolWork?.cancel()
        let seconds = Self.keepWarmSeconds
        lock.lock(); warm = seconds > 0; lock.unlock()
        guard seconds > 0 else { closeIfIdle(); return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.warm = false; self.lock.unlock()
            self.closeIfIdle()
        }
        coolWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // The rest of this state belongs to `audioQueue`.
    private var restartWork: DispatchWorkItem?
    /// The device the current engine was opened on (nil: the system default).
    private var openDevice: AudioDeviceID?
    private var restartAttempt = 0
    /// The current engine has its mic selected and its tap in place but hasn't started: a press only
    /// has to start it. The mic itself (and macOS's indicator) stays off until then.
    private var built = false

    private var wakeObserver: NSObjectProtocol?

    /// Gets an engine ready for the first press, and a fresh one after every wake from sleep (an
    /// engine prepared or running before sleep can report itself running and deliver nothing).
    func prepare() {
        audioQueue.async { [weak self] in self?.prebuild() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            self?.audioQueue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self else { return }
                Log.write("mac woke; fresh mic engine")
                if self.engine.isRunning, self.needed {
                    do { try self.build(); try self.run() } catch { Log.write("mic reopen after wake failed: \(error.localizedDescription)") }
                } else {
                    if self.engine.isRunning { self.engine.stop() }
                    self.prebuild()
                }
            }
        }
    }

    private func prebuild() {
        do { try build() } catch {
            built = false
            Log.write("mic: couldn't get ready (\(error.localizedDescription)); will build on the press")
        }
    }

    private func observe(_ engine: AVAudioEngine) {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Selecting the mic on a new engine reports a configuration change of its own; restarting
            // on it looped every ~0.8 s (12/2). Settle, then restart only if the engine really stopped
            // or our mic went away.
            self?.audioQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                guard self.needed else {
                    // Idle: the ready engine may be stale now; build a fresh one for the next press.
                    if self.built { self.prebuild() }
                    return
                }
                let wanted = AudioDevices.preferredInput()?.id
                if self.engine.isRunning, wanted == nil || wanted == self.openDevice { return }
                Log.write("audio configuration changed; restarting the mic")
                DispatchQueue.main.async { self.onRecovery?(true) }
                self.restartAttempt = 0
                self.scheduleRestart(after: 0)
            }
        }
    }

    /// The input device changed in Settings: reopen the mic on it if it's open, else get it ready.
    func inputDeviceChanged() {
        audioQueue.async { [weak self] in
            guard let self else { return }
            if self.engine.isRunning {
                do { try self.build(); try self.run() } catch { Log.write("mic reopen failed: \(error.localizedDescription)") }
            } else {
                self.prebuild()
            }
        }
    }

    /// A device change arrives as a burst of notifications while the old device is still going away
    /// (Bluetooth, sleep, a USB mic). Wait for it to settle, then retry until the mic comes back.
    private func scheduleRestart(after delay: TimeInterval) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.needed else { return }
            do {
                try self.build()
                try self.run()
                if self.restartAttempt > 0 { Log.write("mic back after \(self.restartAttempt) retries") }
                self.restartAttempt = 0
                DispatchQueue.main.async { self.onRecovery?(false) }
            } catch {
                self.restartAttempt += 1
                Log.write("mic restart failed (try \(self.restartAttempt)): \(error.localizedDescription)")
                self.scheduleRestart(after: self.restartAttempt < 5 ? 0.5 : 3)
            }
        }
        restartWork = work
        audioQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Opens the mic if it isn't open: starts the ready engine, or builds a fresh one if that fails.
    private func open() throws {
        guard !engine.isRunning else { return }
        if built {
            do { try run(); return } catch {
                Log.write("mic: the ready engine didn't start (\(error.localizedDescription)); building a fresh one")
            }
        }
        try build()
        try run()
    }

    /// A fresh engine (a reused one keeps the old device's format), the mic selected, the tap installed,
    /// prepared but not started.
    private func build() throws {
        let old = engine
        old.stop()
        var guardError: NSError?
        _ = QuillTryObjC({ old.inputNode.removeTap(onBus: 0) }, &guardError)
        built = false
        engine = AVAudioEngine()
        observe(engine)
        let input = engine.inputNode
        // The built-in mic (or the one chosen in Settings), not whatever macOS has as the default.
        openDevice = nil
        if let device = AudioDevices.preferredInput(), let unit = input.audioUnit {
            var id = device.id
            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                              &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status == noErr { openDevice = device.id }
            else { Log.write("mic: couldn't select \(device.name) (\(status)); using the default input") }
        }
        let format = input.outputFormat(forBus: 0)
        // Mid-change the input can report no channels or no rate; installing a tap then throws.
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecorderError.noInput }
        lock.lock(); inputRate = format.sampleRate; preRoll.removeAll(); lock.unlock()
        rollSegment()
        guardError = nil
        let installed = QuillTryObjC({ input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.receive(buffer)
        } }, &guardError)
        guard installed else { throw RecorderError.tap(guardError?.localizedDescription ?? "unknown") }
        engine.prepare()
        built = true
    }

    private func run() throws {
        var startError: Error?
        var guardError: NSError?
        let ok = QuillTryObjC({
            do { try self.engine.start() } catch { startError = error }
        }, &guardError)
        built = false   // once started (or failed), this engine is spent; closing builds a fresh one
        if let startError { throw startError }
        if !ok { throw RecorderError.tap(guardError?.localizedDescription ?? "start failed") }
    }

    private func receive(_ buffer: AVAudioPCMBuffer) {
        writeToFile(buffer)
        guard let channel = buffer.floatChannelData?[0] else { return }
        let chunk = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        var sum: Float = 0
        for x in chunk { sum += x * x }
        lock.lock()
        rms = chunk.isEmpty ? 0 : (sum / Float(chunk.count)).squareRoot()
        if capturing, awaitingFirstBuffer {
            awaitingFirstBuffer = false
            DispatchQueue.main.async { self.onFirstBuffer?() }
        }
        if capturing {
            samples.append(contentsOf: chunk)
        } else {
            preRoll.append(contentsOf: chunk)
            let keep = Int(inputRate * Self.preRollSeconds)
            if preRoll.count > keep { preRoll.removeFirst(preRoll.count - keep) }
        }
        lock.unlock()
    }

    /// Starts a capture. Returns at once; the mic opens in the background, `onFirstBuffer` says when
    /// audio is flowing, and `onOpenFailed` if it can't open.
    func start() throws {
        lock.lock()
        samples = preRoll        // non-empty only when the mic was already open (warm or a meeting)
        preRoll.removeAll()
        capturing = true
        awaitingFirstBuffer = true
        rms = 0
        lock.unlock()
        audioQueue.async { [weak self] in
            guard let self, self.needed else { return }
            do {
                try self.open()
                self.watchForAudio(attempt: 1)
            } catch {
                self.lock.lock()
                let wasCapturing = self.capturing
                self.capturing = false
                self.awaitingFirstBuffer = false
                self.lock.unlock()
                Log.write("mic couldn't open: \(error.localizedDescription)")
                if wasCapturing { DispatchQueue.main.async { self.onOpenFailed?(error) } }
            }
        }
    }

    /// The mic can report itself running and deliver nothing (12/2, 20:59: an engine that looked open,
    /// after sleep or while another app held the input). If a capture gets no audio within a second,
    /// build a fresh engine; if that's silent too, say so instead of failing quietly.
    private func watchForAudio(attempt: Int) {
        audioQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }
            self.lock.lock(); let waiting = self.capturing && self.awaitingFirstBuffer; self.lock.unlock()
            guard waiting else { return }
            if attempt == 1 {
                Log.write("mic: no audio 1 s after the press; building a fresh engine")
                do { try self.build(); try self.run(); self.watchForAudio(attempt: 2) } catch {
                    Log.write("mic: fresh engine failed: \(error.localizedDescription)")
                    self.giveUp(RecorderError.silent)
                }
            } else {
                Log.write("mic: still no audio from \(AudioDevices.preferredInput()?.name ?? "the default input")")
                self.giveUp(RecorderError.silent)
            }
        }
    }

    private func giveUp(_ error: Error) {
        lock.lock()
        let wasCapturing = capturing
        capturing = false
        awaitingFirstBuffer = false
        lock.unlock()
        if wasCapturing { DispatchQueue.main.async { self.onOpenFailed?(error) } }
    }

    /// Closes the mic when nothing needs it any more, and gets a fresh engine ready for the next press.
    private func closeIfIdle() {
        audioQueue.async { [weak self] in
            guard let self, !self.needed, self.engine.isRunning else { return }
            self.restartWork?.cancel()
            self.engine.stop()
            var guardError: NSError?
            _ = QuillTryObjC({ self.engine.inputNode.removeTap(onBus: 0) }, &guardError)
            self.lock.lock(); self.preRoll.removeAll(); self.rms = 0; self.lock.unlock()
            self.prebuild()
        }
    }

    /// The capture so far, at 16 kHz, without stopping it. `lastSeconds` trims to the tail.
    func snapshot(lastSeconds: Double? = nil) -> [Float] {
        lock.lock()
        var raw = samples
        let rate = inputRate
        lock.unlock()
        if let lastSeconds {
            let keep = Int(rate * lastSeconds)
            if raw.count > keep { raw.removeFirst(raw.count - keep) }
        }
        return (try? converter.resample(raw, from: rate)) ?? []
    }

    /// Ends the capture and returns it at 16 kHz mono. The mic closes unless a meeting is recording.
    func stop() -> [Float] {
        lock.lock()
        capturing = false
        awaitingFirstBuffer = false
        let raw = samples
        let rate = inputRate
        samples.removeAll()
        lock.unlock()
        stayWarm()
        return (try? converter.resample(raw, from: rate)) ?? []
    }

    // MARK: Meeting file

    /// Starts writing the mic to numbered CAF segments (`nextURL` names each one) from the running tap.
    /// A segment opens on the first buffer that arrives, converting whatever the input is to 16 kHz
    /// mono. Each engine restart (a device change, a gap in the audio) closes it, and the next
    /// buffer opens the next segment, so each file's start is its true place on the meeting clock.
    func startFile(nextURL: @escaping () -> URL) throws {
        fileLock.lock()
        segmentSource = nextURL
        segment = nil
        segmentFailed = false
        fileLock.unlock()
        audioQueue.async { [weak self] in
            do { try self?.open() } catch { Log.write("meeting: the mic couldn't open: \(error.localizedDescription)") }
        }
    }

    /// Stops writing and closes the file. Dictation is untouched.
    func stopFile() {
        fileLock.lock()
        segment?.close()
        segment = nil
        segmentSource = nil
        fileLock.unlock()
        closeIfIdle()
    }

    /// The engine is restarting: close the current segment so the next buffer opens a new one.
    private func rollSegment() {
        fileLock.lock()
        if segment != nil { Log.write("mic file: engine restarted; next segment") }
        segment?.close()
        segment = nil
        segmentFailed = false
        fileLock.unlock()
    }

    private func writeToFile(_ buffer: AVAudioPCMBuffer) {
        fileLock.lock(); defer { fileLock.unlock() }
        guard let source = segmentSource, !segmentFailed else { return }
        if segment == nil {
            do { segment = try SegmentWriter(url: source()) }
            catch {
                segmentFailed = true
                Log.write("mic file couldn't open: \(error.localizedDescription)")
                return
            }
        }
        if let problem = segment?.write(buffer) {
            segmentFailed = true
            Log.write("mic file write failed, segment stops here: \(problem)")
        }
    }
}

enum RecorderError: LocalizedError {
    case noInput
    case tap(String)
    case silent

    var errorDescription: String? {
        switch self {
        case .noInput: "no microphone input right now"
        case .tap(let why): "couldn't open the mic: \(why)"
        case .silent: "the mic is on but no sound is arriving (another app may be using it)"
        }
    }
}
