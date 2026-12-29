import AppKit
import CoreAudio
import SwiftUI
import UniformTypeIdentifiers

/// A black surface fused with the MacBook notch. Idle it disappears inside the physical
/// cutout; music grows compact cover/waveform wings, and an intentional click or trackpad
/// gesture reveals the now-playing controls. A horizontal two-finger swipe on the compact
/// island flips the track: fingers left = previous, fingers right = next.
///
/// On a display without a notch the same island floats as a capsule a hairline under the
/// top edge, and hides above that edge when idle. Every display carries its own
/// controller, so a MacBook with an external screen shows both.
@MainActor
final class NotchWindowController {
    private var window: IslandPanel?
    private let state: AppState
    private let automatesHover: Bool
    private let trayDemoFiles: [URL]
    private let interactions = IslandInteractionRouter()
    /// This window's own hit region. It used to be one shared box, which was right while
    /// there was only ever one island; with one per display, two views writing the same
    /// box would hand each window the other's shape.
    private let hitBox = IslandHitBox()

    init(state: AppState, automatesHover: Bool = false, trayDemoFiles: [URL] = []) {
        self.state = state
        self.automatesHover = automatesHover
        self.trayDemoFiles = trayDemoFiles
    }

    var isShowing: Bool { window?.isVisible ?? false }

    private func panelFrame(on screen: NSScreen, mount: IslandMount) -> NSRect {
        // A floating island shows a whole title rather than scrolling it, so its window
        // leaves room for a long one.
        let width: CGFloat = mount == .floating ? FloatingIsland.windowWidth : 620
        // Tall enough for the expanded player with its output list fully out, AND the
        // detached dock that hangs a gap below that. The window is click-through
        // everywhere the island is not, so the extra height costs nothing.
        let height: CGFloat = 460
        return NSRect(
            x: screen.frame.midX - width / 2,
            y: screen.frame.maxY - height,
            width: width,
            height: height)
    }

    func show(on screen: NSScreen) {
        let mount: IslandMount
        let notchWidth: CGFloat
        let notchHeight: CGFloat
        let notchCentreOffset: CGFloat
        var floating = FloatingMetrics()
        if screen.safeAreaInsets.top > 0,
            let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea
        {
            mount = .notch
            notchWidth = screen.frame.width - left.width - right.width
            notchHeight = screen.safeAreaInsets.top
            // The cutout is not perfectly centred (this machine reports 646pt of screen to
            // its left and 645pt to its right), and the window is placed on the screen's
            // centre — so the island has to carry that half-point difference itself.
            notchCentreOffset =
                (screen.frame.minX + left.width + notchWidth / 2) - screen.frame.midX
        } else {
            // No cutout to fuse with. What the view calls the notch is then only the size
            // an idle island draws into as it goes up behind the top edge; nothing is laid
            // out around it.
            mount = .floating
            floating = FloatingMetrics(scale: FloatingIsland.scale(for: screen))
            notchWidth = floating.stowWidth
            notchHeight = floating.height
            notchCentreOffset = 0
        }
        let islandTop = mount == .floating ? FloatingIsland.gap : 0

        let frame = panelFrame(on: screen, mount: mount)

        if window == nil {
            let w = IslandPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = false
            w.isFloatingPanel = true
            w.becomesKeyOnlyIfNeeded = true
            w.worksWhenModal = true
            // The island animates its own shell. AppKit's inferred utility-panel
            // animation only adds a second, unwanted motion during Space transitions.
            w.animationBehavior = .none
            configureSystemOverlayWindow(w)
            // Files dragged to the notch must be able to land, and WindowServer offers a
            // drop only to windows beneath the drag image's own layer: a probe panel at
            // 499 received the drag, the same panel at the screen-saver layer never did.
            // So the island sits one step under the drag image — still above the menu
            // bar, its menus and tooltips, and every full-screen app.
            w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.draggingWindow)) - 1)
            // Black-on-black with the physical notch in any system appearance.
            w.appearance = NSAppearance(named: .darkAqua)
            w.isReleasedWhenClosed = false
            window = w
        }
        // Rebuild content each show — notch metrics can change with scaling modes.
        let host = PassThroughHostingView(
            rootView: NotchView(
                notchWidth: notchWidth, notchHeight: notchHeight,
                notchCentreOffset: notchCentreOffset,
                mount: mount,
                floating: floating,
                hitBox: hitBox,
                automatesHover: automatesHover,
                trayDemoFiles: trayDemoFiles,
                displayID: screen.displayID
            )
            .environmentObject(state)
            .environmentObject(state.fileTray)
            .environmentObject(interactions))
        host.hitBox = hitBox
        host.interactionStripHeight = notchHeight
        host.contentScrollEnabled = { [weak state, weak interactions] in
            state?.updateAnnouncement != nil
                || (interactions?.showsControlPage == true && ControlCenter.shared.overflows)
        }
        host.passesHorizontalScroll = { [weak interactions] in
            interactions?.panelIsOpen ?? false
        }
        host.islandPanelIsOpen = { [weak interactions] in
            interactions?.panelIsOpen ?? false
        }
        host.onInteractionIntent = { [weak interactions] intent in
            interactions?.send(intent)
        }
        host.wantsLayer = true
        // Before the glass is attached, which is when it reads how its window looks.
        if #available(macOS 26.0, *) {
            window?.drawsAsKey = true
        }
        window?.contentView = host
        window?.setFrame(frame, display: true)
        window?.orderFrontRegardless()

        // Files open the tray once they come within the open panel's width of the cutout
        // and a short reach below the menu bar, not only once they touch the cutout.
        if !RenderMode.active {
            let zoneWidth = NotchView.expandedWidth(notchWidth: notchWidth)
            let zoneHeight = islandTop + notchHeight + NotchView.trayDragReach
            let centreX = screen.frame.midX + notchCentreOffset
            interactions.watchForFileDrags(
                within: CGRect(
                    x: centreX - zoneWidth / 2, y: screen.frame.maxY - zoneHeight,
                    width: zoneWidth, height: zoneHeight))
        }
    }

    /// Development harness only: speaks for the trackpad, so a gesture's whole path —
    /// router, intent, island — can be replayed and recorded without a hand on the pad.
    func sendDemoIntent(_ intent: IslandInteractionRouter.Intent) {
        interactions.send(intent)
    }

    func hide() {
        interactions.stopWatchingForFileDrags()
        interactions.stopWatchingForOutsideClick()
        interactions.panelIsOpen = false
        // The view goes with the window, so its player can no longer be the one holding
        // paused music on the islands of the other displays.
        state.setMusicPlayer(open: false, island: ObjectIdentifier(interactions))
        window?.orderOut(nil)
    }
}

/// The island's window. It never becomes key — typing stays with whatever app is in front
/// and DI is never activated — but on macOS 26+ it is drawn as if it were.
///
/// Liquid Glass bends light through its edges and catches it on its rim only in a window
/// that looks key; anywhere else it is a flat frost. That frost is what made the floating
/// island read as grey smoke, and what Lain turned down on 2026-09-28: 我想要那种透亮的液态
/// 玻璃，就像苹果液态玻璃初版那样. Photographed over the same backdrops, this was the one
/// change that brought the lens and the rim back; nothing public did (`appearsActive`
/// forced on left every pixel as it was). On 2026-09-30 he asked for the same on the notch
/// panel — 这个液态感也用在我们刘海屏的展开岛上 — where it only reaches the glass below the
/// black (see `IslandGlass`); the resident island draws no glass at all.
///
/// `hasKeyAppearance` is AppKit's own and not in its public headers. Should a later macOS
/// stop asking it, the island is frosted again and nothing worse.
final class IslandPanel: NSPanel {
    var drawsAsKey = false
    @objc func hasKeyAppearance() -> Bool { drawsAsKey }
}

/// How an island meets the top of its display.
enum IslandMount: Equatable {
    /// Fused with a MacBook's camera housing: idle, it is exactly the cutout.
    case notch
    /// A capsule floating a hairline under the top edge of a display that has no notch.
    /// With no cutout to disappear into, idle it waits above that edge instead.
    case floating
}

/// The island on a display without a notch: a capsule 4pt under the top edge, centred on
/// the display.
///
/// Nothing sits in the middle of it. On a MacBook the wings part around the physical
/// cutout because the bezel covers that stretch; here the same gap would be black for no
/// reason — Lain: 之前在MacBook上这样是因为有物理刘海遮挡，现在是在全屏幕外接屏上. So
/// the capsule is only as wide as what it shows, it grows evenly about the display's
/// centre, and tall states start their content right under their own top edge instead of
/// below a notch's row.
///
/// Where it sits: a hairline under the top edge, level with the top of the menu bar's own
/// items. It is taller than any menu bar (24pt before macOS 26, 30pt since), so it cannot
/// sit inside that row the way Apple's own Mac Live Activities do; flush with the edge it
/// would read as a notch this display does not have; and the iPhone's 11pt gap only exists
/// because of the camera behind it — here it would push the island down into the toolbar
/// of whatever window sits under the menu bar.
///
/// How big it is comes from `FloatingMetrics`, per display.
enum FloatingIsland {
    /// The island's window. Wider than a notched island's 620pt, because a title is shown
    /// whole here and the capsule grows to fit it.
    static let windowWidth: CGFloat = 900
    /// Between the display's top edge and the island's.
    static let gap: CGFloat = 4
    /// The idle edge handle is wider than the capsule it brings back: it is invisible,
    /// so it has to be easy to find, and at 8pt tall it still takes nothing from the app.
    static let edgeHandleWidth: CGFloat = 172
    /// Where the open player's rows are measured from. Its sleeve sits 12pt above this —
    /// 18pt under the panel's own top edge, about the panel's side inset.
    static let playerTop: CGFloat = 30
    /// The tray page's content inset from the panel's top edge, like its sides.
    static let trayTopInset: CGFloat = 14
    /// The update announcement's text starts 16pt below this.
    static let announcementTop: CGFloat = 4
    /// How far past the top edge an idle island waits. Enough that no spring settling on
    /// it can bring the lower rim back into view.
    static let stowDepth: CGFloat = 12
    /// Idle there is nothing to click, except the edge the island is stowed behind, which
    /// answers while it has something to bring out — parked files, or music the user
    /// folded away. Thin, so it never takes a click from the app underneath.
    static let edgeHandleHeight: CGFloat = 8

    /// How much larger than its base sizes the island is drawn on this display, so that it
    /// looks as big to the eye as the notched island does on the MacBook it was designed on.
    ///
    /// A point is a different physical size on every display, and a bigger display is seen
    /// from farther away. The reference is a 13.6" MacBook Air at its default scaling —
    /// 0.1975mm a point — seen from 50cm. Any other display is taken to be seen from about
    /// its own diagonal, never closer than that laptop: 61–81cm is the usual advice for a
    /// 27" monitor, whose diagonal is 69cm. Kept between 1 and 1.4, in steps of 0.05 — never
    /// smaller than the base, and never a slab on a wall-sized screen.
    static func scale(for screen: NSScreen) -> CGFloat {
        guard let display = screen.displayID else { return 1 }
        // Millimetres, from the display's own description of itself. Measured on the
        // diagonal so a display turned on its side comes out the same.
        let size = CGDisplayScreenSize(display)
        let diagonal = hypot(size.width, size.height)
        let points = hypot(screen.frame.width, screen.frame.height)
        guard diagonal > 100, points > 0 else { return 1 }
        let millimetresPerPoint = diagonal / points
        let viewingDistance = max(500, diagonal)
        let apparent = (0.1975 / millimetresPerPoint) * (viewingDistance / 500)
        return min(1.4, max(1, (apparent * 20).rounded() / 20))
    }
}

/// A floating island's resident sizes on one display, all from one scale.
///
/// At a scale of 1 they are the iPhone's Dynamic Island around DI's own music marks: a
/// capsule 37pt tall (the island is 36.67pt), the notched island's 24pt sleeve — which puts
/// the sleeve at the same two thirds of the height Apple's compact artwork takes — and
/// DI's six bars, the sleeve and the bars each inset from their end of the capsule by
/// the same distance as from its top and bottom, with about one and a fifth sleeves of
/// room between them. Lain's reference had a sleeve under half the capsule's height and
/// read as too small once it was on his 27" display — 是不是太小了.
///
/// The sleeve stays the rounded square it is everywhere else in DI. A round one would sit
/// exactly concentric with the capsule's semicircular end, as Apple's even-margin rule for
/// Live Activities asks; Lain compared the two on his own display and kept the square
/// (我觉得a方案更好).
struct FloatingMetrics: Equatable {
    var scale: CGFloat = 1

    var height: CGFloat { (37 * scale).rounded() }
    var coverSize: CGFloat { (24 * scale).rounded() }
    /// The sleeve's and the bars' distance from the capsule's ends, the same as from its
    /// top and bottom.
    var inset: CGFloat { (height - coverSize) / 2 }
    var barWidth: CGFloat { 2 * scale }
    var barSpacing: CGFloat { 1.8 * scale }
    var barMaxHeight: CGFloat { 14 * scale }
    var barsSpan: CGFloat { 6 * barWidth + 5 * barSpacing }
    var coverToBars: CGFloat { (coverSize * 1.2).rounded() }
    /// The resident music capsule, tight around what it shows — Lain chose this over the
    /// reference's long black middle (贴紧内容).
    var musicWidth: CGFloat { (inset * 2 + coverSize + coverToBars + barsSpan).rounded() }
    /// How narrow an idle island draws in as it goes up behind the edge.
    var stowWidth: CGFloat { (musicWidth * 0.64).rounded() }
    var titleFontSize: CGFloat { 11.5 * scale }
    /// Between the sleeve and an announced title. The title's slot already carries its
    /// measuring slack on the leading side, so this small gap reads as the same one the
    /// bars keep on the title's other side.
    var titleGap: CGFloat { 4 * scale }
    var titleToBars: CGFloat { 10 * scale }
}

/// AppKit receives raw trackpad scroll phases; SwiftUI owns the panel state. This tiny
/// bridge keeps those layers separate and turns one completed physical gesture into one
/// semantic intent.
@MainActor
final class IslandInteractionRouter: ObservableObject {
    enum Intent {
        case expand, collapse, toggle
        /// A two-finger horizontal swipe while music is resident: fingers left = previous
        /// track, fingers right = next track — the same page-turning reading Apple uses
        /// (a swipe to the left turns back to the track you came from).
        case nextTrack, previousTrack
        /// A two-finger swipe up on the resident island itself: nothing is expanded to
        /// collapse, so the whole island folds into the physical notch.
        case dismiss
    }

    @Published private(set) var generation = 0
    private(set) var intent: Intent = .expand
    /// Mirrors the view's open panel for the AppKit side, which has to decide whether a
    /// sideways trackpad scroll is a track-skipping swipe or scrolls the tray's row.
    ///
    /// Opening it also puts away a panel open on another display's island. A click there
    /// is a click somewhere else, but it lands in DI's own window, which the outside-click
    /// monitor below by definition never hears about.
    var panelIsOpen = false {
        didSet {
            guard panelIsOpen, !oldValue else { return }
            NotificationCenter.default.post(name: Self.panelOpened, object: self)
        }
    }
    /// The open panel is on the control page. Its lists can be longer than the island, and
    /// then a vertical swipe scrolls them instead of folding the panel.
    var showsControlPage = false
    private static let panelOpened = Notification.Name("DIIslandPanelOpened")
    private var panelOpenedObserver: NSObjectProtocol?

    private var outsideClickMonitor: Any?

    init() {
        panelOpenedObserver = NotificationCenter.default.addObserver(
            forName: Self.panelOpened, object: nil, queue: nil
        ) { [weak self] notification in
            let opener = notification.object as AnyObject?
            MainActor.assumeIsolated {
                guard let self, opener !== self, self.panelIsOpen else { return }
                self.send(.collapse)
            }
        }
    }

    deinit {
        if let panelOpenedObserver {
            NotificationCenter.default.removeObserver(panelOpenedObserver)
        }
    }

    func send(_ intent: Intent) {
        self.intent = intent
        generation &+= 1
    }

    /// While the player is out, a click anywhere else puts it away — the contract every
    /// transient surface on this system has. A global monitor only reports events that
    /// were delivered to OTHER applications, so a press on the island's own controls is
    /// never reported here and cannot dismiss the thing the user is operating.
    ///
    /// It is installed only for as long as the player is open. A monitor that watched
    /// every click on the machine for the whole life of the process would be a standing
    /// cost, and a standing privacy surface, for a state that is usually not on screen.
    func watchForOutsideClick() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.send(.collapse) }
        }
    }

    func stopWatchingForOutsideClick() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    // MARK: - files approaching the notch

    /// A file is being dragged within reach of the notch.
    ///
    /// On its own the island only learns about a drag once the pointer is over its own
    /// pixels, and idle those pixels are exactly the cutout at the very top of the screen.
    /// Pushing a file up against that edge is also how macOS is asked for Mission
    /// Control's Spaces bar, which then opened over the island before the tray could. So
    /// the tray opens as soon as a file comes near instead, well short of the edge.
    @Published private(set) var fileDragNearNotch = false
    /// Global coordinates. Set by the window controller, which knows the display.
    private var fileDragZone: CGRect = .zero
    private var fileDragMonitors: [Any] = []
    private var dragPasteboardCount = 0
    private var currentDragCarriesFiles: Bool?
    private var fileDragReleaseCheck: Timer?

    /// Unlike the outside-click monitor this has to stand for DI's whole life, because
    /// the drag it waits for starts in another app. It is kept to what that needs: an
    /// ordinary drag — selecting text, moving a window — costs one integer comparison,
    /// and a file drag is followed only by the pointer's position and whether the drag
    /// pasteboard holds file URLs. Nothing is read from the files themselves.
    func watchForFileDrags(within zone: CGRect) {
        fileDragZone = zone
        guard fileDragMonitors.isEmpty else { return }
        dragPasteboardCount = NSPasteboard(name: .drag).changeCount
        let press = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.pointerPressed() }
        }
        let drag = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.pointerDragged() }
        }
        let release = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.fileDragFinished() }
        }
        fileDragMonitors = [press, drag, release].compactMap { $0 }
    }

    func stopWatchingForFileDrags() {
        fileDragMonitors.forEach(NSEvent.removeMonitor)
        fileDragMonitors.removeAll()
        fileDragFinished()
    }

    private func pointerPressed() {
        dragPasteboardCount = NSPasteboard(name: .drag).changeCount
        currentDragCarriesFiles = nil
    }

    private func pointerDragged() {
        let pasteboard = NSPasteboard(name: .drag)
        // Only a dragging session writes the drag pasteboard, so an unchanged count means
        // this press is not dragging anything.
        guard pasteboard.changeCount != dragPasteboardCount else { return }
        if currentDragCarriesFiles == nil {
            currentDragCarriesFiles = pasteboard.types?.contains(.fileURL) ?? false
        }
        let near = currentDragCarriesFiles == true
            && fileDragZone.contains(NSEvent.mouseLocation)
        if near != fileDragNearNotch { fileDragNearNotch = near }
        if near { watchForRelease() }
    }

    /// A missed mouse-up would leave the tray believing a file is still held over it, so
    /// while one is near the button is also checked directly.
    private func watchForRelease() {
        guard fileDragReleaseCheck == nil else { return }
        fileDragReleaseCheck = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
                self?.fileDragFinished()
            }
        }
    }

    private func fileDragFinished() {
        fileDragReleaseCheck?.invalidate()
        fileDragReleaseCheck = nil
        currentDragCarriesFiles = nil
        dragPasteboardCount = NSPasteboard(name: .drag).changeCount
        if fileDragNearNotch { fileDragNearNotch = false }
    }
}

