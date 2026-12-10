import AppKit
import os.log

/// A screen corner that can open the Space switcher when the pointer is pushed into it.
enum HotCorner: String, CaseIterable, Identifiable {
    case off, topLeft, topRight, bottomLeft, bottomRight

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        }
    }

    /// How close (in points) to the corner the pointer must be.
    static let threshold: CGFloat = 3

    /// Whether `point` (global coordinates, origin bottom-left, as `NSEvent.mouseLocation`)
    /// is in this corner of one of the `screens`.
    ///
    /// A corner that touches another display (e.g. the top-right of the left monitor when a
    /// second monitor sits to its right) is ignored, because the pointer is just crossing
    /// between displays there.
    func contains(_ point: CGPoint, screens: [CGRect]) -> Bool {
        guard self != .off else { return false }
        for screen in screens where screen.insetBy(dx: -1, dy: -1).contains(point) {
            let corner = cornerPoint(of: screen)
            guard abs(point.x - corner.x) <= Self.threshold,
                  abs(point.y - corner.y) <= Self.threshold else { continue }

            // Probe just outside the corner, horizontally and vertically.
            let (sx, sy) = outwardDirection
            let horizontalProbe = CGPoint(x: corner.x + sx * 4, y: corner.y - sy * 4)
            let verticalProbe = CGPoint(x: corner.x - sx * 4, y: corner.y + sy * 4)
            let touchesAnotherDisplay = screens.contains { other in
                other != screen && (other.contains(horizontalProbe) || other.contains(verticalProbe))
            }
            if !touchesAnotherDisplay { return true }
        }
        return false
    }

    private func cornerPoint(of frame: CGRect) -> CGPoint {
        switch self {
        case .off: return .zero
        case .topLeft: return CGPoint(x: frame.minX, y: frame.maxY)
        case .topRight: return CGPoint(x: frame.maxX, y: frame.maxY)
        case .bottomLeft: return CGPoint(x: frame.minX, y: frame.minY)
        case .bottomRight: return CGPoint(x: frame.maxX, y: frame.minY)
        }
    }

    /// +1 / -1 for which way is "outside" the screen, horizontally (sx) and vertically (sy).
    private var outwardDirection: (CGFloat, CGFloat) {
        switch self {
        case .off: return (0, 0)
        case .topLeft: return (-1, 1)
        case .topRight: return (1, 1)
        case .bottomLeft: return (-1, -1)
        case .bottomRight: return (1, -1)
        }
    }
}

extension HotCorner {
    /// Whether `point` is within `distance` points of this corner on any screen.
    func isNear(_ point: CGPoint, distance: CGFloat, screens: [CGRect]) -> Bool {
        guard self != .off else { return false }
        return screens.contains { frame in
            guard frame.insetBy(dx: -1, dy: -1).contains(point) else { return false }
            let corner = cornerPoint(of: frame)
            return abs(point.x - corner.x) <= distance && abs(point.y - corner.y) <= distance
        }
    }
}

/// Decides when resting the pointer in a corner should trigger: the pointer must stay in the
/// corner for `dwell` seconds, and after firing the corner re-arms only once the pointer has
/// moved `rearmDistance` away. Pure state machine, fed samples, so it is easy to test.
struct HotCornerTrigger {
    let corner: HotCorner
    var dwell: TimeInterval
    var rearmDistance: CGFloat

    /// Short enough to feel immediate, but long enough (two consecutive samples; this is deliberately a little under the 20 ms poll interval so the second sample always qualifies) that the pointer must
    /// actually arrive in the corner rather than graze a single pixel on the way past.
    static let defaultDwell: TimeInterval = 0.015

    private var enteredAt: TimeInterval?
    private(set) var isArmed = true

    init(corner: HotCorner, dwell: TimeInterval = HotCornerTrigger.defaultDwell, rearmDistance: CGFloat = 40) {
        self.corner = corner
        self.dwell = dwell
        self.rearmDistance = rearmDistance
    }

    /// Feed the current pointer position; returns true when the corner should fire.
    mutating func sample(point: CGPoint, screens: [CGRect], at time: TimeInterval) -> Bool {
        if corner.contains(point, screens: screens) {
            guard isArmed else { return false }
            let entered = enteredAt ?? time
            enteredAt = entered
            if time - entered >= dwell {
                isArmed = false
                enteredAt = nil
                return true
            }
            return false
        }

        enteredAt = nil
        if !isArmed, !corner.isNear(point, distance: rearmDistance, screens: screens) {
            isArmed = true
        }
        return false
    }
}

/// Polls the pointer position and calls `onTrigger` when it rests in the chosen corner.
///
/// Uses permission-free global mouse-moved notifications and cached screen frames to stay idle
/// when the pointer is far from the corner or the Mac is asleep, switching to a 20 ms dwell
/// timer only while the pointer is near the corner (so a pointer pinned at rest still fires
/// accurately). A low-frequency 250 ms fallback timer ensures missed mouse-moved events never
/// leave the corner unresponsive.
@MainActor
final class HotCornerMonitor {
    private var trigger: HotCornerTrigger
    private let onTrigger: () -> Void
    private var screenFrames: [CGRect]
    private var timer: Timer?
    private var isFastPolling = false
    private var isSuspended = false
    private var mouseMonitor: Any?
    private var appObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []

    private static let fastInterval: TimeInterval = 0.02
    private static let idleInterval: TimeInterval = 0.25
    private static let proximityDistance: CGFloat = 80

    init(corner: HotCorner, dwell: TimeInterval = HotCornerTrigger.defaultDwell, onTrigger: @escaping () -> Void) {
        self.trigger = HotCornerTrigger(corner: corner, dwell: dwell)
        self.onTrigger = onTrigger
        self.screenFrames = NSScreen.screens.map(\.frame)

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }

        appObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshScreens() }
        })

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspaceObservers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.suspend() }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.resume() }
            })
        }

        scheduleTimer(fast: false)
    }

    deinit {
        timer?.invalidate()
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        for observer in appObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private func refreshScreens() {
        screenFrames = NSScreen.screens.map(\.frame)
    }

    private func suspend() {
        isSuspended = true
        timer?.invalidate()
        timer = nil
    }

    private func resume() {
        isSuspended = false
        refreshScreens()
        scheduleTimer(fast: false)
    }

    private func scheduleTimer(fast: Bool) {
        guard !isSuspended else { return }
        if timer != nil, isFastPolling == fast { return }
        timer?.invalidate()
        isFastPolling = fast
        let interval = fast ? Self.fastInterval : Self.idleInterval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = fast ? 0.005 : 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard !isSuspended else { return }
        let point = NSEvent.mouseLocation
        let fired = trigger.sample(point: point, screens: screenFrames, at: ProcessInfo.processInfo.systemUptime)
        let shouldPollFast = !trigger.isArmed
            || trigger.corner.isNear(point, distance: Self.proximityDistance, screens: screenFrames)
        scheduleTimer(fast: shouldPollFast)
        if fired { onTrigger() }
    }
}
