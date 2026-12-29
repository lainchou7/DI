import AppKit
import NaturalLanguage
import SwiftUI

// The full-screen lyric stage (D-086): Folia's lyric animations, redrawn natively.
//
// Folia (chthollyphile/folia-major) is AGPL-3.0, so nothing here is its code. Its themes were
// read for what they look like and how they move — the screenshots in its README and the
// order its renderers do things in — and each one is drawn again here on a SwiftUI Canvas.
//
// This file is the stage itself: the window, the colours taken from the sleeve, the
// geometric scenery most themes share, the translation line and the controls. The themes
// are in LyricStageThemes.swift, LyricStageScenes.swift and LyricStageShows.swift.

// MARK: - themes

/// Folia's fifteen lyric animations, by the names its Chinese interface gives them.
enum LyricTheme: String, CaseIterable, Identifiable {
    case classic, tilt, partita, cadenza, fume, claddagh, monet, pendolo, cappella, diorama
    case sonnet, tempera, lumiere, hanabi, still

    var id: String { rawValue }

    var name: String {
        switch self {
        case .classic: return "流光"
        case .tilt: return "倾诉"
        case .partita: return "云阶"
        case .cadenza: return "心象"
        case .fume: return "浮名"
        case .claddagh: return "回环"
        case .monet: return "莫奈"
        case .pendolo: return "时计"
        case .cappella: return "群唱"
        case .diorama: return "镜台"
        case .sonnet: return "商籁"
        case .tempera: return "凝彩"
        case .lumiere: return "绘光"
        case .hanabi: return "花火"
        case .still: return "静止"
        }
    }

    var note: String {
        switch self {
        case .classic: return "一句歌词散成浮动的字，唱到的字放大发光"
        case .tilt: return "一句拆成几行，其中一行细斜体起伏"
        case .partita: return "分行错落成台阶，唱到的字骤然放大"
        case .cadenza: return "字散落在画面里，唱到的字被圆环圈住"
        case .fume: return "整首歌排成一篇文章，镜头跟着唱到的字走"
        case .claddagh: return "歌词绕着倾斜的圆环转，每句转过半圈"
        case .monet: return "封面化成背景，歌词栏缓缓滚动，像一张海报"
        case .pendolo: return "封面嵌在钟表机芯里，歌词沿着齿轮放射排开"
        case .cappella: return "歌词变成聊天记录，左右两边轮流发消息"
        case .diorama: return "镜头飞过空间里一句句摆好的歌词"
        case .sonnet: return "黑白的 MV 排版，字有大有小，镜头推拉"
        case .tempera: return "网点漫画风，大色块切开画面，字压在色块上反色"
        case .lumiere: return "暗场里的体积光、星空和十字闪光"
        case .hanabi: return "夜空烟花，唱到的字放出小烟花"
        case .still: return "静态的上中下三行，最省电"
        }
    }

    var symbol: String {
        switch self {
        case .classic: return "sparkles"
        case .tilt: return "italic"
        case .partita: return "stairs"
        case .cadenza: return "circle.dotted"
        case .fume: return "doc.plaintext"
        case .claddagh: return "rotate.3d"
        case .monet: return "photo.artframe"
        case .pendolo: return "gearshape.2"
        case .cappella: return "bubble.left.and.bubble.right"
        case .diorama: return "cube.transparent"
        case .sonnet: return "film"
        case .tempera: return "square.split.diagonal.2x2"
        case .lumiere: return "rays"
        case .hanabi: return "fireworks"
        case .still: return "text.alignleft"
        }
    }
}

// MARK: - window

/// Opens and closes the stage. One stage at a time, on the display whose island asked.
@MainActor
final class LyricStage {
    static let shared = LyricStage()

    let model = LyricStageModel()
    private var window: LyricStageWindow?
    private var webController: FoliaStageController?
    private var entrance: LyricStageTransitionView?
    private var keyMonitor: Any?
    private var screenObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private weak var state: AppState?

    var isOpen: Bool { window != nil }

    private func usableDisplay(preferredID: CGDirectDisplayID?, near point: NSPoint) -> NSScreen? {
        let screens = NSScreen.screens.filter { $0.frame.width > 1 && $0.frame.height > 1 }
        return screens.first { preferredID != nil && $0.displayID == preferredID }
            ?? screens.first { NSMouseInRect(point, $0.frame, false) }
            ?? screens.first { $0 == NSScreen.main }
            ?? screens.first
    }

    private func log(_ text: @autoclosure () -> String) {
        guard let handle = DIAppEnvironment.openDiagnosticLog("stage") else { return }
        defer { try? handle.close() }
        handle.write(Data((text() + "\n").utf8))
    }

    func open(state: AppState, displayID: CGDirectDisplayID?, sourcePoint: NSPoint? = nil) {
        self.state = state
        let mouse = NSEvent.mouseLocation
        // 幽灵屏（录屏/虚拟显示会注册零尺寸的 NSScreen）不能当舞台：窗口会缩成 0×0，
        // 看着就是「点了没反应」。只认真实有面积的屏幕。
        guard let screen = usableDisplay(preferredID: displayID, near: mouse) else { return }
        log("open: displayID=\(String(describing: displayID)) mouse=\(NSStringFromPoint(mouse)) picked=\(screen.localizedName) frame=\(NSStringFromRect(screen.frame))")

        if let window {
            window.setFrame(screen.frame, display: true)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = LyricStageWindow(
            contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        // Over the menu bar and the Dock, under the island (one level below the drag
        // layer), so the music on the island stays where it always is.
        window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        // The entrance's soft aperture must reveal the desktop outside its light.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        // D-086：Folia 的代码本体（vendored 快照）在 WKWebView 里渲染；bundle 缺席时
        // 退回 SwiftUI 重写的那一版，两个入口和窗口行为完全一致。
        var content: NSView?
        if FoliaStageController.available {
            let controller = FoliaStageController()
            webController = controller
            if let view = controller.makeView(state: state, model: model) {
                content = view
            } else {
                webController = nil
            }
        }
        if content == nil {
            content = NSHostingView(
                rootView: LyricStageView(model: model, lyrics: model.lyrics)
                    .environmentObject(state))
        }
        guard let content else { return }
        let source = sourcePoint ?? NSPoint(x: screen.frame.midX, y: screen.frame.maxY - 48)
        let entrance = LyricStageTransitionView(
            content: content, size: screen.frame.size,
            origin: CGPoint(x: source.x - screen.frame.minX, y: source.y - screen.frame.minY),
            tint: state.nowPlaying.waveTint)
        self.entrance = entrance
        webController?.onFirstFrame = { [weak entrance] in entrance?.contentReady() }
        window.contentView = entrance
        window.setFrame(screen.frame, display: false)
        window.alphaValue = 1
        self.window = window

        model.opened()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        entrance.begin()
        if webController == nil { entrance.contentReady() }
        if DIAppEnvironment.isDevelopment {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak window] in
                guard let window else { return }
                self?.log(String(
                    format: "stage window: visible=%@ alpha=%.2f level=%d screen=%@ active=%d frame=%@",
                    window.isVisible ? "y" : "n", window.alphaValue, window.level.rawValue,
                    window.screen?.localizedName ?? "nil", NSApp.isActive ? 1 : 0,
                    NSStringFromRect(window.frame)))
            }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let stage = self.window, event.window === stage else { return false }
                return self.handle(event)
            }
            return handled ? nil : event
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refit() }
        }
        // Switching to another app puts the stage away. At its level it would otherwise
        // stay over that app — and the sleeve on the island, which opens the player, would
        // open it underneath.
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func close() {
        guard let window else { return }
        self.window = nil
        entrance?.cancel()
        entrance = nil
        webController?.shutdown()
        webController = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        model.closed()
        NSCursor.setHiddenUntilMouseMoves(false)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.32
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                window.orderOut(nil)
                // Dropping the view stops its timeline: a closed stage draws nothing.
                window.contentView = nil
            }
        })
    }

    /// Esc closes, space plays or pauses, ← → change the theme.
    private func handle(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53:
            close()
        case 49:
            state?.mediaCommand(.togglePlayPause)
        case 123:
            model.cycleTheme(-1)
        case 124:
            model.cycleTheme(1)
        default:
            return false
        }
        return true
    }

    /// The display went away or changed size under the stage.
    private func refit() {
        guard let window else { return }
        let centre = NSPoint(x: window.frame.midX, y: window.frame.midY)
        guard let screen = usableDisplay(preferredID: nil, near: centre) else {
            close()
            return
        }
        window.setFrame(screen.frame, display: true)
    }
}