/// The island window spans 620×300 so the compact hanging player and the dock below it have
/// room to grow, but only the island
/// itself should take the mouse — otherwise this window silently swallows clicks across
/// that whole slab of menu bar. Anything landing on a transparent pixel is handed back
/// to whatever is underneath.
final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    /// Published by the view this window hosts; see `IslandHitBox`.
    var hitBox = IslandHitBox()
    var interactionStripHeight: CGFloat = 0
    var contentScrollEnabled: (() -> Bool)?
    /// A swipe only means "next track" on the compact island. With a panel open, sideways
    /// scrolling belongs to whatever scrolls inside it — the tray's row of files.
    var passesHorizontalScroll: (() -> Bool)?
    /// Whether the player panel is up, so a vertical swipe-up means "collapse the panel"
    /// rather than "fold the whole island into the notch".
    var islandPanelIsOpen: (() -> Bool)?
    var onInteractionIntent: ((IslandInteractionRouter.Intent) -> Void)?
    private var preciseScrollY: CGFloat = 0
    private var firedScrollIntent = false
    private var preciseScrollX: CGFloat = 0
    private var firedXIntent = false

    /// hitTest runs on every mouse move, so this has to be pure arithmetic — the
    /// island is always centred horizontally, its top edge is either flush with the
    /// window's or a fixed gap under it, and its current size is published by the view.
    private func islandRect() -> NSRect? {
        let size = hitBox.size
        guard size.width > 0 else { return nil }
        return NSRect(
            x: (bounds.width - size.width) / 2 + hitBox.offsetX,
            y: isFlipped
                ? bounds.minY + hitBox.top
                : bounds.height - hitBox.top - size.height,
            width: size.width, height: size.height)
    }

    /// Centred on the island's own centre, one gap below its bottom edge — the same
    /// arithmetic the view uses, so this never needs a layout pass to stay in step.
    private func dockRect() -> NSRect? {
        let dock = hitBox.dockSize
        guard dock.width > 0, let island = islandRect() else { return nil }
        return NSRect(
            x: island.midX - dock.width / 2,
            y: isFlipped
                ? island.maxY + hitBox.dockGap
                : island.minY - hitBox.dockGap - dock.height,
            width: dock.width,
            height: dock.height)
    }

    private func topInteractionRect() -> NSRect? {
        guard let island = islandRect() else { return nil }
        let strip = hitBox.stripHeight > 0 ? hitBox.stripHeight : interactionStripHeight
        return NSRect(
            x: island.minX,
            y: isFlipped ? island.minY : island.maxY - strip,
            width: island.width,
            height: strip)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // AppKit asks this override with the point in the hosting view's superview
        // coordinate system. Convert before comparing it with the host-local island
        // rectangle; without this, the visible wing can be clicked while the hit test
        // checks the wrong y-origin and returns nil.
        let local = convert(point, from: superview)
        // The dock is its own surface. It never toggles the panel, so it goes straight
        // to SwiftUI rather than through the top interaction strip below.
        if dockRect()?.contains(local) == true { return super.hitTest(point) }
        guard let island = islandRect() else { return nil }
        guard island.contains(local) else { return nil }

        // AppKit owns the top interaction strip. A transparent SwiftUI Button is not a
        // dependable hit target inside a non-activating, transparent NSPanel: its pixels
        // can be visually present while hit testing falls through. Returning `self` here
        // guarantees that compact-island clicks arrive at mouseDown. The rest of the
        // expanded panel is still delegated to SwiftUI so its controls remain independent.
        if topInteractionRect()?.contains(local) == true { return self }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard topInteractionRect()?.contains(point) == true else {
            // Expanded playback controls can also resolve to this NSHostingView because
            // SwiftUI renders them inside one host. Do not let their mouseDown become a
            // panel toggle; leave the event on the normal SwiftUI path.
            super.mouseDown(with: event)
            return
        }
        // Treat a double-click as one deliberate toggle instead of immediately opening
        // and closing again on its second mouseDown.
        guard event.clickCount == 1 else { return }
        onInteractionIntent?(.toggle)
    }

    /// A drop hands the receiving app access to the files it carries, and AppKit takes
    /// that access up when the file URLs are read off the dragging pasteboard. Reading
    /// them here first keeps files dragged in from Downloads or Desktop usable for the
    /// rest of this run without a privacy prompt; SwiftUI's own drop handling follows.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        _ = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return super.performDragOperation(sender)
    }

    override func scrollWheel(with event: NSEvent) {
        // The update announcement owns its lower panel. Let its ScrollView consume
        // vertical wheel/trackpad input before the island-level expand/collapse gesture.
        if contentScrollEnabled?() == true {
            super.scrollWheel(with: event)
            return
        }
        if passesHorizontalScroll?() == true,
            abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        {
            super.scrollWheel(with: event)
            return
        }
        // A notched island should not react to a mouse wheel or momentum that continues
        // after fingers leave the trackpad. Only the direct, precise two-finger phase is
        // interpreted here.
        guard event.hasPreciseScrollingDeltas else {
            super.scrollWheel(with: event)
            return
        }
        guard event.momentumPhase.isEmpty else { return }

        if event.phase == .began || event.phase == .mayBegin {
            preciseScrollY = 0
            firedScrollIntent = false
            preciseScrollX = 0
            firedXIntent = false
        }
        if event.phase == .ended || event.phase == .cancelled {
            preciseScrollY = 0
            firedScrollIntent = false
            preciseScrollX = 0
            firedXIntent = false
            return
        }

        // `scrollingDeltaY` follows the user's natural-scrolling preference. Undo that
        // inversion so the product gesture always means physical fingers down = expand,
        // physical fingers up = collapse.
        let fingerY = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1)
        let fingerX = event.scrollingDeltaX * (event.isDirectionInvertedFromDevice ? -1 : 1)

        // A swipe on the other axis wins the gesture: fingers left = previous track,
        // fingers right = next track (Apple's page-turning reading — swiping left goes
        // back), same threshold and one-shot semantics as the vertical expand/collapse
        // so a single physical gesture can never fire twice.
        if abs(fingerX) > abs(fingerY) * 1.15 {
            preciseScrollX += fingerX
            guard !firedXIntent, abs(preciseScrollX) >= 18 else { return }
            firedXIntent = true
            onInteractionIntent?(fingerX < 0 ? .previousTrack : .nextTrack)
            return
        }
        guard abs(fingerY) > abs(fingerX) * 1.15 else { return }

        preciseScrollY += fingerY
        guard !firedScrollIntent, abs(preciseScrollY) >= 18 else { return }
        firedScrollIntent = true
        if preciseScrollY < 0 {
            onInteractionIntent?(.expand)
        } else if islandPanelIsOpen?() == true {
            onInteractionIntent?(.collapse)
        } else {
            onInteractionIntent?(.dismiss)
        }
    }
}

/// The island's surface.
///
/// Flush with the top of the screen and rounded at the bottom, and — when `shoulder` is
/// non-zero — flaring outward into the menu bar with a concave fillet on each top corner.
/// That fillet is the whole difference between "a slab parked under the bezel" and "the
/// cutout itself spreading", which is what a notch panel has to look like.
struct IslandSurface: Shape {
    var bottomRadius: CGFloat
    var shoulder: CGFloat
    /// A floating island meets no bezel, so every corner is rounded — by `bottomRadius`,
    /// which for a floating island is half its height up to the open panel's radius, and
    /// makes the resident island a capsule.
    var floats = false

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(bottomRadius, shoulder) }
        set {
            bottomRadius = newValue.first
            shoulder = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        if floats {
            return Path(
                roundedRect: rect,
                cornerRadius: max(0, min(bottomRadius, min(rect.width, rect.height) / 2)),
                style: .continuous)
        }
        let r = max(0, min(bottomRadius, min(rect.width, rect.height) / 2))
        let s = max(0, min(shoulder, rect.height - r))
        var path = Path()

        // The flare is a quarter circle of radius `s`, centred `s` out and `s` down from the
        // top corner — the shape measured off Droppy, whose 26pt flare traces a circle to
        // within a point. It used to be a parabola, which pinches into the corner and reads
        // as a notch cut into the menu bar rather than the panel pouring out of it.
        let k: CGFloat = 0.5523 * s

        // Top-left: come in from the menu bar and curve down into the panel's own edge.
        path.move(to: CGPoint(x: rect.minX - s, y: rect.minY))
        if s > 0 {
            path.addCurve(
                to: CGPoint(x: rect.minX, y: rect.minY + s),
                control1: CGPoint(x: rect.minX - s + k, y: rect.minY),
                control2: CGPoint(x: rect.minX, y: rect.minY + s - k))
        }
        // The lower corners. Each is one cubic whose handles reach `c` along the edges
        // toward the corner: at two thirds of `r` that is exactly the parabola the resident
        // island has always used, which the bezel's own small rounding needs; at 0.5523 it
        // is a circle, which is Droppy's open panel. The handle follows the radius, so the
        // corner rounds out continuously as the island opens instead of switching shape.
        let c = r * Self.cornerHandle(radius: r)
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addCurve(
            to: CGPoint(x: rect.minX + r, y: rect.maxY),
            control1: CGPoint(x: rect.minX, y: rect.maxY - r + c),
            control2: CGPoint(x: rect.minX + r - c, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.maxY - r),
            control1: CGPoint(x: rect.maxX - r + c, y: rect.maxY),
            control2: CGPoint(x: rect.maxX, y: rect.maxY - r + c))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + s))
        if s > 0 {
            path.addCurve(
                to: CGPoint(x: rect.maxX + s, y: rect.minY),
                control1: CGPoint(x: rect.maxX, y: rect.minY + s - k),
                control2: CGPoint(x: rect.maxX + s - k, y: rect.minY))
        }
        path.closeSubpath()
        return path
    }

    /// How far a lower corner's handles reach, as a share of its radius: two thirds — the
    /// parabola — up to a 20pt radius, which covers the resident island and a greeting,
    /// then easing to a circle's 0.5523 by 32pt, where the open panel and the update
    /// announcement sit.
    static func cornerHandle(radius r: CGFloat) -> CGFloat {
        let parabola: CGFloat = 2.0 / 3.0
        let circle: CGFloat = 0.5523
        let t = min(1, max(0, (r - 20) / 12))
        return parabola + (circle - parabola) * (t * t * (3 - 2 * t))
    }
}

/// The expanded player's hanging silhouette: straight walls, one continuous radius where
/// they turn into the bottom, and a concave fillet on each top corner. The fillet is what
/// makes the panel read as the cutout itself spreading rather than a slab parked under the
/// bezel — every resident state still stays at 0, because those must equal the cutout.
enum PanelShape {
    /// The floating card's corners (D-083), which keep what they were laid out with.
    static let bottomRadius: CGFloat = 32
    /// The open notch panel's lower corners: circular, 35pt — Droppy's arc on DI's own size.
    /// Measured on 2026-10-01 off the Droppy screenshot Lain sent with 弧度什么的关系:
    /// fitted point by point, with the same fit run on DI's own capture to cancel its bias,
    /// its corner is a circle of about 35pt. DI's had been a 32pt parabola, which turns most
    /// of the way in its middle and reads like a 26pt circle: squarer than Droppy's. Lain
    /// took the arc and kept the size: 那圆弧就用他的，尺寸还是我们原来的.
    static let notchBottomRadius: CGFloat = 35
    /// The flare at full depth, used once the shell has grown a panel's worth past the
    /// cutout. 26pt is Droppy's (2026-09-26, 全面对齐droppy): four screenshots put its
    /// flare on a circle of 25–26pt; Lain's earlier 12pt was a parabola a third as wide.
    /// The sharper screenshot of 2026-10-01 fitted 27pt with a 332pt panel; tried together,
    /// they read as bigger and Lain kept the smaller size.
    static let shoulder: CGFloat = 26
    /// The flare at cutout height. A shell only as tall as the bezel cannot carry the
    /// full fillet — it would eat most of the wing's straight edge and leave two arcs
    /// meeting each other.
    static let residentShoulder: CGFloat = 8
    /// How much growth past the cutout takes the flare from `residentShoulder` to
    /// `shoulder`: the open player's own content height, so the ramp reaches full depth
    /// exactly as the panel does.
    static let shoulderReach: CGFloat = 137
    /// The open player below the cutout. Droppy's panel ends 169pt down on this 32pt
    /// notch, 9pt lower than DI's first 128pt; the extra is all under the transport row,
    /// where its glass shows through.
    static let notchPanelContent: CGFloat = 137
    /// The floating card (D-083) keeps the height it was laid out and photographed with.
    static let floatingPanelContent: CGFloat = 128
}

/// The open panel's Liquid Glass (D-082), after Droppy — the notch app whose screenshot
/// Lain held up on 2026-09-26: 这是droppy软件的效果截图，我们做不到它这样的效果吗？
///
/// Measured off four of its screenshots (the last three sent the same day, 全面对齐droppy):
/// solid black through the text — down to just under the progress row, or with the output
/// list open, past the transport row — then the black lets go towards the bottom edge.
/// Every line of text stays on black; the transport row stands on the ramp.
///
/// Since 2026-10-01 the glass under the ramp is the floating island's liquid kind: the
/// window draws as key (`IslandPanel`), so the lower corners bend what is behind them —
/// Lain: 原本做的效果就很棒了呀，你只需要加上液态感，渐变不要那么突兀. Clear and key, that
/// glass is brighter than the desktop behind it: with the black let go to nothing, the lip
/// climbed from black to 1.3× the wallpaper within 30pt and lit up as a rim. The same day
/// Lain held Droppy's screenshot up again — 渐变还是没有这个丝滑 — and its lip, measured
/// against the wallpaper beside it, never gets past ~0.75 of it. So the black now keeps
/// 0.22 at the lip and lets go along an eased curve from 58% of the height. Photographed
/// over that screenshot's own wallpaper, the panel's brightness against the wallpaper
/// tracks Droppy's to 0.02 (RMS) from the progress row to the lip.
///
/// The passes before it (2026-09-23 and 25) laid smoke radiating from the notch over dark
/// glass, with a lit rim, corner glints and a shadow. Next to the screenshot that read as
/// grey smoke, not glass. PROJECT_CHRONICLE 88–91 keeps their measurements.
enum IslandGlass {
    /// Where the black starts to let go, as a share of the panel's height. A proportion, not
    /// a distance, because Droppy's is — 102 of 168pt closed, 176 of 290pt with the list out
    /// — and it is what moves the ramp off the transport row and onto the list when the
    /// panel grows. 0.58 rather than the 0.607 measured off Droppy because the eased start
    /// keeps nearly all of the black for its first few points.
    static let solid: Double = 0.58
    /// What is left of the black at the bottom edge.
    static let lip: Double = 0.22

    /// The black over the open notch panel, top to bottom: solid down to `solid`, then an
    /// eased fall to `lip`. Eased at both ends, it shows no crease where it begins, just
    /// under the progress row, and it keeps more black behind the transport row than a
    /// straight ramp to a clear lip did.
    static let rampStops: [Gradient.Stop] = {
        let steps = 16
        return [Gradient.Stop(color: .black, location: 0)]
            + (0...steps).map { i in
                let t = Double(i) / Double(steps)
                let eased = t * t * (3 - 2 * t)
                return Gradient.Stop(
                    color: .black.opacity(1 - eased * (1 - lip)),
                    location: solid + (1 - solid) * t)
            }
    }()

    /// The floating island's glass (D-083): `.clear`, in a window drawn as if it were key
    /// (see `IslandPanel`), so it bends what lies behind it at its edges like a drop of
    /// water and lights its own rim — the first release of Liquid Glass, which is what Lain
    /// asked for (2026-09-28, 我想要那种透亮的液态玻璃，就像苹果液态玻璃初版那样; 09-29,
    /// 我想要苹果初代的液态感).
    ///
    /// Nearly nothing darkens it. A pass on 09-29 laid black beneath the glass, deeper
    /// whenever there were words, for white type over a white page: it read as a dark
    /// panel, and the glass visibly darkened each time a name came up — Lain: 太明显了。
    /// 再亮一点应该没关系吧？ Legibility is carried by the type instead, with a soft dark
    /// halo round it, so the glass keeps the same depth in every state. What that costs:
    /// over a plain white page the words are faint (see ENGINEERING_PLAYBOOK).
    enum Floating {
        /// Beneath the glass, in every state. Just enough to keep the capsule a shape over
        /// plain white; bare glass there leaves only the sleeve and the bars.
        static let dim: Double = 0.1
        /// The artist and the times on the open card, once it is glass. The notch panel's
        /// 0.5 and 0.52 are fine on its black; on clear glass over a page 0.5 fell under
        /// 2:1. The card's other quiet type (the tray's count and 清空, the drop hint, an
        /// empty output list, the update and greeting sublines, `dimInk` glyphs) keeps its
        /// notch ink and leans on the halo alone; none of it was photographed on glass.
        static let secondaryInk: Double = 0.72
        /// The halo round the type and glyphs. Photographed at 0.45/2pt and 0.6/3pt: over
        /// white only the stronger one gave the title an edge to read by; over a wallpaper
        /// or a dark app it reads as the faint drop shadow iOS gives its labels.
        static let haloOpacity: Double = 0.6
        static let haloRadius: CGFloat = 3
    }

    /// The dock pill is Droppy's: light glass, white glyphs, a capsule of white behind the
    /// chosen tab. Lain's call (全面按照droppy), made knowing what it costs: white on light
    /// glass is faint over a light desktop — see ENGINEERING_PLAYBOOK for the numbers.
    static let dockEdge: Double = 0.28
    static let dockHighlight: Double = 0.22
    static let dockHighlightHeight: CGFloat = 23.5
    static let dockIconSize: CGFloat = 13

    /// Dim glyphs on the glass — off toggles, an unknown heart. They sit on the ramp: at
    /// white 0.6 they measured 3.6:1 over a white desktop and 4.7:1 or better over a page
    /// or a wallpaper, where the 0.40 black was tuned with falls under 3:1 — and 0.6 is
    /// still well apart from an engaged toggle's 0.92 on its disc. Before Liquid Glass the
    /// panel is black, so the ink stays what it was.
    static var dimInk: Color {
        if #available(macOS 26.0, *) { return .white.opacity(0.6) }
        return HUD.inkDim
    }

    /// A dock tab that is neither chosen nor hovered. Droppy's sit at about 0.75 white on
    /// its light pill; before Liquid Glass the pill is the old opaque grey, where 0.48 was
    /// chosen.
    static var dockRestingIcon: Double {
        if #available(macOS 26.0, *) { return 0.75 }
        return 0.48
    }
}

/// The island's body: black while it is the notch, Liquid Glass once it opens out of it.
///
/// Every resident state on a notched display has to be indistinguishable from the physical
/// cutout, so the shell stays flat black for all of them. The open panel is the one shape
/// that leaves the cutout and hangs over the desktop, and that is where the glass lives.
/// A floating island (D-083) has no cutout to match and is glass in every state.
///
/// Lain asked for this on 2026-09-23 — 让DI实现这样的苹果液态玻璃效果 — and on 2026-09-26
/// pointed at Droppy's panel as the look he meant; `IslandGlass` has what was measured off
/// it. The system's glass sits at the bottom and does the blurring and the colour; a black
/// field over it is solid through the text and lets go down a straight ramp to the lip.
///
/// The black is laid over the glass rather than tinting it because tinting does not
/// darken: the 2026-09-05 round measured `tint(.black)` making the material brighter. A
/// floating island's faint black goes beneath its glass instead, so the glass lenses it
/// with everything else behind it and its rim stays uncovered; `IslandGlass.Floating` has
/// how much and why so little.
private struct IslandShell: View {
    let shape: IslandSurface
    /// The shell's frame, which every layer here is pinned to.
    let size: CGSize
    /// The panel's own 0…1, past 1 while the opening spring blooms.
    var presence: Double
    /// Glass costs a live backdrop for as long as it exists, and the island spends nearly
    /// all of its life resident in the cutout with nothing to show through. The material is
    /// live while the panel is out and for the whole way home, and both edges of that
    /// happen while the black wall is fully opaque, so neither is visible.
    var glassMounted: Bool
    let notchHeight: CGFloat
    /// The concave flares reach outside the shell's rectangle; the solid row must too.
    let shoulder: CGFloat

    private var glassAvailable: Bool {
        if #available(macOS 26.0, *) { return true }
        return false
    }

    var body: some View {
        // A floating island is glass in every state, resident capsule included: black is
        // there only to be indistinguishable from a cutout, and a display without one has
        // nothing to match — Lain: 外接屏静默岛也可以用液态玻璃效果. Being glass from the
        // start, it never crosses from black to glass on its way open or home.
        let glass = glassAvailable && (glassMounted || shape.floats)
        let g = glass ? (shape.floats ? 1 : min(1, max(0, presence))) : 0
        ZStack(alignment: .top) {
            // The layers are always in the tree and only the material is switched on and
            // off. Inserted in the opening transaction instead, they had no earlier frame to
            // animate from: SwiftUI laid them out at the open panel's final size, and the
            // glass's edge stood still while the clip wiped across it.
            if glassAvailable {
                // Beneath the glass, not over it: the glass lenses this black with the rest
                // of what is behind it, and its own rim stays uncovered.
                if shape.floats {
                    shape.fill(.black.opacity(IslandGlass.Floating.dim))
                }
                backdrop(live: glass)
                if !shape.floats {
                    // Whole in every state, like the cutout's row below and for the same
                    // reason. Riding `g` under a wall riding `1 - g`, its solid top was only
                    // 75% black at the midpoint, and once the glass under it turned clear
                    // (2026-10-01) the page behind showed through the whole panel for a few
                    // frames of every open and close. Resident, the wall covers it entirely.
                    // No drawn edge light: the glass now lights its own rim, and the 0.09
                    // white measured off Droppy's frosted panel only doubled it.
                    ramp
                    // The cutout's own row is black in every state, so it is not part of
                    // the cross-fade. Riding `g` against a wall riding `1 - g`, two half-
                    // opaque blacks only make 75% at the midpoint: recorded frame by
                    // frame, the wings of a closing panel came home a shade lighter than
                    // the bezel between them.
                    TopBand(depth: notchHeight, flare: shoulder)
                        .fill(.black)
                }
            }
            // The resident island's black. It thins to nothing as the panel comes out and
            // is whole again by the time the shell is back in the cutout, on the shell's
            // own spring rather than an animation of its own.
            shape.fill(.black)
                .opacity(1 - g)
        }
        // Pinned to the shell's own frame. It used to sit in the stack with the resident
        // content, which is as big as its biggest child: a track announcement makes the
        // wings ~440pt against the open panel's 330, and every shape here was drawn that
        // wide, walls and lower corners outside the clip — each skip under an open player
        // stripped the edge off the glass until the announcement ended. It now hangs off
        // the shell's frame as a background (see `NotchView.body`), and this pin keeps it
        // exactly that frame whatever it is offered.
        .frame(width: size.width, height: size.height)
    }

    /// Off, the material is `.identity` — no glass is drawn and nothing is sampled — so the
    /// resident island pays nothing for a backdrop it does not show.
    ///
    /// `.clear` on both islands. While the windows still drew inactive, the notch panel's
    /// `.clear` tracked Droppy's frosted lip within 0.02 (0.81 against 0.79 of a bright
    /// wallpaper, 0.92 against 0.92 of a dark one), where `.regular` darkened a bright
    /// wallpaper further and the light variants turned a dark one grey. Now that both draw
    /// as key, it is also the variant that stays see-through.
    @ViewBuilder private func backdrop(live: Bool) -> some View {
        if #available(macOS 26.0, *) {
            // `glassEffect` takes the island's own path, so the material follows the notch
            // silhouette — flares, walls and the 32pt corners — not a box near it.
            GlassEffectContainer {
                Color.clear.glassEffect(live ? .clear : .identity, in: shape)
            }
        }
    }

    /// Solid for the top `IslandGlass.solid` of the panel, then an eased fall to clear glass
    /// at the lip (`IslandGlass.rampStops`). Laid against the shell's frame in proportion,
    /// so it rides the morph with the frame and moves onto the output list when the panel
    /// grows for it.
    private var ramp: some View {
        LinearGradient(stops: IslandGlass.rampStops, startPoint: .top, endPoint: .bottom)
            .frame(width: size.width, height: size.height)
    }
}

