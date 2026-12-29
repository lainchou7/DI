import AppKit
import Combine
import SwiftUI

/// The island's control page (D-085): every app making sound, with its own volume and
/// output — what FineTune did for Lain — and every display's brightness — what Crisp did.
/// It is the destination the dock's third tab, 面板, had been waiting for since 0.17, and
/// what an idle notch opens.
///
/// The island's shell has to know the page's height before it lays the page out, so the
/// page's shape is published here on its own: row counts, which change when an app starts
/// or stops making sound, not every value a slider passes through.
@MainActor
final class ControlCenter: ObservableObject {
    static let shared = ControlCenter()

    struct Layout: Equatable {
        var appRows = 1
        var displayRows = 1
        /// One app's outputs are listed in place of the page: how many rows they take.
        var routeRows: Int?
        /// That app is heard noticeably after its picture, and a row above its outputs
        /// says so (see `AppAudioMixer.lateBy`).
        var routeNote = false
    }

    @Published private(set) var layout = Layout()
    /// The app whose outputs are listed, while they are.
    @Published var routeApp: String? {
        didSet { scheduleLayout() }
    }

    private var cancellables: Set<AnyCancellable> = []
    private var layoutScheduled = false

    private init() {
        // objectWillChange fires before the change lands, so the layout is read on the
        // next turn of the run loop, once it has.
        AppAudioMixer.shared.objectWillChange
            .merge(with: DisplayBrightness.shared.objectWillChange)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleLayout() }
            }
            .store(in: &cancellables)
        updateLayout()
    }

    private func scheduleLayout() {
        guard !layoutScheduled else { return }
        layoutScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.layoutScheduled = false
                self?.updateLayout()
            }
        }
    }

    private func updateLayout() {
        let mixer = AppAudioMixer.shared
        var next = Layout()
        // A note in place of the apps when DI cannot take them over, or nothing plays.
        next.appRows = mixer.conflictingTool != nil || mixer.captureBlocked
            ? 1 : max(1, min(ControlPageMetrics.maxAppRows, mixer.apps.count))
        next.displayRows = max(
            1, min(ControlPageMetrics.maxDisplayRows, DisplayBrightness.shared.displays.count))
        if let routeApp, mixer.apps.contains(where: { $0.id == routeApp }) {
            next.routeRows = min(ControlPageMetrics.maxRouteRows, routeRowCount)
            next.routeNote = mixer.lateBy[routeApp] != nil
        } else if routeApp != nil {
            // The app went away while its outputs were open.
            DispatchQueue.main.async { [weak self] in self?.routeApp = nil }
        }
        if next != layout { layout = next }
    }

    /// More apps, or more outputs, than rows: the page scrolls, so a vertical swipe
    /// belongs to it.
    var overflows: Bool {
        let mixer = AppAudioMixer.shared
        if layout.routeRows != nil {
            return routeRowCount > ControlPageMetrics.maxRouteRows
        }
        return mixer.apps.count > ControlPageMetrics.maxAppRows
    }

    var routeRowCount: Int {
        let mixer = AppAudioMixer.shared
        let fallback = routeApp.map { mixer.isOutputUnavailable(for: $0) } ?? false
        return mixer.devices.count + 1 + (fallback ? 1 : 0)
    }
}

/// The page's measurements. The shell grows by exactly `height`, so page and shell agree on
/// where the panel ends.
enum ControlPageMetrics {
    static let horizontalInset: CGFloat = 16
    static let row: CGFloat = 30
    static let rowSpacing: CGFloat = 6
    static let header: CGFloat = 14
    static let headerGap: CGFloat = 6
    static let sectionGap: CGFloat = 14
    static let bottom: CGFloat = 16
    /// Past these the island would stop being an island; more scrolls.
    static let maxAppRows = 4
    static let maxDisplayRows = 3
    static let maxRouteRows = 5

    static func rows(_ count: Int) -> CGFloat {
        CGFloat(count) * row + CGFloat(max(0, count - 1)) * rowSpacing
    }

