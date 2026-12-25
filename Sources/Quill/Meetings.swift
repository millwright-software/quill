import AVFoundation
import AppKit
import UserNotifications

/// Recording from the menu: the mic and the Mac's audio as two tracks, saved to a folder for
/// transcribing later with other tools. Dictation keeps working while it records.
@MainActor
final class Meetings: ObservableObject {
    enum Phase: Equatable {
        case idle
        case recording(since: Date)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastFolder: URL?
    /// How the recording is going; `statusText` is the line for the menu.
    @Published private(set) var status: MeetingStatus = .ok

    private let recorder: MeetingRecorder

    init(recorder: Recorder) {
        self.recorder = MeetingRecorder(recorder: recorder)
        self.recorder.onStatus = { [weak self] in self?.status = $0 }
        self.recorder.onLost = { [weak self] in self?.notifyLost($0) }
        self.recorder.onWarning = { [weak self] in self?.notifyWarning(title: $0, body: $1) }
    }

    /// The menu line while recording, or nil when everything is fine.
    var statusText: String? {
        guard isRecording else { return nil }
        switch status {
        case .ok: return nil
        case .recoveringMic: return "Recovering microphone…"
        case .recoveringSystem: return "Recovering system audio…"
        case .systemLost: return "System audio lost: the mic is still recording"
        case .systemSilent: return "System audio is silent"
        case .micNoAudio: return "Microphone: no audio arriving"
        case .micSilent: return "Microphone: getting only silence"
        }
    }

    var isRecording: Bool { if case .recording = phase { true } else { false } }

    /// Lets the menu-bar meter start following the mic.
    var onRecordingStarted: (() -> Void)?

    func start() {
        do {
            let folder = try recorder.start()
            lastFolder = folder
            phase = .recording(since: Date())
            onRecordingStarted?()
            Log.write("meeting recording started")
            Self.askToNotify()
        } catch {
            Log.write("meeting start failed: \(error)")
            phase = .failed("couldn't start: \(error.localizedDescription)")
        }
    }

    func stop() {
        guard let (folder, duration) = recorder.stop() else { return }
        phase = .idle
        status = .ok
        let systemTracks = MeetingFiles.segments(in: folder).filter { $0.track == "system" }.map(\.url)
        let silent = systemTracks.allSatisfy(Self.isSilent)
        Log.write("meeting recording stopped after \(Int(duration)) s, system audio \(silent ? "silent" : "present")")
        // No prompt: the recording is saved, to be transcribed later with other tools.
        if silent { notifySilentSystemAudio() }
    }

    func openFolder() {
        let folder = lastFolder ?? MeetingRecorder.baseFolder
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: folder.path) ? folder
                                : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop"))
    }

    // MARK: Notifications

    /// Asks once, at the first meeting, so a lost track can post a banner. Only an installed app can;
    /// a bare binary has no bundle and gets the sound and the log line instead.
    private static func askToNotify() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    /// A track was lost for good: a sound, a banner if allowed, and the menu line stays.
    /// The Mac's audio track came out silent: fine in person, but on a call it means the permission is missing.
    private func notifySilentSystemAudio() {
        let content = UNMutableNotificationContent()
        content.title = "Recording saved without the Mac's audio"
        content.body = "If this was a call, allow Quill in System Settings › Privacy & Security › Screen & System Audio Recording."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "quill.system-silent", content: content, trigger: nil))
    }

    private func notifyWarning(title: String, body: String) {
        NSSound(named: "Basso")?.play()
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "quill.mic-warning", content: content, trigger: nil))
    }

    private func notifyLost(_ track: String) {
        Log.write("meeting: \(track) lost; notifying")
        NSSound(named: "Basso")?.play()
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = "Quill lost the \(track)"
        content.body = "The meeting is still recording the microphone. What was captured is saved."
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "quill.track-lost", content: content, trigger: nil))
    }

    // MARK: Helpers

    /// A denied System Audio permission records silence rather than failing, so check the track.
    private static func isSilent(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000) else { return true }
        let channels = Int(file.processingFormat.channelCount)
        var peak: Float = 0
        var framesRead: AVAudioFramePosition = 0
        let limit = AVAudioFramePosition(file.processingFormat.sampleRate * 300)   // the first five minutes is enough
        while framesRead < min(file.length, limit) {
            do { try file.read(into: buffer) } catch { break }
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
            for c in 0..<channels {
                for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(data[c][i])) }
            }
            if peak > 0.001 { return false }
            framesRead += AVAudioFramePosition(buffer.frameLength)
        }
        return true
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}