/// The halo that keeps a floating island's type and glyphs readable on its nearly clear
/// glass (`IslandGlass.Floating`). It goes on the content only, never on a view the glass
/// sits inside: a shadow renders its whole subtree offscreen, and other apps have reported
/// glass in such a subtree losing sight of what is behind the window.
private struct FloatingInk: ViewModifier {
    var active: Bool
    func body(content: Content) -> some View {
        if active, #available(macOS 26.0, *) {
            content.shadow(
                color: .black.opacity(IslandGlass.Floating.haloOpacity),
                radius: IslandGlass.Floating.haloRadius, y: 0.5)
        } else {
            content
        }
    }
}

/// The cutout's row across the shell, reaching into the concave flares on both sides —
/// which lie outside the shell's own rectangle, so a plain rectangle would miss them.
private struct TopBand: Shape {
    var depth: CGFloat
    var flare: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(depth, flare) }
        set {
            depth = newValue.first
            flare = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        Path(CGRect(
            x: rect.minX - flare, y: rect.minY,
            width: rect.width + flare * 2, height: min(depth, rect.height)))
    }
}

/// The island's current on-screen size, shared with the hosting view so it can decide
/// which mouse events belong to the island and which fall through to the menu bar.
/// One per window: every display has its own island.
final class IslandHitBox {
    var size: CGSize = .zero
    /// Matches the view's own horizontal shift, so the hit region tracks the shape.
    var offsetX: CGFloat = 0
    /// How far below the window's top edge the region starts: 0 for a notched island,
    /// the float gap for a floating one.
    var top: CGFloat = 0
    /// The top strip that opens and closes the island, when it is not the window's
    /// default. An open floating panel's sleeve sits much closer to its top edge than a
    /// notched panel's, so its strip is only the band above the sleeve.
    var stripHeight: CGFloat = 0
    /// The dock is a second, detached surface below the panel, so it needs its own
    /// region: the shell's rectangle stops at the panel's bottom edge and everything
    /// past it — the gap included — would otherwise fall straight through to the desktop.
    /// Zero while the player is closed.
    var dockSize: CGSize = .zero
    var dockGap: CGFloat = 0
}

struct NotchView: View {
    /// The cutout the island is built around. A floating island has no real one, so these
    /// describe the invisible cutout at the middle of its capsule (`FloatingIsland`).
    let notchWidth: CGFloat
    let notchHeight: CGFloat
    /// Signed distance from the screen's centre to the cutout's centre.
    var notchCentreOffset: CGFloat = 0
    var mount: IslandMount = .notch
    /// A floating island's sizes on this display. Unused on a notch.
    var floating = FloatingMetrics()
    /// This window's hit region, which the view keeps in step with the shape.
    let hitBox: IslandHitBox
    /// Development harness only: drives the real hover state repeatedly so the morph can
    /// be sampled frame-by-frame without racing a physical pointer.
    var automatesHover = false
    /// Development harness only: files the tray demo drops, lifts and clears on a loop.
    var trayDemoFiles: [URL] = []
    /// The display this island is on, so a level shown for one display (the brightness
    /// keys' HUD) appears on that display's island and no other.
    var displayID: CGDirectDisplayID?

    @EnvironmentObject private var state: AppState
    /// Only the control page's shape — how many rows it has — is watched here; its values
    /// are watched by the page itself, so a slider drag does not redraw the island.
    @ObservedObject private var controlCenter = ControlCenter.shared
    @ObservedObject private var hud = IslandHUD.shared
    @EnvironmentObject private var interactions: IslandInteractionRouter
    @EnvironmentObject private var tray: FileTray
    @State private var panelOpen = false
    /// Panel collapse changes height by tens of points. It must not reuse the looser,
    /// horizontal spring used by a same-height track announcement.
    @State private var closingPanel = false
    @State private var panelSettleTask: Task<Void, Never>?
    @State private var artworkHovering = false
    @State private var barsHovering = false
    /// Apple Music changes a sleeve in two halves: the old face turns edge-on, the
    /// bitmap swaps while it is invisible, then the new face opens from the other
    /// side. Keep our own snapshots so MediaRemote cannot replace the pixels before
    /// the first half has finished.
    @State private var displayedCoverSmall: NSImage?
    @State private var displayedCoverLarge: NSImage?
    @State private var hasDisplayedCover = false
    @State private var artworkFlipAngle = 0.0
    @State private var artworkFlipTask: Task<Void, Never>?
    @State private var pendingCoverSmall: NSImage?
    @State private var pendingCoverLarge: NSImage?
    @State private var artworkFlipInProgress = false
    @State private var artworkPassedEdge = false
    /// 网易云 briefly reports `playing: false` between tracks. Debounce only its
    /// paused artwork treatment so a skip does not flash dark before the sleeve turns.
    @State private var artworkDimmed = false
    @State private var artworkDimmingTask: Task<Void, Never>?
    /// Rapid skips do not cancel a face that is already mid-turn — that produces a
    /// visible snap. Coalesce them into one immediately-following turn to the latest
    /// track, keeping motion continuous without building a long stale animation queue.
    @State private var queuedTrackFlip = false
    /// When a new-track announcement ends, the shell starts shrinking immediately but
    /// its title stays alive for the same motion. Removing both on the first frame makes
    /// the name flash; clipping it letter-by-letter makes it look mechanically sucked in.
    @State private var retainsAnnounceContent = false
    @State private var announceContentReleaseTask: Task<Void, Never>?
    /// 1 while the title is fully out, 0 once it has gone back in with the island.
    /// AnnouncePresence turns this single number into the title's scale and opacity.
    @State private var announcePresence: Double = 0
    /// Focus uses the same content-retention model as a mature track announcement: the
    /// shell starts home immediately, while its icon and status remain mounted and ride
    /// that exact return instead of disappearing on the first frame.
    @State private var retainedFocusAnnouncement: AppState.FocusAnnouncement?
    @State private var focusPresence: Double = 0
    /// The brightness HUD keeps its content through the return the same way focus does.
    @State private var retainedHUD: IslandHUD.Reading?
    @State private var hudPresence: Double = 0
    @State private var hudContentReleaseTask: Task<Void, Never>?
    @State private var focusContentReleaseTask: Task<Void, Never>?
    /// 1 while the expanded player is fully out, 0 once it has gone back into the notch.
    /// ExpandedPresence turns this into the panel's two-axis scale and opacity. Keep the
    /// panel mounted for the whole return: removing it when `panelOpen` flips leaves an
    /// empty black slab doing the entire collapse by itself.
    @State private var panelPresence: Double = 0
    @State private var hitBoxShrinkTask: Task<Void, Never>?
    /// Which page the open panel shows. The dock switches it while music gives the panel
    /// two pages; opened without music, the panel always opens on the tray.
    @State private var dockTab: IslandDock.Tab = .home
    /// Files are being dragged over the island. SwiftUI owns this through `onDrop`.
    @State private var trayDropTargeted = false
    /// The panel came out only because files were dragged onto the notch, so a drag that
    /// leaves again without dropping puts it straight back.
    @State private var panelOpenedForDrop = false
    /// The player page a hovering drag switched away from, restored if nothing lands.
    @State private var pageBeforeDrop: IslandDock.Tab?
    @State private var trayDropAccepted = false
    /// One file drag's visit to the island, from the moment it comes near until it has
    /// gone again.
    @State private var trayDropSession = false
    @State private var trayDropSettleTask: Task<Void, Never>?
    /// A parked file is on its way out of the island; its own drag passing back over
    /// the notch must not read as a new drop.
    @State private var trayDraggingOut = false
    /// The output list is part of the panel, not a popover: opening it grows the same
    /// shell. Routes are snapshotted when it opens, exactly as the old card did.
    @State private var devicePickerOpen = false
    @State private var outputDevices: [AudioOutputDevices.Device] = []
    @State private var currentOutputID: AudioDeviceID?
    @State private var devicePickerCloseTask: Task<Void, Never>?
    /// The list stays mounted for the whole retraction, the same way the panel does.
    /// Dropping it on the first frame leaves the shell shrinking over empty black
    /// instead of visibly swallowing the rows.
    @State private var devicePickerClosing = false
    @State private var devicePickerSettleTask: Task<Void, Never>?

    private enum Stage: Equatable {
        case idle, expanded, greeting, updateAnnouncement, focus, hud, music, musicAnnounce
    }

    /// One value owns every animatable property of the black surface. A single
    /// transaction then moves the frame, offset and corners as one object instead of
    /// launching three overlapping implicit animations.
    private struct ShellGeometry: Equatable {
        var size: CGSize
        var cornerRadius: CGFloat
        /// How far the surface flares outward where it meets the menu bar. 0 for every
        /// resident state — only the expanded player can afford shoulders.
        var shoulder: CGFloat
        var offsetX: CGFloat
        /// Where the island's top edge sits below the display's. Always 0 on a notch;
        /// a floating island hangs at its gap, and idle waits above the edge — which is
        /// why this belongs to the one transaction too: coming out and going home are
        /// the same spring as the island's size, not a slide of their own.
        var offsetY: CGFloat
    }

    private var floats: Bool { mount == .floating }

    /// A floating island that is actually glass. Before macOS 26 it is the same black as
    /// the notch panel, and keeps that panel's inks.
    private var floatsOnGlass: Bool {
        if #available(macOS 26.0, *) { return floats }
        return false
    }

    /// Hover always wins — that is the one gesture that means "show me everything".
    /// Otherwise the stage is whichever activities are live, and music only counts
    /// while it is genuinely playing.
    private var baseResidentStage: Stage {
        if state.concealsIslandForWindowTransition { return .idle }
        if state.updateAnnouncement != nil { return .updateAnnouncement }
        if state.greeting { return .greeting }
        if state.musicActive && !state.musicIslandDismissed {
            // The first playable payload enters through the same announced-track view
            // as a skip, so the song name is present from the first frame. Its only
            // difference is that the shell starts at the physical notch's width. A
            // recalled island opens the same way — wide enough to breathe, then home.
            // A recalled island comes straight back as the compact wings, with no name:
            // Lain, 2026-09-26 — 召回时不要播报歌名.
            return (state.announcingTrack || state.musicEntrying) ? .musicAnnounce : .music
        }
        return .idle
    }

    private var residentStage: Stage {
        if state.focusAnnouncement != nil { return .focus }
        if hudReading != nil { return .hud }
        return baseResidentStage
    }

    /// The brightness keys' reading, when it is for this island's display.
    private var hudReading: IslandHUD.Reading? {
        guard let reading = hud.reading, reading.display == displayID else { return nil }
        return reading
    }

    private var stage: Stage {
        guard panelOpen, state.focusAnnouncement == nil else { return residentStage }
        // The player needs music; the tray and the control page stand on their own.
        return state.musicActive || dockTab != .home ? .expanded : residentStage
    }

    /// The pages that have something to show. The player needs music, and an empty tray
    /// page has nothing to go to — Lain: 在没有放文件的时候就不显示这个 — unless it is the
    /// page on screen, whose tab stays until the user leaves it. The control page always
    /// has the displays at least.
    private var dockTabs: [IslandDock.Tab] {
        var tabs: [IslandDock.Tab] = []
        if state.musicActive { tabs.append(.home) }
        if !tray.items.isEmpty || ((panelOpen || closingPanel) && dockTab == .tray) {
            tabs.append(.tray)
        }
        tabs.append(.grid)
        return tabs
    }

    /// The dock is how pages are chosen between, so it exists only while there are two.
    private var showsDock: Bool {
        dockTabs.count > 1
    }

    /// Where the control page's rows start: under the cutout, or close under a floating
    /// card's own top edge, the same as the tray's.
    private var controlPageTop: CGFloat {
        floats ? FloatingIsland.trayTopInset : notchHeight + 8
    }

    private var expandedShapeSize: CGSize {
        // Measured off the reference screenshot, where the panel can be compared with the
        // screen it sits on: it covers ~22% of a 1470pt display and leaves ~75pt of wing on
        // each side of this machine's 178pt cutout, which is 330pt — not the 400pt the
        // cropped reference renders suggested. Height follows the same shot's 2.05 aspect.
        // The content starts below the physical cutout, so the panel does not need the old
        // 500pt width merely to reserve a second empty notch slot inside its metadata row.
        // This layout is deliberately fixed: the old hidden preference measurer could publish
        // its 84pt default during the opening transaction, shrinking the shell around
        // already-laid-out content and clipping the controls.
        // The 150pt term is not cosmetic: the sleeve now lives in the leading wing, so
        // each wing must stay at least ~75pt wide or the artwork would slide under the
        // opaque cutout. On this machine's 179pt notch the floor still wins at 330pt.
        if dockTab == .grid {
            return CGSize(
                width: Self.expandedWidth(notchWidth: notchWidth),
                height: ControlPageMetrics.height(controlCenter.layout, topInset: controlPageTop))
        }
        return CGSize(
            width: Self.expandedWidth(notchWidth: notchWidth),
            height: playerTop + panelContent + devicePickerHeight)
    }

    /// 330pt, not the 332 measured off Droppy on 2026-10-01: tried, it read as bigger, and
    /// Lain went back to it — 突然感觉还是我们原来的小尺寸好.
    static func expandedWidth(notchWidth: CGFloat) -> CGFloat {
        max(330, notchWidth + 150)
    }

    /// What the open player's rows are measured from: the cutout's lower edge, which only
    /// the text has to clear. A floating panel has no cutout, so its rows start as close to
    /// its own top edge as they sit to its walls.
    private var panelContent: CGFloat {
        floats ? PanelShape.floatingPanelContent : PanelShape.notchPanelContent
    }

    private var playerTop: CGFloat {
        floats ? FloatingIsland.playerTop : notchHeight
    }

    /// How far below the menu bar a dragged file opens the tray. Reaching the cutout
    /// itself means pushing against the screen's top edge, which macOS answers with
    /// Mission Control; this is enough room to never need to.
    static let trayDragReach: CGFloat = 80

    /// The demo-proven architecture: ONE persistent shell whose frame interpolates on a
    /// spring; only the content inside switches. Replacing the whole subtree per stage
    /// kills the morph (SwiftUI sees new identities and hard-swaps).
    private var shapeSize: CGSize {
        let wings = wingWidths
        let across = middleWidth(for: stage) + wings.left + wings.right
        switch stage {
        case .idle:
            // Exactly the notch's own bounds — the black shape sits entirely inside the
            // physical cutout, completely invisible. Hovering the notch region wakes it.
            return CGSize(width: notchWidth, height: notchHeight)
        case .expanded:
            return expandedShapeSize
        case .greeting:
            // The one resident state allowed to be bigger than the cutout. Every other
            // non-hover state is pinned to the notch's own height so no black lip hangs
            // below it over a full-screen app — but this one lasts a moment at launch and
            // is the whole point of the gesture, so Lain waived the rule for it.
            return CGSize(width: across, height: greetingHeight)
        case .updateAnnouncement:
            return CGSize(
                width: updateAnnouncementPanelWidth,
                height: updateAnnouncementHeight)
        case .focus, .hud:
            return CGSize(width: across, height: notchHeight)
        case .music:
            // Music alone: cover on one wing, waveform on the other.
            return CGSize(width: across, height: notchHeight)
        case .musicAnnounce:
            // A new track just started: widen briefly so the title fits beside the
            // waveform, then fall back to .music on its own.
            return CGSize(width: across, height: notchHeight)
        }
    }

    /// What lies between the two wings. On a notch it is the physical cutout, which the
    /// wings have to part around. A floating island has nothing there to clear, so its
    /// wings meet — only the resident music capsule keeps a little air between its sleeve
    /// and its bars, and an announcement never gets narrower than that capsule.
    private func middleWidth(for stage: Stage) -> CGFloat {
        guard floats else { return notchWidth }
        switch stage {
        case .music, .musicAnnounce:
            let wings = wingWidths(for: stage)
            return max(0, floating.musicWidth - wings.left - wings.right)
        default:
            return 0
        }
    }

    private var cornerRadius: CGFloat {
        // Floating, the island is as round as its height allows, up to the open panel's
        // radius: a capsule while resident, the same softly rounded card as the notched
        // panel once it is tall.
        if floats { return min(shapeSize.height / 2, PanelShape.bottomRadius) }
        switch stage {
        case .expanded: return PanelShape.notchBottomRadius
        // A taller shape needs a rounder corner to stay a pill rather than a slab.
        case .greeting: return state.greetingSubtitle == nil ? 17 : 20
        case .updateAnnouncement: return PanelShape.notchBottomRadius
        default: return 11
        }
    }

    /// The skip's character, a touch calmer for the larger surface. This used to be
    /// `.spring(duration: 0.44, bounce: 0.14)`, written down as "about 14% bounce" — but
    /// SwiftUI's `bounce` is not an overshoot. It maps to a damping ratio of 1 − bounce,
    /// and at 0.86 the panel crossed its final height by 0.4%: under a point over 128pt,
    /// which is what "没有回弹" measured on screen. At 0.68 the bottom edge blooms about
    /// 7pt past rest and settles once, the same family as the skip's 0.44/0.66.
    private var panelOpeningAnimation: Animation {
        .spring(response: 0.46, dampingFraction: 0.68, blendDuration: 0.20)
    }

    private var panelClosingAnimation: Animation {
        .smooth(duration: 0.44)
    }

    /// The list travels about a third of what the panel does, so at the panel's damping
    /// its spring would finish before the eye reads any elasticity at all. Loosening it
    /// buys back a rebound of a few points — enough to see, not enough to wobble.
    private var devicePickerOpeningAnimation: Animation {
        .spring(response: 0.40, dampingFraction: 0.66, blendDuration: 0.18)
    }

    /// Home keeps the same perceptual pace and gives up the bounce, so the rows settle
    /// flush against the transport row rather than springing past it.
    private var devicePickerClosingAnimation: Animation {
        .spring(response: 0.46, dampingFraction: 0.82, blendDuration: 0.20)
    }

    /// A folded island coming back out of the notch (swipe down). It borrows the skip's
    /// character, not the first song's — Lain, 2026-09-26: 没有回弹，没有切歌效果那种苹果感.
    /// The same spring would not read the same, though: a skip's trailing edge travels
    /// ~168pt and blooms 8pt past rest, while a recall moves each edge only ~44pt, where the
    /// skip's 0.66 damping blooms 3pt and the first-song spring barely 1pt — both measured
    /// as "no rebound". 0.48 bloomed each edge 8.5pt, the skip's own amount, and Lain asked
    /// for it lighter (回弹可以轻一点): at 0.54 each edge blooms 6pt and settles in about
    /// 0.55s.
    private var recallAnimation: Animation {
        .spring(response: 0.42, dampingFraction: 0.54, blendDuration: 0.22)
    }

    private var musicEntryAnimation: Animation {
        // The first reveal has more distance to cover than a skip, so it gets its own
        // slower spring. Keep a restrained bounce instead of the visibly loose ring of
        // the compact announcement: the eye should feel the surface settle, not watch it
        // overshoot and correct itself.
        .spring(duration: 0.72, bounce: 0.10, blendDuration: 0.20)
    }

    /// Focus borrows the already-proven skip character rather than introducing a new
    /// motion language. Out is quick and lively; home is slower and softer so the icon,
    /// text and black surface read as one object settling into the physical notch.
    private var focusOpeningAnimation: Animation {
        .spring(response: 0.44, dampingFraction: 0.66, blendDuration: 0.22)
    }

    private var focusClosingAnimation: Animation {
        .spring(response: 0.52, dampingFraction: 0.73, blendDuration: 0.24)
    }

    /// A Dynamic-Island morph is not a generic ease. Apple describes its character as
    /// deliberate elasticity, but their spring guidance is equally explicit that a
    /// spring's main job is continuous position and velocity — it does not need visible
    /// bounce. A small (~15%) opening bloom gives the panel life; the return keeps the
    /// same perceptual pace and removes bounce so the surface lands flush on the cutout.
    private var shellAnimation: Animation {
        if state.concealsIslandForWindowTransition {
            return .easeOut(duration: 0.08)
        }
        if closingPanel {
            return panelClosingAnimation
        }
        if state.focusAnnouncement == nil, retainedFocusAnnouncement != nil {
            return focusClosingAnimation
        }
        if hudReading == nil, retainedHUD != nil {
            return focusClosingAnimation
        }
        switch stage {
        case .expanded:
            if devicePickerClosing { return devicePickerClosingAnimation }
            if devicePickerOpen { return devicePickerOpeningAnimation }
            return panelOpeningAnimation
        case .focus, .hud:
            return focusOpeningAnimation
        case .musicAnnounce:
            // A skip keeps its established character. First playback starts from the
            // physical notch too, but takes a calmer, finer route over the longer travel.
            // A recalled island is that same first-reveal moment, so it gets the same
            // entry spring and the same "breathe open, then settle" read.
            if state.musicEntrying || state.islandRestoring {
                return musicEntryAnimation
            }
            return .spring(response: 0.44, dampingFraction: 0.66, blendDuration: 0.22)
        case .music:
            // A recalled island opens straight into the wings, on a spring of its own.
            if state.islandRestoring { return recallAnimation }
            // Back is the opposite character, and this is the half that read as dead.
            // It was both FASTER and stiffer than the expansion (0.46/0.73), which spent
            // nine tenths of the travel in 200ms and then left 350ms of ring-out too
            // small to see — a snap followed by a twitch. Slower and a touch looser
            // spreads the motion across the whole return and leaves a rebound of a few
            // points that is actually visible. Out sharp, back soft: that asymmetry is
            // most of what makes Apple's island feel alive rather than merely animated.
            return .spring(response: 0.52, dampingFraction: 0.73, blendDuration: 0.24)
        default:
            return .spring(response: 0.48, dampingFraction: 0.74, blendDuration: 0.18)
        }
    }

