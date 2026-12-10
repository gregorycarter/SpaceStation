import XCTest

@MainActor
final class SpaceSwitchExecutorTests: XCTestCase {
    @MainActor
    private final class Simulation {
        var clock = Date(timeIntervalSince1970: 0)
        var sleeps: [TimeInterval] = []
        var keys: [KeyBinding] = []
        var currentID = 1
        var hasOrder = true
        var onRefresh: (Simulation) -> Void = { _ in }
        var history = SpaceHistory()
        var steppingDuringRefresh: [Bool] = []
        let left = KeyBinding(keyCode: 123, flags: .maskControl)
        let right = KeyBinding(keyCode: 124, flags: .maskControl)

        lazy var executor = SpaceSwitchExecutor(system: .init(
            post: { [unowned self] in keys.append($0) },
            now: { [unowned self] in clock },
            sleep: { [unowned self] interval in
                sleeps.append(interval)
                clock = clock.addingTimeInterval(interval)
            }), interval: 0.1)

        init() { history.record(currentDesktopID: "A") }

        var order: SpaceOrder? {
            guard hasOrder else { return nil }
            return SpaceOrder(entries: [
                .init(managedID: 1, desktopID: "A"), .init(managedID: 2, desktopID: "B"),
                .init(managedID: 3, desktopID: nil), .init(managedID: 4, desktopID: "C"),
                .init(managedID: 5, desktopID: "D")
            ], currentManagedID: currentID)
        }

        func start(to id: String) -> Task<SpaceSwitchExecutor.StepOutcome, Never>? {
            guard let order, let plan = SpaceStepper.plan(order: order, to: id) else { return nil }
            return executor.start(to: id, firstPlan: plan, moveLeft: left, moveRight: right,
                                  currentOrder: { [self] in self.order }, refresh: { [self] in
                onRefresh(self)
                steppingDuringRefresh.append(executor.isStepping)
                if !executor.isStepping {
                    history.record(currentDesktopID: self.order?.entries.first { $0.managedID == currentID }?.desktopID)
                }
            })
        }
    }

    func testArrivalPreservesPressIntervalsAndRecordsOnlyTheDestination() async throws {
        let s = Simulation()
        var positions = [2, 3, 4] // Pass through a desktop and fullscreen before reaching C.
        s.onRefresh = { if !positions.isEmpty { $0.currentID = positions.removeFirst() } }
        let task = try XCTUnwrap(s.start(to: "C"))
        XCTAssertTrue(s.executor.isStepping, "history must be suppressed before the task starts")
        let arrival = await task.value
        XCTAssertEqual(arrival, .arrived)
        XCTAssertEqual(s.keys, [s.right, s.right, s.right])
        XCTAssertEqual(Array(s.sleeps.prefix(2)), [0.1, 0.1])
        XCTAssertTrue(s.sleeps.dropFirst(2).allSatisfy { $0 == 0.04 })
        XCTAssertEqual(s.history.previousID, "A")
        XCTAssertFalse(s.executor.isStepping)
        XCTAssertEqual(s.steppingDuringRefresh.last, false)
        XCTAssertTrue(s.steppingDuringRefresh.dropLast().allSatisfy { $0 })
    }

    func testOvershootIsCorrectedInTheOppositeDirection() async throws {
        let s = Simulation()
        s.onRefresh = { $0.currentID = $0.keys.count < 3 ? 4 : 2 }
        let outcome = await (try XCTUnwrap(s.start(to: "B"))).value
        XCTAssertEqual(outcome, .arrived)
        XCTAssertEqual(s.keys, [s.right, s.left, s.left])
        XCTAssertEqual(s.currentID, 2)
    }

    func testNoMovementStopsWithoutCorrection() async throws {
        let s = Simulation()
        let outcome = await (try XCTUnwrap(s.start(to: "B"))).value
        XCTAssertEqual(outcome, .stalled)
        XCTAssertEqual(s.keys, [s.right])
        XCTAssertGreaterThanOrEqual(s.clock.timeIntervalSince1970, 1.7)
        XCTAssertFalse(s.executor.isStepping)
        XCTAssertNil(s.history.previousID)
    }