/// Borderless, but able to take the keyboard.
final class LyricStageWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// What the stage remembers between frames and between openings.
@MainActor
final class LyricStageModel: ObservableObject {
    @Published var theme: LyricTheme {
        didSet {
            guard !RenderMode.active else { return }
            DIAppEnvironment.defaults.set(theme.rawValue, forKey: Self.themeKey)
        }
    }
    @Published private(set) var chromeShown = true
    @Published var pickerOpen = false {
        didSet { pickerOpen ? showChrome() : scheduleHide() }
    }

    let lyrics = LyricsStore()
    /// Drawing state. Not observed: it changes every frame and nothing should re-render
    /// because of it.
    let director = StageDirector()

    private var hideWork: DispatchWorkItem?
    private var lastActivity = Date.distantPast
    private static let themeKey = "lyricStageTheme"

    init() {
        theme = LyricTheme(
            rawValue: DIAppEnvironment.defaults.string(forKey: Self.themeKey) ?? "") ?? .classic
    }

    func cycleTheme(_ step: Int) {
        let all = LyricTheme.allCases
        let index = all.firstIndex(of: theme) ?? 0
        theme = all[(index + step + all.count) % all.count]
        pointerMoved()
    }

    /// The controls come back with the pointer and leave when it rests.
    func pointerMoved() {
        showChrome()
        let now = Date()
        guard now.timeIntervalSince(lastActivity) > 0.25 else { return }
        lastActivity = now
        scheduleHide()
    }

    func opened() {
        chromeShown = true
        scheduleHide()
    }

    func closed() {
        hideWork?.cancel()
        hideWork = nil
        pickerOpen = false
        chromeShown = true
        lyrics.pause()
    }

    private func showChrome() {
        guard !chromeShown else { return }
        withAnimation(.easeOut(duration: 0.2)) { chromeShown = true }
    }

    private func scheduleHide() {
        hideWork?.cancel()
        guard !pickerOpen else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.pickerOpen, LyricStage.shared.isOpen else { return }
                withAnimation(.easeInOut(duration: 0.6)) { self.chromeShown = false }
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
    }
}

// MARK: - view

struct LyricStageView: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject var model: LyricStageModel
    @ObservedObject var lyrics: LyricsStore

    private var trackKey: String {
        LyricsStore.key(title: state.nowPlaying.title, artist: state.nowPlaying.artist)
    }

    /// The sheet for the song that is playing — never the one before it while the new
    /// one is still being looked up.
    private var sheet: Lyrics {
        let np = state.nowPlaying
        guard np.hasTrack else { return Lyrics(lines: [], source: .placeholder, wordTimed: false) }
        if lyrics.trackKey == trackKey, case .found(let found) = lyrics.phase { return found }
        return .placeholder(title: np.title, artist: np.artist)
    }

    var body: some View {
        ZStack {
            StageCanvas(
                director: model.director, theme: model.theme,
                nowPlaying: state.nowPlaying, lyrics: sheet, levels: .shared)
                .ignoresSafeArea()

            StageChrome(model: model, lyrics: lyrics, trackKey: trackKey)
                .opacity(model.chromeShown ? 1 : 0)
                .allowsHitTesting(model.chromeShown)
        }
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .onContinuousHover { _ in model.pointerMoved() }
        .onAppear(perform: requestLyrics)
        .onChange(of: trackKey) { requestLyrics() }
    }

    private func requestLyrics() {
        let np = state.nowPlaying
        guard np.hasTrack else { return }
        lyrics.request(title: np.title, artist: np.artist, duration: np.duration)
    }
}

/// The animated part. Its own view so the 30-per-second audio levels re-render only this.
private struct StageCanvas: View {
    let director: StageDirector
    let theme: LyricTheme
    let nowPlaying: NowPlaying
    let lyrics: Lyrics
    @ObservedObject var levels: AudioLevels

    var body: some View {
        let bars = levels.bars.map(Double.init)
        let live = levels.isLive
        // At most 60 frames a second, also on a 120 Hz panel: every lit character carries
        // a glow, and nothing here moves fast enough to need more. 静止 barely moves; it
        // is drawn at half that to stay the cheap one.
        TimelineView(.animation(minimumInterval: theme == .still ? 1.0 / 30 : 1.0 / 60)) { timeline in
            Canvas(rendersAsynchronously: false) { context, size in
                let probeStart = CACurrentMediaTime()  // TEMP-FPS
                director.draw(
                    &context, size: size, date: timeline.date, theme: theme,
                    nowPlaying: nowPlaying, lyrics: lyrics, bars: bars, live: live)
                StageFrameProbe.record(theme: theme, size: size, draw: CACurrentMediaTime() - probeStart)  // TEMP-FPS
            }
        }
    }
}