    /// Left and right wing widths per stage. Everything downstream is derived from
    /// these, because the bezel sits at the CENTRE of the shell: widening the shell for
    /// a long title gives half that width back to the left side, and trailing content
    /// laid out with a Spacer slides under the notch. Explicit zones make that
    /// impossible.
    private func wingWidths(for stage: Stage) -> (left: CGFloat, right: CGFloat) {
        switch stage {
        case .idle, .expanded: return (0, 0)
        case .greeting:
            return (state.greetingSubtitle == nil ? 60 : 68, greetingTrailingWidth)
        case .updateAnnouncement: return (0, 0)
        case .focus, .hud: return (42, 42)
        case .music:
            return floats ? (sleeveZone, wingBars.span + barsInset) : (44, 44)
        // The leading wing grows a little too. Announcing on the trailing side alone made
        // the collapse one-sided — the sleeve sat perfectly still while the far edge did
        // all the travelling, which is most of why the return read as a panel closing
        // rather than an island coming back. Nine points is enough for both edges to
        // arrive home together, and it rides the same ShellGeometry spring, so it is not
        // a second animation. A floating island grows about its own centre, so both of
        // its edges travel anyway, and the title starts right after the sleeve.
        case .musicAnnounce: return (floats ? sleeveZone : 53, announceTrailingWidth)
        }
    }

    /// A floating island's leading zone: the sleeve, its inset from the end, and the gap
    /// an announced title keeps from it.
    private var sleeveZone: CGFloat {
        floating.inset + floating.coverSize + floating.titleGap
    }

    private var wingWidths: (left: CGFloat, right: CGFloat) {
        wingWidths(for: stage)
    }

    private var residentWingWidths: (left: CGFloat, right: CGFloat) {
        wingWidths(for: residentStage)
    }

    /// How far the shell must slide so its empty middle lands on the physical notch.
    ///
    /// The shell is centred on screen, so with unequal wings its middle is NOT where
    /// the bezel is: a wide trailing wing pushes the whole layout left and the first
    /// stretch of trailing content ends up behind the notch. Shifting by half the
    /// difference puts the gap back over the cutout.
    private var islandOffsetX: CGFloat {
        // A floating island has no cutout to keep its middle over; it stays centred on
        // the display and grows evenly both ways.
        guard !floats else { return 0 }
        return (wingWidths.right - wingWidths.left) / 2 + notchCentreOffset
    }

    /// A notched island's top edge is the display's. A floating one hangs its gap below
    /// that edge, and idle — where a notched island disappears into the cutout — goes up
    /// past the edge, so arriving reads as the island dropping out from behind the bezel
    /// and leaving as it being taken back in, on the same spring as everything else.
    private var islandOffsetY: CGFloat {
        guard floats else { return 0 }
        guard stage == .idle else { return FloatingIsland.gap }
        return -(notchHeight + FloatingIsland.stowDepth)
    }

    private var shellGeometry: ShellGeometry {
        ShellGeometry(
            size: shapeSize, cornerRadius: cornerRadius, shoulder: shoulder,
            offsetX: islandOffsetX, offsetY: islandOffsetY)
    }

    /// The flare belongs to the JOINT, not to any one stage.
    ///
    /// It is what makes a shape read as the cutout spreading rather than a slab parked
    /// under the bezel, so it is derived from the only thing that actually matters to
    /// that reading: how far the shell has grown past the cutout. A wing at bezel height
    /// takes the shallow fillet, a full panel takes the deep one, and everything between
    /// — greeting, focus, the update announcement, anything added later — lands on the
    /// ramp without being enumerated here. It also means the flare deepens continuously
    /// while the island opens, instead of stepping between two constants mid-morph.
    ///
    /// Idle is the one state that must take none: it is exactly the cutout, and any
    /// outward flare there paints a black lip onto the menu bar around an island that is
    /// supposed to be completely invisible.
    private var shoulder: CGFloat {
        // A floating island does not meet the menu bar; there is no joint to flare into.
        guard stage != .idle, !floats else { return 0 }
        let growth = max(0, shapeSize.height - notchHeight)
        let progress = min(1, growth / PanelShape.shoulderReach)
        return PanelShape.residentShoulder
            + (PanelShape.shoulder - PanelShape.residentShoulder) * progress
    }

    /// Artwork usually arrives just after the title. Its object identity only tells us
    /// when fresher pixels arrive; trackID, not this value, decides whether to flip.
    private var artworkID: ObjectIdentifier? {
        state.nowPlaying.coverSmall.map(ObjectIdentifier.init)
    }

    /// Playback position, pause/resume and a late artwork delivery all belong to the
    /// same song. Only a different title/artist pair is a track transition.
    private var trackID: String {
        guard state.nowPlaying.hasTrack else { return "" }
        return state.nowPlaying.title + "\u{1}" + state.nowPlaying.artist
    }

    private var presentedCoverSmall: NSImage? {
        hasDisplayedCover ? displayedCoverSmall : state.nowPlaying.coverSmall
    }

    private var presentedCoverLarge: NSImage? {
        hasDisplayedCover ? displayedCoverLarge : state.nowPlaying.coverLarge
    }

    static let announceFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    /// How much room the title gets: exactly its width, capped. There is no floor —
    /// padding a short name like "17" out to a minimum left a gap of empty black
    /// between the bezel and the text, since the title is right-aligned in its slot.
    ///
    /// The measurement is padded because `NSString.size(withAttributes:)` and SwiftUI's
    /// own text layout disagree on CJK — the same title measured 193pt here and drew
    /// wider, which pushed the waveform out of the wing entirely.
    ///
    /// Beside a notch the cap is deliberately tight. A long name is better scrolled than
    /// accommodated: letting the island grow to fit "小幸运 (电影《我的少女时代》主题曲)"
    /// made a slab wide enough to reach the menu-bar icons, and the marquee never had a
    /// reason to run.
    private var announceTitleWidth: CGFloat {
        let measured = (state.nowPlaying.title as NSString)
            .size(withAttributes: [.font: announceFont]).width
        return min(announceTitleLimit, ceil(measured) + 8 * floating.scale)
    }

    /// The title's type, grown with a floating island so it keeps its size beside the
    /// sleeve.
    private var announceFont: NSFont {
        guard floats else { return Self.announceFont }
        return NSFont.systemFont(ofSize: floating.titleFontSize, weight: .medium)
    }

    /// The room the bars take in the trailing wing, and the gap the title keeps from them.
    private var waveformSlotWidth: CGFloat {
        floats ? ceil(wingBars.span) + 1 : Self.waveformSlot
    }

    private var titleToBars: CGFloat { floats ? floating.titleToBars : 10 }

    /// Beside the notch the island may not grow far, so a long title scrolls. A floating
    /// island has the whole top of the display and shows the title in full — Lain: 滚动歌名
    /// 在外接屏上就不用了，可以直接展示完整. Only a title wider than its window could ever
    /// hold still scrolls, rather than being cut.
    private var announceTitleLimit: CGFloat {
        guard floats else { return 150 }
        return FloatingIsland.windowWidth - sleeveZone
            - (titleToBars + waveformSlotWidth + barsInset) - 2 * FloatingIsland.gap
    }

    /// The bars' own width: six 2pt capsules with five 1.8pt gaps, rounded up.
    static let waveformSlot: CGFloat = 22

    /// Trailing wing: title + gap + waveform + padding, and 12pt clear of the cutout — which
    /// a floating island does not have; its sleeve's zone already keeps the title's gap.
    private var announceTrailingWidth: CGFloat {
        announceTitleWidth + titleToBars + waveformSlotWidth + barsInset + (floats ? 0 : 12)
    }

    static let greetingFont = NSFont.systemFont(ofSize: 19, weight: .semibold)
    static let greetingTitleWithSubtitleFont = NSFont.systemFont(ofSize: 17, weight: .semibold)
    static let greetingSubtitleFont = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let updateAnnouncementTitleFont = NSFont.systemFont(ofSize: 15.5, weight: .semibold)
    static let updateAnnouncementLabelFont = NSFont.systemFont(ofSize: 10.5, weight: .medium)
    static let updateAnnouncementNotesFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    private static let updateAnnouncementMaximumHeight: CGFloat = 228

    private var greetingHeight: CGFloat {
        notchHeight + (state.greetingSubtitle == nil ? 28 : 42)
    }

    private var updateAnnouncementTextWidth: CGFloat {
        updateAnnouncementPanelWidth - 48 - 52
    }

    private var updateAnnouncementNotesHeight: CGFloat {
        guard let announcement = state.updateAnnouncement else { return 0 }
        let bounds = (announcement.notes as NSString).boundingRect(
            with: CGSize(width: updateAnnouncementTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: Self.updateAnnouncementNotesFont],
            context: nil)
        return ceil(bounds.height)
    }

