import AppKit

// MARK: - WindowServer reads

private typealias DICollisionWindowServerConnection = Int32

@_silgen_name("CGSMainConnectionID")
private func DICollisionWindowServerMainConnection()
    -> DICollisionWindowServerConnection

@_silgen_name("CGSGetWindowCount")
private func DICollisionWindowServerGetWindowCount(
    _ connection: DICollisionWindowServerConnection,
    _ target: DICollisionWindowServerConnection,
    _ count: inout Int32
) -> CGError

@_silgen_name("CGSGetProcessMenuBarWindowList")
private func DICollisionWindowServerGetMenuBarWindowList(
    _ connection: DICollisionWindowServerConnection,
    _ target: DICollisionWindowServerConnection,
    _ capacity: Int32,
    _ windows: UnsafeMutablePointer<CGWindowID>,
    _ count: inout Int32
) -> CGError

private struct DICollisionStatusItemWindow {
    let id: CGWindowID
    let frame: CGRect
    let title: String
    let ownerName: String
    let isOnScreen: Bool

    /// macOS keeps the screen-sharing privacy indicator visible beside a native divider.
    /// It is deliberately excluded from the movable set rather than fighting Control
    /// Center's system-owned placement.
    var isSystemPinned: Bool { title == "AudioVideoModule" }
}

private enum DICollisionMenuBarWindowReader {
    static func all() -> [DICollisionStatusItemWindow] {
        let connection = DICollisionWindowServerMainConnection()
        var capacity: Int32 = 0
        guard
            DICollisionWindowServerGetWindowCount(connection, 0, &capacity) == .success,
            capacity > 0
        else { return [] }

        var ids = [CGWindowID](repeating: 0, count: Int(capacity))
        var count: Int32 = 0
        guard
            DICollisionWindowServerGetMenuBarWindowList(
                connection, 0, capacity, &ids, &count) == .success,
            count > 0
        else { return [] }

        ids.removeSubrange(Int(count)..<ids.count)
        var pointers = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard
            let array = CFArrayCreate(
                kCFAllocatorDefault, &pointers, pointers.count, nil),
            let descriptions = CGWindowListCreateDescriptionFromArray(array)
                as? [[CFString: Any]]
        else { return [] }

        return descriptions.compactMap { info in
            guard
                let id = info[kCGWindowNumber] as? CGWindowID,
                let dict = info[kCGWindowBounds] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: dict),
                // Status items sit at layer 25. The menu-bar backdrop is below them.
                (info[kCGWindowLayer] as? Int) == 25
            else { return nil }
            return DICollisionStatusItemWindow(
                id: id,
                frame: frame,
                title: info[kCGWindowName] as? String ?? "",
                ownerName: info[kCGWindowOwnerName] as? String ?? "",
                isOnScreen: (info[kCGWindowIsOnscreen] as? Bool) ?? true)
        }
    }

    static func row(on screen: NSScreen) -> [DICollisionStatusItemWindow] {
        let displayID = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID
        let bounds = displayID.map(CGDisplayBounds) ?? screen.frame
        return all().filter { abs($0.frame.minY - bounds.minY) < 2 }
    }
}

// MARK: - Collision-only native section

/// Restores the version from before DI and the purple system item were given a fixed
/// position. DI itself remains a normal, visible square status item; while music is
/// active, one invisible native section lets macOS move only ordinary colliding icons
/// offscreen. There is no drawer, shelf button, or DI-positioning code here.
@MainActor
final class MenuBarCollisionHiderController {
    private enum Metrics {
        static let pollInterval: TimeInterval = 0.25
        static let settleDelay: TimeInterval = 0.55
        static let residentMusicWing: CGFloat = 44
        static let clearGap: CGFloat = 8
        static let dividerOpenLength: CGFloat = 1
    }

    private let dividerAutosaveName = "DICollisionDividerV1"
    private weak var state: AppState?
    private var dividerItem: NSStatusItem?
    private var pollTimer: Timer?
    private var settleWork: DispatchWorkItem?
    /// Recreating an NSStatusItem gives it a new WindowServer id. Remember the requested
    /// rank separately from that id, otherwise a rebuild would trigger another rebuild.
    private var lastRequestedTarget: CGFloat?