// TEMP-FPS: frame cadence and draw time per theme, every four seconds, to DI Dev's private log.
// Measurement only; not for commit.
enum StageFrameProbe {
    private static var last: CFTimeInterval = 0
    private static var windowStart: CFTimeInterval = 0
    private static var frames = 0
    private static var maxGap = 0.0
    private static var slow = 0
    private static var drawTotal = 0.0
    private static var drawMax = 0.0
    private static var theme: LyricTheme?

    static func record(theme: LyricTheme, size: CGSize, draw: Double) {
        guard DIAppEnvironment.isDevelopment else { return }
        let now = CACurrentMediaTime()
        if theme != self.theme {
            self.theme = theme
            windowStart = now
            last = 0
            frames = 0; maxGap = 0; slow = 0; drawTotal = 0; drawMax = 0
        }
        if last > 0 {
            let gap = now - last
            maxGap = max(maxGap, gap)
            if gap > 1.5 / 60 { slow += 1 }
        }
        last = now
        frames += 1
        drawTotal += draw
        drawMax = max(drawMax, draw)
        guard now - windowStart >= 4 else { return }
        let text = String(
            format: "%@ %@ %dx%d fps=%.1f maxGap=%.1fms slow=%d drawAvg=%.2fms drawMax=%.2fms\n",
            ISO8601DateFormatter().string(from: Date()), theme.rawValue, Int(size.width), Int(size.height),
            Double(frames) / (now - windowStart), maxGap * 1000, slow,
            drawTotal / Double(max(1, frames)) * 1000, drawMax * 1000)
        if let handle = DIAppEnvironment.openDiagnosticLog("stage-fps") {
            handle.write(Data(text.utf8))
            try? handle.close()
        }
        windowStart = now
        frames = 0; maxGap = 0; slow = 0; drawTotal = 0; drawMax = 0
    }
}

// MARK: - controls

struct StageChrome: View {
    @EnvironmentObject private var state: AppState
    @ObservedObject var model: LyricStageModel
    @ObservedObject var lyrics: LyricsStore
    let trackKey: String

    var body: some View {
        ZStack {
            VStack {
                // The top middle belongs to the island, so the corners take these.
                HStack(alignment: .center) {
                    StageRoundButton(symbol: "xmark", help: "退出全屏歌词（Esc）") {
                        LyricStage.shared.close()
                    }
                    Spacer()
                    statusChip
                }
                .padding(.horizontal, 28)
                .padding(.top, 26)
                Spacer()
            }

            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    Color.clear.frame(width: 44, height: 44)
                    Spacer()
                    player
                    Spacer()
                    themeControl
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 26)
            }
        }
    }

    private var statusText: String? {
        let np = state.nowPlaying
        guard np.hasTrack else { return "没有正在播放的音乐" }
        guard lyrics.trackKey == trackKey else { return "正在找歌词…" }
        switch lyrics.phase {
        case .idle, .searching: return "正在找歌词…"
        case .instrumental: return "纯音乐"
        case .missing: return "没有找到这首歌的歌词"
        case .found(let sheet):
            return "歌词来自\(sheet.source.rawValue) · \(sheet.wordTimed ? "逐字" : "逐行")"
        }
    }

    @ViewBuilder private var statusChip: some View {
        if let statusText {
            Text(statusText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.72))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: statusText)
        }
    }

    private var player: some View {
        let np = state.nowPlaying
        return HStack(spacing: 14) {
            Button {
                state.mediaCommand(.togglePlayPause)
            } label: {
                Image(systemName: np.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white.opacity(0.94)))
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .disabled(!state.canControlNowPlaying)
            .help(np.isPlaying ? "暂停（空格）" : "播放（空格）")

            VStack(spacing: 6) {
                Text(np.hasTrack ? np.title : "DI")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                MusicProgressRow(
                    np: np, canSeek: state.canControlNowPlaying, ink: 0.55
                ) {
                    state.seekMusic(to: $0)
                }
            }
            .frame(width: 250)

            HStack(spacing: 4) {
                StagePlainButton(symbol: "backward.fill", help: "上一首") {
                    state.mediaCommand(.previousTrack)
                }
                StagePlainButton(symbol: "forward.fill", help: "下一首") {
                    state.mediaCommand(.nextTrack)
                }
            }
            .disabled(!state.canControlNowPlaying)
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .padding(.vertical, 8)
        .background { playerSurface.allowsHitTesting(false) }
    }

    @ViewBuilder private var playerSurface: some View {
        if #available(macOS 26.0, *) {
            ZStack {
                Capsule().fill(.black.opacity(0.06))
                Color.clear.glassEffect(.clear, in: Capsule())
            }
            .environment(\.colorScheme, .dark)
        } else {
            Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().fill(.black.opacity(0.25)))
                .overlay(Capsule().strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
        }
    }

    private var themeControl: some View {
        VStack(alignment: .trailing, spacing: 10) {
            if model.pickerOpen {
                VStack(alignment: .leading, spacing: 6) {
                    // Fifteen rows would run off a small screen: two columns of names, the
                    // current theme's note underneath, each note also on hover.
                    HStack(alignment: .top, spacing: 2) {
                        themeColumn(Array(LyricTheme.allCases.prefix(8)))
                        themeColumn(Array(LyricTheme.allCases.dropFirst(8)))
                    }
                    Text(model.theme.note)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(width: 300, alignment: .leading)
                        .padding(.horizontal, 10)
                    Text("← → 也可以切换")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.horizontal, 10)
                }
                .padding(8)
                .background(
                    .ultraThinMaterial,
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
                .transition(.opacity.combined(with: .offset(y: 8)))
            }
            StageRoundButton(
                symbol: "slider.horizontal.3", help: "歌词动画：\(model.theme.name)", size: 44
            ) {
                withAnimation(.easeOut(duration: 0.2)) { model.pickerOpen.toggle() }
            }
        }
    }
}

extension StageChrome {
    fileprivate func themeColumn(_ themes: [LyricTheme]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(themes) { theme in
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { model.theme = theme }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: theme.symbol)
                            .font(.system(size: 12, weight: .medium))
                            .frame(width: 18)
                        Text(theme.name)
                            .font(.system(size: 13, weight: .semibold))
                        Spacer(minLength: 4)
                        if model.theme == theme {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10, weight: .bold))
                        }
                    }
                    .foregroundStyle(.white.opacity(model.theme == theme ? 0.96 : 0.78))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(width: 150, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(.white.opacity(model.theme == theme ? 0.1 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(theme.note)
            }
        }
    }
}

private struct StageRoundButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 36
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(.white.opacity(hovering ? 0.95 : 0.72))
                .frame(width: size, height: size)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