    private func updateAnnouncementFontLineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }

    private var updateAnnouncementTextColumnHeight: CGFloat {
        let titleHeight = updateAnnouncementFontLineHeight(Self.updateAnnouncementTitleFont)
        let labelHeight = updateAnnouncementFontLineHeight(Self.updateAnnouncementLabelFont)
        return titleHeight + 5 + labelHeight + 5 + updateAnnouncementNotesHeight
    }

    /// What the announcement's text has to clear: the physical notch, or on a floating
    /// island only its own top edge.
    private var announcementTop: CGFloat {
        floats ? FloatingIsland.announcementTop : notchHeight
    }

    private var updateAnnouncementHeight: CGFloat {
        guard state.updateAnnouncement != nil else {
            return announcementTop + 84
        }
        let desiredHeight = announcementTop
            + 16 // top padding below the physical notch
            + max(38, updateAnnouncementTextColumnHeight) // keep the icon vertically balanced
            + 20 // bottom padding
        // The hosting window is 240pt tall. Let the island grow with merged release notes,
        // then hand the excess to the notes scroll view instead of clipping the last lines.
        return min(
            Self.updateAnnouncementMaximumHeight,
            max(announcementTop + 126, ceil(desiredHeight)))
    }

    private var updateAnnouncementNotesViewportHeight: CGFloat {
        guard state.updateAnnouncement != nil else { return 0 }
        let fixedHeight = updateAnnouncementFontLineHeight(Self.updateAnnouncementTitleFont)
            + 5
            + updateAnnouncementFontLineHeight(Self.updateAnnouncementLabelFont)
            + 5
        let availableHeight = updateAnnouncementHeight
            - announcementTop
            - 16
            - 20
            - fixedHeight
        return max(1, availableHeight)
    }

    private var updateAnnouncementPanelWidth: CGFloat {
        max(420, min(480, notchWidth + 280))
    }

    /// A greeting with a subtitle uses a wider, two-line block so the copy never
    /// has to compress into one dense row.
    private var greetingTrailingWidth: CGFloat {
        let font = state.greetingSubtitle == nil
            ? Self.greetingFont
            : Self.greetingTitleWithSubtitleFont
        let measured = (state.greetingTitle as NSString)
            .size(withAttributes: [.font: font]).width
        // The inset from the end, and a gap from the cutout — or on a floating island, where
        // the mark sits right beside the name, the same 14pt the plain greeting keeps.
        let inset: CGFloat = state.greetingSubtitle == nil ? 18 : 20
        let gap: CGFloat = state.greetingSubtitle == nil || floats ? 14 : 28
        return ceil(measured) + inset + gap
    }

    /// Opens on the player when music is live, on the tray when it holds files or files are
    /// being dragged in, and on the control page otherwise (D-085) — unless a page is asked
    /// for. Since the control page there is always somewhere to open onto.
    private func setPanel(open: Bool, page: IslandDock.Tab? = nil) {
        guard panelOpen != open else { return }
        let musicWasActive = state.musicActive
        if open {
            let natural: IslandDock.Tab = musicWasActive
                ? .home : (!tray.items.isEmpty || fileDragHovering ? .tray : .grid)
            let asked = page ?? natural
            dockTab = asked == .home && !musicWasActive ? natural : asked
            // Looking the parked files over can make macOS ask about Downloads or Desktop.
            // That is fine when the user has just opened the island; under a file being
            // dragged in it would pull a dialog across the drag, so a drop waits.
            if !fileDragHovering { tray.refresh() }
        }
        panelSettleTask?.cancel()
        panelSettleTask = nil
        closingPanel = !open
        interactions.panelIsOpen = open
        if open {
            interactions.watchForOutsideClick()
        } else {
            interactions.stopWatchingForOutsideClick()
            closeDevicePicker()
            panelOpenedForDrop = false
            pageBeforeDrop = nil
        }
        withAnimation(open ? panelOpeningAnimation : panelClosingAnimation) {
            panelOpen = open
            panelPresence = open ? 1 : 0
            // The target stops taking hits as it folds away, so its hover may never
            // report leaving; the sleeve must not come home still lit.
            if !open { artworkHovering = false }
            // Paused music outlives its grace only while the panel is out. Put away
            // after that, this same transaction folds the panel straight into the notch.
            // Music that had already gone is not revived by opening the tray.
            state.setMusicPlayer(open: open && musicWasActive, island: playerIsland)
        }
        if open {
            if showsDock { publishDockHitBox() }
            if musicWasActive {
                // Playback modes are not part of MediaRemote's now-playing stream. Read
                // Apple Music when the user explicitly asks for the full player.
                state.refreshPlaybackModes()
                // Nor is 网易云's like; its heart re-reads the menu on the same gesture.
                state.refreshNeteaseLike()
            }
        } else {
            panelSettleTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, !panelOpen else { return }
                closingPanel = false
                clearDockHitBox()
                panelSettleTask = nil
            }
        }
    }

    private func togglePanel() {
        setPanel(open: !panelOpen)
    }

    /// Which island this is, to the state every display's island shares. The router is
    /// this window's own, and outlives the view across rebuilds.
    private var playerIsland: ObjectIdentifier { ObjectIdentifier(interactions) }

    /// The dock is outside the shell's rectangle, so it needs its own hit region published
    /// the moment it starts coming out — the same "growing can apply at once" rule
    /// `updateHitBox` follows for the shell. Without a dock it claims nothing, so those
    /// pixels keep falling through to the desktop.
    private func publishDockHitBox() {
        hitBox.dockSize = IslandDock.size(for: dockTabs.count)
        hitBox.dockGap = IslandDock.gap
    }

    private func clearDockHitBox() {
        hitBox.dockSize = .zero
        hitBox.dockGap = 0
    }

    // MARK: - tray drops

    /// A file is over the island, or near enough to the notch to open it.
    private var fileDragHovering: Bool {
        trayDropTargeted || interactions.fileDragNearNotch
    }

    /// Files dragged near the notch open the tray; files dragged over an open player turn
    /// it to the tray page. Either is undone if the drag goes away without dropping.
    private func syncTrayDropHover() {
        guard fileDragHovering else {
            endTrayDropHover()
            return
        }
        trayDropSettleTask?.cancel()
        trayDropSettleTask = nil
        guard !trayDraggingOut else { return }
        // Nearness and SwiftUI's targeting overlap and hand over to each other during one
        // drag; only the first of them starts a session, so a drop that has already landed
        // is not forgotten when the other one catches up.
        if !trayDropSession {
            trayDropSession = true
            trayDropAccepted = false
        }
        if !panelOpen {
            setPanel(open: true, page: .tray)
            panelOpenedForDrop = panelOpen
        } else if dockTab != .tray {
            pageBeforeDrop = dockTab
            closeDevicePicker()
            withAnimation(IslandDock.selectionAnimation) { dockTab = .tray }
        }
    }

    private func endTrayDropHover() {
        guard trayDropSession else { return }
        trayDropSettleTask?.cancel()
        trayDropSettleTask = Task { @MainActor in
            // SwiftUI reports a drop and the end of targeting as two separate callbacks,
            // in either order. Wait a beat so a file that really landed is not taken for
            // a drag that wandered off.
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled, !fileDragHovering else { return }
            trayDropSettleTask = nil
            defer {
                trayDropSession = false
                trayDropAccepted = false
                panelOpenedForDrop = false
                pageBeforeDrop = nil
            }
            // A drop keeps the tray open on what just landed, until the user moves on.
            guard !trayDropAccepted else { return }
            if panelOpenedForDrop {
                setPanel(open: false)
            } else if let page = pageBeforeDrop, state.musicActive, panelOpen {
                withAnimation(IslandDock.selectionAnimation) { dockTab = page }
            }
        }
    }

    private func acceptTrayDrop(_ providers: [NSItemProvider]) -> Bool {
        guard !trayDraggingOut else { return false }
        let files = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !files.isEmpty else { return false }
        trayDropAccepted = true
        // Collected before adding, so several files land as one change and in the order
        // they were dragged.
        let tray = self.tray
        var urls = [URL?](repeating: nil, count: files.count)
        let group = DispatchGroup()
        for (index, provider) in files.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async {
                    urls[index] = url
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                withAnimation(FileTrayPanel.landingAnimation) {
                    tray.add(urls.compactMap { $0 })
                }
            }
        }
        return true
    }

    /// Development harness only: the tray's whole life on a loop — files reaching the notch,
    /// landing, another file dropped onto the open tray, one lifted out, the rest cleared,
    /// the island closing — driven through the same state a real drag drives, so the
    /// motion can be recorded without anyone holding a file.
    private func runTrayDemo() async {
        func hold(_ seconds: Double) async -> Bool {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            return !Task.isCancelled
        }
        func drop(_ urls: ArraySlice<URL>) {
            trayDropAccepted = true
            withAnimation(FileTrayPanel.landingAnimation) { tray.add(Array(urls)) }
            trayDropTargeted = false
        }
        let files = trayDemoFiles
        while !Task.isCancelled {
            guard await hold(1.2) else { return }
            trayDropTargeted = true
            guard await hold(1.2) else { return }
            drop(files.prefix(3))
            guard await hold(2.0) else { return }
            trayDropTargeted = true
            guard await hold(0.9) else { return }
            drop(files.dropFirst(3).prefix(1))
            guard await hold(1.8) else { return }
            if let lifted = tray.items.dropFirst().first {
                withAnimation(FileTrayPanel.departureAnimation) { tray.remove([lifted.id]) }
            }
            guard await hold(1.5) else { return }
            withAnimation(FileTrayPanel.departureAnimation) { tray.removeAll() }
            guard await hold(1.3) else { return }
            setPanel(open: false)
        }
    }

    var body: some View {
        let geometry = shellGeometry
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                // Holds the stack at the shell's size, exactly as the black shape that used
                // to sit here did; the surface itself is the frame's background below.
                Color.clear
                // Keep the resident state alive while the expanded player opens. Apple asks
                // expanded layouts to preserve relative placement; fading the compact
                // content from the same tree is more coherent than removing it on frame
                // one and constructing it again at the end of the return.
                residentContent
                    .modifier(ResidentPresence(hoverPresence: panelPresence))
                    .modifier(FloatingInk(active: floats))
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            // The surface hangs off the frame, not the stack. The stack is as big as its
            // biggest child — announcement wings ~440pt wide, an update announcement's text
            // up to 228pt tall — and a surface laid out in it either ran past the clip or,
            // pinned to the shell, was centred up out of it and left the panel's lower edge
            // bare. A background is offered exactly the frame.
            .background(alignment: .top) {
                IslandShell(
                    shape: IslandSurface(
                        bottomRadius: geometry.cornerRadius, shoulder: geometry.shoulder,
                        floats: floats),
                    size: geometry.size,
                    presence: panelPresence,
                    glassMounted: panelOpen || closingPanel,
                    notchHeight: notchHeight,
                    shoulder: geometry.shoulder)
            }
            .overlay(alignment: .top) {
                announceTitle.modifier(FloatingInk(active: floats))
            }
            // A real overlay, not a ZStack child. A fixed-size expanded row inside the
            // ZStack makes that stack keep the panel's full 183pt ideal height even when
            // the shell is a 32pt compact island; the outer frame then crops a centre
            // strip, putting the resident cover and waveform above the visible area.
            // Overlay content never participates in the shell's layout, while still
            // staying mounted for the whole return.
            .overlay(alignment: .top) {
                expandedRow()
                    .modifier(FloatingInk(active: floats))
                    .allowsHitTesting(panelOpen && panelPresence > 0.92)
                    .accessibilityHidden(!panelOpen)
            }
            // Keep the sleeve and waveform above the player's transparent metadata
            // slots so those slots cannot intercept their mouse clicks. The pair still
            // uses the shell's live frame, preserving its path through every transition.
            .overlay(alignment: .top) {
                musicMarks.modifier(FloatingInk(active: floats))
            }
            // Mask everything with the shell's own shape: content is revealed as the
            // shell grows and swallowed as it shrinks. Without this, SwiftUI lays the
            // incoming content out at its FINAL size immediately and fades it in over
            // the wallpaper while the shell is still mid-morph.
            .clipShape(
                IslandSurface(
                    bottomRadius: geometry.cornerRadius, shoulder: geometry.shoulder,
                    floats: floats))
            // The whole shell is the drop target, whatever it is showing. Idle it is exactly
            // the physical cutout, so "drag a file to the notch" is literal; the drag only
            // reaches DI where the island has pixels, and passes over the transparent rest
            // of the window to whatever is underneath.
            .onDrop(of: [.fileURL], isTargeted: $trayDropTargeted, perform: acceptTrayDrop)
            // Keep the window's hit region in step with the shape, so the rest of the
            // 620×240 window stays click-through.
            .offset(x: geometry.offsetX, y: geometry.offsetY)
            // One geometry key, one spring transaction: size, position, corners and
            // child layout inherit the same velocity and settle on the same frame.
            .animation(shellAnimation, value: geometry)
            .onChange(of: hitSize) { old, size in
                updateHitBox(
                    to: size, top: hitTop, strip: hitStrip, offsetX: islandOffsetX, from: old)
            }
            .onAppear {
                hitBoxShrinkTask?.cancel()
                hitBoxShrinkTask = nil
                hitBox.size = hitSize
                hitBox.top = hitTop
                hitBox.stripHeight = hitStrip
                hitBox.offsetX = islandOffsetX
            }
            islandDock
                .offset(x: geometry.offsetX, y: geometry.offsetY)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .onChange(of: interactions.generation) { _, _ in
            switch interactions.intent {
            case .expand:
                // The swipe-down twin of the fold-away swipe: a dismissed island comes
                // back as the compact resident island first; another swipe down from
                // there opens the player. It returns straight into the wings on
                // `recallAnimation` — no name is announced (Lain, 2026-09-26).
                if state.musicIslandDismissed {
                    state.restoreMusicIsland()
                } else {
                    setPanel(open: true)
                }
            case .collapse: setPanel(open: false)
            case .dismiss: state.dismissMusicIsland()
            case .toggle: togglePanel()
            case .nextTrack, .previousTrack:
                // A swipe is a static-island gesture. While the expanded player is up it
                // would sit under a real cursor racing the transport buttons, so it only
                // speaks to the compact resident island — and not to an island that has
                // been folded away on purpose.
                guard state.musicActive, !panelOpen, !state.musicIslandDismissed
                else { return }
                state.mediaCommand(
                    interactions.intent == .nextTrack ? .nextTrack : .previousTrack)
            }
        }
        .onChange(of: state.announcingTrack) { wasAnnouncing, announcing in
            updateAnnouncementContent(
                wasAnnouncing: wasAnnouncing, announcing: announcing)
        }
        .onChange(of: state.focusAnnouncement) { previous, announcement in
            FocusDiagnostics.record(
                "notch view-observed status=\(announcement?.status ?? "nil") symbol=\(announcement?.symbol ?? "nil") geometry=\(Int(shapeSize.width))x\(Int(shapeSize.height))")
            updateFocusContent(previous: previous, announcement: announcement)
            guard announcement != nil, panelOpen else { return }
            setPanel(open: false)
        }
        .onChange(of: trackID) { oldID, newID in
            guard !oldID.isEmpty, !newID.isEmpty, state.musicActive else {
                syncArtwork(
                    small: state.nowPlaying.coverSmall,
                    large: state.nowPlaying.coverLarge)
                return
            }
            beginTrackFlip()
        }
        .onChange(of: artworkID) { _, _ in
            receiveArtwork(
                small: state.nowPlaying.coverSmall,
                large: state.nowPlaying.coverLarge)
        }
        .onChange(of: trayDropTargeted) { _, _ in
            syncTrayDropHover()
        }
        .onChange(of: interactions.fileDragNearNotch) { _, _ in
            syncTrayDropHover()
        }
        .onChange(of: dockTab) { _, tab in
            // The output list belongs to the player page; the other pages must not inherit
            // its height.
            if tab != .home { closeDevicePicker() }
            interactions.showsControlPage = panelOpen && tab == .grid
        }
        .onChange(of: panelOpen) { _, open in
            interactions.showsControlPage = open && dockTab == .grid
        }
        .onChange(of: dockTabs.count) { _, _ in
            // Music arriving under an open tray, or the first file landing under an open
            // player, brings a tab; the last file leaving takes one away. The dock's hit
            // region has to follow, or empty pixels would keep eating clicks.
            guard panelOpen else { return }
            if showsDock {
                publishDockHitBox()
            } else {
                clearDockHitBox()
            }
        }
        .onChange(of: hudReading) { previous, reading in
            updateHUDContent(previous: previous, reading: reading)
        }
        .onChange(of: state.musicActive) { _, active in
            guard !active else { return }
            state.setMusicPlayer(open: false, island: playerIsland)
            if panelOpen && dockTab != .home {
                // The tray and the control page are not the music's. They stay open; only
                // the player's tab goes from the dock.
                closeDevicePicker()
                if showsDock { publishDockHitBox() } else { clearDockHitBox() }
            } else if panelOpen {
                clearDockHitBox()
                // Fold home through the ordinary close, never by tearing the panel down in
                // place. The open panel is glass, and glass may only leave while the black
                // wall over it is opaque: setting the flags here dropped it in one frame —
                // the smoked panel turned into a black slab when the player quit.
                setPanel(open: false)
            } else {
                // Already closed, or folding home — a player put away after the paused grace
                // runs this mid-fold, and resetting `closingPanel` then took its glass away
                // halfway home. Leave that close to its own settle; only keep the shared
                // router honest, as this branch always has.
                clearDockHitBox()
                interactions.panelIsOpen = false
                interactions.stopWatchingForOutsideClick()
                closeDevicePicker()
            }
            // The dim is left alone: a player put away after the grace is still folding
            // home with its sleeve on screen, and lighting it up now would flash it.
            // `coverDimmed` already clears it the moment music comes back.
            artworkDimmingTask?.cancel()
            artworkDimmingTask = nil
            artworkFlipTask?.cancel()
            artworkFlipTask = nil
            artworkFlipInProgress = false
            artworkPassedEdge = false
            queuedTrackFlip = false
            announceContentReleaseTask?.cancel()
            announceContentReleaseTask = nil
            retainsAnnounceContent = false
            announcePresence = 0
            hasDisplayedCover = false
            displayedCoverSmall = nil
            displayedCoverLarge = nil
            pendingCoverSmall = nil
            pendingCoverLarge = nil
            artworkFlipAngle = 0
        }
        .onAppear {
            // Every show rebuilds this view with its player closed, so a panel that was
            // out when the window went away must not keep paused music on the island.
            state.setMusicPlayer(open: panelOpen, island: playerIsland)
            updateArtworkDimming(isPlaying: state.nowPlaying.isPlaying)
            retainsAnnounceContent = state.announcingTrack
            announcePresence = state.announcingTrack ? 1 : 0
            retainedFocusAnnouncement = state.focusAnnouncement
            focusPresence = state.focusAnnouncement == nil ? 0 : 1
            syncArtwork(
                small: state.nowPlaying.coverSmall,
                large: state.nowPlaying.coverLarge)
        }
        .onChange(of: state.nowPlaying.isPlaying) { _, playing in
            updateArtworkDimming(isPlaying: playing)
        }
        .onChange(of: state.nowPlaying.bundleID) { _, _ in
            updateArtworkDimming(isPlaying: state.nowPlaying.isPlaying)
        }
        .task {
            if !trayDemoFiles.isEmpty {
                await runTrayDemo()
                return
            }
            // Holds the player open for as long as the harness runs. Not tied to the
            // hover loop: `--music-demo --hold-open` is how a skip arriving at an ALREADY
            // open player is watched, which is a state neither harness reached on its own.
            if CommandLine.arguments.contains("--hold-open"), RenderMode.active {
                try? await Task.sleep(nanoseconds: 700_000_000)
                // The synthetic track can still be arriving at 0.7s; opening before it is
                // live either did nothing or, with `--with-tray`, opened the tray instead.
                for _ in 0..<30 where !state.musicActive {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard !Task.isCancelled else { return }
                setPanel(open: true)
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                }
                return
            }
            guard automatesHover else { return }
            var interruptNextReturn = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 900_000_000)
                guard !Task.isCancelled else { return }
                setPanel(open: true)

                try? await Task.sleep(nanoseconds: 1_250_000_000)
                guard !Task.isCancelled else { return }
                setPanel(open: false)

                if interruptNextReturn {
                    // Every other cycle reverses halfway home. This is the case that
                    // exposes mismatched springs or an eagerly removed content tree:
                    // either failure snaps instead of inheriting the current velocity.
                    try? await Task.sleep(nanoseconds: 170_000_000)
                    guard !Task.isCancelled else { return }
                    setPanel(open: true)
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    guard !Task.isCancelled else { return }
                    setPanel(open: false)
                }
                interruptNextReturn.toggle()

                try? await Task.sleep(nanoseconds: 1_150_000_000)
                closingPanel = false
            }
        }
    }

    // MARK: - stage content

    @ViewBuilder private var residentContent: some View {
        ZStack {
            baseResidentContent
                .modifier(ResidentPresence(hoverPresence: max(focusPresence, hudPresence)))
            if let announcement = retainedFocusAnnouncement {
                focusContent(announcement)
            } else if let reading = retainedHUD {
                hudContent(reading)
            }
        }
    }

    @ViewBuilder private var baseResidentContent: some View {
        switch baseResidentStage {
        case .idle:
            EmptyView()

        case .expanded:
            EmptyView()

        case .greeting:
            wings(
                height: greetingHeight,
                padding: state.greetingSubtitle == nil ? 18 : 20
            ) {
                appMark
            } right: {
                if let subtitle = state.greetingSubtitle {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(state.greetingTitle)
                            .font(Font(Self.greetingTitleWithSubtitleFont))
                            .foregroundStyle(.white)
                            .kerning(0.7)
                        Text(subtitle)
                            .font(Font(Self.greetingSubtitleFont))
                            .foregroundStyle(.white.opacity(0.58))
                            .kerning(2.4)
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    Text(state.greetingTitle)
                        .font(Font(Self.greetingFont))
                        .foregroundStyle(.white)
                        .kerning(1)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .contentShape(Rectangle())
            .help(
                state.greetingSubtitle.map { "\(state.greetingTitle) \($0)" }
                    ?? state.greetingTitle)

        case .updateAnnouncement:
            updateAnnouncementSection

        case .focus, .hud:
            EmptyView()

        case .music, .musicAnnounce:
            // Keep one view tree across compact and announcement states. Replacing the
            // whole row here made the cover, waveform and black shell look like three
            // separate animations, and briefly doubled the compositing work.
            //
            // The sleeve and the bars are not drawn here any more: `musicMarks` draws them
            // once for the wings and the open player alike. Their slots stay in this
            // layout, so the wing is measured exactly as it was.
            wings {
                Color.clear
                    .frame(width: wingCoverSize, height: wingCoverSize)
            } right: {
                // A ZStack, not an HStack, and the difference is the whole point. In a row
                // the bars are a SIBLING of the title, so the moment a new track inserts
                // the title the bars' offset inside that row jumps from 0 to ~160pt — and
                // SwiftUI animates it. Their real trajectory was therefore the island's
                // motion PLUS a slide of their own: they set off from where the title now
                // is, drew straight through its letters, and only caught up with the
                // island's edge about 150ms after the island had stopped. Trailing-aligned
                // here, the bars are simply the last thing in the wing whether or not a
                // title exists, so their position depends on the island's edge and nothing
                // else. It also settles an older bug for free: a CJK title measures
                // narrower with NSString than SwiftUI draws it, and in a row that overflow
                // used to squeeze the bars out — here nothing can take their space.
                ZStack(alignment: .trailing) {
                    // The slot is always in the layout; only its CONTENT comes and goes.
                    // Otherwise inserting the title changes this container's width, a
                    // trailing-aligned container's LEADING edge jumps by that amount, and
                    // everything inside gets one more animated slide on top of the
                    // island's — which is how the title's own tail was still crossing the
                    // bars for the first frames of the announcement.
                    Color.clear
                        .frame(
                            width: announceTitleWidth + waveformSlotWidth + titleToBars,
                            height: 1)
                    // The title's slot. The title itself is `announceTitle`, drawn against
                    // the shell's live edge rather than inside this layout.
                    Color.clear
                        .frame(
                            width: wingBars.span,
                            height: wingBars.maxHeight)
                }
            }
        }
    }

    /// Focus content is independent of the current shell stage. Keeping this snapshot
    /// mounted after AppState clears the event is what lets it follow the shell all the
    /// way home, exactly like the retained title in the mature track-change path.
    private func focusContent(_ announcement: AppState.FocusAnnouncement) -> some View {
        let progress = CGFloat(min(1.05, max(0, focusPresence)))
        let visibleWing = 42 * progress
        return HStack(spacing: 0) {
            Image(systemName: announcement.symbol)
                .font(.system(size: 16, weight: .medium))
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(focusTint)
                .shadow(color: focusGlow, radius: 2.5)
                .frame(width: 22, height: 22)
                .padding(.leading, 10 * progress)
                .frame(width: visibleWing, alignment: .leading)
                .modifier(
                    AnnouncePresence(
                        presence: focusPresence, anchor: .leading))
            Color.clear.frame(width: middleWidth(for: .focus))
            Text(announcement.status)
                .font(.system(size: 11.5, weight: .medium, design: .rounded))
                .foregroundStyle(focusTint)
                .shadow(color: focusGlow, radius: 2.5)
                .lineLimit(1)
                .fixedSize()
                .padding(.trailing, 10 * progress)
                .frame(width: visibleWing, alignment: .trailing)
                .modifier(
                    AnnouncePresence(
                        presence: focusPresence, anchor: .trailing))
        }
        .frame(width: middleWidth(for: .focus) + visibleWing * 2, height: notchHeight)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(announcement.modeName ?? "专注模式")已\(announcement.status == "On" ? "开启" : "关闭")")
    }

    /// A level for this display, laid out the way focus is: the glyph in one wing, the
    /// level in the other, riding the same presence home.
    private func hudContent(_ reading: IslandHUD.Reading) -> some View {
        let progress = CGFloat(min(1.05, max(0, hudPresence)))
        let visibleWing = 42 * progress
        return HStack(spacing: 0) {
            Image(systemName: reading.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .padding(.leading, 10 * progress)
                .frame(width: visibleWing, alignment: .leading)
                .modifier(AnnouncePresence(presence: hudPresence, anchor: .leading))
            Color.clear.frame(width: middleWidth(for: .hud))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22))
                Capsule().fill(.white)
                    .frame(width: max(4, 24 * CGFloat(reading.level)))
                    .animation(.easeOut(duration: 0.12), value: reading.level)
            }
            .frame(width: 24, height: 4)
            .padding(.trailing, 10 * progress)
            .frame(width: visibleWing, alignment: .trailing)
            .modifier(AnnouncePresence(presence: hudPresence, anchor: .trailing))
        }
        .frame(width: middleWidth(for: .hud) + visibleWing * 2, height: notchHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("亮度 \(Int((reading.level * 100).rounded()))%")
    }

    @ViewBuilder private var updateAnnouncementSection: some View {
        if let announcement = state.updateAnnouncement {
            HStack(alignment: .top, spacing: 14) {
                appMark
                VStack(alignment: .leading, spacing: 5) {
                    Text(announcement.title)
                        .font(Font(Self.updateAnnouncementTitleFont))
                        .foregroundStyle(.white)
                        .kerning(0.35)
                        .lineLimit(1)
                    Text("更新内容：")
                        .font(Font(Self.updateAnnouncementLabelFont))
                        .foregroundStyle(.white.opacity(0.46))
                    ScrollView(.vertical, showsIndicators: false) {
                        Text(announcement.notes)
                            .font(Font(Self.updateAnnouncementNotesFont))
                            .foregroundStyle(.white.opacity(0.72))
                            .lineSpacing(1)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(height: updateAnnouncementNotesViewportHeight, alignment: .top)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 24)
            .padding(.top, announcementTop + 16)
            .padding(.bottom, 20)
            .frame(
                width: updateAnnouncementPanelWidth,
                height: updateAnnouncementHeight,
                alignment: .top)
            .contentShape(Rectangle())
            .help(announcement.notes)
        }
    }

    /// The open panel's page stays mounted through the whole open/close transition so its
    /// content grows and retracts with the same shell instead of being replaced
    /// mid-animation. Switching pages while open is a crossfade inside that shell.
    private func expandedRow() -> some View {
        ZStack(alignment: .top) {
            if dockTab == .tray {
                FileTrayPanel(
                    tray: tray,
                    dropTargeted: fileDragHovering,
                    topInset: floats ? FloatingIsland.trayTopInset : notchHeight + 8,
                    dropHint: floats ? "把文件拖到屏幕顶部暂存" : "把文件拖到刘海暂存",
                    onDragOutBegan: { trayDraggingOut = true },
                    onDragOutEnded: { trayDraggingOut = false })
                    .modifier(TrayPagePresence(presence: panelPresence))
                    .transition(Self.pageTransition(for: .tray))
            } else if dockTab == .grid {
                ControlPagePanel(topInset: controlPageTop, active: panelOpen)
                    .modifier(TrayPagePresence(presence: panelPresence))
                    .transition(Self.pageTransition(for: .grid))
            } else {
                musicSection
                    .fixedSize()
                    .modifier(
                        ExpandedPresence(
                            presence: panelPresence,
                            collapsedScaleX: panelCollapsedScale.x,
                            collapsedScaleY: panelCollapsedScale.y))
                    .transition(Self.pageTransition(for: .home))
            }
        }
    }

    /// Where the player page starts from on each axis: the cutout's own size against the
    /// open panel's. Read by the page and by each of its rows, which must agree exactly.
    private var panelCollapsedScale: (x: Double, y: Double) {
        (
            Double(notchWidth / max(expandedShapeSize.width, 1)),
            Double(notchHeight / max(expandedShapeSize.height, 1))
        )
    }

    private func proportionalRow<Row: View>(_ row: Row) -> some View {
        row.modifier(
            PanelRowProportion(
                presence: panelPresence,
                collapsedScaleX: panelCollapsedScale.x,
                collapsedScaleY: panelCollapsedScale.y))
    }

    /// Each page keeps its side: the tray lives to the right of the player and the control
    /// page to the right of both, as their tabs do in the dock, so a switch slides a few
    /// points toward where the other page is while the two crossfade inside the one shell.
    private static func pageTransition(for tab: IslandDock.Tab) -> AnyTransition {
        let shift: CGFloat
        switch tab {
        case .home: shift = -14
        case .tray: shift = 14
        case .grid: shift = 20
        }
        return .opacity.combined(with: .offset(x: shift))
    }

    /// Hangs a fixed gap below the panel and rides the same open/close number the panel
    /// does, so it arrives and leaves as part of one gesture rather than as a second
    /// animation. It stays mounted while closed at zero presence — the same reason the
    /// panel does: removing it on the first frame leaves nothing to travel home.
    @ViewBuilder private var islandDock: some View {
        if showsDock {
            mountedIslandDock
        }
    }

    private var mountedIslandDock: some View {
        let p = min(1, max(0, panelPresence))
        let ramp = min(1, max(0, (p - 0.32) / 0.5))
        return IslandDock(tabs: dockTabs, selection: $dockTab)
            .scaleEffect(0.82 + 0.18 * p, anchor: .top)
            .offset(y: -IslandDock.gap * (1 - p))
            .opacity(ramp * ramp * (3 - 2 * ramp))
            .padding(.top, IslandDock.gap)
            .allowsHitTesting(panelOpen && panelPresence > 0.92)
            .accessibilityHidden(!panelOpen)
    }

    /// A three-level player matching the supplied reference. Its metadata starts just below
    /// the physical cutout and can therefore use the whole row; progress spans the middle,
    /// and transport owns a quiet row at the bottom.
    ///
    /// The reference weights those rows very differently from the first pass: the track name
    /// is the loudest thing on the panel, the sleeve sits a little tighter to the wall, and
    /// the transport row is given real glyph sizes rather than the compact ones it inherited
    /// from the mini island.
    private var musicSection: some View {
        return VStack(spacing: 0) {
            proportionalRow(HStack(alignment: .top, spacing: expandedMetadataGap) {
                // The sleeve's slot, not the sleeve: `musicMarks` brings the very sleeve
                // from the wing to this spot, and carries its button with it. Nothing
                // here may be a click target — a fully transparent button is not a
                // dependable one inside this non-activating panel, which is exactly why
                // the press stayed with the pixels.
                Color.clear
                    .frame(width: expandedCoverSize, height: expandedCoverSize)

                VStack(alignment: .leading, spacing: 2) {
                    // No truncation mode: a name with nowhere left to go is let out of the
                    // slot at its full width and cut by it, so the fade below has real
                    // glyphs to dissolve rather than an ellipsis to hide.
                    Text(state.nowPlaying.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(HUD.ink)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentTransition(.opacity)
                        .animation(
                            .easeInOut(duration: 0.32), value: state.nowPlaying.title)

                    Text(state.nowPlaying.artist.isEmpty
                            ? state.nowPlayingSourceName : state.nowPlaying.artist)
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            .white.opacity(floatsOnGlass ? IslandGlass.Floating.secondaryInk : 0.5))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentTransition(.opacity)
                        .animation(
                            .easeInOut(duration: 0.32).delay(0.04),
                            value: state.nowPlaying.artist)
                }
                // Only the text has to clear the cutout: it starts one point below the
                // bezel, while the sleeve beside it is already past the notch's edge.
                .padding(.top, expandedCoverRise + 1)
                // A fixed slot, not a flexible one: the names inside it are allowed to be
                // wider than the row, and a flexible frame would answer that by handing the
                // row their full width — which pushes the bars off the panel.
                .frame(width: metadataSlotWidth, alignment: .leading)
                .clipped()
                .mask(metadataFade)

                Color.clear
                    .frame(
                        width: MusicMarks.panelBars.span,
                        height: MusicMarks.panelBars.maxHeight)
                    .frame(height: expandedCoverSize)
            }
            .padding(.leading, Self.expandedMetadataLeading)
            .padding(.trailing, Self.expandedMetadataTrailing)
            .frame(height: expandedCoverSize)
            .allowsHitTesting(false))

            // The reference aligns the elapsed time with the sleeve's own left edge, so
            // this row takes the metadata row's leading inset rather than one of its own.
            proportionalRow(
                MusicProgressRow(
                    np: state.nowPlaying, canSeek: state.canControlNowPlaying,
                    ink: floatsOnGlass ? IslandGlass.Floating.secondaryInk : 0.52
                ) {
                    state.seekMusic(to: $0)
                })
                .padding(.horizontal, 14)
                // The progress bar centred 94pt down on the notch panel, as Droppy's is.
                .padding(.top, floats ? 21 : 17)

            // On the notch panel the transport row sits where Droppy's does, its glyphs
            // centred 133pt down, with the panel's extra 9pt under it. The floating card
            // keeps its own spacing.
            proportionalRow(transport)
                .padding(.horizontal, 14)
                .padding(.top, floats ? 13 : 18)
                .padding(.bottom, floats ? 10 : 22)

            if devicePickerOpen || devicePickerClosing {
                proportionalRow(outputPicker)
            }
        }
        // The sleeve sits in the leading wing, BESIDE the cutout rather than under it, so
        // the row is allowed to start above the bezel's lower edge — which is the only
        // reason a 48pt sleeve fits a 160pt panel at all.
        .padding(.top, expandedMetadataTop)
        .frame(width: expandedShapeSize.width)
    }

    /// How far the metadata row climbs past the cutout's lower edge, and the sleeve it
    /// buys room for.
    /// Droppy's sleeve is 51.5pt, its top edge 14pt above the cutout's lower edge; DI's
    /// first cut was 48 and 12. The floating card (D-083) keeps the 48 it was laid out with.
    private var expandedCoverRise: CGFloat { floats ? 12 : 14 }
    private var expandedCoverSize: CGFloat { floats ? 48 : 52 }
    /// The metadata row's insets from the panel's walls, and the gaps inside it.
    private static let expandedMetadataLeading: CGFloat = 17
    private static let expandedMetadataTrailing: CGFloat = 21
    /// Sleeve to title. 14 on the notch panel puts the title 83pt in from the wall, where
    /// Droppy's is, with the larger sleeve.
    private var expandedMetadataGap: CGFloat { floats ? 16 : 14 }
    /// How much of the name's slot the dissolve takes — about one glyph of the 15pt title.
    /// Longer than this and the tail of every long name reads as dimmed rather than cut.
    private static let metadataFadeWidth: CGFloat = 16

    /// What the metadata row has left for the track name once the sleeve, the bars and the
    /// gaps have taken their share.
    private var metadataSlotWidth: CGFloat {
        max(
            60,
            expandedShapeSize.width
                - Self.expandedMetadataLeading
                - expandedCoverSize
                - expandedMetadataGap
                - MusicMarks.panelBars.span
                - expandedMetadataGap
                - Self.expandedMetadataTrailing)
    }

    /// The player's name never scrolls, so it dissolves at its tail alone — the same
    /// `TextDissolve` the announcement's crawl uses, so both surfaces end a name the same
    /// way. A name that fits never reaches the band and is not touched.
    private var metadataFade: LinearGradient {
        TextDissolve.mask(width: metadataSlotWidth, trailing: Self.metadataFadeWidth)
    }
    /// The sleeve in the compact wing, and the wing's inset from the shell's ends. A
    /// floating island takes the smaller pair of Lain's reference.
    private var wingCoverSize: CGFloat { floats ? floating.coverSize : 24 }
    private var wingPadding: CGFloat { floats ? floating.inset : 14 }
    /// The bars' inset from the trailing end: the same as the sleeve's from the leading one.
    private var barsInset: CGFloat { wingPadding }
    /// The wing's bars, scaled with the rest of a floating island.
    private var wingBars: MusicMarks.Bars {
        guard floats else { return MusicMarks.wingBars }
        return MusicMarks.Bars(
            width: floating.barWidth, spacing: floating.barSpacing,
            maxHeight: floating.barMaxHeight)
    }

    /// The metadata row's top edge inside the open panel.
    private var expandedMetadataTop: CGFloat {
        max(8, playerTop - expandedCoverRise)
    }

    /// The sleeve and the bars, drawn once for every music state.
    ///
    /// They are the two things the wings and the open player both show, and the player
    /// used to redraw its own copies: opening the island faded the small sleeve out where
    /// it stood while a second, squashed sleeve grew out from under the cutout — two
    /// objects trading places, where a skip moves one. Now the pair is laid against the
    /// shell's live frame and carried from its wing spot to its player spot by the
    /// panel's own presence, so it rides the shell's spring, bloom included, and is the
    /// same sleeve at both ends of the gesture.
    ///
    /// Shown only where the wings would have shown them, so every compact path — first
    /// playback, a skip and its return — keeps exactly its old geometry. But mounted even
    /// while it has nothing to show. A pair inserted in the transaction that
    /// opens the island for the first song has no earlier frame to animate from, so it was
    /// drawn where it would end up: the bars stood still while the island grew past them.
    /// Kept in the tree at the cutout's own size, hidden, it rides the opening from its
    /// first frame like everything else the island carries.
    private var musicMarks: some View {
            MusicMarks(
                presence: panelPresence,
                playerPage: dockTab == .home ? 1 : 0,
                focusPresence: max(focusPresence, hudPresence),
                notchHeight: notchHeight,
                panelMetadataTop: expandedMetadataTop,
                wingInset: wingPadding,
                wingBarMetrics: wingBars,
                panelLeading: Self.expandedMetadataLeading,
                panelTrailing: Self.expandedMetadataTrailing,
                wingCoverSize: wingCoverSize,
                panelCoverSize: expandedCoverSize,
                coverSmall: presentedCoverSmall,
                coverLarge: presentedCoverLarge,
                dimmed: coverDimmed,
                flipAngle: artworkFlipAngle,
                hovering: artworkHovering && panelOpen,
                playing: state.nowPlaying.isPlaying,
                tint: Color(nsColor: state.nowPlaying.waveTint),
                // The sleeve answers clicks only where it used to: in the open player,
                // once it has arrived. In a wing it is scenery, and the island's own top
                // strip owns those clicks.
                interactive: showsMusicMarks && panelOpen && panelPresence > 0.92
                    && dockTab == .home,
                shown: showsMusicMarks,
                label: "前往 \(state.nowPlayingSourceName)",
                onActivate: { state.activateNowPlayingApp() },
                onHover: { hovering in
                    // An explicit transaction, not `.animation(_:value:)`: this sleeve
                    // travels with the island, and an implicit animation landing in the
                    // same update as the shell would take over its frame.
                    withAnimation(.easeOut(duration: 0.16)) { artworkHovering = hovering }
                },
                // The bars are the song's own picture, so they are the way into the
                // full-screen lyric stage (D-086) — on the same terms as the sleeve.
                barsInteractive: showsMusicMarks && panelOpen && panelPresence > 0.92
                    && dockTab == .home,
                barsHovering: barsHovering && panelOpen,
                barsLabel: "全屏歌词",
                onBarsActivate: { openLyricStage() },
                onBarsHover: { hovering in
                    if hovering, let handle = DIAppEnvironment.openDiagnosticLog("stage") {
                        handle.write("bars hover\n".data(using: .utf8) ?? Data())
                        try? handle.close()
                    }
                    withAnimation(.easeOut(duration: 0.16)) { barsHovering = hovering }
                })
    }

    /// Puts the player away and opens the stage on this island's display. The stage waits
    /// for the panel to finish dispatching its click, as the sleeve does for its app.
    private func openLyricStage() {
        barsHovering = false
        // Capture the settled waveform's screen position before the panel folds away;
        // accessibility activation need not leave the pointer anywhere near the bars.
        let source = NSScreen.screens.first(where: { $0.displayID == displayID }).map { screen in
            NSPoint(
                x: screen.frame.midX + islandOffsetX + expandedShapeSize.width / 2
                    - Self.expandedMetadataTrailing - MusicMarks.panelBars.span / 2,
                y: screen.frame.maxY - hitTop - expandedMetadataTop - expandedCoverSize / 2)
        }
        setPanel(open: false)
        let appState = state
        let display = displayID
        if let handle = DIAppEnvironment.openDiagnosticLog("stage") {
            handle.write("ripple tapped\n".data(using: .utf8) ?? Data())
            try? handle.close()
        }
        Task { @MainActor in
            LyricStage.shared.open(state: appState, displayID: display, sourcePoint: source)
        }
    }

    /// The announced track name, beside the bars, laid against the shell's live trailing
    /// edge the way the bars are.
    ///
    /// It used to sit in the wing layout. That layout is built at the size the island is
    /// heading for and centred in it, and a title inserted in the same transaction that
    /// starts the island opening has no earlier frame to animate from — so it was drawn at
    /// its final place from the first frame, and the opening island wiped across it: the
    /// name came out cut ("Who", then "Who Kno"), the bars, which do ride the edge, crossed
    /// its last letters, and it drifted sideways as the island settled. Lain's recording of
    /// 2026-09-26: 这个歌名出来的这个动画没设计好. Hung off the shell's frame, the name keeps
    /// its distance from the bars on every frame, and `AnnouncePresence` grows it out of
    /// them as the wing opens — the same one-to-one ride it already took home.
    ///
    /// Like the sleeve and the bars it stays mounted between announcements, for the same
    /// reason: a first song opens the island in the same transaction that would insert
    /// it. Between announcements it holds no text, so a long name's marquee does not keep
    /// crawling behind a resting island.
    private var announceTitle: some View {
        Color.clear
            .overlay(alignment: .topTrailing) {
                MarqueeText(
                    text: announcesTitle ? state.nowPlaying.title : "", font: announceFont,
                    width: announceTitleWidth)
                    .modifier(AnnouncePresence(presence: announcePresence))
                    .frame(height: notchHeight)
                    .padding(.trailing, barsInset + waveformSlotWidth + titleToBars)
            }
            // The wing content it used to live in yields to a focus announcement, the
            // brightness HUD and the open player; so does it.
            .modifier(ResidentPresence(hoverPresence: max(focusPresence, hudPresence)))
            .modifier(ResidentPresence(hoverPresence: panelPresence))
            .opacity(showsAnnounceTitle ? 1 : 0)
            .accessibilityHidden(!showsAnnounceTitle)
            .allowsHitTesting(false)
    }

    private var announcesTitle: Bool {
        state.announcingTrack || retainsAnnounceContent
    }

    private var showsAnnounceTitle: Bool {
        guard state.musicActive, announcesTitle else { return false }
        switch baseResidentStage {
        case .music, .musicAnnounce: return true
        default: return false
        }
    }

    private var showsMusicMarks: Bool {
        guard state.musicActive else { return false }
        switch baseResidentStage {
        case .music, .musicAnnounce: return true
        // Something else holds the wings, but an open player still has its sleeve.
        default: return panelOpen
        }
    }

    // The output list's own metrics. `devicePickerHeight` is the single number the shell
    // and the content both grow by, so they can never disagree about where the panel ends.
    private static let devicePickerHandleBlock: CGFloat = 15
    private static let devicePickerRowHeight: CGFloat = 40
    private static let devicePickerRowSpacing: CGFloat = 2
    private static let devicePickerBottomPad: CGFloat = 12
    /// Past this the island would stop being an island. A longer list scrolls instead.
    private static let devicePickerMaxRows = 4

    private var devicePickerRowCount: Int {
        max(1, min(Self.devicePickerMaxRows, outputDevices.count))
    }

    private var devicePickerListHeight: CGFloat {
        let rows = CGFloat(devicePickerRowCount)
        return rows * Self.devicePickerRowHeight
            + (rows - 1) * Self.devicePickerRowSpacing
    }

    private var devicePickerHeight: CGFloat {
        guard devicePickerOpen else { return 0 }
        return Self.devicePickerHandleBlock
            + devicePickerListHeight
            + Self.devicePickerBottomPad
    }

    /// The routes, listed inside the island rather than in a popover floating beside it.
    /// The shell has already grown by exactly `devicePickerHeight`, so this content is
    /// revealed by the shell's own mask as it opens instead of fading in over it.
    private var outputPicker: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(.white.opacity(0.16))
                .frame(width: 74, height: 3)
                .padding(.vertical, 6)

            Group {
                if outputDevices.isEmpty {
                    Text("没有可用的输出设备")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .frame(
                            maxWidth: .infinity,
                            minHeight: Self.devicePickerRowHeight,
                            maxHeight: Self.devicePickerRowHeight,
                            alignment: .leading)
                        .padding(.horizontal, 12)
                } else {
                    ScrollView(
                        .vertical,
                        showsIndicators: outputDevices.count > Self.devicePickerMaxRows
                    ) {
                        VStack(spacing: Self.devicePickerRowSpacing) {
                            ForEach(outputDevices, id: \.id) { device in
                                AudioOutputRow(
                                    device: device,
                                    selected: currentOutputID == device.id
                                ) {
                                    selectOutput(device)
                                }
                            }
                        }
                    }
                    .frame(height: devicePickerListHeight)
                }
            }
            .padding(.horizontal, 10)
        }
        .padding(.bottom, Self.devicePickerBottomPad)
    }

    private func toggleDevicePicker() {
        setDevicePicker(open: !devicePickerOpen)
    }

    private func setDevicePicker(open: Bool) {
        guard devicePickerOpen != open else { return }
        devicePickerCloseTask?.cancel()
        devicePickerCloseTask = nil
        devicePickerSettleTask?.cancel()
        devicePickerSettleTask = nil
        devicePickerClosing = !open
        if open {
            // Snapshot the routes the way the old card did: a list that reshuffles
            // itself under the pointer is worse than one that is a second stale.
            outputDevices = AudioOutputDevices.available()
            currentOutputID = AudioOutputDevices.defaultDeviceID()
        }
        withAnimation(
            open ? devicePickerOpeningAnimation : devicePickerClosingAnimation
        ) {
            devicePickerOpen = open
        }
        guard !open else { return }
        devicePickerSettleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 520_000_000)
            guard !Task.isCancelled, !devicePickerOpen else { return }
            devicePickerClosing = false
            devicePickerSettleTask = nil
        }
    }

    private func selectOutput(_ device: AudioOutputDevices.Device) {
        guard AudioOutputDevices.select(device.id) else {
            NSSound.beep()
            return
        }
        withAnimation(.easeOut(duration: 0.14)) { currentOutputID = device.id }
        devicePickerCloseTask?.cancel()
        // Let the check land visibly before the list goes away, so the choice is
        // confirmed on screen rather than only in the system.
        devicePickerCloseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, devicePickerOpen else { return }
            setDevicePicker(open: false)
        }
    }

    /// The whole panel is leaving, so the list goes with it in the same transaction
    /// rather than running its own retraction inside a shell that is already shrinking.
    private func closeDevicePicker() {
        devicePickerCloseTask?.cancel()
        devicePickerCloseTask = nil
        devicePickerSettleTask?.cancel()
        devicePickerSettleTask = nil
        devicePickerClosing = false
        devicePickerOpen = false
    }

    /// Playback modes, transport and the Mac's real output-device picker. The panel is
    /// the one place with room for them, and an explicit gesture is what opens it.
    /// Five evenly divided slots, which is what puts play/pause on the panel's own
    /// centre line — an even count cannot. Repeat keeps the leading slot for Apple Music;
    /// 网易云, whose mode DI cannot read back but whose like it can, puts its heart there;
    /// any other player holds it empty, so the centre never moves.
    private var transport: some View {
        HStack(spacing: 0) {
            if state.supportsPlaybackModes {
                TransportButton(
                    symbol: state.repeatMode.symbol, size: 17, isToggle: true,
                    active: state.repeatMode.isOn
                ) {
                    state.cycleRepeat()
                }
                .frame(maxWidth: .infinity)
            } else if state.supportsNeteaseLike {
                NeteaseLikeButton(like: state.neteaseLike) {
                    state.toggleNeteaseLike()
                }
                .frame(maxWidth: .infinity)
            } else {
                Color.clear.frame(maxWidth: .infinity, minHeight: 34)
            }
            transportButton("backward.fill", size: 24) {
                state.mediaCommand(.previousTrack)
            }
            .frame(maxWidth: .infinity)
            transportButton(
                state.nowPlaying.isPlaying ? "pause.fill" : "play.fill", size: 27
            ) {
                state.mediaCommand(.togglePlayPause)
            }
            .frame(maxWidth: .infinity)
            .contentTransition(.symbolEffect(.replace))
            .animation(.easeInOut(duration: 0.2), value: state.nowPlaying.isPlaying)
            transportButton("forward.fill", size: 24) {
                state.mediaCommand(.nextTrack)
            }
            .frame(maxWidth: .infinity)
            AudioOutputToggle(isOpen: devicePickerOpen) { toggleDevicePicker() }
                .frame(maxWidth: .infinity)
        }
        .frame(height: 34)
    }

    /// Skip and play/pause only exist to reach the player on the island. When a video
    /// holds the media session they cannot, so they say so rather than steering it.
    private func transportButton(
        _ symbol: String, size: CGFloat, action: @escaping () -> Void
    ) -> some View {
        TransportButton(
            symbol: symbol, size: size, enabled: state.canControlNowPlaying,
            action: action)
    }

    /// The app's own icon, at wing size. It is a black tile with a grey grid and a white
    /// wordmark, so on the island's black it reads as the mark alone — which is the point.
    @ViewBuilder private var appMark: some View {
        if let icon = NSApp.applicationIconImage {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        } else {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(.white.opacity(0.9))
                .frame(width: 38, height: 38)
        }
    }

    /// Compact-island layout as three fixed zones: leading wing, the bezel's own width,
    /// trailing wing. A Spacer between them looks equivalent but is not — it lets wide
    /// trailing content run leftward beneath the opaque notch.
    /// `height` is only passed by the launch greeting, the one compact state taller than
    /// the cutout; everything else is exactly the notch's own height.
    private func wings<L: View, R: View>(
        height: CGFloat? = nil, padding: CGFloat? = nil,
        @ViewBuilder _ left: () -> L, @ViewBuilder right: () -> R
    ) -> some View {
        let w = residentWingWidths
        let middle = middleWidth(for: residentStage)
        let padding = padding ?? wingPadding
        return HStack(spacing: 0) {
            left()
                .padding(.leading, padding)
                .frame(width: w.left, alignment: .leading)
            Color.clear.frame(width: middle)
            right()
                .padding(.trailing, padding)
                .frame(width: w.right, alignment: .trailing)
        }
        .frame(width: middle + w.left + w.right, height: height ?? notchHeight)
    }

    private var focusTint: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.54, green: 0.49, blue: 0.84),
                Color(red: 0.38, green: 0.33, blue: 0.69),
            ],
            startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    private var focusGlow: Color {
        Color(red: 0.43, green: 0.37, blue: 0.76).opacity(0.34)
    }

    /// The paused sleeve, checked against playback itself as well. The flag is only set
    /// after SwiftUI reports the change, so a sleeve re-entering with resumed music would
    /// otherwise be laid out dark for its first frame and brighten as it leaves the notch.
    private var coverDimmed: Bool {
        artworkDimmed && !state.nowPlaying.isPlaying
    }

    private func updateArtworkDimming(isPlaying: Bool) {
        artworkDimmingTask?.cancel()
        artworkDimmingTask = nil

        if isPlaying {
            artworkDimmed = false
            return
        }

        guard state.nowPlaying.bundleID == "com.netease.163music" else {
            artworkDimmed = true
            return
        }

        artworkDimmingTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled,
                state.nowPlaying.bundleID == "com.netease.163music",
                !state.nowPlaying.isPlaying
            else { return }
            artworkDimmed = true
            artworkDimmingTask = nil
        }
    }

    private func updateAnnouncementContent(
        wasAnnouncing: Bool, announcing: Bool
    ) {
        announceContentReleaseTask?.cancel()
        announceContentReleaseTask = nil

        if announcing {
            retainsAnnounceContent = true
            withAnimation(shellAnimation) {
                announcePresence = 1
            }
            return
        }
        guard wasAnnouncing, retainsAnnounceContent else {
            retainsAnnounceContent = false
            announcePresence = 0
            return
        }
        withAnimation(shellAnimation) {
            announcePresence = 0
        }

        // The title is already uniformly invisible by the time this expires. Removing
        // its layout then cannot reveal a letter-by-letter clipping effect. It is kept
        // short because a marquee title holds a repeatForever animation for as long as
        // it is mounted, and there is no reason to run one behind a morphing island.
        announceContentReleaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.14)) {
                retainsAnnounceContent = false
            }
            announceContentReleaseTask = nil
        }
    }

    /// The same retention as focus: out on the opening spring, and the content stays
    /// mounted for the return so it goes home with the shell.
    private func updateHUDContent(previous: IslandHUD.Reading?, reading: IslandHUD.Reading?) {
        hudContentReleaseTask?.cancel()
        hudContentReleaseTask = nil
        if let reading {
            retainedHUD = reading
            guard hudPresence < 1 else { return }
            withAnimation(focusOpeningAnimation) { hudPresence = 1 }
            return
        }
        guard previous != nil, retainedHUD != nil else {
            retainedHUD = nil
            hudPresence = 0
            return
        }
        withAnimation(focusClosingAnimation) { hudPresence = 0 }
        hudContentReleaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled, hudReading == nil else { return }
            retainedHUD = nil
            hudContentReleaseTask = nil
        }
    }

    private func updateFocusContent(
        previous: AppState.FocusAnnouncement?,
        announcement: AppState.FocusAnnouncement?
    ) {
        focusContentReleaseTask?.cancel()
        focusContentReleaseTask = nil

        if let announcement {
            retainedFocusAnnouncement = announcement
            withAnimation(focusOpeningAnimation) {
                focusPresence = 1
            }
            return
        }

        guard previous != nil, retainedFocusAnnouncement != nil else {
            retainedFocusAnnouncement = nil
            focusPresence = 0
            return
        }

        withAnimation(focusClosingAnimation) {
            focusPresence = 0
        }
        focusContentReleaseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 420_000_000)
            guard !Task.isCancelled, state.focusAnnouncement == nil else { return }
            retainedFocusAnnouncement = nil
            focusContentReleaseTask = nil
        }
    }

    private func syncArtwork(small: NSImage?, large: NSImage?) {
        artworkFlipTask?.cancel()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            displayedCoverSmall = small
            displayedCoverLarge = large
            pendingCoverSmall = small
            pendingCoverLarge = large
            hasDisplayedCover = true
            artworkFlipAngle = 0
            artworkFlipInProgress = false
            artworkPassedEdge = false
            queuedTrackFlip = false
        }
        artworkFlipTask = nil
    }

    /// Artwork is independent from track identity in MediaRemote's incremental stream.
    /// A player may send it before the edge, during the opening half, much later, or not
    /// at all when adjacent songs share a sleeve. Feed the latest pixels into the one
    /// track-driven flip without turning an artwork refresh into a second transition.
    private func receiveArtwork(small: NSImage?, large: NSImage?) {
        pendingCoverSmall = small
        pendingCoverLarge = large
        guard artworkFlipInProgress else {
            syncArtwork(small: small, large: large)
            return
        }
        guard artworkPassedEdge else { return }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            displayedCoverSmall = small
            displayedCoverLarge = large
        }
    }

    private func beginTrackFlip() {
        pendingCoverSmall = state.nowPlaying.coverSmall
        pendingCoverLarge = state.nowPlaying.coverLarge
        let isNetease = state.nowPlaying.bundleID == "com.netease.163music"
        guard !artworkFlipInProgress else {
            queuedTrackFlip = true
            return
        }

        artworkFlipInProgress = true
        artworkPassedEdge = false
        queuedTrackFlip = false

        artworkFlipTask = Task { @MainActor in
            // MediaRemote normally publishes the new title just before its artwork.
            // Apple Music benefits from a tiny lead that lets its almost-simultaneous
            // artwork join the same turn. 网易云 reports the whole transition later and
            // in several steps, so another 70ms here only makes an already-late skip feel
            // slower: begin turning as soon as its new title reaches DI.
            if !isNetease {
                try? await Task.sleep(nanoseconds: 70_000_000)
            }
            guard !Task.isCancelled else { return }

            while !Task.isCancelled {
                artworkPassedEdge = false
                withAnimation(.easeIn(duration: 0.16)) {
                    artworkFlipAngle = 90
                }
                try? await Task.sleep(nanoseconds: 160_000_000)
                guard !Task.isCancelled else { return }

                // At 90° there are no visible pixels, so the face can change without a
                // crossfade. Re-entering from -90° preserves the direction of the turn.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    displayedCoverSmall = pendingCoverSmall
                    displayedCoverLarge = pendingCoverLarge
                    hasDisplayedCover = true
                    artworkFlipAngle = -90
                    artworkPassedEdge = true
                }
                // A full frame, not Task.yield(). The jump to -90 only reads as "carried
                // on turning" if SwiftUI commits it before the spring below retargets;
                // lose that race and the two coalesce into a single 90 -> 0 move, and the
                // card flaps back the way it came instead of turning through.
                try? await Task.sleep(nanoseconds: 17_000_000)
                guard !Task.isCancelled else { return }
                withAnimation(.spring(response: 0.34, dampingFraction: 0.72)) {
                    artworkFlipAngle = 0
                }
                // Leave the transition open long enough for a slightly late artwork
                // diff to join it. If more skips arrived, the next turn starts directly
                // from this settled face rather than cancelling the spring midway.
                try? await Task.sleep(nanoseconds: 320_000_000)
                guard !Task.isCancelled else { return }

                var finish = Transaction()
                finish.disablesAnimations = true
                withTransaction(finish) {
                    displayedCoverSmall = pendingCoverSmall
                    displayedCoverLarge = pendingCoverLarge
                    artworkFlipAngle = 0
                    artworkPassedEdge = false
                }
                guard queuedTrackFlip else { break }
                queuedTrackFlip = false
            }

            artworkFlipInProgress = false
            artworkPassedEdge = false
            artworkFlipTask = nil
        }
    }

    /// The window only forwards the mouse where the island actually is, so the hit region
    /// has to track what the user can SEE. Handing it the target size on the first frame
    /// meant that for the whole half-second of a collapse the still-visible wing was
    /// click-through: reaching for the island the moment a track announcement ended did
    /// nothing. Growing can apply at once — the shape is on its way there. Shrinking waits
    /// for the shell to arrive, and only for a same-height morph, so a wing over the menu
    /// bar can linger a moment but the tall expanded panel never does.
    private func updateHitBox(
        to size: CGSize, top: CGFloat, strip: CGFloat, offsetX: CGFloat, from old: CGSize
    ) {
        hitBoxShrinkTask?.cancel()
        hitBoxShrinkTask = nil

        let shrinking = size.width < old.width || size.height < old.height
        guard shrinking else {
            hitBox.size = size
            hitBox.top = top
            hitBox.stripHeight = strip
            hitBox.offsetX = offsetX
            return
        }
        // Same-height track morphs settle sooner. A tall expanded panel remains visibly
        // present for most of its 0.44s return, so keep that visible surface interactive
        // long enough for a re-entry to reverse the spring instead of passing through it.
        let delay: UInt64 = size.height < old.height ? 440_000_000 : 300_000_000
        hitBoxShrinkTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            hitBox.size = size
            hitBox.top = top
            hitBox.stripHeight = strip
            hitBox.offsetX = offsetX
            hitBoxShrinkTask = nil
        }
    }

    /// What the window hands to the island. On a notch that is simply the shape. A
    /// floating island that has gone home above the top edge has nothing on screen to
    /// click, and the empty strip under that edge must not take clicks from whatever app
    /// is there — so it keeps only a thin handle at the edge itself, and only while there
    /// is something to bring back out of it: the counterpart of clicking an idle notch.
    ///
    /// Since D-085 there is always something: an idle island opens the control page, so
    /// the handle stays — Lain chose that over keeping the edge clear (打开控制页).
    private var hitSize: CGSize {
        guard floats, stage == .idle else { return shapeSize }
        return CGSize(
            width: FloatingIsland.edgeHandleWidth, height: FloatingIsland.edgeHandleHeight)
    }

    private var hitTop: CGFloat {
        guard floats, stage != .idle else { return 0 }
        return FloatingIsland.gap
    }

    /// 0 keeps the window's own strip, the cutout's height. Over an open floating panel
    /// that would cover the top of the sleeve, whose click goes to the music app.
    private var hitStrip: CGFloat {
        floats && stage == .expanded ? expandedMetadataTop : 0
    }

}

