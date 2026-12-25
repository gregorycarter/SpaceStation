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
    /// True while the Dock is being restarted; switches picked meanwhile wait for it.
    @Published private(set) var isRestartingDock = false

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
    private lazy var coordinator = SpaceSwitchCoordinator(
        environment: .init(
            hotkeys: { SystemShortcuts.current() },
            isLiveEnabled: { SystemShortcuts.isLiveSymbolicHotKeyEnabled($0) },
            refresh: { [weak self] in self?.updateCurrentSpace() },
            isCurrent: { [weak self] in self?.visibleDesktopIDs.contains($0.id) ?? false },
            order: { [weak self] in self?.spaceOrder },
            allowsDockRestart: { [weak self] in self?.allowAutomaticDockRestart() ?? false }),
        executor: switchExecutor, recovery: recovery)
    /// The desktop showing on each display.
    private var visibleDesktopIDs: Set<String> = []
    private var screenFrames = NSScreen.screens.map(\.frame)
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
        coordinator.$staleDesktops
            .sink { [weak self] stale in
                guard let self, self.staleShortcutDesktops != stale else { return }
                self.staleShortcutDesktops = stale
            }
            .store(in: &subscriptions)
        self.recovery.$isRestartingDock
            .sink { [weak self] restarting in
                guard let self, self.isRestartingDock != restarting else { return }
                self.isRestartingDock = restarting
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
        let missing = SystemShortcuts.missingDesktopShortcuts(desktops: spaces.map(\.shortcutNumber), in: hotkeys)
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
            Task { @MainActor in self?.handleScreenParametersChange() }
        })

        logger.debug("Space and wake observers registered")
    }

    private func handleSystemWake(resetCooldown: Bool) {
        if resetCooldown { recovery.resetCooldown() }
        coordinator.forgetStaleShortcuts()
        recheckSpacesAndShortcuts()
    }

    /// Also sent when only the Dock or menu bar moved, which says nothing about the shortcuts.
    private func handleScreenParametersChange() {
        let frames = NSScreen.screens.map(\.frame)
        if frames != screenFrames {
            screenFrames = frames
            coordinator.forgetStaleShortcuts()
        }
        recheckSpacesAndShortcuts()
    }

    private func recheckSpacesAndShortcuts() {
        updateCurrentSpace()
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        scheduleProactiveShortcutHealthCheck(delay: 1.2)
    }

    /// Shortly after wake, unlock, launch or display changes, repairs shortcuts WindowServer dropped.
    private func scheduleProactiveShortcutHealthCheck(delay: TimeInterval) {
        wakeRecoveryTask?.cancel()
        wakeRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.updateCurrentSpace()
            await self.coordinator.reloadDriftedShortcuts(desktops: self.spaces.map(\.shortcutNumber))
            self.checkKeyboardShortcuts()
        }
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
        visibleDesktopIDs = snapshot?.visibleDesktopIDs ?? []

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
        if visibleDesktopIDs.contains(space.id) { return .alreadyCurrent }

        // Re-check permission before attempting
        checkAccessibilityPermission()
        guard hasAccessibilityPermission else {
            logger.warning("Cannot switch space - no accessibility permission")
            requestAccessibilityPermission()
            return .needsAccessibility
        }

        guard coordinator.canReach(space) else {
            logger.warning("Space \(space.index) has no shortcut and can't be stepped to")
            checkKeyboardShortcuts()
            return .unavailable
        }

        // Only the latest pick counts, so rapid picks don't race or falsely mark shortcuts stale.
        activeSwitchTask?.cancel()
        switchExecutor.cancel()
        activeSwitchTask = Task { @MainActor [coordinator] in await coordinator.perform(space) }
        return .started
    }

    /// Restarts the Dock, which reloads the "Switch to Desktop N" shortcuts. It relaunches by
    /// itself and needs no permission. Asking again while it restarts does nothing.
    func restartDock() {
        guard !isRestartingDock else { return }
        activeSwitchTask?.cancel()
        switchExecutor.cancel()
        Task { @MainActor [coordinator] in await coordinator.restartDock() }
    }
}

// MARK: - Private Core Graphics APIs

// CGSConnectionID is a C `int` (32-bit), so it must be Int32, not Int.
typealias CGSConnectionID = Int32

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CGSConnectionID

@_silgen_name("CGSCopyManagedDisplaySpaces")
func CGSCopyManagedDisplaySpaces(_ connection: CGSConnectionID) -> CFArray?