private struct StagePlainButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(hovering ? 0.95 : 0.7))
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

// MARK: - drawing

/// What the stage knows about the song beyond its words: names and the sleeve.
struct StageTrack {
    var title = ""
    var artist = ""
    var album = ""
    /// The sleeve as it arrived, for themes that show it.
    var artwork: NSImage?
    /// The same sleeve already blurred, for themes that lay it under everything.
    var backdrop: NSImage?
}

/// Everything one frame needs, worked out once and handed to the theme.
struct StageFrame {
    let size: CGSize
    /// The song's position, seconds.
    let time: Double
    /// Scenery time: runs while the music does and holds while it is paused, the way
    /// Folia freezes its loops on pause.
    let clock: Double
    let lyrics: Lyrics
    /// Changes whenever the sheet does; themes drop their cached layouts on it.
    let sheetID: String
    let palette: StagePalette
    /// The island's six bands, low first, 0…1; flat when nothing is playing.
    let bars: [Double]
    let live: Bool
    var track = StageTrack()

    var width: CGFloat { size.width }
    var height: CGFloat { size.height }
    var centre: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }
    /// Proportion of a 1000pt-tall screen, for sizes that should look the same everywhere.
    var unit: CGFloat { max(0.6, min(size.height, size.width * 0.625) / 1000) }

    var currentIndex: Int? { lyrics.lineIndex(at: time) }

    /// The line on stage: the current one; the next one in the last fifth of a second before
    /// it starts, as its first word comes in early; or the first when it is about to begin,
    /// so the opening line warms up instead of popping in.
    var shownIndex: Int? {
        let upcoming = (currentIndex ?? -1) + 1
        if upcoming > 0, upcoming < lyrics.lines.count, lyrics.lines[upcoming].start - time < 0.2 {
            return upcoming
        }
        if let index = currentIndex { return index }
        guard let first = lyrics.lines.first, first.start - time < 0.8 else { return nil }
        return 0
    }

    /// Folia's interlude: a gap of more than three seconds between lines, or before the
    /// first, is a line of its own, from just after the last word to just before the next.
    var interlude: (start: Double, end: Double)? {
        guard let index = currentIndex else {
            guard let first = lyrics.lines.first, first.start > 3 else { return nil }
            return (0.5, first.start - 0.5)
        }
        let line = lyrics.lines[index]
        let next = index + 1 < lyrics.lines.count ? lyrics.lines[index + 1].start : nil
        if line.isInterlude { return (line.start, (next ?? line.end) - 0.05) }
        guard let next, next - line.end > 3 else { return nil }
        return (line.end + 0.05, next - 0.05)
    }

    /// Inside an interlude: once the line before it has rested a moment, and until the next
    /// line's first word starts to come in.
    var inInterlude: Bool {
        guard let span = interlude else { return false }
        let resting = currentIndex.map { !lyrics.lines[$0].isInterlude } ?? false
        return time >= span.start + (resting ? 0.75 : 0) && time < span.end - 0.15
    }

    /// The low bands' energy, for scenery that breathes with the bass.
    var energy: Double {
        guard live, !bars.isEmpty else { return 0 }
        return bars.reduce(0, +) / Double(bars.count)
    }

    func band(_ index: Int) -> Double {
        guard live, bars.indices.contains(index) else { return 0 }
        return bars[index]
    }
}

protocol StageRenderer: AnyObject {
    /// Whether the shared drifting shapes go behind this theme.
    var drawsScenery: Bool { get }
    /// Whether the shared translation line goes under it.
    var showsSubtitle: Bool { get }
    /// Whether that line is set in the theme's serif, as Folia sets it in the lyrics' font.
    var subtitleSerif: Bool { get }
    func draw(_ context: inout GraphicsContext, _ frame: StageFrame)
}

extension StageRenderer {
    var subtitleSerif: Bool { false }
}

/// Owns the per-frame state: the scenery clock, the colour blend, one renderer per theme.
/// Not main-actor bound: it is only ever reached from inside the canvas.
final class StageDirector {
    private var clockSeconds: Double = 0
    private var lastDate: Date?
    private let blend = StagePaletteBlend()
    private let scenery = StageScenery()
    private var renderers: [LyricTheme: StageRenderer] = [:]
    private var shownTheme: LyricTheme?
    private var themeChangedAt: Double = -10
    /// The sleeve tone the cached palette was made from; the palette is only worked out
    /// again when the song's sleeve changes, not on every frame.
    private var paletteSource: NSColor?
    private var paletteHasCover = false
    private var coverPalette = StagePalette.standard

    func draw(
        _ context: inout GraphicsContext, size: CGSize, date: Date, theme: LyricTheme,
        nowPlaying np: NowPlaying, lyrics: Lyrics, bars: [Double], live: Bool
    ) {
        let wall = date.timeIntervalSinceReferenceDate
        if let lastDate, np.advancing {
            clockSeconds += min(0.1, max(0, date.timeIntervalSince(lastDate)))
        }
        lastDate = date
        if shownTheme != theme {
            if shownTheme != nil { themeChangedAt = wall }
            shownTheme = theme
        }

        let hasCover = np.coverSmall != nil
        if hasCover != paletteHasCover || paletteSource != np.tint {
            paletteHasCover = hasCover
            paletteSource = np.tint
            coverPalette = StagePalette.from(cover: hasCover ? np.tint : nil)
        }
        let palette = blend.palette(toward: coverPalette, wall: wall)
        let frame = StageFrame(
            size: size, time: np.liveElapsed, clock: clockSeconds, lyrics: lyrics,
            sheetID: Self.identity(of: lyrics), palette: palette,
            bars: bars, live: live && np.isPlaying,
            track: StageTrack(
                title: np.title, artist: np.artist, album: np.album,
                artwork: np.artwork, backdrop: np.backdrop))

        let renderer = self.renderer(for: theme)
        StageGround.draw(&context, frame, still: theme == .still)
        if renderer.drawsScenery {
            scenery.draw(&context, frame, seed: np.title)
        }
        renderer.draw(&context, frame)
        if renderer.showsSubtitle {
            StageSubtitle.draw(&context, frame, serif: renderer.subtitleSerif)
        }

        // A theme switch comes up out of a short dip rather than cutting.
        let switchAge = wall - themeChangedAt
        if switchAge < 0.45 {
            let p = switchAge / 0.45
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(.black.opacity(0.85 * (1 - StageMotion.easeOut(p)))))
        }
    }

    private func renderer(for theme: LyricTheme) -> StageRenderer {
        if let existing = renderers[theme] { return existing }
        let made: StageRenderer
        switch theme {
        case .classic: made = ClassicStage()
        case .tilt: made = TiltStage()
        case .partita: made = PartitaStage()
        case .cadenza: made = CadenzaStage()
        case .fume: made = FumeStage()
        case .claddagh: made = CladdaghStage()
        case .monet: made = MonetStage()
        case .pendolo: made = PendoloStage()
        case .cappella: made = CappellaStage()
        case .diorama: made = DioramaStage()
        case .sonnet: made = SonnetStage()
        case .tempera: made = TemperaStage()
        case .lumiere: made = LumiereStage()
        case .hanabi: made = HanabiStage()
        case .still: made = StillStage()
        }
        renderers[theme] = made
        return made
    }

    private static func identity(of lyrics: Lyrics) -> String {
        "\(lyrics.source.rawValue)|\(lyrics.lines.count)|\(lyrics.lines.first?.text ?? "")|"
            + "\(lyrics.lines.last?.start ?? 0)"
    }
}