// MARK: - shared animatable drivers

/// The announced title's whole life on one animatable number: 1 fully out, 0 gone.
///
/// The scale is the island's own return, one to one — at every instant the name is exactly
/// as wide as the room the island has opened for it. That is not a stylistic choice, it is
/// forced. The title lives in the trailing wing, which loses ~160pt on the way home, and the
/// physical notch stands immediately to its left: any name that shrinks slower than the wing
/// slides in behind the bezel and gets eaten glyph by glyph from the left. That is precisely
/// the 字往里收 look Lain rejected, and it is what the shipped 7% shrink produced — measured,
/// the whole name was behind the bezel before the fade had finished hiding it. Riding the
/// wing exactly keeps the name clear of the cutout for its entire visible life, at any title
/// width, and it is also the truest reading of "字跟着岛一起收缩消失".
///
/// The anchor is the trailing edge for the same reason: it is the one anchor that moves the
/// name AWAY from the bezel as it shrinks.
private struct AnnouncePresence: ViewModifier, Animatable {
    var presence: Double
    var anchor: UnitPoint = .trailing

    var animatableData: Double {
        get { presence }
        set { presence = newValue }
    }

    func body(content: Content) -> some View {
        // The spring rings past both ends. A little over 1 is a bloom as the name arrives
        // and is worth keeping; below 0 would turn the text inside out.
        let scale = min(1.05, max(0, presence))
        // Alpha is the wrong thing to hand to a spring — it has nowhere to overshoot to, so
        // ringing just clips. Held while the island is plainly moving, gone by two-thirds of
        // the way home, leaving the shell to close the last of the distance on its own.
        let ramp = min(1, max(0, (presence - 0.36) / 0.44))
        content
            .scaleEffect(scale, anchor: anchor)
            .opacity(ramp * ramp * (3 - 2 * ramp))
    }
}

