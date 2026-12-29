import AppKit
import Combine

/// Menu-bar collision protection for the notched display on macOS 27.3.
/// MenuBarAgent owns the icons and their order. DI adjusts only its own button
/// and temporary empty overflow slots.
@MainActor
final class MenuBarCollisionProtector {
    static var enabled: Bool {
        if #available(macOS 27.3, *) {
            return true
        }
        return false
    }

    private struct Layout: Equatable {
        let notchRight: CGFloat
        let pill: CGRect
        let arrow: CGRect
        let button: CGRect

        // The pill sits 4.5 pt down, clear of the tip of the 8 pt shoulder.
        var fits: Bool { pill.minX >= notchRight + 44 + 4 }
        var buttonVisible: Bool { button.minX >= arrow.maxX }
        var extra: CGFloat? {
            // Don't fold DI itself if it is already first, or if it is in overflow.
            guard !fits, button.minX - arrow.maxX >= 32 else { return nil }
            // On this Mac the system starts folding below a 20 pt inset. Ask
            // for the smallest whole-point change and verify the actual layout.
            let space = ceil(pill.minX - notchRight - 20)
            guard (1...28).contains(space) else { return nil }
            return space
        }
    }

    private enum Phase {
        case idle
        case checking(Layout)
        case holding(Layout)
        case rejected(Layout)
    }

    private enum Row: Sendable {
        case expanded
        case closed(pill: CGRect?, arrow: CGRect, overflow: OverflowSample?)
    }

    private let overflow = OverflowClearance()
    private var nextSample: TimeInterval = 0
    private let item: NSStatusItem
    private let original: CGFloat
    private var phase = Phase.idle
    private var observation: AnyCancellable?
    private var timer: Timer?
    private var release: DispatchWorkItem?
    private var reading = false
    private var previous: Layout?
    private var missingRow = false

    init(item: NSStatusItem, state: AppState) {
        self.item = item
        original = item.length
        observation = state.objectWillChange.receive(on: RunLoop.main)
            .map { [weak state] _ in
                guard let state else { return false }
                return state.musicActive && !state.musicIslandDismissed
            }
            .removeDuplicates()
            .sink { [weak self] in self?.setActive($0) }
        setActive(state.musicActive && !state.musicIslandDismissed)
    }

    deinit { timer?.invalidate() }

    private func setActive(_ active: Bool) {
        release?.cancel()
        release = nil
        if !active {
            timer?.invalidate()
            timer = nil
            // Keep the space until the wing has actually cleared the menu bar.
            let work = DispatchWorkItem { [weak self] in self?.clear() }
            release = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: work)
        } else if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated { self?.poll(timer) }
            }
            // On a swipe down we only have the duration of the spring to move the pill.
            timer?.fire()
        }
    }

    private func reset() {
        if item.length != original { item.length = original }
        phase = .idle
        previous = nil
        missingRow = false
    }

    private func clear() {
        overflow.remove()
        nextSample = 0
        reset()
    }

    private func poll(_ tick: Timer) {
        guard !reading, tick === timer, NSEvent.pressedMouseButtons == 0 else { return }
        guard let window = item.button?.window, let screen = window.screen,
              screen.safeAreaInsets.top > 0, let right = screen.auxiliaryTopRightArea,
              let display = screen.displayID,
              let agent = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.MenuBarAgent").first
        else { clear(); return }
        let pid = agent.processIdentifier
        let bounds = CGDisplayBounds(display)
        let button = window.frame
        let tickID = ObjectIdentifier(tick)
        // A status item appears on every display. Never add empty slots to an
        // external menu bar just to clear the MacBook's cutout.
        let single = NSScreen.screens.count == 1
        if !single { overflow.remove() }
        let sample = single && ProcessInfo.processInfo.systemUptime >= nextSample
        reading = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Self.readRow(pid: pid, bounds: bounds, sample: sample)
            DispatchQueue.main.async {
                guard let self else { return }
                self.reading = false
                guard self.timer.map(ObjectIdentifier.init) == tickID, window.screen?.displayID == display,
                      window.frame == button, NSEvent.pressedMouseButtons == 0 else { return }
                guard let result else {
                    if self.missingRow { self.clear() }
                    self.missingRow = true
                    return
                }
                self.missingRow = false
                // The system swaps the arrow's AX identifier when opening overflow.
                // Keep the current width so the icons under the pointer don't jump.
                guard case let .closed(pill, arrow, snapshot) = result else { return }
                if let snapshot, NSScreen.screens.count == 1 {
                    let changed = self.overflow.fit(snapshot, notchRight: right.minX, arrow: arrow,
                                                    screenRight: bounds.maxX)
                    self.nextSample = ProcessInfo.processInfo.systemUptime + (changed ? 0.3 : 1.6)
                }
                guard let pill else { self.reset(); return }
                self.accept(Layout(notchRight: right.minX, pill: pill, arrow: arrow, button: button))
            }
        }
    }

    private func accept(_ row: Layout) {
        // Act on the first measurement. Wait for two equal samples before
        // judging a reflow so an intermediate frame can't undo the adjustment.
        if previous != row {
            previous = row
            switch phase {
            case .checking, .holding: return
            case .idle, .rejected: break
            }
        }
        switch phase {
        case .checking(let before):
            if row.fits && row.buttonVisible {
                phase = .holding(row)
            } else {
                reset()
                phase = .rejected(before)
            }
        case .holding(let fitted):
            // A change in the real menu bar invalidates the old measurement.
            if row != fitted { reset() }
        case .rejected(let failed) where failed == row:
            break
        case .idle, .rejected:
            guard let padding = row.extra else { return }
            phase = .checking(row)
            previous = nil
            item.length = NSStatusBar.system.thickness + padding
        }
    }

    /// Read system layout, never icon contents. No screen capture or permission prompt.
    private nonisolated static func readRow(pid: pid_t, bounds: CGRect, sample: Bool) -> Row? {
        guard AXIsProcessTrusted() else { return nil }
        let agent = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(agent, 0.15)
        func value(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, key as CFString, &result) == .success
            else { return nil }
            return result
        }
        guard let menu = value(agent, kAXExtrasMenuBarAttribute),
              CFGetTypeID(menu) == AXUIElementGetTypeID(),
              let nodes = value(menu as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]
        else { return nil }
        var pill: CGRect?
        var arrow: CGRect?
        for node in nodes {
            guard let id = value(node, kAXIdentifierAttribute) as? String else { continue }
            let isPill = id == "live-activity-pill-com.apple.accessibility.AXVisualSupportAgent"
            let expanded = id == "menu-bar-overflow-indicator-expanded"
            guard isPill || expanded || id == "menu-bar-overflow-indicator",
                  let xy = value(node, kAXPositionAttribute), CFGetTypeID(xy) == AXValueGetTypeID(),
                  let wh = value(node, kAXSizeAttribute), CFGetTypeID(wh) == AXValueGetTypeID()
            else { continue }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(xy as! AXValue, .cgPoint, &point),
                  AXValueGetValue(wh as! AXValue, .cgSize, &size) else { continue }
            let rect = CGRect(origin: point, size: size)
            guard bounds.contains(rect), rect.minY - bounds.minY < 10, !rect.isEmpty else { continue }
            if expanded { return .expanded }
            if isPill { pill = rect } else { arrow = rect }
        }
        guard let arrow, pill.map({ $0.maxX <= arrow.minX }) ?? true else { return nil }
        let snapshot = sample ? OverflowSample.read(agent, arrow: arrow, value: value) : nil
        return .closed(pill: pill, arrow: arrow, overflow: snapshot)
    }
}

