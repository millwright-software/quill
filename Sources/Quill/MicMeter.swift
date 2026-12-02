import AppKit
import Combine

/// How loud the mic is, in six steps, for the red feather in the menu bar (Eric 12/2: "react red
/// based on microphone volume"). Runs only while Quill is listening or a meeting records, and
/// publishes only when the step changes, so the menu bar redraws a few times a second at most.
@MainActor
final class MicMeter: ObservableObject {
    @Published private(set) var step = 0
    /// True while a menu is open: hold the feather still (the 11/17 crash was the menu redrawing while open).
    var paused = false

    private var timer: Timer?
    private var active: () -> Bool = { false }
    private var level: () -> Float = { 0 }

    func configure(active: @escaping () -> Bool, level: @escaping () -> Float) {
        self.active = active
        self.level = level
    }

    /// Starts sampling if it isn't already; it stops by itself once nothing is listening.
    func run() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard active() else {
            timer?.invalidate()
            timer = nil
            if step != 0 { step = 0 }
            return
        }
        guard !paused else { return }
        let next = min(5, Int((level() * 5).rounded()))
        if next != step { step = next }
    }

    /// The feather in red, from a dim red when quiet to full red at a normal speaking voice.
    static func redFeather(step: Int) -> NSImage {
        let base = NSImage(named: "quill-idle") ?? NSImage(systemSymbolName: "mic", accessibilityDescription: "Quill")!
        base.isTemplate = true
        let alpha = 0.45 + 0.11 * Double(max(0, min(5, step)))
        let red = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect)
            NSColor.systemRed.withAlphaComponent(alpha).set()
            rect.fill(using: .sourceIn)
            return true
        }
        red.isTemplate = false
        return red
    }
}
