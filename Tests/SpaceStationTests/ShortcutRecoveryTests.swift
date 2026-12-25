import XCTest

@MainActor
final class ShortcutRecoveryTests: XCTestCase {
    func testReloadSymbolicHotKeysWaitsBrieflyOnlyOnSuccess() async {
        var sleeps: [TimeInterval] = []
        let okRecovery = ShortcutRecovery(system: .init(
            reloadSymbolicHotKeys: { true },
            dockProcessIdentifier: { 100 },
            killDock: { true },
            now: Date.init,
            sleep: { sleeps.append($0) }))
        let ok = await okRecovery.reloadSymbolicHotKeys()
        XCTAssertTrue(ok)
        XCTAssertEqual(sleeps, [0.08])

        sleeps.removeAll()
        let failRecovery = ShortcutRecovery(system: .init(
            reloadSymbolicHotKeys: { false },
            dockProcessIdentifier: { 100 },
            killDock: { true },
            now: Date.init,
            sleep: { sleeps.append($0) }))
        let failed = await failRecovery.reloadSymbolicHotKeys()
        XCTAssertFalse(failed)
        XCTAssertTrue(sleeps.isEmpty)
    }

    func testRestartDockWaitsForReplacementPIDAndSettleDelay() async {
        var clock = Date(timeIntervalSince1970: 1000)
        var polls = 0
        var sleeps: [TimeInterval] = []
        var killed = 0
        let recovery = ShortcutRecovery(system: .init(
            reloadSymbolicHotKeys: { true },
            dockProcessIdentifier: {
                polls += 1
                // The old Dock (100) is still listed for two polls before the new one (200) appears.
                return polls >= 4 ? 200 : 100
            },
            killDock: { killed += 1; return true },
            now: { clock },
            sleep: { interval in
                sleeps.append(interval)
                clock = clock.addingTimeInterval(interval)
            }))

        let restarted = await recovery.restartDockAndWait()
        XCTAssertTrue(restarted)
        XCTAssertEqual(killed, 1)
        XCTAssertEqual(sleeps, [0.05, 0.05, ShortcutRecovery.dockSettleDelay])
    }

    func testAutomaticDockRestartHonoursEnabledCooldownAndWakeReset() async {
        var clock = Date(timeIntervalSince1970: 10_000)
        var kills = 0
        var pid: pid_t = 100
        let recovery = ShortcutRecovery(system: .init(
            reloadSymbolicHotKeys: { true },
            dockProcessIdentifier: { pid },
            killDock: { kills += 1; pid += 1; return true },
            now: { clock },
            sleep: { clock = clock.addingTimeInterval($0) }))

        let whenOff = await recovery.recoverDock(restartAllowed: false)
        XCTAssertEqual(whenOff, .notAllowed)
        XCTAssertEqual(kills, 0)

        let first = await recovery.recoverDock(restartAllowed: true)
        XCTAssertEqual(first, .recovered)
        XCTAssertEqual(kills, 1)

        clock = clock.addingTimeInterval(60)
        let duringCooldown = await recovery.recoverDock(restartAllowed: true)
        XCTAssertEqual(duringCooldown, .notAllowed)
        XCTAssertEqual(kills, 1)

        // Waking from sleep clears the cooldown so recovery works on the fresh wake cycle.
        recovery.resetCooldown()
        let afterWake = await recovery.recoverDock(restartAllowed: true)
        XCTAssertEqual(afterWake, .recovered)
        XCTAssertEqual(kills, 2)
    }

    /// A Dock that launchd relaunches only after `delay` seconds (nil: never).
    private func recovery(relaunchAfter delay: TimeInterval?, initialPID: pid_t? = 100,
                          kills: @escaping () -> Void = {}) -> (ShortcutRecovery, clock: () -> TimeInterval) {
        var clock: TimeInterval = 0
        var pid = initialPID
        var goneAt: TimeInterval? = initialPID == nil ? 0 : nil
        let recovery = ShortcutRecovery(system: .init(
            reloadSymbolicHotKeys: { true },
            dockProcessIdentifier: {
                if let gone = goneAt, let delay, clock >= gone + delay { pid = 200 }
                return pid
            },
            killDock: { kills(); pid = nil; goneAt = clock; return true },
            now: { Date(timeIntervalSince1970: clock) },
            sleep: { clock += $0; await Task.yield() }))
        return (recovery, { clock })
    }

    func testWaitsForADockThatTakesFifteenSecondsToComeBack() async {
        let (recovery, clock) = recovery(relaunchAfter: 15.6)
        let restarted = await recovery.restartDockAndWait()
        XCTAssertTrue(restarted)
        XCTAssertGreaterThanOrEqual(clock(), 15.6 + ShortcutRecovery.dockSettleDelay - 0.001)
    }

    func testReportsFailureWhenTheDockNeverComesBack() async {
        let (recovery, _) = recovery(relaunchAfter: nil)
        let result = await recovery.recoverDock(restartAllowed: true)
        XCTAssertEqual(result, .unavailable)
        XCTAssertFalse(recovery.isRestartingDock)
    }

    func testAMissingDockIsWaitedForRatherThanKilled() async {
        var kills = 0
        let (recovery, _) = recovery(relaunchAfter: 5, initialPID: nil, kills: { kills += 1 })
        let result = await recovery.recoverDock(restartAllowed: false)
        XCTAssertEqual(result, .recovered)
        XCTAssertEqual(kills, 0)
    }

    func testRepeatedRequestsShareOneRestartEvenIfTheFirstIsCancelled() async {
        var kills = 0
        let (recovery, _) = recovery(relaunchAfter: 10, kills: { kills += 1 })
        let first = Task { await recovery.restartDockAndWait() }
        while !recovery.isRestartingDock { await Task.yield() }
        first.cancel()
        async let second = recovery.restartDockAndWait()
        async let third = recovery.restartDockAndWait()
        let results = await [second, third]
        XCTAssertEqual(results, [true, true])
        XCTAssertEqual(kills, 1)
        XCTAssertFalse(recovery.isRestartingDock)
    }
}
