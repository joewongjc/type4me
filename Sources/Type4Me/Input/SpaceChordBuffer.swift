import Cocoa

/// Holds one eligible Space down. All calls and the timer run on the event tap's run loop.
final class SpaceChordBuffer {
    static let enabledKey = "tf_spaceChordToleranceEnabled"
    static let keyCode: CGKeyCode = 49
    static let window: TimeInterval = 0.060

    private struct Pending {
        let event: CGEvent
        let initialModifiers: CGEventFlags
        let deadline: TimeInterval
    }

    private var pending: Pending?
    private var timer: Timer?
    var isPending: Bool { pending != nil }

    // A timer has no tap proxy. Its post loops back through the session tap.
    // Mark our copies so they cannot become hotkeys, and queue trailing input
    // behind the last outstanding post until we see it come back.
    private let tag = Int64.random(in: 1...Int64(Int32.max)) << 32
    private var sequence: UInt32 = 0
    private var lastPost: (token: Int64, deadline: TimeInterval)?
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var post: (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }

    deinit { timer?.invalidate() }

    func begin(_ event: CGEvent, bindings: [ModeBinding]) -> Bool {
        let initial = ModeBinding.normalizedModifierFlags(event.flags)
        guard bindings.contains(where: { binding in
            guard binding.keyCode == Self.keyCode else { return false }
            let required = ModeBinding.normalizedModifierFlags(binding.modifiers)
            return initial.isStrictSubset(of: required)
                && required.subtracting(initial).rawValue.nonzeroBitCount == 1
        }), let copy = event.copy() else { return false }

        pending = Pending(event: copy, initialModifiers: initial, deadline: uptime() + Self.window)
        let timer = Timer(timeInterval: Self.window, repeats: false) { [weak self] _ in
            self?.flush()
        }
        self.timer = timer
        RunLoop.current.add(timer, forMode: .common)
        return true
    }

    func complete(modifier: CGKeyCode, flags: CGEventFlags, bindings: [ModeBinding]) -> ModeBinding? {
        let current = ModeBinding.normalizedModifierFlags(flags)
        guard let pending, uptime() <= pending.deadline,
              let added = ModeBinding.modifierEventFlag(for: Int(modifier)),
              ModeBinding.isModifierPressed(keyCode: Int(modifier), flags: flags),
              pending.initialModifiers.isStrictSubset(of: current),
              current.subtracting(pending.initialModifiers) == added,
              let binding = bindings.first(where: {
                  $0.keyCode == Self.keyCode && ModeBinding.normalizedModifierFlags($0.modifiers) == current
              }) else { return nil }
        cancel()
        return binding
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
        pending = nil
    }

    func flush(proxy: CGEventTapProxy? = nil) {
        guard let pending else { return }
        cancel()
        if let proxy, !awaitingPost {
            // CGEventTapPostEvent precedes the event returned by this callback.
            pending.event.tapPostEvent(proxy)
        } else {
            enqueue(pending.event)
        }
    }

    func consumeReplay(_ event: CGEvent) -> Bool {
        guard sequence != 0 else { return false }
        let token = event.getIntegerValueField(.eventSourceUserData)
        guard token >> 32 == tag >> 32 else { return false }
        if lastPost?.token == token { lastPost = nil }
        return true
    }

    func queueBehindReplay(_ event: CGEvent) -> Bool {
        guard awaitingPost, let copy = event.copy() else { return false }
        enqueue(copy)
        return true
    }

    private var awaitingPost: Bool {
        guard let lastPost else { return false }
        // Fail open if the tap was interrupted and never observed its own post.
        return uptime() < lastPost.deadline
    }

    private func enqueue(_ event: CGEvent) {
        sequence &+= 1
        let token = tag | Int64(sequence)
        event.setIntegerValueField(.eventSourceUserData, value: token)
        // Trailing keys must not keep extending a lost post's timeout.
        if awaitingPost {
            lastPost?.token = token
        } else {
            lastPost = (token, uptime() + 0.1)
        }
        post(event)
    }
}