// MARK: - colour

struct StageRGB: Equatable {
    var r: Double
    var g: Double
    var b: Double

    init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    init(hue: Double, saturation: Double, brightness: Double) {
        let color = NSColor(
            calibratedHue: hue, saturation: min(1, max(0, saturation)),
            brightness: min(1, max(0, brightness)), alpha: 1
        ).usingColorSpace(.sRGB) ?? .white
        self.init(Double(color.redComponent), Double(color.greenComponent), Double(color.blueComponent))
    }

    func color(_ opacity: Double = 1) -> Color {
        Color(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }

    static func mix(_ a: StageRGB, _ b: StageRGB, _ t: Double) -> StageRGB {
        let t = min(1, max(0, t))
        return StageRGB(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t)
    }
}

/// Folia lets an AI pick each song's colours. DI takes them from the sleeve instead: the
/// ground is the sleeve's hue sunk almost to black, the word being sung is the same hue
/// at full strength. A grey or missing sleeve gets Folia's own navy and gold.
struct StagePalette: Equatable {
    var ground: StageRGB
    var deep: StageRGB
    var ink: StageRGB
    var accent: StageRGB
    var shape: StageRGB
    var subtitle: StageRGB

    static let standard = StagePalette(
        ground: StageRGB(0.075, 0.098, 0.18),
        deep: StageRGB(0.027, 0.04, 0.086),
        ink: StageRGB(0.93, 0.93, 0.95),
        accent: StageRGB(0.98, 0.76, 0.2),
        shape: StageRGB(0.17, 0.3, 0.45),
        subtitle: StageRGB(0.33, 0.62, 0.86))

    static func from(cover tint: NSColor?) -> StagePalette {
        guard let tint = tint?.usingColorSpace(.sRGB) else { return .standard }
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        tint.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        let h = Double(hue)
        let s = Double(saturation)
        guard s > 0.14 else { return .standard }
        return StagePalette(
            ground: StageRGB(hue: h, saturation: min(0.62, s * 0.9), brightness: 0.14),
            deep: StageRGB(hue: h, saturation: min(0.7, s), brightness: 0.05),
            ink: StageRGB(hue: h, saturation: 0.05, brightness: 0.95),
            accent: StageRGB(hue: h, saturation: max(0.55, min(0.88, s + 0.2)), brightness: 1),
            shape: StageRGB(hue: h, saturation: min(0.6, s), brightness: 0.48),
            subtitle: StageRGB(hue: h, saturation: max(0.32, s * 0.7), brightness: 0.9))
    }

    static func mix(_ a: StagePalette, _ b: StagePalette, _ t: Double) -> StagePalette {
        StagePalette(
            ground: .mix(a.ground, b.ground, t), deep: .mix(a.deep, b.deep, t),
            ink: .mix(a.ink, b.ink, t), accent: .mix(a.accent, b.accent, t),
            shape: .mix(a.shape, b.shape, t), subtitle: .mix(a.subtitle, b.subtitle, t))
    }
}

/// A new song's colours arrive over a second and a half, as Folia's do.
final class StagePaletteBlend {
    private var from = StagePalette.standard
    private var to = StagePalette.standard
    private var changedAt: Double = -100
    private var started = false

    func palette(toward target: StagePalette, wall: Double) -> StagePalette {
        if !started {
            started = true
            from = target
            to = target
        } else if target != to {
            from = current(wall)
            to = target
            changedAt = wall
        }
        return current(wall)
    }

    private func current(_ wall: Double) -> StagePalette {
        StagePalette.mix(from, to, StageMotion.easeInOut((wall - changedAt) / 1.5))
    }
}

// MARK: - shared scenery

enum StageGround {
    /// The sleeve's colour in the middle sinking to near black at the edges.
    static func draw(_ context: inout GraphicsContext, _ frame: StageFrame, still: Bool) {
        let rect = CGRect(origin: .zero, size: frame.size)
        let radius = hypot(frame.width, frame.height) / 2
        let lift = 0.04 * frame.energy
        context.fill(
            Path(rect),
            with: .radialGradient(
                Gradient(colors: [
                    StageRGB.mix(frame.palette.ground, frame.palette.ink, lift).color(),
                    frame.palette.deep.color(),
                ]),
                center: frame.centre, startRadius: 0, endRadius: radius))
        context.fill(
            Path(rect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: .clear, location: 0.4),
                    .init(color: .black.opacity(still ? 0.65 : 0.5), location: 1),
                ]),
                center: frame.centre, startRadius: 0, endRadius: radius))
    }
}

/// Folia's common background: a few outlined and filled circles, squares, triangles and
/// crosses drifting and turning slowly, each breathing with its own band of the music,
/// and motes rising and fading.
final class StageScenery {
    private struct Figure {
        enum Kind: Int { case circle, square, triangle, cross }
        let kind: Kind
        let x: Double
        let y: Double
        let size: Double
        let period: Double
        let phase: Double
        let opacity: Double
        let filled: Bool
        let direction: Double
        let rotation: Double
    }

    private struct Mote {
        let x: Double
        let y: Double
        let size: Double
        let period: Double
        let phase: Double
        let opacity: Double
    }