/// When overflow is closed, MenuBarAgent parks each folded item against the
/// arrow's right edge. Its groups stay in their eventual left-to-right order.
private struct OverflowSample: Sendable {
    var widths: [CGFloat] = [] // nearest the arrow first, excluding our spacers
    var spacers: [Int] = []   // number of ordinary folded items to their right

    static func read(_ agent: AXUIElement, arrow: CGRect,
                     value: (AXUIElement, String) -> CFTypeRef?) -> Self? {
        guard let windows = value(agent, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        for window in windows {
            guard let groups = value(window, kAXChildrenAttribute) as? [AXUIElement],
                  groups.contains(where: { value($0, kAXIdentifierAttribute) as? String
                      == "menu-bar-overflow-indicator" }) else { continue }
            var sample = Self()
            for group in groups.reversed() {
                guard value(group, kAXRoleAttribute) as? String == kAXGroupRole,
                      let xy = value(group, kAXPositionAttribute),
                      CFGetTypeID(xy) == AXValueGetTypeID() else { continue }
                var p = CGPoint.zero
                guard AXValueGetValue(xy as! AXValue, .cgPoint, &p),
                      abs(p.y - arrow.minY) < 6, p.x < arrow.minX,
                      let wh = value(group, kAXSizeAttribute),
                      CFGetTypeID(wh) == AXValueGetTypeID() else { continue }
                var size = CGSize.zero
                guard AXValueGetValue(wh as! AXValue, .cgSize, &size),
                      abs(p.x + size.width - arrow.maxX) < 2, size.width > 0 else { continue }
                // The group belongs to MenuBarAgent. Its child is a remote reference;
                // checking its PID avoids treating another app's 37 pt icon as ours.
                var pid: pid_t = 0
                if size.width == 37,
                   let child = (value(group, kAXChildrenAttribute) as? [AXUIElement])?.first,
                   AXUIElementGetPid(child, &pid) == .success, pid == getpid() {
                    sample.spacers.append(sample.widths.count)
                } else {
                    sample.widths.append(size.width)
                }
            }
            return sample
        }
        return nil
    }
}

@MainActor
private final class OverflowClearance {
    private struct Plan: Equatable {
        let skip: Int
        let count: Int
        let rank: CGFloat
    }

