import Foundation
import Cocoa
import Combine
import os.log

/// Tracks the current Space (virtual desktop) and notifies observers of changes
@MainActor
class SpaceTracker: ObservableObject {
    @Published private(set) var currentSpaceIndex: Int = 1
    @Published private(set) var spaces: [SpaceInfo] = [.placeholder]
    /// True while the active Space is a fullscreen app rather than a desktop.
    @Published private(set) var isInFullscreenSpace: Bool = false
    /// Every Space on the focused display (fullscreen included), for stepping with the arrow shortcuts.
    @Published private(set) var spaceOrder: SpaceOrder?
    /// The desktop that was current before the present one, so the switcher can open on it and
    /// open + Return toggles between the last two Spaces.
    @Published private(set) var previousSpaceID: String?
    private var history = SpaceHistory()
    @Published private(set) var isTrackingAvailable: Bool = true
    @Published private(set) var hasAccessibilityPermission: Bool = false
    /// Set when Accessibility isn't granted and the build's signature suggests why.
    @Published private(set) var accessibilityHint: CodeSigning.AccessibilityHint?
    /// True when "Switch to Desktop N" is enabled for every desktop that exists (up to 9).
    @Published private(set) var hasKeyboardShortcutsEnabled: Bool = false
    /// Desktops (1-based, up to 9) whose "Switch to Desktop N" shortcut is not enabled.
    @Published private(set) var missingShortcuts: [Int] = []
    /// Desktops (1-based) whose "Switch to Desktop N" shortcut is enabled in the preferences but
    /// that macOS did not act on when it was sent, which means the Dock's copy of the shortcuts is
    /// stale. Switching to these steps with the arrow shortcuts instead until the Dock is restarted.
    @Published private(set) var staleShortcutDesktops: Set<Int> = []

    /// The current desktop Space (never empty; falls back to a placeholder).
    var currentSpace: SpaceInfo {
        spaces.first { $0.index == currentSpaceIndex } ?? spaces.first ?? .placeholder
    }

    /// Whether SpaceStation may restart the Dock automatically when macOS ignores a Space shortcut.
    var allowAutomaticDockRestart: () -> Bool = { false }