    private var seed = "\u{0}"
    private var shapes: [Figure] = []
    private var motes: [Mote] = []

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame, seed: String) {
        if seed != self.seed { rebuild(seed) }
        let unit = frame.unit
        let color = frame.palette.shape

        for shape in shapes {
            let turn = frame.clock / shape.period + shape.phase
            let swing = CGFloat(cos(turn * 2 * .pi) * shape.direction) * unit
            let x = CGFloat(shape.x) * frame.width - 15 * swing
            let y = CGFloat(shape.y) * frame.height + 30 * swing
            let band: Double
            switch shape.kind {
            case .circle: band = (frame.band(0) + frame.band(1)) / 2
            case .square: band = frame.band(2)
            case .triangle: band = frame.band(3)
            case .cross: band = frame.band(5)
            }
            let side = CGFloat(shape.size * (0.95 + 0.4 * band)) * unit
            // A copy of the context, not a layer: the state is the copy's own, and nothing
            // has to be composited off screen for a shape this plain.
            var layer = context
            layer.translateBy(x: x, y: y)
            layer.rotate(by: .degrees(shape.rotation + 360 * turn * shape.direction))
            layer.opacity = shape.opacity
            let box = CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
            let ink = GraphicsContext.Shading.color(color.color())
            switch shape.kind {
            case .circle:
                let path = Path(ellipseIn: box)
                if shape.filled {
                    layer.fill(path, with: ink)
                } else {
                    layer.stroke(path, with: ink, lineWidth: 1)
                }
            case .square:
                let path = Path(box)
                if shape.filled {
                    layer.fill(path, with: ink)
                } else {
                    layer.stroke(path, with: ink, lineWidth: 1)
                }
            case .triangle:
                var path = Path()
                path.move(to: CGPoint(x: 0, y: box.minY))
                path.addLine(to: CGPoint(x: box.maxX, y: box.maxY))
                path.addLine(to: CGPoint(x: box.minX, y: box.maxY))
                path.closeSubpath()
                layer.fill(path, with: ink)
            case .cross:
                let arm = side * 0.3
                var path = Path()
                path.addRect(CGRect(x: -arm / 2, y: -side / 2, width: arm, height: side))
                path.addRect(CGRect(x: -side / 2, y: -arm / 2, width: side, height: arm))
                layer.rotate(by: .degrees(45))
                layer.fill(path, with: ink)
            }
        }

        for mote in motes {
            let cycle = (frame.clock / mote.period + mote.phase).truncatingRemainder(dividingBy: 1)
            let alpha = mote.opacity * sin(cycle * .pi)
            let r = CGFloat(mote.size) * unit
            let x = CGFloat(mote.x) * frame.width
            let y = CGFloat(mote.y) * frame.height - 100 * unit * CGFloat(cycle)
            context.fill(
                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                with: .color(frame.palette.subtitle.color(alpha)))
        }
    }

    private func rebuild(_ seed: String) {
        self.seed = seed
        var random = StageRandom(seed: StageRandom.hash(seed))
        shapes = (0..<16).map { _ in
            Figure(
                kind: Figure.Kind(rawValue: Int(random.next() * 4)) ?? .circle,
                x: random.next(), y: random.next(),
                size: 40 + random.next() * 150,
                period: 22 + random.next() * 22,
                phase: random.next(),
                opacity: 0.05 + random.next() * 0.12,
                filled: random.next() > 0.45,
                direction: random.next() > 0.5 ? 1 : -1,
                rotation: random.next() * 360)
        }
        motes = (0..<28).map { _ in
            Mote(
                x: random.next(), y: 0.15 + random.next() * 0.85,
                size: 0.8 + random.next() * 1.6,
                period: 7 + random.next() * 9,
                phase: random.next(),
                opacity: 0.12 + random.next() * 0.3)
        }
    }
}

/// The current line's translation, low in the middle, as Folia's subtitle overlay: small, in
/// the secondary colour at 0.6, in the lyrics' own family, rising 20 pt into place.
/// For the placeholder sheet, the artist sits there instead.
enum StageSubtitle {
    static func draw(_ context: inout GraphicsContext, _ frame: StageFrame, serif: Bool) {
        guard !frame.inInterlude, let index = frame.currentIndex else { return }
        let line = frame.lyrics.lines[index]
        guard let translation = line.translation, !translation.isEmpty else { return }
        let rise = StageMotion.easeOut((frame.time - line.start + 0.05) / 0.24)
        let size = 19.2 * max(1, frame.unit)
        let font = serif ? StageText.serif(size, .regular) : StageText.sans(size, .medium)
        let text = context.resolve(
            Text(translation).font(font).foregroundColor(frame.palette.subtitle.color()))
        var layer = context
        layer.opacity = 0.6 * rise
        layer.addFilter(.shadow(color: frame.palette.deep.color(0.6), radius: 3))
        layer.draw(
            text,
            at: CGPoint(
                x: frame.width / 2,
                y: frame.height - max(128, frame.height * 0.15) + 20 * CGFloat(1 - rise)),
            anchor: .center)
    }
}

// MARK: - shared helpers

enum StageMotion {
    static func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

    static func progress(_ time: Double, from start: Double, to end: Double) -> Double {
        guard end > start else { return time >= start ? 1 : 0 }
        return clamp((time - start) / (end - start))
    }

    static func easeOut(_ t: Double) -> Double {
        let t = clamp(t)
        return 1 - pow(1 - t, 3)
    }

    static func easeIn(_ t: Double) -> Double {
        let t = clamp(t)
        return t * t * t
    }

    static func easeInOut(_ t: Double) -> Double {
        let t = clamp(t)
        return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    /// Overshoots a little before it lands.
    static func easeOutBack(_ t: Double) -> Double {
        let t = clamp(t)
        let c1 = 1.70158
        let c3 = c1 + 1
        return 1 + c3 * pow(t - 1, 3) + c1 * pow(t - 1, 2)
    }

    static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: Double) -> CGFloat {
        a + (b - a) * CGFloat(t)
    }

    /// Where a piece is in its own life at `time`. A piece shorter than `minimum` is held
    /// lit that long, so a fast run of syllables still reads one by one.
    static func state(of word: LyricWord, at time: Double, minimum: Double = 0.18) -> StagePieceState {
        if time < word.start { return .waiting }
        if time < max(word.end, word.start + minimum) { return .active }
        return .passed
    }

    /// When a piece stops being the one sung, with the same minimum.
    static func activeEnd(_ word: LyricWord, minimum: Double = 0.18) -> Double {
        max(word.end, word.start + minimum)
    }

    /// How lit a piece is: rises and falls over its own singing, then keeps a quarter
    /// as afterglow — the curve Folia's 倾诉 uses for each character.
    static func pulse(_ time: Double, _ word: LyricWord) -> Double {
        let duration = min(0.9, max(0.2, word.end - word.start))
        let elapsed = time - word.start
        if elapsed < 0 { return 0 }
        if elapsed <= duration { return sin(elapsed / duration * .pi) }
        let after = elapsed - duration
        let ramp = duration * 1.2
        return after >= ramp ? 0.25 : 0.25 * after / ramp
    }
}

enum StagePieceState {
    case waiting, active, passed
}

