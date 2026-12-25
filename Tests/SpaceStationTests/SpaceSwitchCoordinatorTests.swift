import XCTest

/// Runs whole switches against a pretend Mac: real executor, recovery and coordinator, fake
/// keyboard, WindowServer, Dock and clock.
@MainActor
final class SpaceSwitchCoordinatorTests: XCTestCase {
    @MainActor
    private final class Mac {
        var clock: TimeInterval = 1000
        var keys: [CGKeyCode] = []
        var reloads = 0
        var kills = 0
        var current = 0

        var directWorks = true
        var arrowsWork = true
        /// Hotkey IDs that WindowServer reports as off.
        var liveOff: Set<Int> = []
        var reloadFixes: (Mac) -> Void = { _ in }
        var restartFixes: (Mac) -> Void = { _ in }
        var allowRestart = true
        var arrowsEnabled = true
        var relaunchDelay: TimeInterval = 0.2

        private var pid: pid_t? = 100
        private var nextPID: pid_t = 101
        private var goneAt: TimeInterval?

        /// Desktops D1-D4, as on a second display whose shortcuts start at 1 + offset.
        let spaces: [SpaceInfo]
        init(shortcutOffset: Int = 0) {
            spaces = (1...4).map { SpaceInfo(id: "D\($0)", index: $0, shortcutNumber: $0 + shortcutOffset) }
        }

        static let digitKeys: [CGKeyCode] = [18, 19, 20, 21, 23, 22, 26, 28, 25]
        static let left: CGKeyCode = 123, right: CGKeyCode = 124

        var hotkeys: [String: Any] {
            var entries: [String: Any] = [:]
            for n in 1...9 {
                entries[String(117 + n)] = ["enabled": 1, "value": ["parameters": [65535, Int(Self.digitKeys[n - 1]), 262_144]]]
            }
            if !arrowsEnabled { for id in ["79", "81"] { entries[id] = ["enabled": 0] } }
            return ["AppleSymbolicHotKeys": entries]
        }

        private func press(_ key: CGKeyCode) {
            keys.append(key)
            guard dockPID != nil else { return }
            if key == Self.left { if arrowsWork { current = max(0, current - 1) } }
            else if key == Self.right { if arrowsWork { current = min(spaces.count - 1, current + 1) } }
            else if directWorks, let number = Self.digitKeys.firstIndex(of: key).map({ $0 + 1 }),
                    let target = spaces.firstIndex(where: { $0.shortcutNumber == number }) { current = target }
        }

        var dockPID: pid_t? {
            if let gone = goneAt, clock >= gone + relaunchDelay { replaceDock() }
            return pid
        }

        func replaceDock() {
            pid = nextPID
            nextPID += 1
            goneAt = nil
            restartFixes(self)
        }

        lazy var recovery = ShortcutRecovery(system: .init(
            reloadSymbolicHotKeys: { [unowned self] in reloads += 1; reloadFixes(self); return true },
            dockProcessIdentifier: { [unowned self] in dockPID },
            killDock: { [unowned self] in kills += 1; pid = nil; goneAt = clock; return true },
            now: { [unowned self] in Date(timeIntervalSince1970: clock) },
            sleep: { [unowned self] in clock += $0; await Task.yield() }))

        lazy var executor = SpaceSwitchExecutor(system: .init(
            post: { [unowned self] in press($0.keyCode) },
            now: { [unowned self] in Date(timeIntervalSince1970: clock) },
            sleep: { [unowned self] in clock += $0; await Task.yield() }), interval: 0.1)

        lazy var coordinator = SpaceSwitchCoordinator(
            environment: .init(
                hotkeys: { [unowned self] in hotkeys },
                isLiveEnabled: { [unowned self] in !liveOff.contains($0) },
                refresh: {},
                isCurrent: { [unowned self] in spaces[current].id == $0.id },
                order: { [unowned self] in
                    SpaceOrder(entries: spaces.map { .init(managedID: $0.index, desktopID: $0.id) },
                               currentManagedID: spaces[current].index)
                },
                allowsDockRestart: { [unowned self] in allowRestart }),
            executor: executor, recovery: recovery)

        func go(to index: Int) async { await coordinator.perform(spaces[index - 1]) }
        var usedArrows: Bool { keys.contains(Self.left) || keys.contains(Self.right) }
    }

    func testAWorkingShortcutIsSentOnceAndNothingIsRepaired() async {
        let mac = Mac()
        await mac.go(to: 3)
        XCTAssertEqual(mac.current, 2)
        XCTAssertEqual(mac.keys, [20])
        XCTAssertEqual(mac.reloads, 0)
        XCTAssertEqual(mac.kills, 0)
    }

    func testReloadIsTriedBeforeTheDockIsRestarted() async {
        let mac = Mac()
        mac.directWorks = false   // Ignored although WindowServer says it is on, as seen on macOS 27.
        mac.reloadFixes = { $0.directWorks = true }
        await mac.go(to: 3)
        XCTAssertEqual(mac.current, 2)
        XCTAssertEqual(mac.reloads, 1)
        XCTAssertEqual(mac.kills, 0)
        XCTAssertFalse(mac.usedArrows)
    }

    func testDockRestartFinishesTheSwitchWithoutArrows() async {
        let mac = Mac()
        mac.directWorks = false
        mac.restartFixes = { $0.directWorks = true }
        await mac.go(to: 3)
        XCTAssertEqual(mac.current, 2)
        XCTAssertEqual(mac.kills, 1)
        XCTAssertFalse(mac.usedArrows)
        XCTAssertTrue(mac.coordinator.staleDesktops.isEmpty)
    }