    static func height(_ layout: ControlCenter.Layout, topInset: CGFloat) -> CGFloat {
        if let routes = layout.routeRows {
            // The app's own row, its boost, then its outputs — after a note when it is late.
            let note = layout.routeNote ? row + rowSpacing : 0
            return topInset + rows(2) + sectionGap + header + headerGap + note + rows(routes)
                + bottom
        }
        return topInset
            + header + headerGap + rows(layout.appRows)
            + sectionGap
            + header + headerGap + rows(layout.displayRows)
            + bottom
    }
}

// MARK: - the island page

struct ControlPagePanel: View {
    let topInset: CGFloat
    /// The panel is out and on this page. The page stays mounted while the panel folds
    /// home, so it cannot use its own appearance to know.
    let active: Bool

    @ObservedObject private var center = ControlCenter.shared
    @ObservedObject private var mixer = AppAudioMixer.shared
    @ObservedObject private var brightness = DisplayBrightness.shared
    @State private var observing = false

    static let switchAnimation = Animation.spring(response: 0.36, dampingFraction: 0.86)

    var body: some View {
        ZStack(alignment: .top) {
            if let bundleID = center.routeApp,
                let app = mixer.apps.first(where: { $0.id == bundleID })
            {
                IslandRouteList(app: app)
                    .transition(.opacity.combined(with: .offset(x: 14)))
            } else {
                overview
                    .transition(.opacity.combined(with: .offset(x: -14)))
            }
        }
        .padding(.horizontal, ControlPageMetrics.horizontalInset)
        .padding(.top, topInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { setObserving(active) }
        .onChange(of: active) { _, active in
            setObserving(active)
            if !active { center.routeApp = nil }
        }
        .onDisappear { setObserving(false) }
    }

    private func setObserving(_ on: Bool) {
        guard on != observing else { return }
        observing = on
        if on {
            brightness.beginObserving()
        } else {
            brightness.endObserving()
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            IslandSectionHeader(title: "声音")
            Group {
                if let tool = mixer.conflictingTool {
                    IslandNote(symbol: "exclamationmark.triangle", text: "\(tool) 正在运行，退出后由 DI 接管")
                } else if mixer.captureBlocked {
                    IslandNote(symbol: "lock", text: "需要在系统设置里允许“系统录音”")
                } else if mixer.apps.isEmpty {
                    IslandNote(symbol: "speaker.slash", text: "没有 App 在出声")
                } else {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: ControlPageMetrics.rowSpacing) {
                            ForEach(mixer.apps) { app in
                                IslandAppRow(app: app)
                            }
                        }
                    }
                    .scrollDisabled(mixer.apps.count <= ControlPageMetrics.maxAppRows)
                }
            }
            .frame(height: ControlPageMetrics.rows(center.layout.appRows), alignment: .top)

            Color.clear.frame(height: ControlPageMetrics.sectionGap)

            IslandSectionHeader(title: "显示器")
            VStack(spacing: ControlPageMetrics.rowSpacing) {
                ForEach(brightness.displays.prefix(ControlPageMetrics.maxDisplayRows)) { display in
                    IslandDisplayRow(display: display)
                }
            }
            .frame(height: ControlPageMetrics.rows(center.layout.displayRows), alignment: .top)
        }
    }
}

private struct IslandSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.5))
            .frame(height: ControlPageMetrics.header, alignment: .leading)
            .padding(.bottom, ControlPageMetrics.headerGap)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct IslandNote: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 22)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(.white.opacity(0.55))
        .frame(maxWidth: .infinity, minHeight: ControlPageMetrics.row, alignment: .leading)
    }
}

/// One app: its icon, which mutes it, its volume, and the output it plays on.
private struct IslandAppRow: View {
    let app: AppAudioMixer.App
    @ObservedObject private var mixer = AppAudioMixer.shared
    @ObservedObject private var center = ControlCenter.shared

