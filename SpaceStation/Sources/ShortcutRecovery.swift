import AppKit
import Combine
import Foundation
import os.log

/// Recovers macOS's Space shortcuts when WindowServer or the Dock stops honouring them.
/// System calls and time are injectable so unit tests never run subprocesses or touch the Dock.
@MainActor
final class ShortcutRecovery: ObservableObject {
    struct System {
        var reloadSymbolicHotKeys: @MainActor () async -> Bool
        var dockProcessIdentifier: @MainActor () -> pid_t?
        var killDock: @MainActor () async -> Bool
        var now: @MainActor () -> Date
        var sleep: @MainActor (TimeInterval) async -> Void

        static let activateSettingsPath = "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"

        static let live = System(
            reloadSymbolicHotKeys: {
                await runProcess(path: activateSettingsPath, arguments: ["-u"])
            },
            dockProcessIdentifier: {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
            },
            killDock: {
                await runProcess(path: "/usr/bin/killall", arguments: ["Dock"])
            },
            now: Date.init,
            sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
        )

        private static func runProcess(path: String, arguments: [String]) async -> Bool {
            await Task.detached {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                } catch {
                    return false
                }
            }.value
        }
    }

    /// launchd normally relaunches the Dock in well under a second, but can hold it back for much
    /// longer (15 s has been seen on macOS 27).
    nonisolated static let dockRelaunchTimeout: TimeInterval = 30
    /// A new Dock ignores shortcuts until it has finished setting up its Spaces, which takes
    /// roughly 0.8 s after the process appears.
    nonisolated static let dockSettleDelay: TimeInterval = 1.0

    enum DockRecovery: Equatable {
        /// A new Dock is running and has settled.
        case recovered
        /// Automatic restarts are off or cooling down, or the restart failed; the old Dock is still there.
        case notAllowed
        /// There is no Dock, and none appeared in time.
        case unavailable
    }

    /// True from the moment the Dock is told to quit until its replacement has settled.
    @Published private(set) var isRestartingDock = false

    private let system: System
    private var restartTask: Task<Bool, Never>?
    private var lastAutomaticDockRestart: Date?
    private let logger = Logger(subsystem: "com.gregorycarter.SpaceStation", category: "SpaceRecovery")

    init(system: System? = nil) {
        self.system = system ?? .live
    }

    var now: Date { system.now() }
    var dockProcessIdentifier: pid_t? { system.dockProcessIdentifier() }

    /// Clears the automatic-restart cooldown after a sleep/wake cycle so a fresh wake isn't
    /// blocked by a restart that happened shortly before sleep.
    func resetCooldown() {
        lastAutomaticDockRestart = nil
    }

    /// Re-applies `com.apple.symbolichotkeys` to WindowServer without restarting the Dock.
    @discardableResult
    func reloadSymbolicHotKeys() async -> Bool {
        let ok = await system.reloadSymbolicHotKeys()
        if ok {
            logger.notice("Reloaded symbolic hotkeys via activateSettings")
            await system.sleep(0.08)
        } else {
            logger.warning("activateSettings -u did not succeed")
        }
        return ok
    }

    /// Restarts the Dock if automatic restarts are enabled and outside the cooldown. If there is
    /// no Dock at all, waits for launchd to bring it back instead, which needs no permission.
    func recoverDock(restartAllowed: Bool) async -> DockRecovery {
        if system.dockProcessIdentifier() != nil {
            let now = system.now()
            guard DockRestartPolicy.shouldRestart(enabled: restartAllowed, now: now, lastRestart: lastAutomaticDockRestart) else {
                return .notAllowed
            }
            lastAutomaticDockRestart = now
        }
        if await restartDockAndWait() { return .recovered }
        return system.dockProcessIdentifier() == nil ? .unavailable : .notAllowed
    }

    /// Returns once any restart that is under way has finished.
    func waitForRestartInProgress() async {
        _ = await restartTask?.value
    }

    /// Restarts the Dock and waits for the new one to be ready for shortcuts. Calls made while a
    /// restart is under way join it rather than restarting the Dock again. The restart has its own
    /// task, so it is seen through even if the switch that asked for it is cancelled.
    @discardableResult
    func restartDockAndWait() async -> Bool {
        if let restartTask { return await restartTask.value }
        isRestartingDock = true
        let task = Task { @MainActor in
            let restarted = await replaceDock()
            restartTask = nil
            isRestartingDock = false
            return restarted
        }
        restartTask = task
        return await task.value
    }

    private func replaceDock() async -> Bool {
        let started = system.now()
        let oldPID = system.dockProcessIdentifier()
        if oldPID != nil {
            logger.notice("Restarting the Dock to reload the Switch to Desktop shortcuts")
            let killed = await system.killDock()
            guard killed || system.dockProcessIdentifier() != oldPID else {
                logger.error("Could not restart the Dock")
                return false
            }
        } else {
            logger.notice("The Dock isn't running; waiting for it to come back")
        }

        let deadline = started.addingTimeInterval(Self.dockRelaunchTimeout)
        while system.now() < deadline {
            if let pid = system.dockProcessIdentifier(), pid != oldPID {
                await system.sleep(Self.dockSettleDelay)
                logger.notice("The Dock was ready after \(self.system.now().timeIntervalSince(started), format: .fixed(precision: 1)) s")
                return true
            }
            await system.sleep(0.05)
        }
        logger.error("The Dock did not come back within \(Int(Self.dockRelaunchTimeout)) s")
        return false
    }
}