    init(state: AppState) {
        self.state = state
        pollTimer = Timer.scheduledTimer(
            withTimeInterval: Metrics.pollInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        DispatchQueue.main.async { [weak self] in self?.poll() }
    }

    deinit {
        pollTimer?.invalidate()
        settleWork?.cancel()
    }

    private func poll() {
        guard let state, let screen = notchedScreen() else {
            removeDivider()
            return
        }
        guard state.musicActive else {
            removeDivider()
            return
        }

        if dividerItem == nil {
            installDivider()
            return
        }

        let row = DICollisionMenuBarWindowReader.row(on: screen)
        guard !row.isEmpty, dividerWindow(in: row) != nil else { return }

        let displayID = screen.deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID
        let displayBounds = displayID.map(CGDisplayBounds) ?? screen.frame
        let visible = row
            .filter {
                $0.isOnScreen
                    && $0.frame.minX >= displayBounds.minX
                    && $0.frame.maxX <= displayBounds.maxX + 4
            }
            .sorted { $0.frame.minX < $1.frame.minX }

        let boundary = notchRight(on: screen)
            + Metrics.residentMusicWing
            + Metrics.clearGap
        let movable = visible.filter { !isOwn($0) && !$0.isSystemPinned }

        // The purple privacy indicator cannot be hidden, but it still needs a divider on
        // its left so macOS keeps it on the safe side while ordinary icons farther left
        // are moved out.
        let intruder = movable.last(where: { $0.frame.minX < boundary })
            ?? visible.last(where: {
                $0.isSystemPinned && $0.frame.minX < boundary
            })

        guard let intruder else {
            // Keep the divider expanded once the row is safe. It has no image, so only
            // DI's own normal status item remains visible on the DI side.
            dividerItem?.length = collapseLength()
            lastRequestedTarget = nil
            return
        }

        guard
            let neighbour = visible.first(where: {
                $0.frame.minX >= intruder.frame.maxX - 1
            }),
            let anchor = visible.map(\.frame.maxX).max()
        else { return }

        let target = anchor - neighbour.frame.maxX + neighbour.frame.width * 0.75
        guard target > 0 else { return }
        guard lastRequestedTarget.map({ abs($0 - target) >= 1 }) ?? true else {
            return
        }
        lastRequestedTarget = target
        moveDivider(to: target)
    }

    private func installDivider() {
        let item = NSStatusBar.system.statusItem(
            withLength: Metrics.dividerOpenLength)
        item.autosaveName = dividerAutosaveName
        item.button?.image = nil
        item.button?.toolTip = nil
        item.isVisible = true
        dividerItem = item
        scheduleSettle()
    }

    private func moveDivider(to position: CGFloat) {
        // Control Center removes the preferred-position key with the item, so remove,
        // write, recreate, then expand the native divider.
        if let dividerItem {
            NSStatusBar.system.removeStatusItem(dividerItem)
        }
        dividerItem = nil
        DIAppEnvironment.defaults.set(
            position,
            forKey: "NSStatusItem Preferred Position \(dividerAutosaveName)")
        installDivider()
        dividerItem?.length = collapseLength()
        scheduleSettle()
    }

    private func removeDivider() {
        settleWork?.cancel()
        settleWork = nil
        if let dividerItem {
            dividerItem.length = Metrics.dividerOpenLength
            NSStatusBar.system.removeStatusItem(dividerItem)
        }
        dividerItem = nil
        lastRequestedTarget = nil
    }

    private func scheduleSettle() {
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.poll() }
        settleWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Metrics.settleDelay, execute: work)
    }

    private func collapseLength() -> CGFloat {
        let widest = NSScreen.screens.map(\.frame.width).max() ?? 1_920
        return min(max(widest * 2, 1_000), 10_000)
    }

    private func notchedScreen() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
    }

    private func notchRight(on screen: NSScreen) -> CGFloat {
        screen.auxiliaryTopRightArea?.minX ?? (screen.frame.midX + 100)
    }

    private func dividerWindow(
        in row: [DICollisionStatusItemWindow]
    ) -> DICollisionStatusItemWindow? {
        if let exact = row.first(where: { $0.title == dividerAutosaveName }) {
            return exact
        }
        let own = row.filter {
            $0.title == (Bundle.main.bundleIdentifier ?? "com.lainchou.di")
        }
        // Control Center may substitute the bundle id for the autosave name. In that
        // case the collision divider is the narrower of DI's two status-item windows.
        return own.min { $0.frame.width < $1.frame.width }
    }

    private func isOwn(_ window: DICollisionStatusItemWindow) -> Bool {
        window.title == dividerAutosaveName
            || window.title == "DIStatusItem"
            || window.title == (Bundle.main.bundleIdentifier ?? "com.lainchou.di")
    }
}