    var body: some View {
        let setting = mixer.setting(for: app.id)
        HStack(spacing: 10) {
            Button {
                mixer.setMuted(!setting.muted, for: app.id)
            } label: {
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 22, height: 22)
                    .opacity(setting.muted ? 0.35 : (app.isPlaying ? 1 : 0.7))
                    .overlay(alignment: .bottomTrailing) {
                        if setting.muted {
                            Image(systemName: "speaker.slash.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(2)
                                .background(Circle().fill(.black.opacity(0.75)))
                                .offset(x: 3, y: 3)
                        }
                    }
                    .frame(width: 26, height: ControlPageMetrics.row)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(setting.muted ? "\(app.name)：已静音，点按取消" : "\(app.name)：点按静音")
            .accessibilityLabel(setting.muted ? "取消静音 \(app.name)" : "静音 \(app.name)")

            IslandSlider(
                value: setting.volume,
                symbol: setting.muted || setting.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                badge: setting.boost > 1 ? "×\(Int(setting.boost))" : nil,
                dimmed: setting.muted
            ) { mixer.setVolume($0, for: app.id) }
            .accessibilityLabel("\(app.name) 音量")

            IslandRouteButton(
                symbol: mixer.outputDevice(for: app.id)?.symbol ?? "speaker.wave.2.fill",
                active: setting.deviceUID != nil && !mixer.isOutputUnavailable(for: app.id)
            ) {
                withAnimation(ControlPagePanel.switchAnimation) { center.routeApp = app.id }
            }
            .help("\(app.name) 的输出：\(mixer.outputDescription(for: app.id))")
            .accessibilityLabel("\(app.name) 的输出：\(mixer.outputDescription(for: app.id))")
        }
        .frame(height: ControlPageMetrics.row)
    }

}

private struct IslandRouteButton: View {
    let symbol: String
    /// The app has an output of its own rather than following the system's.
    let active: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white.opacity(active ? 0.95 : 0.6))
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.white.opacity(hovering ? 0.16 : (active ? 0.1 : 0))))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

private struct IslandDisplayRow: View {
    let display: DisplayBrightness.Display
    @ObservedObject private var brightness = DisplayBrightness.shared

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: display.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .frame(width: 26, height: ControlPageMetrics.row)
                .help(display.name)

            IslandSlider(value: display.brightness, symbol: "sun.max.fill") {
                brightness.setBrightness($0, for: display.id)
            }
            .accessibilityLabel("\(display.name) 亮度")

            Text(display.isKnown ? "\(Int((display.brightness * 100).rounded()))" : "—")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 26)
                .help(display.isKnown ? "" : "这台显示器还没有报告亮度，拖动后以拖到的位置为准")
        }
        .frame(height: ControlPageMetrics.row)
    }
}

/// One app's outputs, listed in place of the page — the way the player grows its own list
/// rather than opening a card beside it. Its boost lives here too.
private struct IslandRouteList: View {
    let app: AppAudioMixer.App
    @ObservedObject private var mixer = AppAudioMixer.shared
    @ObservedObject private var center = ControlCenter.shared
    @State private var closeTask: Task<Void, Never>?

