import Combine
import Foundation
import os.log

/// Carries out one switch at a time and decides what to do when macOS ignores a shortcut.
///
/// The order is always the same, and each repair is tried at most once per attempt, so a switch
/// always finishes:
/// 1. Send the direct shortcut (or step with the arrow shortcuts if there is no usable direct one).
/// 2. If ignored, reload the shortcuts (`activateSettings -u`, no flicker) and send it once more.
/// 3. If still ignored, restart the Dock if the user allows it, and repeat 1 and 2.
/// 4. Otherwise mark the shortcut stale and step there.
///
/// A shortcut that WindowServer reports as off is never sent: it would land in the frontmost app.
@MainActor
final class SpaceSwitchCoordinator: ObservableObject {
    /// What the coordinator needs to know about the Mac. Injectable so the whole flow can be tested.
    struct Environment {
        var hotkeys: @MainActor () -> [String: Any]?
        var isLiveEnabled: @MainActor (Int) -> Bool
        /// Re-reads the Spaces from WindowServer.
        var refresh: @MainActor () -> Void
        var isCurrent: @MainActor (SpaceInfo) -> Bool
        var order: @MainActor () -> SpaceOrder?
        var allowsDockRestart: @MainActor () -> Bool
    }

    private enum Attempt { case arrived, ignored, gaveUp, cancelled }

    /// "Switch to Desktop N" numbers that macOS ignored even after the repairs above. Those Spaces
    /// are stepped to until something suggests the shortcut may work again.
    @Published private(set) var staleDesktops: Set<Int> = []

    private let environment: Environment
    private let executor: SpaceSwitchExecutor
    private let recovery: ShortcutRecovery
    private var staleSince: Date?
    private var staleDockPID: pid_t?
    // Recovery steps are logged at `notice` or above so they are kept on disk and can be counted later.
    private let logger = Logger(subsystem: "com.gregorycarter.SpaceStation", category: "SpaceRecovery")

    init(environment: Environment, executor: SpaceSwitchExecutor, recovery: ShortcutRecovery) {
        self.environment = environment
        self.executor = executor
        self.recovery = recovery
    }

    // MARK: - Switching

    /// Whether any enabled macOS shortcut can reach `space`.
    func canReach(_ space: SpaceInfo) -> Bool {
        let hotkeys = environment.hotkeys()
        return directBinding(for: space, in: hotkeys) != nil || canStep(to: space, in: hotkeys)
    }

    func perform(_ space: SpaceInfo) async {
        // Keys sent while the Dock is away are lost, so a pick made meanwhile waits for it.
        await recovery.waitForRestartInProgress()
        guard !Task.isCancelled else { return }
        forgetStaleShortcutsIfWorthRetrying()
        environment.refresh()
        if environment.isCurrent(space) { return }

        guard await attempt(space) == .ignored, !Task.isCancelled else { return }

        switch await recovery.recoverDock(restartAllowed: environment.allowsDockRestart()) {
        case .recovered:
            forgetStaleShortcuts()
            guard !Task.isCancelled else { return }
            environment.refresh()
            if environment.isCurrent(space) { return }
            guard await attempt(space) == .ignored, !Task.isCancelled else { return }
            logger.warning("Desktop \(space.shortcutNumber) was still ignored after restarting the Dock")
        case .notAllowed:
            break
        case .unavailable:
            logger.error("Gave up switching: the Dock isn't running")
            return
        }
        guard !Task.isCancelled else { return }

        let hotkeys = environment.hotkeys()
        guard directBinding(for: space, in: hotkeys) != nil else { return }
        let triedDirect = usesDirect(for: space, in: hotkeys)
        markStale(space.shortcutNumber)
        if triedDirect, canStep(to: space, in: hotkeys) { _ = await step(to: space) }
    }

    private func attempt(_ space: SpaceInfo) async -> Attempt {
        usesDirect(for: space, in: environment.hotkeys()) ? await sendDirect(to: space) : await step(to: space)
    }

    private func sendDirect(to space: SpaceInfo) async -> Attempt {
        let number = space.shortcutNumber
        let id = SystemShortcuts.ID.switchToDesktop(number)
        for round in 0..<2 {
            // The second round, or a shortcut that is off in WindowServer, needs a reload first.
            var reloaded = false
            if round == 1 || !environment.isLiveEnabled(id) {
                reloaded = await recovery.reloadSymbolicHotKeys()
                guard !Task.isCancelled else { return .cancelled }
                guard reloaded, environment.isLiveEnabled(id) else { break }
                environment.refresh()
                if environment.isCurrent(space) { return .arrived }
            }
            guard let binding = directBinding(for: space, in: environment.hotkeys()) else { return .gaveUp }
            let arrived = await executor.postAndConfirm(
                binding,
                isDestination: { environment.isCurrent(space) },
                refresh: { environment.refresh() })
            guard !Task.isCancelled else { return .cancelled }
            if arrived {
                if reloaded { logger.notice("Reloading the shortcuts fixed desktop \(number); no Dock restart needed") }
                staleDesktops.remove(number)
                return .arrived
            }
            logger.warning("macOS ignored the shortcut for desktop \(number) (reloaded first: \(reloaded))")
            if reloaded { break }
        }
        return .ignored
    }