    private var workspaceObservers: [NSObjectProtocol] = []
    private var appObservers: [NSObjectProtocol] = []
    private var activeSwitchTask: Task<Void, Never>?
    private var wakeRecoveryTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "com.gregorycarter.SpaceStation", category: "SpaceTracker")
    private let accessibility: AccessibilityController
    private let switchExecutor: SpaceSwitchExecutor
    private let recovery: ShortcutRecovery
    private var subscriptions = Set<AnyCancellable>()

    init(recovery: ShortcutRecovery? = nil) {
        accessibility = AccessibilityController()
        switchExecutor = SpaceSwitchExecutor()
        self.recovery = recovery ?? ShortcutRecovery()
        accessibility.$isTrusted
            .sink { [weak self] trusted in
                guard let self, self.hasAccessibilityPermission != trusted else { return }
                self.hasAccessibilityPermission = trusted
            }
            .store(in: &subscriptions)
        accessibility.$hint
            .sink { [weak self] hint in
                guard let self, self.accessibilityHint != hint else { return }
                self.accessibilityHint = hint
            }
            .store(in: &subscriptions)
        checkAccessibilityPermission()
        checkKeyboardShortcuts()
        setupObservers()
        updateCurrentSpace()
        accessibility.startMonitoring()
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            scheduleProactiveShortcutHealthCheck(delay: 1.5)
        }
    }

    deinit {
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        for observer in appObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        activeSwitchTask?.cancel()
        wakeRecoveryTask?.cancel()
    }

    // Keep the existing observable interface for views and controllers.
    func checkAccessibilityPermission() { accessibility.check() }
    func requestAccessibilityPermission() { accessibility.request() }
    func openAccessibilitySettings() { accessibility.openSettings() }
    func resetAndRequestPermission(openSettings: Bool = true) {
        accessibility.resetAndRequest(openSettings: openSettings)
    }

    // MARK: - Keyboard Shortcuts Check

    func checkKeyboardShortcuts() {
        // "Switch to Desktop N" shortcuts live in com.apple.symbolichotkeys,
        // keys 118-126 (Desktop 1-9). macOS only offers (and enables) them for
        // desktops that exist, so a Mac with 7 desktops can have 6 of 7 enabled.
        let hotkeys = SystemShortcuts.current()
        let missing = SystemShortcuts.missingDesktopShortcuts(spaceCount: spaces.count, in: hotkeys)
        let allEnabled = missing.isEmpty
        let changed = missingShortcuts != missing || hasKeyboardShortcutsEnabled != allEnabled
        if missingShortcuts != missing { missingShortcuts = missing }
        if hasKeyboardShortcutsEnabled != allEnabled { hasKeyboardShortcutsEnabled = allEnabled }
        if changed {
            let summary = allEnabled ? "all enabled" : "missing for desktops \(missing)"
            logger.info("Keyboard shortcuts: \(summary, privacy: .public)")
        }
    }

    // MARK: - Space & Lifecycle Observers

    private func setupObservers() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateCurrentSpace() }
        })

        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake(resetCooldown: true) }
        })

        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleSystemWake(resetCooldown: false) }
            })
        }

        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake(resetCooldown: false) }
        })

        logger.debug("Space and wake observers registered")
    }

    private func handleSystemWake(resetCooldown: Bool) {
        if resetCooldown { recovery.resetCooldown() }
        updateCurrentSpace()
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        scheduleProactiveShortcutHealthCheck(delay: 1.2)
    }

    /// After wake, unlock, launch or display changes, checks whether WindowServer's live
    /// SymbolicHotKey table has drifted from `com.apple.symbolichotkeys` and silently reloads
    /// it via `activateSettings -u` (no Dock restart, no flicker).
    private func scheduleProactiveShortcutHealthCheck(delay: TimeInterval) {
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.healDriftedShortcutsIfNeeded()
        }
    }

    private func healDriftedShortcutsIfNeeded() async {
        updateCurrentSpace()
        let hotkeys = SystemShortcuts.current()
        let driftedDesktops = SystemShortcuts.driftedDesktopShortcuts(spaceCount: spaces.count, in: hotkeys)
        let moveDrifted = SystemShortcuts.hasDriftedMoveShortcuts(in: hotkeys)
        guard !driftedDesktops.isEmpty || moveDrifted else { return }

        logger.warning("WindowServer dropped shortcuts (desktops=\(driftedDesktops, privacy: .public), move=\(moveDrifted, privacy: .public)); reloading via activateSettings")
        let reloaded = await recovery.reloadSymbolicHotKeys()
        guard reloaded, !Task.isCancelled else { return }
        // Clear any stale flags for desktops whose live shortcut is enabled again.
        let healed = staleShortcutDesktops.filter { SystemShortcuts.isLiveSymbolicHotKeyEnabled(SystemShortcuts.ID.switchToDesktop($0)) }
        if !healed.isEmpty { staleShortcutDesktops.subtract(healed) }
        checkKeyboardShortcuts()
    }

    private func updateCurrentSpace() {
        let snapshot = readSpaces()
        let isFullscreen = snapshot.currentIndex == nil
        // In a fullscreen Space there is no desktop index; keep the last known one.
        let newIndex = snapshot.currentIndex ?? currentSpaceIndex

        let spacesChanged = snapshot.spaces != spaces
        let indexChanged = newIndex != currentSpaceIndex
        let fullscreenChanged = isFullscreen != isInFullscreenSpace

        if spacesChanged || indexChanged || fullscreenChanged {
            logger.info("Space changed: index=\(newIndex), total=\(snapshot.spaces.count), fullscreen=\(isFullscreen)")
        }

        if spacesChanged { spaces = snapshot.spaces }
        if indexChanged { currentSpaceIndex = newIndex }
        if fullscreenChanged { isInFullscreenSpace = isFullscreen }
        recordPreviousSpace()
        // The set of shortcuts that matter depends on how many desktops exist.
        if spacesChanged { checkKeyboardShortcuts() }
    }

    private func recordPreviousSpace() {
        guard !switchExecutor.isStepping else { return }
        let current = isInFullscreenSpace ? nil : spaces.first(where: { $0.index == currentSpaceIndex })?.id
        history.record(currentDesktopID: current == SpaceInfo.placeholder.id ? nil : current)
        if previousSpaceID != history.previousID { previousSpaceID = history.previousID }
    }

    /// `currentIndex` is nil when the active Space is not a desktop (e.g. a fullscreen app).
    private func readSpaces() -> SpaceSnapshot.Desktops {
        let fallback = SpaceSnapshot.Desktops.placeholder
        let conn = CGSMainConnectionID()

        guard conn != 0 else {
            logger.warning("Failed to get CGS connection ID")
            if isTrackingAvailable { isTrackingAvailable = false }
            return fallback
        }

        guard let spacesRef = CGSCopyManagedDisplaySpaces(conn),
              let displays = spacesRef as? [[String: Any]] else {
            logger.warning("Failed to get managed display spaces")
            if isTrackingAvailable { isTrackingAvailable = false }
            return fallback
        }

        if !isTrackingAvailable { isTrackingAvailable = true }
        let snapshot = SpaceSnapshot.parse(displays: displays, focusedDisplayUUID: Self.focusedDisplayUUID())
        if spaceOrder != snapshot?.order { spaceOrder = snapshot?.order }

        guard let desktops = snapshot?.desktops else {
            logger.debug("No spaces found, returning defaults")
            return fallback
        }
        return desktops
    }

    /// UUID string of the display with keyboard focus, if it can be determined.
    private static func focusedDisplayUUID() -> String? {
        guard let screen = NSScreen.main,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    // MARK: - Space Switching

    enum SwitchOutcome: Equatable {
        /// A shortcut was sent (or stepping toward the Space has begun).
        case started
        case alreadyCurrent
        case needsAccessibility
        /// macOS has neither a "Switch to Desktop N" shortcut for this Space nor usable
        /// "Move left/right a space" shortcuts to step to it.
        case unavailable
    }

    /// Switch to a desktop. Uses the user's "Switch to Desktop N" shortcut when macOS has one
    /// enabled (Desktops 1-9), and otherwise steps there with the "Move left/right a space"
    /// shortcuts, which works for any number of Spaces. Never posts a key that isn't one of
    /// macOS's own enabled shortcuts, since it would otherwise land in the frontmost app.
    @discardableResult
    func switchTo(_ space: SpaceInfo) -> SwitchOutcome {
        guard space.id != SpaceInfo.placeholder.id else { return .unavailable }
        if !isInFullscreenSpace && space.index == currentSpaceIndex { return .alreadyCurrent }

        // Re-check permission before attempting
        checkAccessibilityPermission()
        guard hasAccessibilityPermission else {
            logger.warning("Cannot switch space - no accessibility permission")
            requestAccessibilityPermission()
            return .needsAccessibility
        }

        let hotkeys = SystemShortcuts.current()
        let hasDirect = !staleShortcutDesktops.contains(space.index) && SystemShortcuts.switchToDesktop(space.index, in: hotkeys) != nil
        let canStep = spaceOrder.flatMap { SpaceStepper.plan(order: $0, to: space.id) } != nil
            && SystemShortcuts.moveLeftASpace(in: hotkeys) != nil
            && SystemShortcuts.moveRightASpace(in: hotkeys) != nil
        guard hasDirect || canStep else {
            logger.warning("Space \(space.index) has no shortcut and can't be stepped to")
            checkKeyboardShortcuts()
            return .unavailable
        }

        // Cancel any previous in-flight switch so rapid picks don't race or falsely mark spaces stale.
        activeSwitchTask?.cancel()
        switchExecutor.cancel()
        activeSwitchTask = Task { @MainActor [weak self] in
            await self?.performSwitch(to: space, allowDockRestart: true)
        }
        return .started
    }

    private func performSwitch(to space: SpaceInfo, allowDockRestart: Bool) async {
        guard !Task.isCancelled else { return }
        let hotkeys = SystemShortcuts.current()
        var useDirectShortcut = !staleShortcutDesktops.contains(space.index)
        #if DEBUG
        // Test hook (Debug builds only): force the arrow-key stepping path.
        if ProcessInfo.processInfo.environment["SPACESTATION_DEBUG_FORCE_STEP"] != nil { useDirectShortcut = false }
        #endif

        if useDirectShortcut, let direct = SystemShortcuts.switchToDesktop(space.index, in: hotkeys) {
            logger.info("Switching to space \(space.index) with its shortcut")
            let arrived = await switchExecutor.postAndConfirm(
                direct,
                isDestination: { [self] in !isInFullscreenSpace && currentSpaceIndex == space.index },
                refresh: { [self] in updateCurrentSpace() })
            guard !Task.isCancelled else { return }
            if arrived {
                if staleShortcutDesktops.remove(space.index) != nil {
                    logger.info("Shortcut for space \(space.index) works again")
                }
                return
            }

            // First try a flicker-free WindowServer reload if the live hotkey table drifted.
            let hotkeyID = SystemShortcuts.ID.switchToDesktop(space.index)
            if !SystemShortcuts.isLiveSymbolicHotKeyEnabled(hotkeyID), await recovery.reloadSymbolicHotKeys() {
                guard !Task.isCancelled else { return }
                let retried = await switchExecutor.postAndConfirm(
                    direct,
                    timeout: 0.5,
                    isDestination: { [self] in !isInFullscreenSpace && currentSpaceIndex == space.index },
                    refresh: { [self] in updateCurrentSpace() })
                guard !Task.isCancelled else { return }
                if retried {
                    staleShortcutDesktops.remove(space.index)
                    return
                }
            }

            logger.warning("Shortcut for space \(space.index) was ignored; the Dock's shortcuts look stale")

            // If automatic Dock restart is on, restart Dock, wait for it to finish relaunching,
            // clear the stale set, and complete the user's switch instead of stepping into a dead Dock.
            if allowDockRestart, await recovery.restartDockAutomaticallyIfAllowed(enabled: allowAutomaticDockRestart()) {
                guard !Task.isCancelled else { return }
                if !staleShortcutDesktops.isEmpty { staleShortcutDesktops = [] }
                updateCurrentSpace()
                if !isInFullscreenSpace && currentSpaceIndex == space.index { return }
                await performSwitch(to: space, allowDockRestart: false)
                return
            }

            // Otherwise record the stale desktop for Settings and step while Dock is still alive.
            staleShortcutDesktops.insert(space.index)
            await performStep(to: space, hotkeys: SystemShortcuts.current(), allowDockRestart: false)
            return
        }

        await performStep(to: space, hotkeys: hotkeys, allowDockRestart: allowDockRestart)
    }

    /// Steps to `space` with the "Move left/right a space" shortcuts, and recovers if Dock
    /// ignores even the arrow shortcuts (e.g. after sleep/wake).
    private func performStep(to space: SpaceInfo, hotkeys: [String: Any]?, allowDockRestart: Bool) async {
        guard !Task.isCancelled else { return }
        guard let order = spaceOrder, let plan = SpaceStepper.plan(order: order, to: space.id) else {
            logger.warning("Space \(space.index) has no shortcut and can't be stepped to")
            checkKeyboardShortcuts()
            return
        }
        // Both directions are needed: the first plan may need a correction the other way.
        guard let left = SystemShortcuts.moveLeftASpace(in: hotkeys),
              let right = SystemShortcuts.moveRightASpace(in: hotkeys) else {
            logger.warning("Space \(space.index) has no shortcut and the Move a space shortcuts are off")
            return
        }

        logger.info("Stepping \(plan.steps) to space \(space.index)")
        guard let task = switchExecutor.start(
            to: space.id, firstPlan: plan, moveLeft: left, moveRight: right,
            currentOrder: { [self] in spaceOrder },
            refresh: { [self] in updateCurrentSpace() }
        ) else { return }

        let outcome = await task.value
        guard !Task.isCancelled, outcome == .stalled else { return }

        // Even Move left/right a space didn't move the Space: try reloading shortcuts or restarting Dock.
        if SystemShortcuts.hasDriftedMoveShortcuts(in: hotkeys), await recovery.reloadSymbolicHotKeys() {
            guard !Task.isCancelled else { return }
            updateCurrentSpace()
            if !isInFullscreenSpace && currentSpaceIndex == space.index { return }
            await performStep(to: space, hotkeys: SystemShortcuts.current(), allowDockRestart: false)
            return
        }

        if allowDockRestart, await recovery.restartDockAutomaticallyIfAllowed(enabled: allowAutomaticDockRestart()) {
            guard !Task.isCancelled else { return }
            if !staleShortcutDesktops.isEmpty { staleShortcutDesktops = [] }
            updateCurrentSpace()
            if !isInFullscreenSpace && currentSpaceIndex == space.index { return }
            await performSwitch(to: space, allowDockRestart: false)
            return
        }

        if SystemShortcuts.switchToDesktop(space.index, in: hotkeys) != nil {
            staleShortcutDesktops.insert(space.index)
        }
    }

    // MARK: - Repairing stale shortcuts

    /// Restarts the Dock, which reloads the "Switch to Desktop N" shortcuts. It relaunches by
    /// itself within a second and needs no permission.
    func restartDock() {
        activeSwitchTask?.cancel()
        switchExecutor.cancel()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let restarted = await self.recovery.restartDockAndWait()
            if restarted {
                if !self.staleShortcutDesktops.isEmpty { self.staleShortcutDesktops = [] }
                self.updateCurrentSpace()
            }
        }
    }
}

// MARK: - Private Core Graphics APIs

// CGSConnectionID is a C `int` (32-bit), so it must be Int32, not Int.
typealias CGSConnectionID = Int32

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ connection: CGSConnectionID) -> CFArray?