/// The compact activity remains the same view while the expanded surface grows around it.
///
/// It yields early to the expanded controls, then returns during the last part of the
/// collapse. Keeping it mounted is what lets a mid-return reversal inherit its current
/// opacity and velocity instead of flashing between two newly constructed state trees.
private struct ResidentPresence: ViewModifier, Animatable {
    var hoverPresence: Double

    var animatableData: Double {
        get { hoverPresence }
        set { hoverPresence = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(1, max(0, hoverPresence))
        let handoff = min(1, max(0, p / 0.42))
        let smooth = handoff * handoff * (3 - 2 * handoff)
        content
            .scaleEffect(1 - 0.035 * smooth, anchor: .top)
            .opacity(1 - smooth)
    }
}

/// The expanded panel's whole life on one animatable number: 1 fully out, 0 back in the notch.
///
/// The panel used to be laid out at its final size from the very first frame and simply
/// faded in, so the shell's clip wiped across a stationary picture: the album sleeve spent
/// the opening as a vertical sliver being uncovered by the left edge, and the control row
/// popped into existence when the bottom edge finally reached it. It read as a window
/// opening OVER the content rather than as the island growing into it.
///
/// So the panel now carries the same scale the island does, independently on both axes.
/// The old uniform width-derived scale left the content much taller than the collapsing
/// surface and made the bottom row get chopped off. Matching width and height separately
/// keeps the panel inside the black surface for every frame of the morph.
private struct ExpandedPresence: ViewModifier, Animatable {
    var presence: Double
    var collapsedScaleX: Double
    var collapsedScaleY: Double

    /// The opening spring carries the shell a few points past open before it settles. The
    /// page follows it there — clamping at 1 left the controls parked while the black
    /// surface bloomed around them, which reads as a frame breathing around a picture.
    /// The cap only guards against a far looser spring someone might try later.
    static let bloomLimit = 1.08

    var animatableData: Double {
        get { presence }
        set { presence = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(1, max(0, presence))
        let reach = min(Self.bloomLimit, max(0, presence))
        // The shell leads. Keeping controls fully opaque below half size makes them read
        // as a tiny squashed interface even when they are geometrically inside the mask.
        // Fade them before that point, while the black surface continues all the way home;
        // this is the same "move one thing, fade the colliding things" handoff Apple
        // recommends for Live Activity layout changes.
        let ramp = min(1, max(0, (p - 0.26) / 0.44))
        content
            .scaleEffect(
                x: collapsedScaleX + (1 - collapsedScaleX) * reach,
                y: collapsedScaleY + (1 - collapsedScaleY) * reach,
                anchor: .top)
            .opacity(ramp * ramp * (3 - 2 * ramp))
    }
}

/// Gives one row of the player page back its own proportions.
///
/// `ExpandedPresence` has to scale the page on two axes: the surface grows 128pt taller
/// but only a few dozen points wider, and anything short of the vertical squash lets the
/// lower rows hang past the bottom edge while it is still arriving. On type, though, two
/// different scales are a distortion — halfway out, the title and the transport glyphs
/// were a fifth shorter than they were wide, which no Apple surface ever does to text.
///
/// Undoing the difference on the row's own vertical axis, about its own centre, splits
/// the two jobs: the page's scale still decides WHERE each row is, so rows spread down
/// with the shell and never cross its edge, while each row's glyphs zoom uniformly.
private struct PanelRowProportion: ViewModifier, Animatable {
    var presence: Double
    var collapsedScaleX: Double
    var collapsedScaleY: Double

    var animatableData: Double {
        get { presence }
        set { presence = newValue }
    }

    func body(content: Content) -> some View {
        let reach = min(ExpandedPresence.bloomLimit, max(0, presence))
        let x = collapsedScaleX + (1 - collapsedScaleX) * reach
        let y = collapsedScaleY + (1 - collapsedScaleY) * reach
        content.scaleEffect(x: 1, y: x / max(y, 0.01), anchor: .center)
    }
}

/// The music island's sleeve and bars — one of each, for the wings and the open player.
///
/// Laid against the shell's live frame: the sleeve from its leading corner, the bars from
/// its trailing one. The shell's spring therefore already moves both ends; `presence`
/// only adds the difference between a wing slot and a player slot, and because it is the
/// panel's own presence, on the panel's own spring, the two motions stay one.
///
/// Size changes are made inside fixed boxes and every move is an offset. Nothing whose
/// layout the shell is animating ever receives a per-frame layout change of its own —
/// that would cancel the shell's animation on it and snap it straight to its end.
private struct MusicMarks: View, Animatable {
    struct Bars {
        let width: CGFloat
        let spacing: CGFloat
        let maxHeight: CGFloat
        static let count = 6

        var span: CGFloat {
            CGFloat(Self.count) * width + CGFloat(Self.count - 1) * spacing
        }
    }

    /// The bars as the wing has always drawn them, and as the player does.
    static let wingBars = Bars(width: 2, spacing: 1.8, maxHeight: 14)
    static let panelBars = Bars(width: 3, spacing: 2.4, maxHeight: 15)
    /// How far the bars' click target reaches past them.
    static let barsTarget: CGFloat = 8

    /// 0 in the wings, 1 in the open player. Past 1 while the opening spring blooms.
    var presence: Double
    /// 1 while the open panel shows the player, 0 on the tray page, which has no sleeve.
    var playerPage: Double
    /// The focus announcement takes the wings from the pair as it does from the rest.
    var focusPresence: Double

    let notchHeight: CGFloat
    let panelMetadataTop: CGFloat
    let wingInset: CGFloat
    /// The bars as this island's wing draws them: `wingBars` on a notch, scaled with the
    /// rest of a floating island.
    let wingBarMetrics: Bars
    let panelLeading: CGFloat
    let panelTrailing: CGFloat
    let wingCoverSize: CGFloat
    let panelCoverSize: CGFloat
    let coverSmall: NSImage?
    let coverLarge: NSImage?
    let dimmed: Bool
    let flipAngle: Double
    let hovering: Bool
    let playing: Bool
    let tint: Color
    /// The sleeve takes clicks only in the settled player.
    let interactive: Bool
    /// Whether the pair is on screen at all. It stays mounted either way — see
    /// `NotchView.musicMarks` — and this only hides it.
    let shown: Bool
    let label: String
    let onActivate: () -> Void
    let onHover: (Bool) -> Void
    /// The bars open the lyric stage, only in the settled player.
    let barsInteractive: Bool
    let barsHovering: Bool
    let barsLabel: String
    let onBarsActivate: () -> Void
    let onBarsHover: (Bool) -> Void

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(presence, AnimatablePair(playerPage, focusPresence)) }
        set {
            presence = newValue.first
            playerPage = newValue.second.first
            focusPresence = newValue.second.second
        }
    }

    var body: some View {
        // Placement rides the bloom; the bars' own drawing metrics stop at the player's.
        let travel = CGFloat(max(0, presence))
        let shape = min(1, travel)
        let coverSize = mix(wingCoverSize, panelCoverSize, travel)
        let coverCorner = coverSize * 0.28
        let rowCentre = mix(notchHeight / 2, panelMetadataTop + panelCoverSize / 2, travel)
        let bars = Bars(
            width: mix(wingBarMetrics.width, Self.panelBars.width, shape),
            spacing: mix(wingBarMetrics.spacing, Self.panelBars.spacing, shape),
            maxHeight: mix(wingBarMetrics.maxHeight, Self.panelBars.maxHeight, shape))

        let open = min(1, max(0, presence))
        let page = min(1, max(0, playerPage))
        // Opened onto the tray, the pair has nowhere to go: it steps aside the way the
        // rest of the wing content does. Switched between pages while open, it leaves and
        // returns with the player page, sliding the same way that page does.
        let handoff = smoothstep(open / 0.42)
        let focus = smoothstep(min(1, max(0, focusPresence)) / 0.42)
        let visibility = (page + (1 - page) * (1 - handoff)) * (1 - focus)

        // Overlays on a clear fill, never stack children: the sleeve's 48pt box is taller
        // than a 32pt wing, and as a ZStack child it stretched the shell's own stack past
        // the shell, which then centred it and lifted everything 8pt out of the wing.
        Color.clear
            .overlay(alignment: .topLeading) {
                Button(action: onActivate) {
                    MiniCover(
                        // The wing's own bitmap at rest; the player's once it starts to grow.
                        image: presence < 0.02 ? coverSmall : coverLarge,
                        size: coverSize, dimmed: dimmed,
                        glyphSize: coverSize < (wingCoverSize + panelCoverSize) / 2
                            ? wingCoverSize : panelCoverSize)
                        .modifier(
                            CoverFlip(angle: flipAngle, cornerRadius: coverCorner))
                        .brightness(hovering ? 0.08 : 0)
                        .scaleEffect(hovering ? 1.035 : 1)
                }
                .buttonStyle(.plain)
                .contentShape(
                    RoundedRectangle(cornerRadius: coverCorner, style: .continuous))
                .onHover(perform: onHover)
                .help(label)
                .accessibilityLabel(label)
                .allowsHitTesting(interactive)
                .accessibilityHidden(!interactive)
                .frame(
                    width: panelCoverSize, height: panelCoverSize, alignment: .topLeading)
                .offset(
                    x: mix(wingInset, panelLeading, travel),
                    y: rowCentre - coverSize / 2)
            }
            .overlay(alignment: .topTrailing) {
                // The button's target reaches `barsTarget` past the bars on every side,
                // and the offset takes that back, so the bars sit exactly where they did.
                Button(action: onBarsActivate) {
                    MiniWaveform(
                        playing: playing, tint: tint, bars: Bars.count,
                        maxHeight: bars.maxHeight, width: bars.width, spacing: bars.spacing,
                        levels: shown ? .shared : .silent)
                        .frame(
                            width: Self.panelBars.span, height: Self.panelBars.maxHeight,
                            alignment: .trailing)
                        .brightness(barsHovering ? 0.12 : 0)
                        .scaleEffect(barsHovering ? 1.12 : 1, anchor: .trailing)
                        .padding(Self.barsTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover(perform: onBarsHover)
                .help(barsLabel)
                .accessibilityLabel(barsLabel)
                .allowsHitTesting(barsInteractive)
                .accessibilityHidden(!barsInteractive)
                .offset(
                    x: -mix(wingInset, panelTrailing, travel) + Self.barsTarget,
                    y: rowCentre - Self.panelBars.maxHeight / 2 - Self.barsTarget)
            }
            .offset(x: -14 * (1 - page) * open)
            .opacity(visibility)
            .opacity(shown ? 1 : 0)
            .accessibilityHidden(!shown)
    }

    /// The wing's value at 0, the player's at 1, and past it while the spring blooms.
    private func mix(_ wing: CGFloat, _ panel: CGFloat, _ t: CGFloat) -> CGFloat {
        wing + (panel - wing) * t
    }

    private func smoothstep(_ value: Double) -> Double {
        let t = min(1, max(0, value))
        return t * t * (3 - 2 * t)
    }
}

/// The tray page's share of the same open/close number: a fade only.
///
/// The page does not need the player's two-axis squash, and it must not be pinned at its
/// open size either — recorded frame by frame, a pinned page read as the shell's edge
/// wiping across a still picture on the way out and back. It is laid out against the
/// shell's live frame instead, so its geometry already grows and shrinks with the island;
/// this only keeps it invisible while the shell is still too small to hold it.
private struct TrayPagePresence: ViewModifier, Animatable {
    var presence: Double

    var animatableData: Double {
        get { presence }
        set { presence = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(1, max(0, presence))
        let ramp = min(1, max(0, (p - 0.34) / 0.46))
        content.opacity(ramp * ramp * (3 - 2 * ramp))
    }
}

/// A sleeve turning like a card rather than like a matrix.
///
/// Rotation on its own is geometrically correct and lifeless — the face gets thin and comes
/// back with no sense of mass. A real card turning away also loses a little size and takes
/// less light across its face. Both come off the same angle, so this stays one animation
/// instead of three racing chains.
private struct CoverFlip: ViewModifier, Animatable {
    var angle: Double
    /// The sleeve's own corner, so the shade covers the face and nothing around it.
    var cornerRadius: CGFloat

    var animatableData: Double {
        get { angle }
        set { angle = newValue }
    }

    func body(content: Content) -> some View {
        // 0 face-on, 1 edge-on — the whole shape of the turn on one number.
        let edgeOn = abs(sin(angle * .pi / 180))
        return content
            // The light is done with a black veil, not a brightness filter, and not with
            // alpha any more. Fading the sleeve used to be the shading because the surface
            // behind it was pure black; the open player is glass now, and the same fade
            // would turn the face into a window onto the wallpaper. A veil of black over
            // the face is the same arithmetic on any surface — and at rest it is a clear
            // shape, which costs nothing, where a filter would sit on the layer for the
            // whole time the island is idle.
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.black.opacity(0.26 * edgeOn)))
            .scaleEffect(1 - 0.08 * edgeOn)
            .rotation3DEffect(
                .degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.62)
    }
}

// MARK: - music components

/// Album art. The image handed in is already scaled to this exact point size, so the
/// view never resamples a 600×600 original mid-animation.
struct MiniCover: View {
    let image: NSImage?
    let size: CGFloat
    /// Paused artwork desaturates a little, so a resting island reads as "paused"
    /// rather than "playing something silent".
    var dimmed = false
    /// The sleeve size the placeholder note is drawn for. A sleeve growing between the
    /// wing and the player passes the size it is heading to or leaving, so the glyph is
    /// set in two sizes and scaled between them rather than set anew on every frame.
    var glyphSize: CGFloat?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable()
            } else {
                let glyphSize = self.glyphSize ?? size
                LinearGradient(
                    colors: [Color(white: 0.30), Color(white: 0.18)],
                    startPoint: .topLeading, endPoint: .bottomTrailing)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: glyphSize * 0.42, weight: .medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .scaleEffect(size / max(glyphSize, 1)))
            }
        }
        .frame(width: size, height: size)
        .saturation(dimmed ? 0.25 : 1)
        // Paused artwork is darkened, not faded: a 35% black veil is exactly what 65%
        // opacity over the old pure-black shell looked like, but on the open player's
        // glass a fade would let the wallpaper through the sleeve instead of dimming it.
        .overlay(Color.black.opacity(dimmed ? 0.35 : 0))
        .animation(.easeOut(duration: 0.3), value: dimmed)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .strokeBorder(.white.opacity(0.10), lineWidth: 0.5))
    }
}