/// The sleeve, for themes that show it.
enum StageArt {
    /// `image` filling `rect` (the longer side cropped), seen through `clip` when given.
    static func draw(
        _ context: inout GraphicsContext, _ image: NSImage, filling rect: CGRect,
        clip: Path? = nil, opacity: Double = 1
    ) {
        let size = image.size
        guard size.width > 0, size.height > 0, opacity > 0.004 else { return }
        let scale = max(rect.width / size.width, rect.height / size.height)
        let drawn = CGRect(
            x: rect.midX - size.width * scale / 2, y: rect.midY - size.height * scale / 2,
            width: size.width * scale, height: size.height * scale)
        var layer = context
        layer.clip(to: clip ?? Path(rect))
        layer.opacity = opacity
        layer.draw(Image(nsImage: image), in: drawn)
    }

    /// One cell of the sleeve cut into `grid` × `grid`, filling `rect`: how one sleeve
    /// becomes several different-looking avatars.
    static func drawCell(
        _ context: inout GraphicsContext, _ image: NSImage, cell: Int, grid: Int,
        in rect: CGRect, clip: Path
    ) {
        let column = CGFloat(cell % grid)
        let row = CGFloat(cell / grid)
        let whole = CGRect(
            x: rect.minX - column * rect.width, y: rect.minY - row * rect.height,
            width: rect.width * CGFloat(grid), height: rect.height * CGFloat(grid))
        var layer = context
        layer.clip(to: clip)
        layer.draw(Image(nsImage: image), in: whole)
    }
}

/// Dots gathered by brightness, so a field of hundreds of them is a handful of fills.
struct StageDots {
    private var paths: [Path]

    init(levels: Int = 8) {
        paths = Array(repeating: Path(), count: max(1, levels))
    }

    mutating func add(_ point: CGPoint, radius: CGFloat, alpha: Double) {
        guard alpha > 0.015, radius > 0 else { return }
        let level = min(paths.count - 1, Int(min(1, alpha) * Double(paths.count)))
        paths[level].addEllipse(in: CGRect(
            x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
    }

    func fill(_ context: inout GraphicsContext, _ color: StageRGB) {
        for (level, path) in paths.enumerated() where !path.isEmpty {
            context.fill(path, with: .color(color.color((Double(level) + 0.5) / Double(paths.count))))
        }
    }
}

/// A small seeded generator, so a line lays out the same way on every frame.
struct StageRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    init(line: LyricLine, salt: UInt64 = 0) {
        let ms = UInt64(max(0, line.start * 1000))
        self.init(seed: ms &* 0x2545_F491_4F6C_DD1D &+ UInt64(line.id) &+ salt &* 0x9E37)
    }

    mutating func next() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(1 << 53)
    }

    /// -1…1.
    mutating func signed() -> Double { next() * 2 - 1 }

    static func hash(_ text: String) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in text.utf8 {
            value ^= UInt64(byte)
            value = value &* 0x100_0000_01B3
        }
        return value
    }
}

/// A piece of a line as the themes draw it.
struct StagePiece {
    var word: LyricWord
    /// The text without its trailing space.
    var text: String
    /// A word space follows it (Latin).
    var spaced: Bool
    var cjk: Bool

    var isPunctuation: Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0)
        }
    }
}

/// A word as 流光 and 云阶 move it: one timed Latin word, or a few CJK characters that read
/// as one, each still lit by its own timing.
struct StageWord {
    var pieces: [StagePiece]

    var start: Double { pieces.first?.word.start ?? 0 }
    var end: Double { pieces.map(\.word.end).max() ?? start }
    var spaced: Bool { pieces.last?.spaced ?? false }
    var cjk: Bool { pieces.first?.cjk ?? false }
}

