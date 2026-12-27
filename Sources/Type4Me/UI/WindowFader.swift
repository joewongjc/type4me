import AppKit

/// Fades a window in or out, and makes sure that it gets there.
///
/// AppKit steps a window's opacity frame by frame. In a test process, whose windows
/// are never on screen, that stood still while the display was asleep and never
/// reported its end, so a window would stay invisible, or open. All later window
/// animations of that process stood still too, even with the display back on.
/// Whether the running app is affected as well has not been verified. As a precaution
/// nothing is animated while the display is asleep, and a fade that is not done
/// shortly after its time is finished without animation.
///
/// The recording bar normally closes with a layer animation, not with this.
@MainActor
final class WindowFader {
    struct Fade {
        let window: NSWindow
        let alpha: CGFloat
        let duration: TimeInterval
        let timing: CAMediaTimingFunctionName
    }

    /// Replaced by tests, as what AppKit does depends on whether the display is asleep.
    static var animate: (Fade, _ completion: @escaping () -> Void) -> Void = animateWithAppKit

    /// Also replaced by tests.
    static var isDisplayAsleep: (NSWindow) -> Bool = { displayIsAsleep(of: $0) }

    /// How much longer than planned a fade may take, for example on a busy main thread.
    static let grace: TimeInterval = 0.3

    private var generation = 0

    /// `completion` runs once, or not at all if another fade starts before the end.
    func fade(
        _ window: NSWindow, to alpha: CGFloat, duration: TimeInterval, timing: CAMediaTimingFunctionName,
        completion: @escaping () -> Void = {}
    ) {
        generation &+= 1
        let id = generation
        // Keeps the window, whose owner may let go of it as soon as it fades out.
        let finish = {
            guard self.generation == id else { return }
            self.generation &+= 1
            if window.alphaValue != alpha { window.alphaValue = alpha }
            completion()
        }
        guard !Self.isDisplayAsleep(window) else { return finish() }
        Self.animate(Fade(window: window, alpha: alpha, duration: duration, timing: timing), finish)
        Task {
            try? await Task.sleep(for: .seconds(duration + Self.grace))
            finish()
        }
    }

    /// Whether the window's display or the main one is asleep. With mirrored displays
    /// the system can report only the main one as asleep, and the window on the other.
    static func displayIsAsleep(
        of window: NSWindow, main: CGDirectDisplayID = CGMainDisplayID(),
        isAsleep: (CGDirectDisplayID) -> Bool = { CGDisplayIsAsleep($0) != 0 }
    ) -> Bool {
        isAsleep(main) || window.screen.flatMap(FloatingBarPanel.displayID).map(isAsleep) == true
    }

    static func animateWithAppKit(_ fade: Fade, completion: @escaping () -> Void) {
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = fade.duration
            context.timingFunction = CAMediaTimingFunction(name: fade.timing)
            fade.window.animator().alphaValue = fade.alpha
        }, completionHandler: {
            MainActor.assumeIsolated { completion() }
        })
    }
}