    var body: some View {
        let setting = mixer.setting(for: app.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    back()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 20, height: 20)
                Text(app.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !setting.isNeutral {
                    Button("恢复默认") { mixer.reset(app.id) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(height: ControlPageMetrics.row)

            Color.clear.frame(height: ControlPageMetrics.rowSpacing)

            HStack(spacing: 10) {
                Text("增益")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 36, alignment: .leading)
                ForEach(AppAudioSetting.boosts, id: \.self) { boost in
                    let selected = setting.boost == boost
                    Button {
                        mixer.setBoost(boost, for: app.id)
                    } label: {
                        Text("\(Int(boost))×")
                            .font(.system(size: 12, weight: selected ? .semibold : .medium).monospacedDigit())
                            .foregroundStyle(selected ? .black : .white.opacity(0.75))
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(.white.opacity(selected ? 0.92 : 0.1)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("增益 \(Int(boost)) 倍")
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                }
            }
            .frame(height: ControlPageMetrics.row)

            Color.clear.frame(height: ControlPageMetrics.sectionGap)
            IslandSectionHeader(title: "输出")

            if let late = mixer.lateBy[app.id], let uid = setting.deviceUID {
                IslandLateNote(seconds: late) { mixer.useAsSystemOutput(uid) }
                Color.clear.frame(height: ControlPageMetrics.rowSpacing)
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: ControlPageMetrics.rowSpacing) {
                    if mixer.isOutputUnavailable(for: app.id) {
                        IslandNote(symbol: "arrow.triangle.branch",
                                   text: "原设备未连接，重连后自动切回")
                    }
                    IslandRouteRow(
                        symbol: "arrow.triangle.branch",
                        title: mixer.isOutputUnavailable(for: app.id) ? "临时跟随系统" : "跟随系统",
                        detail: mixer.devices.first(where: { $0.uid == mixer.systemDeviceUID })?.name,
                        selected: setting.deviceUID == nil || mixer.isOutputUnavailable(for: app.id)
                    ) { choose(nil) }
                    .help(mixer.isOutputUnavailable(for: app.id)
                          ? "当前临时跟随系统；点按改为始终跟随系统，不再自动切回原设备"
                          : "使用系统当前选择的输出设备")
                    ForEach(mixer.devices) { device in
                        IslandRouteRow(
                            symbol: device.symbol, title: device.name, detail: nil,
                            selected: setting.deviceUID == device.uid
                        ) { choose(device.uid) }
                    }
                }
            }
            .scrollDisabled(center.routeRowCount <= ControlPageMetrics.maxRouteRows)
            .frame(
                height: ControlPageMetrics.rows(center.layout.routeRows ?? 1), alignment: .top)
        }
        .onDisappear { closeTask?.cancel() }
    }

    private func choose(_ uid: String?) {
        mixer.setDevice(uid, for: app.id)
        closeTask?.cancel()
        // Let the check land visibly before going back, as the player's own list does.
        closeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            back()
        }
    }

    private func back() {
        withAnimation(ControlPagePanel.switchAnimation) { center.routeApp = nil }
    }
}

/// Said where it can be acted on: a route that plays on a slower output than the app's own
/// is heard after its picture, and only making that output the system's lets the app allow
/// for it.
private struct IslandLateNote: View {
    let seconds: Double
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 22)
            Text("比画面晚约 \(String(format: "%.2f", seconds)) 秒")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 6)
            Button(action: action) {
                Text("设为系统输出")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.black.opacity(0.8))
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(Capsule().fill(.white.opacity(hovering ? 1 : 0.88)))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help("应用会按系统输出的延迟对齐画面，所以把这台设备设为系统输出就能同步")
        }
        .foregroundStyle(.white.opacity(0.62))
        .padding(.horizontal, 8)
        .frame(height: ControlPageMetrics.row)
        .accessibilityElement(children: .combine)
    }
}

private struct IslandRouteRow: View {
    let symbol: String
    let title: String
    let detail: String?
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(selected ? 0.95 : 0.7))
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(selected ? 0.96 : 0.8))
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                } else {
                    Circle().fill(.white.opacity(0.18)).frame(width: 13, height: 13)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: ControlPageMetrics.row)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(.white.opacity(hovering ? 0.18 : (selected ? 0.12 : 0))))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(detail.map { "\(title)，\($0)" } ?? title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Control Center's slider, on the island's black: a thick capsule whose white fill
/// carries the glyph, never narrower than the glyph needs.
struct IslandSlider: View {
    let value: Double
    var symbol: String?
    /// A few characters at the far end of the track — the boost, for an app.
    var badge: String?
    var dimmed = false
    let onChange: (Double) -> Void

    @State private var dragValue: Double?
    static let height: CGFloat = 22

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, Self.height)
            let shown = min(1, max(0, dragValue ?? value))
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(.white.opacity(0.14))
                Capsule(style: .continuous)
                    .fill(.white.opacity(dimmed ? 0.45 : 0.92))
                    .frame(width: Self.height + (width - Self.height) * shown)
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.black.opacity(0.6))
                        .frame(width: Self.height, height: Self.height)
                }
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(shown > 0.82 ? .black.opacity(0.6) : .white.opacity(0.7))
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.trailing, 8)
                }
            }
            .contentShape(Capsule(style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let fraction = Double(
                            (drag.location.x - Self.height / 2) / max(1, width - Self.height))
                        let clamped = min(1, max(0, fraction))
                        dragValue = clamped
                        onChange(clamped)
                    }
                    .onEnded { _ in dragValue = nil })
        }
        .frame(height: Self.height)
        .accessibilityElement()
        .accessibilityValue("\(Int(((dragValue ?? value) * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            let step = direction == .increment ? 0.0625 : -0.0625
            onChange(min(1, max(0, value + step)))
        }
    }
}