    /// Steps to `space` with the "Move left/right a space" shortcuts.
    private func step(to space: SpaceInfo) async -> Attempt {
        for round in 0..<2 {
            var reloaded = false
            if round == 1 || areMoveShortcutsOff {
                reloaded = await recovery.reloadSymbolicHotKeys()
                guard !Task.isCancelled else { return .cancelled }
                guard reloaded, !areMoveShortcutsOff else { break }
                environment.refresh()
                if environment.isCurrent(space) { return .arrived }
            }
            // Both directions are needed: the first plan may need a correction the other way.
            let hotkeys = environment.hotkeys()
            guard let plan = environment.order().flatMap({ SpaceStepper.plan(order: $0, to: space.id) }),
                  let left = SystemShortcuts.moveLeftASpace(in: hotkeys),
                  let right = SystemShortcuts.moveRightASpace(in: hotkeys),
                  let task = executor.start(
                    to: space.id, firstPlan: plan, moveLeft: left, moveRight: right,
                    currentOrder: { [environment] in environment.order() },
                    refresh: { [environment] in environment.refresh() }) else {
                logger.warning("Desktop \(space.shortcutNumber) can't be stepped to")
                return .gaveUp
            }
            let outcome = await task.value
            guard !Task.isCancelled else { return .cancelled }
            switch outcome {
            case .arrived: return .arrived
            case .incomplete: return .gaveUp
            case .cancelled: return .cancelled
            case .stalled: logger.warning("macOS ignored the arrow shortcuts (reloaded first: \(reloaded))")
            }
            if reloaded { break }
        }
        return .ignored
    }

    // MARK: - Choosing a shortcut

    private func directBinding(for space: SpaceInfo, in hotkeys: [String: Any]?) -> KeyBinding? {
        SystemShortcuts.switchToDesktop(space.shortcutNumber, in: hotkeys)
    }

    private func canStep(to space: SpaceInfo, in hotkeys: [String: Any]?) -> Bool {
        environment.order().flatMap { SpaceStepper.plan(order: $0, to: space.id) } != nil
            && SystemShortcuts.moveLeftASpace(in: hotkeys) != nil
            && SystemShortcuts.moveRightASpace(in: hotkeys) != nil
    }

    /// Direct whenever macOS has a shortcut, unless it is known to be ignored and stepping is possible.
    private func usesDirect(for space: SpaceInfo, in hotkeys: [String: Any]?) -> Bool {
        #if DEBUG
        // Test hook (Debug builds only): force the arrow-key stepping path.
        if ProcessInfo.processInfo.environment["SPACESTATION_DEBUG_FORCE_STEP"] != nil { return false }
        #endif
        guard directBinding(for: space, in: hotkeys) != nil else { return false }
        return !staleDesktops.contains(space.shortcutNumber) || !canStep(to: space, in: hotkeys)
    }

    private var areMoveShortcutsOff: Bool {
        SystemShortcuts.hasDriftedMoveShortcuts(in: environment.hotkeys(), isLiveEnabled: { environment.isLiveEnabled($0) })
    }

    // MARK: - Stale shortcuts

    private func markStale(_ number: Int) {
        staleDesktops.insert(number)
        staleSince = recovery.now
        staleDockPID = recovery.dockProcessIdentifier
        logger.notice("Marked the shortcut for desktop \(number) as stale")
    }

    /// Call when the shortcuts may work again: after wake, unlock or a display change.
    func forgetStaleShortcuts() {
        if !staleDesktops.isEmpty { staleDesktops = [] }
        staleSince = nil
        staleDockPID = nil
    }

    /// Goes back to the direct shortcuts if the Dock has been replaced since (by anyone), or if a
    /// Dock restart is allowed again and could therefore repair them.
    private func forgetStaleShortcutsIfWorthRetrying() {
        guard !staleDesktops.isEmpty else { return }
        let dockReplaced = recovery.dockProcessIdentifier != staleDockPID
        let cooledDown = environment.allowsDockRestart()
            && staleSince.map { recovery.now.timeIntervalSince($0) >= DockRestartPolicy.cooldown } ?? true
        if dockReplaced || cooledDown { forgetStaleShortcuts() }
    }

    // MARK: - Repairs outside a switch

    /// Reloads shortcuts that are on in the preferences but off in WindowServer (after wake, unlock,
    /// launch or display changes), before the user runs into them.
    func reloadDriftedShortcuts(desktops: [Int]) async {
        let hotkeys = environment.hotkeys()
        let drifted = SystemShortcuts.driftedDesktopShortcuts(
            desktops: desktops, in: hotkeys, isLiveEnabled: { environment.isLiveEnabled($0) })
        guard !drifted.isEmpty || areMoveShortcutsOff else { return }
        logger.warning("WindowServer dropped shortcuts (desktops=\(drifted, privacy: .public), move=\(self.areMoveShortcutsOff, privacy: .public)); reloading")
        if await recovery.reloadSymbolicHotKeys() { staleDesktops.subtract(drifted) }
    }

    /// Restarts the Dock because the user asked for it.
    func restartDock() async {
        guard await recovery.restartDockAndWait() else { return }
        forgetStaleShortcuts()
        environment.refresh()
    }
}
