import AppKit
import SwiftUI

@main
struct QuillApp: App {
    // @State, not @StateObject: the views below observe the model themselves. Observing it here
    // re-evaluated the scenes on every change, which reconfigured the MenuBarExtra while its
    // menu was open and could recurse until the main thread's stack ran out (crash 11/17).
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            MenuBarIcon(model: model, meetings: model.meetings, meter: model.meter)
        }
        .menuBarExtraStyle(.menu)

        Window("Welcome to Quill", id: "welcome") {
            OnboardingView(model: model)
        }
        .windowResizability(.contentSize)

        Window("Quill Settings", id: "settings") {
            SettingsView(model: model)
        }
        .windowResizability(.contentSize)
    }
}

/// Dictation's state wins while it's active; otherwise a meeting shows: recording, then writing.
struct MenuBarIcon: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meetings: Meetings
    @ObservedObject var meter: MicMeter
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: image)
            .onAppear { FirstLaunch.openIfNeeded { openWindow(id: "welcome") } }
    }

    private var image: NSImage {
        // Listening, or a meeting recording: the feather in red, brighter as you speak.
        if model.state == .listening || (meetings.isRecording && model.state != .transcribing && model.state != .held) {
            return MicMeter.redFeather(step: meter.step)
        }
        return model.state.menuBarImage
    }
}

/// The meeting section of the menu.
struct MeetingMenu: View {
    @ObservedObject var meetings: Meetings
    var developer = false

    var body: some View {
        switch meetings.phase {
        case .recording(let since):
            // A start time, not a live timer: a ticking Text rebuilds the open menu every second.
            Text("Recording since \(since, style: .time)")
            if let note = meetings.statusText { Text(note) }
            Button("Stop Recording") { meetings.stop() }
        case .failed(let why):
            Text("Recording: \(why)")
            Button("Start Recording") { meetings.start() }
        case .idle:
            Button("Start Recording") { meetings.start() }
        }
        if developer || meetings.lastFolder != nil {
            Button("Open Recordings Folder") { meetings.openFolder() }
        }
    }
}

struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    /// Option held while opening the menu shows the developer items (timings, log, re-transcribe…).
    private var developer: Bool { model.developerMenu }

    var body: some View {
        // Only say something when there's something to say; "Ready" is the quiet default.
        if model.state != .idle || developer {
            Text(model.state.label)
        }
        if developer, let timing = model.lastTiming {
            Text(timing)
        }
        if !model.accessibilityTrusted {
            Button("Grant Accessibility…") { Permissions.openAccessibilitySettings() }
        }
        if !model.microphoneGranted {
            Button("Grant Microphone…") { Permissions.openMicrophoneSettings() }
        }
        if model.lastText != nil {
            Button("Paste Last Transcript") { model.pasteLast() }
            Button("Copy Last Transcript") { model.copyLast() }
        }
        if developer {
            Button("Re-transcribe Last Recording") { model.retranscribeLast() }
                .disabled(model.lastAudio == nil)
            if let text = model.lastText {
                Text(text.count > 60 ? String(text.prefix(60)) + "…" : text)
            }
        }
        Divider()
        Menu(model.micTitle) {
            Picker("Microphone", selection: $model.micChoice) {
                Text("System Default").tag("")
                ForEach(model.micInputs) { Text($0.name).tag($0.uid) }
                // A locked mic that isn't connected stays listed, so the lock is visible and can be undone.
                if !model.micChoice.isEmpty, !model.micInputs.contains(where: { $0.uid == model.micChoice }) {
                    Text("\(AudioInputs.lockedName ?? "Chosen mic") (not connected)").tag(model.micChoice)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Menu(model.speakerTitle) {
            Picker("Speaker", selection: Binding(get: { model.speaker }, set: { model.chooseSpeaker($0) })) {
                ForEach(model.speakers) { Text($0.name).tag(Optional($0.id)) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        Divider()
        MeetingMenu(meetings: model.meetings, developer: developer)
        Divider()
        if developer {
            Text("Hold \(model.hotkeyKey.name) to talk")
            Toggle("Live Preview While Talking", isOn: $model.livePreview)
            Button("Welcome to Quill…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "welcome")
            }
            Button("Open Log") { NSWorkspace.shared.open(Log.url) }
            Divider()
        }
        Button("Settings…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        .keyboardShortcut(",")
        Button("About Quill") { About.show() }
        Button("Quit Quill") {
            if model.meetings.isRecording { model.meetings.stop() }   // never lose a meeting to Quit
            NSApp.terminate(nil)
        }
            .keyboardShortcut("q")
    }
}