    private var slots: [NSStatusItem] = []
    private var plan: Plan?
    private var attempts = 0
    private var position: CGFloat = 0

    /// Simulate the system's right-to-left placement. In the observed layout,
    /// items start 7 pt before the arrow and wrap 20 pt before the cutout.
    /// One blank goes against the left edge of the notch. An additional blank
    /// goes on the right only when it would fit on that side before wrapping.
    private func proposal(_ widths: [CGFloat], notchRight: CGFloat,
                          arrow: CGRect, screenRight: CGFloat) -> Plan? {
        var edge = arrow.minX - 7
        for (index, width) in widths.enumerated() {
            if edge - width < notchRight + 48 {
                let available = edge - notchRight - 20
                guard available < 74 else { return nil }
                // AppKit's saved position is a ranking hint. The measured offset
                // is only a first guess. Verify both actual indices after layout.
                let rank = screenRight - edge - 140
                guard rank > 0 else { return nil }
                return Plan(skip: index, count: available >= 37 ? 2 : 1, rank: rank)
            }
            edge -= width
        }
        return nil
    }

    func fit(_ sample: OverflowSample, notchRight: CGFloat, arrow: CGRect,
             screenRight: CGFloat) -> Bool {
        guard let wanted = proposal(sample.widths, notchRight: notchRight,
                                    arrow: arrow, screenRight: screenRight) else {
            remove()
            return false
        }
        if plan != wanted {
            plan = wanted
            attempts = 0
            position = wanted.rank
        }
        if slots.count == wanted.count, sample.spacers.count == slots.count,
           sample.spacers.allSatisfy({ $0 == wanted.skip }) { return false }

        // A changed menu bar can put the requested rank on the wrong side of
        // a neighbour. Allow one correction, then abandon this layout.
        if attempts == 1, let actual = sample.spacers.first {
            position += sample.widths.prefix(wanted.skip).reduce(0, +)
                      - sample.widths.prefix(actual).reduce(0, +)
        }
        discardSlots()
        guard attempts < 2, position > 0 else { return false }
        attempts += 1
        let defaults = DIAppEnvironment.defaults
        let domain = UserDefaults.argumentDomain
        let original = defaults.volatileDomain(forName: domain)
        defer { defaults.setVolatileDomain(original, forName: domain) }
        for index in 0..<wanted.count {
            let name = "\(DIAppEnvironment.statusItemAutosaveName)OverflowGap\(index)"
            var temporary = original
            temporary["NSStatusItem Preferred Position \(name)"] = position
            defaults.setVolatileDomain(temporary, forName: domain)
            // 21 pt plus the system's 8 pt padding on either side.
            let slot = NSStatusBar.system.statusItem(withLength: 21)
            slot.autosaveName = name
            slot.button?.isEnabled = false
            slots.append(slot)
        }
        return true
    }

    func remove() {
        discardSlots()
        plan = nil
    }

    private func discardSlots() {
        for slot in slots { NSStatusBar.system.removeStatusItem(slot) }
        slots.removeAll()
    }
}