enum StageText {
    /// Folia's lyrics are set in a Mincho; Songti is the Mac's own.
    static func serif(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        Font.custom("Songti SC", size: size).weight(weight)
    }

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }

    /// The line's pieces, optionally with every CJK character on its own, its time
    /// shared evenly within the word it came from.
    static func pieces(of line: LyricLine, splitCJK: Bool) -> [StagePiece] {
        var pieces: [StagePiece] = []
        for word in line.words {
            let trimmed = word.text.trimmingCharacters(in: .whitespaces)
            let spaced = word.text.last == " "
            guard !trimmed.isEmpty else {
                if !pieces.isEmpty { pieces[pieces.count - 1].spaced = true }
                continue
            }
            let characters = Array(trimmed)
            if splitCJK, characters.count > 1, characters.allSatisfy({ $0.isCJK }) {
                let step = (word.end - word.start) / Double(characters.count)
                for (index, character) in characters.enumerated() {
                    let start = word.start + step * Double(index)
                    pieces.append(StagePiece(
                        word: LyricWord(text: String(character), start: start, end: start + step),
                        text: String(character), spaced: false, cjk: true))
                }
                if spaced { pieces[pieces.count - 1].spaced = true }
            } else {
                pieces.append(StagePiece(
                    word: word, text: trimmed, spaced: spaced,
                    cjk: characters.first?.isCJK == true))
            }
        }
        return pieces
    }

    /// The line as words a reader would see: Latin words as timed, and each run of CJK
    /// characters cut where the system's word breaker cuts it, so "刘海里住着" moves as
    /// 刘海 · 里 · 住着 rather than five loose characters. Punctuation stays on the word
    /// before it. Every character keeps its own timing.
    static func words(of line: LyricLine) -> [StageWord] {
        let pieces = pieces(of: line, splitCJK: true)
        var words: [StageWord] = []
        var index = 0
        while index < pieces.count {
            let piece = pieces[index]
            if piece.isPunctuation, !words.isEmpty {
                words[words.count - 1].pieces.append(piece)
                index += 1
                continue
            }
            guard piece.cjk else {
                words.append(StageWord(pieces: [piece]))
                index += 1
                continue
            }
            var end = index + 1
            while end < pieces.count, pieces[end].cjk, !pieces[end - 1].spaced { end += 1 }
            for group in segment(Array(pieces[index..<end])) {
                if group.allSatisfy(\.isPunctuation), !words.isEmpty {
                    words[words.count - 1].pieces += group
                } else {
                    words.append(StageWord(pieces: group))
                }
            }
            index = end
        }
        return words
    }

    /// Cuts a run of CJK pieces into words, none longer than four characters.
    private static func segment(_ run: [StagePiece]) -> [[StagePiece]] {
        guard run.count > 1 else { return [run] }
        let text = run.map(\.text).joined()
        var owner: [Int] = []
        for (index, piece) in run.enumerated() {
            owner += Array(repeating: index, count: piece.text.count)
        }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        if text.unicodeScalars.contains(where: { (0x3040...0x30FF).contains($0.value) }) {
            tokenizer.setLanguage(.japanese)
        } else if text.unicodeScalars.contains(where: { (0xAC00...0xD7AF).contains($0.value) }) {
            tokenizer.setLanguage(.korean)
        } else {
            tokenizer.setLanguage(.simplifiedChinese)
        }
        var starts = Set<Int>()
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let offset = text.distance(from: text.startIndex, to: range.lowerBound)
            if offset < owner.count { starts.insert(owner[offset]) }
            return true
        }
        var groups: [[StagePiece]] = []
        for (index, piece) in run.enumerated() {
            let opens = starts.contains(index) && !piece.isPunctuation
            if groups.isEmpty || opens || groups[groups.count - 1].count >= 4 {
                groups.append([piece])
            } else {
                groups[groups.count - 1].append(piece)
            }
        }
        return groups
    }

    /// Widths of the pieces at `font`, and the space after each at `size`.
    static func measure(
        _ context: GraphicsContext, _ pieces: [StagePiece], font: Font, size: CGFloat
    ) -> (widths: [CGFloat], gaps: [CGFloat]) {
        (pieces.map { width(context, $0.text, font) }, pieces.map { gap(after: $0, size: size) })
    }

    /// Draws a piece lit from the left up to `progress` of its width: `base` under, `lit`
    /// over the sung part — the karaoke sweep. The point is the piece's leading baseline
    /// corner given by `anchor`.
    static func drawSweep(
        _ context: inout GraphicsContext, _ text: String, font: Font, width: CGFloat,
        base: Color, lit: Color, progress: Double, at point: CGPoint,
        anchor: UnitPoint = .leading, glow: Color? = nil, glowRadius: CGFloat = 0
    ) {
        draw(&context, text, font: font, color: base, at: point, anchor: anchor)
        guard progress > 0.001 else { return }
        let left = point.x - width * anchor.x
        var clipped = context
        clipped.clip(to: Path(CGRect(
            x: left - 4, y: point.y - 400, width: width * CGFloat(min(1, progress)) + 4, height: 800)))
        draw(&clipped, text, font: font, color: lit, at: point, anchor: anchor,
             glow: glow, glowRadius: glowRadius)
    }

    static func width(_ context: GraphicsContext, _ text: String, _ font: Font) -> CGFloat {
        context.resolve(Text(text).font(font))
            .measure(in: CGSize(width: 100_000, height: 100_000)).width
    }

    /// The space after a piece at a given size.
    static func gap(after piece: StagePiece, size: CGFloat) -> CGFloat {
        if piece.spaced { return size * 0.28 }
        return piece.cjk ? size * 0.03 : size * 0.06
    }

    /// Greedy rows no wider than `limit`; widths include any scale the caller allows for.
    static func wrap(_ widths: [CGFloat], gaps: [CGFloat], limit: CGFloat) -> [Range<Int>] {
        var rows: [Range<Int>] = []
        var start = 0
        var running: CGFloat = 0
        for index in widths.indices {
            let add = (index == start ? 0 : gaps[index - 1]) + widths[index]
            if index > start, running + add > limit {
                rows.append(start..<index)
                start = index
                running = widths[index]
            } else {
                running += add
            }
        }
        if start < widths.count { rows.append(start..<widths.count) }
        return rows
    }

    /// Draws one piece of text centred on `point` with the given transform, colour and
    /// glow. It draws through a copy of the context, so the transform and the filters
    /// stay with this piece, without compositing a layer off screen for every character.
    /// `squash` narrows it along its own baseline, as type turned away from the viewer.
    static func draw(
        _ context: inout GraphicsContext, _ text: String, font: Font, color: Color,
        at point: CGPoint, anchor: UnitPoint = .center, scale: CGFloat = 1,
        rotation: Double = 0, shear: CGFloat = 0, opacity: Double = 1,
        glow: Color? = nil, glowRadius: CGFloat = 0, blur: CGFloat = 0, squash: CGFloat = 1
    ) {
        guard opacity > 0.004 else { return }
        let resolved = context.resolve(Text(text).font(font).foregroundColor(color))
        var layer = context
        layer.opacity = opacity
        if let glow, glowRadius > 0.5 {
            layer.addFilter(.shadow(color: glow, radius: glowRadius))
            layer.addFilter(.shadow(color: glow.opacity(0.6), radius: glowRadius * 0.4))
        }
        if blur > 0.3 { layer.addFilter(.blur(radius: blur)) }
        layer.translateBy(x: point.x, y: point.y)
        if rotation != 0 { layer.rotate(by: .degrees(rotation)) }
        if shear != 0 { layer.concatenate(CGAffineTransform(a: 1, b: 0, c: shear, d: 1, tx: 0, ty: 0)) }
        if scale != 1 || squash != 1 { layer.scaleBy(x: scale * squash, y: scale) }
        layer.draw(resolved, at: .zero, anchor: anchor)
    }

    /// Folia's interlude: six dots spread across the gap, each coming in as a word of 流光 does
    /// — springing in, swelling in the accent colour, then resting at one and a half times the
    /// size — so the row fills like a progress bar and tells how long until the singing comes
    /// back. They fade as the next line comes in.
    static func drawInterlude(_ context: inout GraphicsContext, _ frame: StageFrame) {
        guard let span = frame.interlude, span.end > span.start else { return }
        let unit = max(1, frame.unit)
        let size = min(72 * unit, max(36, frame.width * 0.06))
        let font = serif(size)
        let dot = width(context, ".", font)
        let spacing = dot + 48 * unit
        let step = (span.end - span.start) / 6
        let fade = StageMotion.clamp((span.end - 0.15 - frame.time) / 0.3)
        var random = StageRandom(seed: UInt64(max(0, span.start * 1000)))
        for index in 0..<6 {
            let start = span.start + Double(index) * step
            let word = StageWord(pieces: [StagePiece(
                word: LyricWord(text: ".", start: start, end: start + step), text: ".",
                spaced: false, cjk: false)])
            let lift = CGFloat(random.signed()) * 7.5 * unit
            let entry = CGSize(
                width: CGFloat(random.signed()) * 100 * unit, height: CGFloat(random.signed()) * 50 * unit)
            guard let pose = StageGlow.pose(
                frame.time, word, scale: 1.5, rotation: 0, passedRotation: 0, entry: entry)
            else { continue }
            StageGlow.draw(
                &context, word, offsets: [0], width: dot, font: font,
                centre: CGPoint(
                    x: frame.centre.x + (CGFloat(index) - 2.5) * spacing, y: frame.centre.y + lift),
                pose: pose, time: frame.time, palette: frame.palette, unit: frame.unit, opacity: fade)
        }
    }
}