// MARK: - menu-bar windows

/// The same controls in ordinary windows, from the menu bar: Lain asked for both — the
/// island page and a window like the ones FineTune and Crisp had.
@MainActor
final class ControlWindowController: NSWindowController, NSWindowDelegate {
    enum Kind {
        case sound, displays

        var title: String {
            switch self {
            case .sound: return "声音"
            case .displays: return "显示器"
            }
        }
    }

    let kind: Kind

    init(kind: Kind) {
        self.kind = kind
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = kind.title
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 420, height: 260)
        window.setFrameAutosaveName(
            "DIControlWindow.\(kind)")
        switch kind {
        case .sound:
            window.contentView = NSHostingView(rootView: SoundWindowView())
        case .displays:
            window.contentView = NSHostingView(rootView: DisplaysWindowView())
        }
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        guard let window else { return }
        let opening = !window.isVisible
        if opening { showWindow(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Once per opening: the close below ends exactly one.
        if opening, kind == .displays { DisplayBrightness.shared.beginObserving() }
    }

    func windowWillClose(_ notification: Notification) {
        if kind == .displays { DisplayBrightness.shared.endObserving() }
    }
}

private struct ControlGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
            VStack(spacing: 0) { content }
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
        }
    }
}

private struct ControlNote: View {
    let symbol: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }
}