    func testArrowsAreOnlyTheLastResortAndTheShortcutIsMarkedStale() async {
        let mac = Mac()
        mac.directWorks = false
        await mac.go(to: 3)
        XCTAssertEqual(mac.current, 2)
        XCTAssertEqual(mac.keys, [20, 20, 20, 20, 124, 124], "direct, reload, restart, direct, reload, then step")
        XCTAssertEqual(mac.kills, 1)
        XCTAssertEqual(mac.coordinator.staleDesktops, [3])
    }

    func testWithoutPermissionTheDockIsLeftAlone() async {
        let mac = Mac()
        mac.directWorks = false
        mac.allowRestart = false
        await mac.go(to: 3)
        XCTAssertEqual(mac.kills, 0)
        XCTAssertEqual(mac.current, 2)
        XCTAssertEqual(mac.coordinator.staleDesktops, [3])
    }

    func testAPickMadeWhileTheDockIsAwayWaitsAndWins() async {
        let mac = Mac()
        mac.directWorks = false
        mac.relaunchDelay = 15.6
        mac.restartFixes = { $0.directWorks = true }
        let first = Task { await mac.go(to: 2) }
        while !mac.recovery.isRestartingDock { await Task.yield() }
        let sentBefore = mac.keys.count
        first.cancel()
        await mac.go(to: 4)
        await first.value
        XCTAssertEqual(mac.current, 3)
        XCTAssertEqual(mac.keys.count, sentBefore + 1, "nothing is sent until the Dock is back")
        XCTAssertEqual(mac.kills, 1)
        XCTAssertTrue(mac.coordinator.staleDesktops.isEmpty)
    }

    func testArrowShortcutsThatStayOffAreNeverSentAndTheSwitchEnds() async {
        let mac = Mac()
        mac.liveOff = [79, 81, 120]
        await mac.go(to: 3)
        XCTAssertEqual(mac.keys, [], "a shortcut that is off would land in the frontmost app")
        XCTAssertLessThanOrEqual(mac.reloads, 3)
        XCTAssertEqual(mac.kills, 1)
    }

    func testStalledArrowsAreReloadedOncePerAttempt() async {
        let mac = Mac()
        mac.directWorks = false
        mac.arrowsWork = false
        mac.allowRestart = false
        await mac.go(to: 2)
        XCTAssertEqual(mac.keys, [19, 19, 124, 124])
        XCTAssertEqual(mac.current, 0)
    }

    // MARK: - Going back to the direct shortcut

    private func macWithStaleShortcut(allowRestart: Bool) async -> Mac {
        let mac = Mac()
        mac.directWorks = false
        mac.allowRestart = allowRestart
        await mac.go(to: 3)
        XCTAssertEqual(mac.coordinator.staleDesktops, [3])
        mac.current = 0
        mac.keys = []
        mac.directWorks = true
        return mac
    }

    func testAStaleShortcutIsSteppedToUntilSomethingChanges() async {
        let mac = await macWithStaleShortcut(allowRestart: false)
        await mac.go(to: 3)
        XCTAssertEqual(mac.keys, [124, 124])
    }

    func testAStaleShortcutIsRetriedAfterWakeOrADisplayChange() async {
        let mac = await macWithStaleShortcut(allowRestart: false)
        mac.coordinator.forgetStaleShortcuts()
        await mac.go(to: 3)
        XCTAssertEqual(mac.keys, [20])
    }

    func testAStaleShortcutIsRetriedOnceTheDockHasBeenReplaced() async {
        let mac = await macWithStaleShortcut(allowRestart: false)
        mac.replaceDock()   // e.g. `killall Dock` in Terminal
        await mac.go(to: 3)
        XCTAssertEqual(mac.keys, [20])
        XCTAssertTrue(mac.coordinator.staleDesktops.isEmpty)
    }

    func testAStaleShortcutIsRetriedOnceTheDockMayBeRestartedAgain() async {
        let mac = await macWithStaleShortcut(allowRestart: true)
        mac.clock += DockRestartPolicy.cooldown
        await mac.go(to: 3)
        XCTAssertEqual(mac.keys, [20])
    }

    func testAStaleShortcutIsStillUsedWhenTheArrowShortcutsAreTurnedOff() async {
        let mac = Mac()
        mac.arrowsEnabled = false
        mac.allowRestart = false
        mac.directWorks = false
        await mac.go(to: 3)
        XCTAssertFalse(mac.usedArrows)
        XCTAssertTrue(mac.coordinator.canReach(mac.spaces[2]))
        mac.directWorks = true
        await mac.go(to: 3)
        XCTAssertEqual(mac.current, 2)
        XCTAssertTrue(mac.coordinator.staleDesktops.isEmpty)
    }

    // MARK: - Several displays, and repairs outside a switch

    func testASecondDisplayUsesMacOSNumbering() async {
        let mac = Mac(shortcutOffset: 3)
        await mac.go(to: 2)
        XCTAssertEqual(mac.keys, [23], "the second desktop here is macOS's Desktop 5")
        XCTAssertEqual(mac.current, 1)
        XCTAssertEqual(mac.kills, 0)
    }

    func testDriftedShortcutsAreReloadedProactively() async {
        let mac = Mac()
        await mac.coordinator.reloadDriftedShortcuts(desktops: [1, 2, 3])
        XCTAssertEqual(mac.reloads, 0)
        mac.liveOff = [118]
        await mac.coordinator.reloadDriftedShortcuts(desktops: [1, 2, 3])
        XCTAssertEqual(mac.reloads, 1)
    }

    func testRestartingByHandClearsStaleShortcuts() async {
        let mac = await macWithStaleShortcut(allowRestart: false)
        await mac.coordinator.restartDock()
        XCTAssertEqual(mac.kills, 1)
        XCTAssertTrue(mac.coordinator.staleDesktops.isEmpty)
    }
}
