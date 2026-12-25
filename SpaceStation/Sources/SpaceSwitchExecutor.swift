import AppKit
import CoreGraphics
import Foundation
import os.log

/// Executes a stepping plan, polls for arrival, and makes at most two corrections.
/// System effects and time are injectable so tests never send keys or wait for animations.
@MainActor
final class SpaceSwitchExecutor {
    struct System {
        var post: @MainActor (KeyBinding) -> Void
        var now: @MainActor () -> Date
        var sleep: @MainActor (TimeInterval) async -> Void

        static let live = System(post: KeyEventPoster.post, now: Date.init, sleep: {
            try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        })
    }

    enum StepOutcome: Equatable {
        /// Reached the target Space.
        case arrived
        /// Moved at least once, but ran out of corrections before reaching the target.
        case incomplete
        /// The Space never changed at all after posting the move shortcut (Dock ignored it).
        case stalled
        /// Cancelled because another switch began.
        case cancelled
    }

    private(set) var isStepping = false
    private var steppingTask: Task<StepOutcome, Never>?
    private var steppingToken = UUID()
    private let system: System
    private let interval: TimeInterval
    private let logger = Logger(subsystem: "com.gregorycarter.SpaceStation", category: "SpaceSwitching")

    init(system: System? = nil, interval: TimeInterval? = nil) {
        self.system = system ?? .live
        self.interval = interval ?? Self.stepInterval
    }

    /// macOS queues transitions, so presses can be sent before each animation finishes.
    static var stepInterval: TimeInterval {
        #if DEBUG
        if let ms = ProcessInfo.processInfo.environment["SPACESTATION_DEBUG_STEP_INTERVAL_MS"].flatMap(Double.init) {
            return ms / 1000
        }
        #endif
        return 0.1
    }

    func post(_ binding: KeyBinding) { system.post(binding) }

    /// Cancels any in-flight stepping sequence so a newer switch can take over immediately.
    func cancel() {
        steppingTask?.cancel()
        steppingTask = nil
        steppingToken = UUID()
        isStepping = false
    }

    /// How long a direct "Switch to Desktop N" shortcut gets to take effect. macOS starts the
    /// transition almost at once, so a Space that hasn't changed by now is not going to.
    nonisolated static let directConfirmationTimeout: TimeInterval = 0.8

    /// Posts a direct shortcut and reports whether the Space actually changed to the destination.
    /// macOS silently ignores the shortcut when the Dock's copy of the shortcuts is stale.
    func postAndConfirm(_ binding: KeyBinding,
                        timeout: TimeInterval = SpaceSwitchExecutor.directConfirmationTimeout,
                        isDestination: () -> Bool,
                        refresh: () -> Void) async -> Bool {
        post(binding)
        let deadline = system.now().addingTimeInterval(timeout)
        while system.now() < deadline {
            if Task.isCancelled { return false }
            await system.sleep(0.04)
            if Task.isCancelled { return false }
            refresh()
            if isDestination() { return true }
        }
        return false
    }

    @discardableResult
    func start(to desktopID: String, firstPlan: SpaceStepper.Plan, moveLeft: KeyBinding, moveRight: KeyBinding,
               currentOrder: @escaping () -> SpaceOrder?, refresh: @escaping () -> Void) -> Task<StepOutcome, Never>? {
        guard !isStepping else { return nil }
        isStepping = true
        let token = UUID()
        steppingToken = token
        let task = Task { @MainActor () -> StepOutcome in
            defer {
                if steppingToken == token {
                    isStepping = false
                    steppingTask = nil
                    refresh()   // Only now record the destination in desktop history.
                }
            }
            var plan: SpaceStepper.Plan? = firstPlan
            var movedAnyRound = false
            for _ in 0..<3 {
                if Task.isCancelled { return .cancelled }
                guard let current = plan else { return .arrived }
                let key = current.direction == .right ? moveRight : moveLeft
                for pressed in 0..<current.steps {
                    if Task.isCancelled { return .cancelled }
                    post(key)
                    if pressed < current.steps - 1 { await system.sleep(interval) }
                }
                guard await waitUntilSettled(on: desktopID, expectedSteps: current.steps,
                                            currentOrder: currentOrder, refresh: refresh) else {
                    if Task.isCancelled { return .cancelled }
                    logger.warning("Stepping stopped: the Space did not change")
                    return movedAnyRound ? .incomplete : .stalled
                }
                movedAnyRound = true
                refresh()
                guard let order = currentOrder() else { return .incomplete }
                plan = SpaceStepper.plan(order: order, to: desktopID)
                if let plan {
                    logger.info("Stepping: correcting by \(plan.steps)")
                } else if let to = order.position(ofDesktop: desktopID), order.currentPosition == to {
                    return .arrived
                }
            }
            return .incomplete
        }
        steppingTask = task
        return task
    }

    private func waitUntilSettled(on desktopID: String, expectedSteps: Int,
                                  currentOrder: () -> SpaceOrder?, refresh: () -> Void) async -> Bool {
        let start = currentOrder()?.currentManagedID
        let deadline = system.now().addingTimeInterval(1.0 + 0.7 * Double(expectedSteps))
        var lastChange = system.now()
        var lastSeen = start
        var everMoved = false
        while system.now() < deadline {
            if Task.isCancelled { return false }
            await system.sleep(0.04)
            if Task.isCancelled { return false }
            refresh()
            let order = currentOrder()
            let now = order?.currentManagedID
            if now != lastSeen { lastSeen = now; lastChange = system.now(); everMoved = true }
            if let order, let to = order.position(ofDesktop: desktopID), order.currentPosition == to {
                return true
            }
            if everMoved, system.now().timeIntervalSince(lastChange) > 0.9 { return true }
        }
        return everMoved
    }
}

/// Sends the existing press/release sequence, including its nonblocking 20 ms delay.
@MainActor
private enum KeyEventPoster {
    static func post(_ binding: KeyBinding) {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let keyDown = CGEvent(keyboardEventSource: source, virtualKey: binding.keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: binding.keyCode, keyDown: false) else {
            Logger(subsystem: "com.gregorycarter.SpaceStation", category: "SpaceSwitching")
                .error("Failed to create key events")
            return
        }
        keyDown.flags = binding.flags
        keyUp.flags = binding.flags
        keyDown.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { keyUp.post(tap: .cghidEventTap) }
    }
}