private struct SoundWindowView: View {
    @ObservedObject private var mixer = AppAudioMixer.shared
    @State private var importMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let tool = mixer.conflictingTool {
                    ControlNote(
                        symbol: "exclamationmark.triangle",
                        text: "\(tool) 正在运行。两个工具同时接管同一个 App 会让它重复出声，DI 会等它退出后再接管。")
                }
                if mixer.captureBlocked {
                    ControlNote(
                        symbol: "lock",
                        text: "DI 没能读取 App 的声音。请在“系统设置 › 隐私与安全性 › 屏幕与系统音频录制”里允许 DI 的“仅系统录音”。")
                }
                ControlGroup(title: "App") {
                    if mixer.apps.isEmpty {
                        Text("没有 App 在出声。App 开始播放后会出现在这里；调过的 App 运行时也会一直列出。")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    } else {
                        ForEach(Array(mixer.apps.enumerated()), id: \.element.id) { index, app in
                            if index > 0 { Divider().padding(.leading, 56) }
                            SoundWindowRow(app: app)
                        }
                    }
                }
                ControlNote(
                    symbol: "info.circle",
                    text: "标有「DI 正在接管」的 App 会让 macOS 显示「系统录音」，即使它暂时没有出声。点「恢复默认」可停止接管该 App。")
                if AppAudioMixer.fineTuneSettingsURL != nil {
                    HStack(spacing: 10) {
                        Button("从 FineTune 导入") {
                            let count = mixer.importFineTuneSettings()
                            importMessage = count > 0
                                ? "已导入 \(count) 个 App 的音量与输出设备。"
                                : "FineTune 里没有可导入的设置。"
                        }
                        if let importMessage {
                            Text(importMessage)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(22)
        }
        .frame(minWidth: 420, minHeight: 260)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SoundWindowRow: View {
    let app: AppAudioMixer.App
    @ObservedObject private var mixer = AppAudioMixer.shared

    var body: some View {
        let setting = mixer.setting(for: app.id)
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: app.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 30, height: 30)
                .opacity(app.isPlaying ? 1 : 0.6)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    if !app.isPlaying {
                        Text("未在出声")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    Picker("", selection: Binding(
                        get: { setting.deviceUID ?? "" },
                        set: { mixer.setDevice($0.isEmpty ? nil : $0, for: app.id) })
                    ) {
                        Text("跟随系统").tag("")
                        if let uid = setting.deviceUID, !mixer.devices.contains(where: { $0.uid == uid }) {
                            Text("临时使用：\(mixer.outputDevice(for: app.id)?.name ?? "系统输出")").tag(uid)
                        }
                        ForEach(mixer.devices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("\(app.name) 的输出设备")
                    .help(mixer.outputDescription(for: app.id))
                }
                HStack(spacing: 8) {
                    Button {
                        mixer.setMuted(!setting.muted, for: app.id)
                    } label: {
                        Image(systemName: setting.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .frame(width: 18)
                    }
                    .buttonStyle(.borderless)
                    .help(setting.muted ? "取消静音" : "静音")
                    .accessibilityLabel(setting.muted ? "取消静音 \(app.name)" : "静音 \(app.name)")
                    Slider(
                        value: Binding(
                            get: { setting.volume },
                            set: { mixer.setVolume($0, for: app.id) }),
                        in: 0...1)
                        .controlSize(.small)
                        .disabled(setting.muted)
                        .accessibilityLabel("\(app.name) 音量")
                    Text("\(Int((setting.volume * setting.boost * 100).rounded()))%")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                    Picker("", selection: Binding(
                        get: { setting.boost },
                        set: { mixer.setBoost($0, for: app.id) })
                    ) {
                        ForEach(AppAudioSetting.boosts, id: \.self) { boost in
                            Text("\(Int(boost))×").tag(boost)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .help("增益：音量拉满后还嫌小，可以再放大")
                    .accessibilityLabel("\(app.name) 增益")
                }
                if let late = mixer.lateBy[app.id], let uid = setting.deviceUID {
                    HStack(spacing: 6) {
                        Text("声音比画面晚约 \(String(format: "%.2f", late)) 秒：这台设备比 \(app.name) 原来的输出慢。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("设为系统输出") { mixer.useAsSystemOutput(uid) }
                            .controlSize(.small)
                            .help("应用会按系统输出的延迟对齐画面，所以把这台设备设为系统输出就能同步")
                    }
                }
                if !setting.isNeutral {
                    HStack(spacing: 6) {
                        if mixer.routedAppIDs.contains(app.id) {
                            Label("DI 正在接管", systemImage: "waveform")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复默认") { mixer.reset(app.id) }
                            .controlSize(.small)
                            .help("将 \(app.name) 的音量、增益、静音和输出恢复为默认")
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

private struct DisplaysWindowView: View {
    @ObservedObject private var brightness = DisplayBrightness.shared
    @ObservedObject private var keys = BrightnessKeys.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlGroup(title: "亮度") {
                    ForEach(Array(brightness.displays.enumerated()), id: \.element.id) { index, display in
                        if index > 0 { Divider().padding(.leading, 56) }
                        DisplayWindowRow(display: display)
                    }
                }
                ControlGroup(title: "亮度键") {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("亮度键调指针所在的外接屏")
                                .font(.system(size: 13, weight: .medium))
                            Text(keys.statusText)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 12)
                        if keys.enabled && !keys.trusted {
                            Button("打开系统设置") { BrightnessKeys.openAccessibilitySettings() }
                                .buttonStyle(.bordered)
                        }
                        HUDToggle(isOn: Binding(
                            get: { keys.enabled },
                            set: { keys.setEnabled($0) }))
                            .accessibilityLabel("亮度键调指针所在的外接屏")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                ControlNote(
                    symbol: "info.circle",
                    text: "外接屏通过 DDC 调节真实背光；不支持 DDC 的显示器会改用软件调暗，退出 DI 后恢复。")
            }
            .padding(22)
        }
        .frame(minWidth: 420, minHeight: 260)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { keys.refreshTrust() }
    }
}

private struct DisplayWindowRow: View {
    let display: DisplayBrightness.Display
    @ObservedObject private var brightness = DisplayBrightness.shared

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: display.symbol)
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(display.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(backendLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                HStack(spacing: 8) {
                    Image(systemName: "sun.min")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { display.brightness },
                            set: { brightness.setBrightness($0, for: display.id) }),
                        in: 0...1)
                        .controlSize(.small)
                        .accessibilityLabel("\(display.name) 亮度")
                    Image(systemName: "sun.max")
                        .foregroundStyle(.secondary)
                    Text(display.isKnown ? "\(Int((display.brightness * 100).rounded()))%" : "—")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 40, alignment: .trailing)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var backendLabel: String {
        switch display.backend {
        case .system: return "系统"
        case .ddc: return "DDC"
        case .software: return "软件调暗"
        }
    }
}