/// Four bars breathing on their own timer. This is a separate view on purpose: its
/// state changes redraw only itself, never the island around it — a ticking value on
/// the shared model restarts the shell's spring mid-flight and reads as jank.
struct MiniWaveform: View {
    let playing: Bool
    var tint: Color = .white
    /// Six bars, matching what the Dynamic Island shows.
    var bars = 6
    var maxHeight: CGFloat = 13
    var width: CGFloat = 2
    var spacing: CGFloat = 1.8

    /// Real band levels from system audio. Observed here and nowhere else, so its ~30Hz
    /// updates redraw six capsules rather than the whole island. A hidden waveform is
    /// handed `AudioLevels.silent` instead.
    @ObservedObject var levels: AudioLevels = .shared

    /// 0 while paused, 1 while playing, eased on a transaction of its own — see `body`.
    @State private var sounding: Double?

    /// A bar with no sound under it is a dot, exactly as tall as it is wide. That covers a
    /// pause and playing too quietly to lift a bar off the meter's floor alike; only the
    /// shape changes, the tint stays the record's.
    private func height(_ index: Int) -> CGFloat {
        let value = levels.isLive ? levels.bars[index % levels.bars.count] : 0.4
        let live = max(width, maxHeight * value)
        return width + (live - width) * CGFloat(sounding ?? (playing ? 1 : 0))
    }

    /// NOTHING may attach an `.animation` modifier to the outermost view here.
    ///
    /// `.animation(_:value:)` governs every animatable change in its subtree — and when it
    /// is the outermost modifier, that includes the frame the ISLAND gives this view. The
    /// bars used to carry `.animation(.easeInOut(0.45), value: tint)` out here, so on a
    /// track change, the moment the new sleeve's colour arrived, the bars' own position
    /// stopped following the shell's spring and finished on a 0.45s ease instead. That is
    /// what "跟不上" was: mid-expansion they fell ~70pt behind the island's edge, drifted
    /// through the song title's letters, and only landed once the island had already
    /// stopped. It never showed up against a synthetic session, because there the album
    /// colour never changes — it needs a real player handing over new artwork mid-skip.
    ///
    /// So each animation now sits on the smallest thing it is actually about, and this
    /// view's placement is left to whatever transaction the island is running.
    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(0..<bars, id: \.self) { index in
                // No animation modifier on the capsules either. `.animation(_:value:)`
                // claims every change under it in the update its value changes — the
                // capsule's place in the island included. A first song flips `playing`
                // in the same update that opens the island, and the capsules used to
                // take that 0.2s ease for their position too: they reached their final
                // spot in a fifth of a second and the island grew on past them. The
                // levels need no animation (the meter's attack and decay already shape
                // them), and the dot-to-bar change is eased below, on its own.
                Capsule()
                    .fill(tint)
                    .frame(width: width, height: height(index))
            }
        }
        .onChange(of: playing) { _, now in
            // A transaction that carries nothing but this number, one update after the
            // island's own: only the bars' heights ride it.
            withAnimation(.easeOut(duration: 0.2)) { sounding = now ? 1 : 0 }
        }
        // Pinned to its natural size so a level change can never resize the row and nudge
        // whatever sits beside it.
        .frame(
            width: CGFloat(bars) * width + CGFloat(max(0, bars - 1)) * spacing,
            height: maxHeight)
    }
}

/// Playback progress, refreshed by its own timeline rather than by a published tick
/// on AppState — same reason as the waveform.
struct MusicProgressBar: View {
    let np: NowPlaying

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.18))
                    Capsule().fill(.white.opacity(0.85))
                        .frame(width: proxy.size.width * np.progress)
                        .animation(.easeOut(duration: 0.3), value: np.title)
                }
            }
        }
        .frame(height: 2.5)
    }
}

/// Full-width elapsed / scrubber / remaining row used by the expanded player.
/// Its timeline is local so the half-second text refresh never restarts the island spring.
struct MusicProgressRow: View {
    let np: NowPlaying
    var canSeek = true
    /// The times' white.
    var ink = 0.52
    let onSeek: (Double) -> Void

    private func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let whole = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let elapsed = np.liveElapsed
            HStack(spacing: 10) {
                Text(time(elapsed))
                    .frame(width: 30, alignment: .leading)
                MusicScrubber(np: np, canSeek: canSeek, onSeek: onSeek)
                Text("-" + time(max(0, np.duration - elapsed)))
                    .frame(width: 36, alignment: .trailing)
            }
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.white.opacity(ink))
        }
        .frame(height: 14)
    }
}

/// A title that scrolls when it does not fit, and sits still when it does.
///
/// The island can only grow so far before it stops being an island, so past that cap
/// the name moves instead of being cut — the same answer Apple reaches for.
/// The island's one way of ending a name that has run out of room: it dissolves.
///
/// Not an ellipsis and not a cut. A "…" reads as a truncated string, and a hard edge — on
/// the compact island, an edge that sits against the physical notch — reads as the bezel
/// eating the name letter by letter, which is the one thing Lain has already rejected once.
///
/// The ramp is not a straight line and not a smoothstep either. Both spend the middle of
/// the band near half alpha, and a band with a dim middle on BOTH ends — which is what a
/// scrolling name has — stops reading as text running out and starts reading as a
/// spotlight on the middle of the name. This curve holds the text almost solid through
/// most of the band and gives it up in the last few points, so what the eye gets is a
/// glyph dissolving at the edge rather than a lit patch with dark shoulders.
enum TextDissolve {
    /// Roughly alpha = t^0.55, sampled where it departs from a straight line.
    private static let ramp: [(t: Double, alpha: Double)] = [
        (0, 0), (0.15, 0.34), (0.35, 0.55), (0.6, 0.76), (0.8, 0.9), (1, 1),
    ]

    /// A mask for a slot `width` wide, dissolving `leading` points at its head and
    /// `trailing` points at its tail. Zero on a side means that side stays crisp.
    static func mask(width: CGFloat, leading: CGFloat = 0, trailing: CGFloat = 0)
        -> LinearGradient
    {
        let w = max(width, 1)
        // Neither band may reach the other, or the stops would cross and the gradient
        // would invert.
        let room = w * 0.45
        let head = min(max(0, leading), room) / w
        let tail = min(max(0, trailing), room) / w

        var stops: [Gradient.Stop] = []
        if head > 0 {
            stops += ramp.map { .init(color: .black.opacity($0.alpha), location: head * $0.t) }
        } else {
            stops.append(.init(color: .black, location: 0))
        }
        if tail > 0 {
            stops += ramp.map {
                .init(color: .black.opacity(1 - $0.alpha), location: 1 - tail * (1 - $0.t))
            }
        } else {
            stops.append(.init(color: .black, location: 1))
        }
        return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
    }
}

/// The crawl and both of its edges on one number.
///
/// Which side of a scrolling name is hiding text changes as it travels, so a fixed pair of
/// fades is wrong at both ends: it would dim the first glyphs while the name is still
/// parked at its start. Each edge here dissolves only as deep as the text actually hidden
/// behind it — tail only at rest, head only at the far end, both in between — and because
/// that depth is derived from the same number the offset is, the two can never disagree.
private struct MarqueeScroll: ViewModifier, Animatable {
    var shift: Double
    let width: CGFloat
    let overflow: CGFloat

    /// About one glyph at the announcement's type size — enough to take the hard edge off
    /// the cut, short enough that the name never looks lit from the middle.
    static let fade: CGFloat = 10
    /// The head needs less than the tail. It only has to keep glyphs from disappearing
    /// into the bezel beside it; the tail is where a name is actually still going.
    static let headFade: CGFloat = 6.5

    var animatableData: Double {
        get { shift }
        set { shift = newValue }
    }

    func body(content: Content) -> some View {
        let hiddenLeading = min(overflow, max(0, CGFloat(-shift)))
        let hiddenTrailing = max(0, overflow - hiddenLeading)
        content
            .offset(x: shift)
            // A name that fits sits against the bars; one that does not starts at its
            // head and crawls.
            .frame(width: width, alignment: overflow > 0 ? .leading : .trailing)
            .clipped()
            .mask(
                TextDissolve.mask(
                    width: width,
                    leading: min(Self.headFade, hiddenLeading),
                    trailing: min(Self.fade, hiddenTrailing)))
    }
}

struct MarqueeText: View {
    let text: String
    let font: NSFont
    /// Space the text is allowed to occupy.
    let width: CGFloat

    @State private var shift: CGFloat = 0
    /// The name a mid-announcement skip is fading out, and how far the swap has got.
    @State private var outgoing: String?
    @State private var swap: Double = 1

    private var textWidth: CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }
    private var overflow: CGFloat { max(0, textWidth - width) }

    var body: some View {
        ZStack(alignment: .trailing) {
            if let outgoing {
                Text(outgoing)
                    .font(Font(font))
                    .foregroundStyle(HUD.ink)
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: width, alignment: .trailing)
                    .clipped()
                    .opacity(1 - swap)
            }
            current
                .opacity(outgoing == nil ? 1 : swap)
        }
        // Skipping again mid-announcement leaves the island already open, so
        // announcingTrack never falls and nothing else marks the change — the name would
        // simply cut to the next one. The cross-fade is its own transaction, started after
        // the update that brought the new name. It used to be `.animation(_:value: text)`
        // on this view, which also claimed the view's PLACE in that update: a first song
        // sets the name in the same update that opens the island, and the name took the
        // 0.24s ease to its final spot while the island was still growing towards it.
        .onChange(of: text) { old, new in
            guard !old.isEmpty, !new.isEmpty, old != new else { return }
            outgoing = old
            swap = 0
            withAnimation(.easeInOut(duration: 0.24)) {
                swap = 1
            } completion: {
                outgoing = nil
            }
        }
        .frame(width: width, alignment: .trailing)
    }

    /// One view whether the name fits or not. It used to be two, swapped by an `if` and an
    /// `.id(text)`, and a name arriving in the same transaction that opens the island then
    /// put a brand-new view in: with no earlier frame to animate from it was drawn where it
    /// would end up while the island was still opening towards it.
    private var current: some View {
        Text(text)
            .font(Font(font))
            .foregroundStyle(HUD.ink)
            .lineLimit(1)
            .fixedSize()
            .modifier(MarqueeScroll(shift: Double(shift), width: width, overflow: overflow))
            .onAppear { restartCrawl() }
            .onChange(of: text) { _, _ in restartCrawl() }
            .onChange(of: width) { _, _ in restartCrawl() }
    }

    /// Hold at the start, crawl to the end, settle, come back. Speed is per-point so a very
    /// long name doesn't scroll faster. The curve is eased rather than linear: a linear
    /// crawl reverses at full speed, and that instant turn is what makes a marquee look
    /// mechanical — easing gives each end its own small pause without a second timer. A
    /// name that fits, or no name, simply rests.
    private func restartCrawl() {
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { shift = 0 }
        guard overflow > 0 else { return }
        let travel = overflow
        DispatchQueue.main.async {
            withAnimation(
                .easeInOut(duration: Double(travel) / 26)
                    .delay(0.9)
                    .repeatForever(autoreverses: true)
            ) {
                shift = -travel
            }
        }
    }
}

/// A transport control that answers the moment it is touched.
///
/// The command itself crosses a process boundary and takes ~100ms to come back, so the
/// button cannot wait for it to say something happened. Hover raises a soft disc, the
/// press pushes the glyph in, and the symbol bounces — three acknowledgements, none of
/// which depends on the media app replying.
struct TransportButton: View {
    let symbol: String
    let size: CGFloat
    /// Shuffle and repeat are toggles and dim when off; skip and play/pause are plain
    /// actions and stay at full strength.
    var isToggle = false
    /// Engaged controls brighten and take a soft rounded square behind them — the
    /// reference's mark, and the one AppKit itself uses for a selected segment. The album
    /// colour stays on the waveform alone: it is the one place it means something, and
    /// spreading it to the controls made them look like they were reporting the record
    /// rather than their own state.
    var active = false
    /// False while DI cannot reach the player it is showing — a video holding the one
    /// media session puts every other player out of reach. A control that quietly did
    /// nothing would read as broken, and one that still fired would steer the video.
    var enabled = true
    let action: () -> Void

    @State private var hovering = false
    @State private var taps = 0

    private var backdrop: some Shape {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size))
                .foregroundStyle(isToggle ? (active ? HUD.ink : IslandGlass.dimInk) : HUD.ink)
                .opacity(enabled ? 1 : 0.3)
                .symbolEffect(.bounce, value: taps)
                .frame(width: 34, height: 34)
                .background(
                    ZStack {
                        if active { backdrop.fill(.white.opacity(0.16)) }
                        backdrop.fill(.white.opacity(hovering ? 0.10 : 0))
                    }
                )
                .animation(.easeOut(duration: 0.18), value: active)
                .animation(.easeOut(duration: 0.18), value: enabled)
                .contentShape(backdrop)
        }
        .buttonStyle(TransportButtonStyle())
        .disabled(!enabled)
        .onHover { hovering = enabled && $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(isToggle ? (active ? "已开启" : "未开启") : "")
    }

    private var accessibilityName: String {
        switch symbol {
        case "shuffle": return "随机播放"
        case "repeat.1": return "单曲循环"
        case "repeat": return "循环播放"
        case "backward.fill": return "上一首"
        case "forward.fill": return "下一首"
        case "pause.fill": return "暂停"
        case "play.fill": return "播放"
        default: return symbol
        }
    }
}

/// 网易云's heart: red and filled only when 网易云 reports the song as liked, an outline
/// when it reports it is not. Whenever DI cannot know — before the Accessibility
/// permission, or while 网易云 has not answered — the outline dims, so an unknown like
/// never passes for "not liked". It keeps `TransportButton`'s touch: the hover square,
/// the press, the bounce; the state itself waits for 网易云.
struct NeteaseLikeButton: View {
    let like: NeteaseLikeState
    let action: () -> Void

    @State private var hovering = false
    @State private var taps = 0

    private var backdrop: some Shape {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    private var tint: Color {
        switch like {
        case .liked: return Color(nsColor: .systemRed)
        case .notLiked: return HUD.ink
        case .needsAccess, .accessLost, .unknown: return IslandGlass.dimInk
        }
    }

    private var hint: String {
        switch like {
        case .liked: return "取消喜欢"
        case .notLiked: return "喜欢"
        case .needsAccess: return "允许辅助功能后，DI 才能读取和切换网易云的红心"
        case .accessLost:
            return "DI 更新后这项授权失效了：在系统设置的辅助功能里删掉 DI，再重新添加"
        case .unknown: return "暂时读不到网易云的红心"
        }
    }

    var body: some View {
        Button {
            taps += 1
            action()
        } label: {
            Image(systemName: like == .liked ? "heart.fill" : "heart")
                .font(.system(size: 17))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: taps)
                .frame(width: 34, height: 34)
                .background(backdrop.fill(.white.opacity(hovering ? 0.10 : 0)))
                .animation(.easeOut(duration: 0.2), value: like)
                .contentShape(backdrop)
        }
        .buttonStyle(TransportButtonStyle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .help(hint)
        .accessibilityLabel("红心")
        .accessibilityValue(
            like == .liked ? "已喜欢" : like == .notLiked ? "未喜欢" : "状态未知")
        .accessibilityHint(hint)
    }
}

private struct TransportButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .animation(
                .spring(response: 0.24, dampingFraction: 0.55),
                value: configuration.isPressed)
    }
}

/// A progress bar you can drag.
///
/// While dragging, the bar shows the finger's position rather than the stream's — the
/// player keeps reporting the old time for a moment after a seek, and letting that win
/// would make the handle snap backwards under the pointer.
struct MusicScrubber: View {
    let np: NowPlaying
    /// The bar still reports the position when DI cannot reach the player; it just
    /// cannot move it, so it does not grow under the pointer either.
    var canSeek = true
    let onSeek: (Double) -> Void

    @State private var dragFraction: Double?
    @State private var hovering = false

    private var active: Bool { dragFraction != nil || hovering }
    private var height: CGFloat { active ? 5.5 : 4 }
    private static let knob: CGFloat = 10

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let fraction = max(0, min(1, dragFraction ?? np.progress))
                // EVERY layer states its own height. A flexible bar stacked with a taller
                // sibling takes the SIBLING's height, not the track's — that is what drew
                // the fill as a fat white pill lying on a thin grey line.
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.24))
                        .frame(width: width, height: height)
                    Capsule().fill(.white)
                        // Never narrower than it is tall: a hairline capsule at the very
                        // start of a track reads as a rendering fault, not as "0:00".
                        .frame(width: max(height, width * fraction), height: height)
                    // At rest the fill's own rounded cap IS the playhead, exactly as in
                    // the reference. A handle only appears under a finger that is
                    // already seeking, where naming the target position earns its weight.
                    if dragFraction != nil {
                        Circle().fill(.white)
                            .frame(width: Self.knob, height: Self.knob)
                            .offset(
                                x: max(
                                    0,
                                    min(
                                        width - Self.knob,
                                        width * fraction - Self.knob / 2)))
                    }
                }
                .frame(width: width, height: Self.knob)
                .animation(.easeOut(duration: 0.3), value: np.title)
            }
            .frame(maxHeight: .infinity)
            // A 2.5pt bar is far too thin to grab; the touch target is the whole row.
            .contentShape(Rectangle())
            .onHover { hovering = canSeek && $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard canSeek, np.duration > 0 else { return }
                        dragFraction = max(0, min(1, value.location.x / width))
                    }
                    .onEnded { value in
                        guard canSeek, np.duration > 0 else { return }
                        let fraction = max(0, min(1, value.location.x / width))
                        dragFraction = nil
                        onSeek(fraction * np.duration)
                    }
            )
        }
        .frame(height: 12)
        .animation(.easeOut(duration: 0.15), value: height)
    }
}

/// The reference's detached tab pill, hanging a gap below the expanded panel.
///
/// It chooses between the panel's pages — the player while music is live, the file tray
/// while it holds files, and the control page, which is always there — and appears
/// whenever there are at least two of them. It is deliberately NOT part of the island's
/// own surface — the reference keeps it a separate object with its own lighter fill, and
/// the black shell stays exactly the shape that grew out of the cutout.
struct IslandDock: View {
    enum Tab: String, CaseIterable, Identifiable {
        case home, tray, grid

        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .home: return "house.fill"
            case .tray: return "tray.fill"
            case .grid: return "square.grid.2x2.fill"
            }
        }

        var label: String {
            switch self {
            case .home: return "播放器"
            case .tray: return "托盘"
            case .grid: return "面板"
            }
        }
    }

    /// Droppy's pill, measured 2026-09-26: a 29pt capsule, 29pt per tab with 3pt between,
    /// 13pt under the panel. The grid was left out until it led somewhere — a public build
    /// must not ship a control that answers a click by moving only itself, Lain's rule from
    /// before 0.17 — and since D-085 it is the control page, so the pill is Droppy's three
    /// tabs whenever all three pages exist, and one shorter when the player or the tray
    /// has nothing to show.
    static let tabWidth: CGFloat = 29

    static func size(for count: Int) -> CGSize {
        CGSize(
            width: 5 + CGFloat(count) * tabWidth + CGFloat(max(0, count - 1)) * 3, height: 29)
    }
    static let selectionAnimation = Animation.spring(response: 0.32, dampingFraction: 0.82)
    /// Distance between the panel's bottom edge and the pill's top edge.
    static let gap: CGFloat = 13
    static let cornerRadius: CGFloat = 14.5

    /// The pages that have something to show, in the pill's order.
    let tabs: [Tab]
    @Binding var selection: Tab
    @Namespace private var selectionNamespace

    var body: some View {
        HStack(spacing: 3) {
            ForEach(tabs) { tab in
                DockTab(
                    tab: tab, selected: selection == tab,
                    namespace: selectionNamespace
                ) {
                    guard selection != tab else { return }
                    withAnimation(Self.selectionAnimation) {
                        selection = tab
                    }
                }
            }
        }
        .padding(.horizontal, 2.5)
        .frame(width: Self.size(for: tabs.count).width, height: Self.size(for: tabs.count).height)
        .background { surface }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("灵动岛面板")
    }

    /// Its own piece of glass — Droppy's light kind, with a pale hairline round it. It is a
    /// separate object from the shell, not glass on glass: nothing of the panel is behind
    /// it. Without Liquid Glass it keeps the plain lighter fill it has always had.
    @ViewBuilder private var surface: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            ZStack {
                Color.clear.glassEffect(.regular, in: shape)
                    .environment(\.colorScheme, .light)
                shape.strokeBorder(.white.opacity(IslandGlass.dockEdge), lineWidth: 0.5)
            }
        } else {
            shape.fill(Color(white: 0.22))
        }
    }
}

/// One segment. The highlight is a single shared shape so it slides between tabs
/// instead of fading out in one slot and in again in the next.
private struct DockTab: View {
    let tab: IslandDock.Tab
    let selected: Bool
    let namespace: Namespace.ID
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: tab.symbol)
                .font(.system(size: IslandGlass.dockIconSize, weight: .medium))
                .foregroundStyle(
                    .white.opacity(
                        selected ? 0.95 : (hovering ? 0.85 : IslandGlass.dockRestingIcon)))
                .frame(maxWidth: .infinity)
                .frame(height: IslandGlass.dockHighlightHeight)
                .background {
                    if selected {
                        Capsule(style: .continuous)
                            .fill(.white.opacity(IslandGlass.dockHighlight))
                            .matchedGeometryEffect(id: "dockSelection", in: namespace)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.16), value: hovering)
        .accessibilityLabel(tab.label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}