    func testGivesUpAfterTwoCorrections() async throws {
        let s = Simulation()
        s.onRefresh = { $0.currentID = $0.keys.count == 7 ? 3 : 2 }
        let outcome = await (try XCTUnwrap(s.start(to: "D"))).value
        XCTAssertEqual(outcome, .incomplete)
        XCTAssertEqual(s.keys.count, 9, "4 initial presses, then corrections of 3 and 2")
        XCTAssertNotEqual(s.currentID, 5)
        XCTAssertFalse(s.executor.isStepping)
    }

    func testSecondSteppingRequestDoesNotStartAnotherSequence() async throws {
        let s = Simulation()
        s.onRefresh = { $0.currentID = 2 }
        let task = try XCTUnwrap(s.start(to: "B"))
        XCTAssertNil(s.start(to: "C"))
        let outcome = await task.value
        XCTAssertEqual(outcome, .arrived)
        XCTAssertEqual(s.keys, [s.right])
    }

    func testCancelClearsSteppingImmediately() async throws {
        let s = Simulation()
        let task = try XCTUnwrap(s.start(to: "B"))
        XCTAssertTrue(s.executor.isStepping)
        s.executor.cancel()
        XCTAssertFalse(s.executor.isStepping)
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
    }

    func testLosingTheOrderStillFinishesAndRestoresHistoryRecording() async throws {
        let s = Simulation()
        s.onRefresh = { $0.hasOrder = false }
        let outcome = await (try XCTUnwrap(s.start(to: "B"))).value
        XCTAssertEqual(outcome, .incomplete)
        XCTAssertEqual(s.keys, [s.right])
        XCTAssertFalse(s.executor.isStepping)
        XCTAssertEqual(s.steppingDuringRefresh.last, false)
    }

    func testDirectShortcutIsConfirmedWhenTheSpaceChanges() async {
        let s = Simulation()
        let direct = KeyBinding(keyCode: 20, flags: .maskControl)
        let arrived = await s.executor.postAndConfirm(direct, isDestination: { s.currentID == 4 }, refresh: {
            if s.keys.count == 1 { s.currentID = 4 }
        })
        XCTAssertTrue(arrived)
        XCTAssertEqual(s.keys, [direct])
        XCTAssertLessThan(s.clock.timeIntervalSince1970, 0.2)
    }

    func testIgnoredDirectShortcutIsReportedAfterTheTimeout() async {
        let s = Simulation()
        let direct = KeyBinding(keyCode: 20, flags: .maskControl)
        let arrived = await s.executor.postAndConfirm(direct, isDestination: { s.currentID == 4 }, refresh: {})
        XCTAssertFalse(arrived)
        XCTAssertEqual(s.keys, [direct], "the shortcut is sent once, never repeated")
        XCTAssertGreaterThanOrEqual(s.clock.timeIntervalSince1970, SpaceSwitchExecutor.directConfirmationTimeout)
        XCTAssertLessThan(s.clock.timeIntervalSince1970, 1.0)
    }

    func testCancelledDirectConfirmationExitsEarly() async {
        let s = Simulation()
        let direct = KeyBinding(keyCode: 20, flags: .maskControl)
        let task = Task { @MainActor in
            await s.executor.postAndConfirm(direct, isDestination: { false }, refresh: {})
        }
        task.cancel()
        let arrived = await task.value
        XCTAssertFalse(arrived)
        XCTAssertLessThan(s.clock.timeIntervalSince1970, SpaceSwitchExecutor.directConfirmationTimeout)
    }
}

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
                // Initial PID is 100; after 2 polls the replacement Dock launches with PID 200.
                return polls >= 3 ? 200 : 100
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

        // Disabled -> never restarts.
        let disabledResult = await recovery.restartDockAutomaticallyIfAllowed(enabled: false)
        XCTAssertFalse(disabledResult)
        XCTAssertEqual(kills, 0)

        // First enabled attempt -> restarts.
        let first = await recovery.restartDockAutomaticallyIfAllowed(enabled: true)
        XCTAssertTrue(first)
        XCTAssertEqual(kills, 1)

        // Within cooldown -> skipped.
        clock = clock.addingTimeInterval(60)
        let duringCooldown = await recovery.restartDockAutomaticallyIfAllowed(enabled: true)
        XCTAssertFalse(duringCooldown)
        XCTAssertEqual(kills, 1)

        // Waking from sleep clears cooldown so recovery works on the fresh wake cycle.
        recovery.resetCooldown()
        let afterWake = await recovery.restartDockAutomaticallyIfAllowed(enabled: true)
        XCTAssertTrue(afterWake)
        XCTAssertEqual(kills, 2)
    }
}
