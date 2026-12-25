import Foundation

/// A desktop's stable ID follows reordering; its one-based Mission Control index does not.
struct SpaceInfo: Identifiable, Equatable {
    let id: String
    /// Position among the desktops of its own display.
    let index: Int
    /// The N in macOS's "Desktop N" and "Switch to Desktop N". macOS counts on from one display to
    /// the next, so this differs from `index` on every display but the first.
    let shortcutNumber: Int

    init(id: String, index: Int, shortcutNumber: Int? = nil) {
        self.id = id
        self.index = index
        self.shortcutNumber = shortcutNumber ?? index
    }

    static let placeholder = SpaceInfo(id: "placeholder", index: 1)
}

/// Both views of one decoded WindowServer display. Either may be absent for malformed data.
struct SpaceSnapshot {
    struct Desktops {
        let spaces: [SpaceInfo]
        /// Nil while a fullscreen Space is active.
        let currentIndex: Int?

        static let placeholder = Desktops(spaces: [.placeholder], currentIndex: 1)
    }

    let desktops: Desktops?
    let order: SpaceOrder?
    /// The desktop showing on each display (none for a display showing a fullscreen Space).
    let visibleDesktopIDs: Set<String>

    static func parse(displays: [[String: Any]], focusedDisplayUUID: String?) -> SpaceSnapshot? {
        guard let position = activeDisplay(in: displays, focusedDisplayUUID: focusedDisplayUUID) else { return nil }
        let display = displays[position]
        let desktopsOnEarlierDisplays = displays[..<position].reduce(0) { $0 + desktopSpaces(of: $1).count }
        guard let current = display["Current Space"] as? [String: Any],
              let currentID = current["ManagedSpaceID"] as? Int,
              let spaces = display["Spaces"] as? [[String: Any]] else { return nil }

        // Keep entries with a missing managed ID for desktop naming, but omit them from stepping.
        // Those are intentionally different fallbacks inherited from the original parsers.
        var desktops: [SpaceInfo] = []
        var entries: [SpaceOrder.Entry] = []
        var currentIndex: Int?
        for space in spaces {
            let managedID = space["ManagedSpaceID"] as? Int
            let desktopID = isDesktop(space) ? stableID(for: space) : nil
            if let desktopID {
                let index = desktops.count + 1
                desktops.append(SpaceInfo(id: desktopID, index: index,
                                          shortcutNumber: desktopsOnEarlierDisplays + index))
                if currentIndex == nil, managedID == currentID { currentIndex = index }
            }
            if let managedID {
                entries.append(SpaceOrder.Entry(managedID: managedID, desktopID: desktopID))
            }
        }
        return SpaceSnapshot(
            desktops: desktops.isEmpty ? nil : Desktops(spaces: desktops, currentIndex: currentIndex),
            order: entries.isEmpty ? nil : SpaceOrder(entries: entries, currentManagedID: currentID),
            visibleDesktopIDs: Set(displays.compactMap(visibleDesktopID)))
    }

    /// Index of the focused display, falling back to the one macOS calls "Main", then the first.
    private static func activeDisplay(in displays: [[String: Any]], focusedDisplayUUID: String?) -> Int? {
        func identifier(_ display: [String: Any]) -> String? { display["Display Identifier"] as? String }
        guard displays.count > 1 else { return displays.indices.first }
        if let focusedDisplayUUID,
           let match = displays.firstIndex(where: {
               identifier($0)?.caseInsensitiveCompare(focusedDisplayUUID) == .orderedSame
           }) { return match }
        return displays.firstIndex { identifier($0) == "Main" } ?? 0
    }

    private static func isDesktop(_ space: [String: Any]) -> Bool { (space["type"] as? Int ?? 0) == 0 }

    private static func desktopSpaces(of display: [String: Any]) -> [[String: Any]] {
        (display["Spaces"] as? [[String: Any]] ?? []).filter(isDesktop)
    }

    private static func visibleDesktopID(of display: [String: Any]) -> String? {
        guard let currentID = (display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int else { return nil }
        return desktopSpaces(of: display).first { $0["ManagedSpaceID"] as? Int == currentID }.map(stableID)
    }

    static func stableID(for space: [String: Any]) -> String {
        if let uuid = space["uuid"] as? String, !uuid.isEmpty { return uuid }
        return "managed-\(space["ManagedSpaceID"] as? Int ?? 0)"
    }
}
