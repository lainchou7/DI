import AppKit
import SwiftUI

/// Development harnesses for the current settings center and music island.
@MainActor
enum RenderHarness {
    static var outDir: String {
        DIAppEnvironment.diagnosticURL("render").deletingPathExtension().path
    }

    private struct Scheme {
        let name: String
        let appearance: NSAppearance.Name
        let colorScheme: ColorScheme
        let backdrop: Double
    }

    private static let schemes = [
        Scheme(name: "light", appearance: .aqua, colorScheme: .light, backdrop: 0.90),
        Scheme(name: "dark", appearance: .darkAqua, colorScheme: .dark, backdrop: 0.18),
    ]

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        RenderMode.active = true
        try? FileManager.default.createDirectory(
            atPath: outDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: outDir)

        for scheme in schemes {
            app.appearance = NSAppearance(named: scheme.appearance)
            let model = SettingsModel(state: AppState())
            write(
                SettingsCenterView(model: model).frame(width: 780, height: 540),
                "settings-general", scheme)
            write(
                SettingsCenterView(model: model, initialSection: .permissions)
                    .frame(width: 780, height: 540),
                "settings-permissions", scheme)
            write(
                SettingsCenterView(model: model, initialSection: .about)
                    .frame(width: 780, height: 540),
                "settings-about", scheme)
        }

        FileHandle.standardOutput.write(Data("rendered → \(outDir)\n".utf8))
        exit(0)
    }

    private static func write(_ view: some View, _ name: String, _ scheme: Scheme) {
        let framed = view
            .padding(20)
            .background(Color(white: scheme.backdrop))
            .environment(\.colorScheme, scheme.colorScheme)
        let renderer = ImageRenderer(content: framed)
        renderer.scale = 2
        guard let image = renderer.nsImage,
            let tiff = image.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        else {
            FileHandle.standardError.write(
                Data("failed to render \(name)_\(scheme.name)\n".utf8))
            return
        }
        try? png.write(to: URL(fileURLWithPath: "\(outDir)/\(name)_\(scheme.name).png"))
    }

    /// Renders the current hover silhouette beside its flat-shouldered comparison.
    static func panelShapes() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(
            atPath: outDir, withIntermediateDirectories: true)

        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }),
            let left = screen.auxiliaryTopLeftArea,
            let right = screen.auxiliaryTopRightArea
        else {
            NSLog("DI: --panel-shapes needs the built-in notched display")
            exit(1)
        }
        let notchWidth = screen.frame.width - left.width - right.width
        let notchHeight = screen.safeAreaInsets.top
        let panel = CGSize(width: 330, height: notchHeight + PanelShape.notchPanelContent)
        let styles: [(String, String, CGFloat, CGFloat)] = [
            ("现在", "直壁带肩", PanelShape.notchBottomRadius, PanelShape.shoulder),
            ("对照", "无肩", PanelShape.notchBottomRadius, 0),
        ]

        let sheet = VStack(spacing: 30) {
            ForEach(styles, id: \.0) { style in
                VStack(spacing: 9) {
                    ZStack(alignment: .top) {
                        Rectangle().fill(Color(white: 0.42))
                            .frame(width: panel.width + 150, height: notchHeight)
                            .frame(maxHeight: .infinity, alignment: .top)
                        IslandSurface(bottomRadius: style.2, shoulder: style.3)
                            .fill(.black)
                            .frame(width: panel.width, height: panel.height)
                            .frame(maxHeight: .infinity, alignment: .top)
                        Rectangle()
                            .strokeBorder(
                                Color(red: 1, green: 0.42, blue: 0.30),
                                style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                            .frame(width: notchWidth, height: notchHeight)
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                    .frame(width: panel.width + 150, height: panel.height + 16)
                    Text("\(style.0) · \(style.1)　圆角 \(Int(style.2))"
                        + (style.3 > 0 ? " · 肩 \(Int(style.3))" : " · 无肩"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color(white: 0.35))
                }
            }
        }
        .padding(26)
        .background(Color(white: 0.90))

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 3
        let path = outDir + "/panel-shapes.png"
        if let image = renderer.nsImage,
            let tiff = image.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let png = rep.representation(using: .png, properties: [:])
        {
            try? png.write(to: URL(fileURLWithPath: path))
            print(path)
        }
        exit(0)
    }

    /// The notched display when there is one, as the harnesses have always used; otherwise
    /// the main display, where the island floats.
    private static var islandDemoScreen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first
    }

    /// Drives the real island through synthetic track changes.
    static func musicDemo() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.active = true

        guard let screen = islandDemoScreen else {
            NSLog("DI: --music-demo found no display")
            exit(1)
        }

        // Exercise the same status item and lifecycle as a normal DI Dev music session.
        let menuDelegate = MenuBarCollisionProtector.enabled ? AppDelegate() : nil
        let state = menuDelegate?.state ?? AppState()
        menuDelegate?.installStatusItem()
        // Parks the tray demo's files too, so the player opens with its dock — the pill
        // only exists while music and parked files are both there.
        if CommandLine.arguments.contains("--with-tray") {
            state.fileTray.add(trayDemoFiles())
        }
        let controller = NotchWindowController(state: state)
        controller.show(on: screen)
        let tracks = [
            ("I'm Tired of Feeling This Way", "MyKey"),
            ("this is what autumn feels like", "Kudasai"),
            ("太阳与地球", "橘子海"),
            ("デート", "ずっと真夜中でいいのに。"),
        ]
        let demoBundle = "com.lainchou.di.musicdemo"
        let sleeves: [NSColor] = [.systemOrange, .systemTeal, .systemPink, .systemIndigo]
        var index = 0

        func sleeve(_ i: Int, size: CGFloat) -> NSImage {
            let image = NSImage(size: CGSize(width: size, height: size))
            image.lockFocus()
            sleeves[i % sleeves.count].setFill()
            NSRect(x: 0, y: 0, width: size, height: size).fill()
            NSColor.white.withAlphaComponent(0.65).setFill()
            NSRect(x: size * 0.2, y: size * 0.2, width: size * 0.6, height: size * 0.25).fill()
            image.unlockFocus()
            return image
        }

        func present(_ i: Int) {
            var track = NowPlaying()
            track.title = tracks[i].0
            track.artist = tracks[i].1
            track.bundleID = demoBundle
            track.isPlaying = true
            track.isMusicApp = true
            track.mediaType = "music"
            track.duration = 210
            track.elapsed = 42
            track.sampledAt = Date()
            let startsMusic = !state.musicActive
            if startsMusic {
                state.beginMusicEntry()
                state.announcingTrack = true
            }
            state.nowPlaying = track

            if startsMusic {
                let hold = AppState.announceDuration(for: track.title)
                DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
                    MainActor.assumeIsolated {
                        guard state.nowPlaying.title == track.title else { return }
                        state.announcingTrack = false
                    }
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                MainActor.assumeIsolated {
                    guard state.nowPlaying.title == tracks[i].0 else { return }
                    var withArt = state.nowPlaying
                    withArt.coverSmall = sleeve(i, size: 24)
                    withArt.coverLarge = sleeve(i, size: 56)
                    if !CommandLine.arguments.contains("--no-tint") {
                        withArt.tint = sleeves[i % sleeves.count]
                        withArt.waveTint = sleeves[i % sleeves.count]
                    }
                    state.nowPlaying = withArt
                }
            }
        }

        let entryDemo = CommandLine.arguments.contains("--entry-demo")
        let period = CommandLine.arguments.contains("--rapid") ? 1.2 : 5.0
        func startPlaybackTimer() {
            Timer.scheduledTimer(withTimeInterval: period, repeats: true) { _ in
                MainActor.assumeIsolated {
                    index = (index + 1) % tracks.count
                    present(index)
                    state.announcingTrack = true
                    let hold = AppState.announceDuration(for: tracks[index].0)
                    DispatchQueue.main.asyncAfter(deadline: .now() + min(hold, period - 0.15)) {
                        MainActor.assumeIsolated { state.announcingTrack = false }
                    }
                }
            }
        }

        if CommandLine.arguments.contains("--recall-demo") {
            // One song, no skips: the resting island is folded away and called back over
            // and over, through the same intents a two-finger swipe up and down sends.
            present(0)
            Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { _ in
                MainActor.assumeIsolated {
                    controller.sendDemoIntent(.dismiss)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                        MainActor.assumeIsolated { controller.sendDemoIntent(.expand) }
                    }
                }
            }
        } else if entryDemo {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                MainActor.assumeIsolated {
                    present(0)
                    startPlaybackTimer()
                }
            }
        } else {
            present(0)
            startPlaybackTimer()
        }
        withExtendedLifetime(menuDelegate) { app.run() }
    }

    /// Repeatedly opens and closes the real music panel, including a mid-return reversal.
    static func hoverDemo() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.active = true

        guard let screen = islandDemoScreen else {
            NSLog("DI: --hover-demo found no display")
            exit(1)
        }

        let state = AppState()
        var track = NowPlaying()
        track.title = "Make your notch feel alive."
        track.artist = "DI Motion Study"
        let neteaseControls = CommandLine.arguments.contains("--netease-controls")
        track.bundleID = CommandLine.arguments.contains("--apple-controls")
            ? "com.apple.Music"
            : neteaseControls ? NeteaseLike.bundleID : "com.lainchou.di.hoverdemo"
        track.isPlaying = true
        track.isMusicApp = true
        track.mediaType = "music"
        track.duration = 210
        track.elapsed = 72
        track.sampledAt = Date()
        state.nowPlaying = track
        if neteaseControls {
            // Walks the heart through everything 网易云 can report, without touching it.
            let likes: [NeteaseLikeState] = [.liked, .notLiked, .needsAccess]
            var shown = 0
            state.neteaseLike = likes[shown]
            Timer.scheduledTimer(withTimeInterval: 1.6, repeats: true) { _ in
                MainActor.assumeIsolated {
                    shown = (shown + 1) % likes.count
                    state.neteaseLike = likes[shown]
                }
            }
        }

        let controller = NotchWindowController(state: state, automatesHover: true)
        controller.show(on: screen)
        app.run()
    }

    /// Replays the file tray's motion on a loop with a few generated files, so it can be
    /// watched and recorded without a real drag. The files live in a temporary folder and
    /// the harness tray never persists.
    /// Opens the real island onto the control page (D-085) with the real apps and displays
    /// in it. `--floating` puts it on a display without a notch; `--routes` then lists the
    /// first app's outputs; `--hud` instead closes the panel and steps the brightness HUD.
    /// Nothing is changed: no volume, output or brightness is set.
    static func controlDemo() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.active = true

        let floating = CommandLine.arguments.contains("--floating")
        guard let screen = floating
            ? NSScreen.screens.first(where: { $0.safeAreaInsets.top <= 0 })
            : islandDemoScreen
        else {
            NSLog("DI: --control-demo found no display")
            exit(1)
        }

        let state = AppState()
        AppAudioMixer.shared.start(evenInHarness: true)
        DisplayBrightness.shared.start(evenInHarness: true)
        let controller = NotchWindowController(state: state)
        controller.show(on: screen)

        func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                MainActor.assumeIsolated { work() }
            }
        }
        if CommandLine.arguments.contains("--windows") {
            // The menu bar's two windows, side by side, in the asked-for appearance.
            let appearance = NSAppearance(
                named: CommandLine.arguments.contains("--dark") ? .darkAqua : .aqua)
            for (index, kind) in [ControlWindowController.Kind.sound, .displays].enumerated() {
                let window = ControlWindowController(kind: kind)
                window.window?.appearance = appearance
                window.show()
                if let frame = window.window?.frame, let visible = NSScreen.main?.visibleFrame {
                    window.window?.setFrameOrigin(NSPoint(
                        x: visible.minX + 40 + CGFloat(index) * (frame.width + 24),
                        y: visible.maxY - frame.height - 40))
                }
                demoWindows.append(window)
            }
        } else if CommandLine.arguments.contains("--hud"), let display = screen.displayID {
            var level = 0.25
            var rising = true
            Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { _ in
                MainActor.assumeIsolated {
                    level += rising ? 0.0625 : -0.0625
                    if level >= 1 || level <= 0.25 { rising.toggle() }
                    IslandHUD.shared.show(
                        display: display, symbol: level < 0.5 ? "sun.min.fill" : "sun.max.fill",
                        level: min(1, max(0, level)))
                }
            }
        } else {
            after(0.8) { controller.sendDemoIntent(.expand) }
            if CommandLine.arguments.contains("--routes") {
                after(2.4) {
                    withAnimation(ControlPagePanel.switchAnimation) {
                        ControlCenter.shared.routeApp = AppAudioMixer.shared.apps.first?.id
                    }
                }
            }
        }
        app.run()
    }

    /// Keeps the control demo's windows alive for as long as it runs.
    private static var demoWindows: [ControlWindowController] = []

    /// Opens the full-screen lyric stage (D-086) on a synthetic, word-timed sheet that
    /// loops every 40 seconds, without the network and without a real player.
    /// `--theme <name>` picks the first theme by its raw name (classic, tilt, … hanabi,
    /// still), `--cycle` moves to the next theme on every loop, `--cover-hue 0…1` tints the
    /// stage as a sleeve of that hue would. A made-up sleeve stands in for the cover in the
    /// themes that show one.
    static func stageDemo() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.active = true

        let arguments = CommandLine.arguments
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
                return nil
            }
            return arguments[index + 1]
        }

        let state = AppState()
        var track = NowPlaying()
        track.title = "刘海里的小岛"
        track.artist = "DI Stage Study"
        track.bundleID = "com.lainchou.di.stagedemo"
        track.isPlaying = true
        track.isMusicApp = true
        track.mediaType = "music"
        track.duration = 40
        let hue = value(after: "--cover-hue").flatMap(Double.init)
        if let hue {
            track.tint = NSColor(calibratedHue: hue, saturation: 0.6, brightness: 0.85, alpha: 1)
            track.coverSmall = NSImage(size: NSSize(width: 1, height: 1))
        }
        let sleeve = stageSleeve(hue: hue ?? 0.6)
        track.artwork = sleeve
        track.backdrop = NowPlaying.blurred(sleeve)

        func restart() {
            track.elapsed = 0
            track.sampledAt = Date()
            state.nowPlaying = track
            LyricStage.shared.model.lyrics.inject(
                stageDemoSheet, title: track.title, artist: track.artist)
        }
        restart()
        if let name = value(after: "--theme"), let theme = LyricTheme(rawValue: name) {
            LyricStage.shared.model.theme = theme
        }
        LyricStage.shared.open(state: state, displayID: nil)

        let cycles = arguments.contains("--cycle")
        Timer.scheduledTimer(withTimeInterval: 40, repeats: true) { _ in
            MainActor.assumeIsolated {
                if cycles { LyricStage.shared.model.cycleTheme(1) }
                restart()
            }
        }
        app.run()
    }

    /// Draws the stage's themes on the demo sheet into JPEGs, with no window and no screen:
    /// how the stage is looked at from somewhere without a display, such as a CI runner.
    /// `--stage-render <folder>` writes `<theme>-<tenths of a second>.jpg` at 1512×982 for
    /// six moments of the sheet (a line being sung, a Latin line, a CJK line with a space,
    /// the interlude, a line with a translation, a line long enough to break), and 流光
    /// under two sleeve colours. `--stage-times 17.2,18.4,…` picks other seconds.
    static func stageRender() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        RenderMode.active = true

        let arguments = CommandLine.arguments
        var folder = outDir + "/stage"
        if let index = arguments.firstIndex(of: "--stage-render"), index + 1 < arguments.count {
            folder = arguments[index + 1]
        }
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)

        let sheet = stageDemoSheet
        // `--stage-times 17.2,18.4` draws those seconds instead.
        var seconds = [2.0, 10.4, 15.0, 18.4, 23.4, 28.6]
        if let index = arguments.firstIndex(of: "--stage-times"), index + 1 < arguments.count {
            let asked = arguments[index + 1].split(separator: ",").compactMap { Double($0) }
            if !asked.isEmpty { seconds = asked }
        }
        var shots: [(name: String, theme: LyricTheme, second: Double, hue: Double?)] = []
        for theme in LyricTheme.allCases {
            for second in seconds {
                shots.append((name: "\(theme.rawValue)-\(Int(second * 10))", theme: theme, second: second, hue: nil))
            }
        }
        shots.append((name: "classic-rose-150", theme: .classic, second: 15.0, hue: 0.95))
        shots.append((name: "classic-green-150", theme: .classic, second: 15.0, hue: 0.33))

        var written = 0
        var sleeves: [Double: (art: NSImage, blurred: NSImage?)] = [:]
        for shot in shots {
            var track = NowPlaying()
            track.title = "刘海里的小岛"
            track.artist = "DI Stage Study"
            track.album = "DI"
            track.duration = 40
            // Paused, so the position is exactly the moment asked for.
            track.elapsed = shot.second
            if let hue = shot.hue {
                track.tint = NSColor(calibratedHue: hue, saturation: 0.6, brightness: 0.85, alpha: 1)
                track.coverSmall = NSImage(size: NSSize(width: 1, height: 1))
            }
            let hue = shot.hue ?? 0.6
            if sleeves[hue] == nil {
                let art = stageSleeve(hue: hue)
                sleeves[hue] = (art, NowPlaying.blurred(art))
            }
            track.artwork = sleeves[hue]?.art
            track.backdrop = sleeves[hue]?.blurred
            let still = track
            let director = StageDirector()
            let canvas = Canvas { context, size in
                director.draw(
                    &context, size: size, date: Date(timeIntervalSinceReferenceDate: 0),
                    theme: shot.theme, nowPlaying: still, lyrics: sheet,
                    bars: Array(repeating: 0.5, count: 6), live: false)
            }
            .frame(width: 1512, height: 982)
            let renderer = ImageRenderer(content: canvas)
            renderer.scale = 1
            guard let image = renderer.nsImage,
                let tiff = image.tiffRepresentation,
                let bitmap = NSBitmapImageRep(data: tiff),
                let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.82])
            else {
                NSLog("DI: --stage-render could not draw %@", shot.name)
                continue
            }
            let url = URL(fileURLWithPath: folder).appendingPathComponent(shot.name + ".jpg")
            if (try? jpeg.write(to: url)) != nil { written += 1 }
        }
        FileHandle.standardOutput.write(Data("rendered \(written) of \(shots.count) stage frames → \(folder)\n".utf8))
        exit(written == shots.count ? 0 : 1)
    }

    /// A made-up sleeve for the stage demos, so the themes that show the cover (莫奈, 时计,
    /// 群唱) have one: a field in `hue`, a disc in the opposite hue and a few bars — nobody's
    /// artwork.
    private static func stageSleeve(hue: Double) -> NSImage {
        let side: CGFloat = 600
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let light = NSColor(calibratedHue: hue, saturation: 0.55, brightness: 0.8, alpha: 1)
            let deep = NSColor(calibratedHue: hue, saturation: 0.7, brightness: 0.25, alpha: 1)
            NSGradient(starting: light, ending: deep)?.draw(in: rect, angle: -60)
            NSColor(
                calibratedHue: (hue + 0.5).truncatingRemainder(dividingBy: 1), saturation: 0.6,
                brightness: 0.95, alpha: 0.9
            ).setFill()
            NSBezierPath(ovalIn: NSRect(x: side * 0.42, y: side * 0.4, width: side * 0.4, height: side * 0.4)).fill()
            NSColor.white.withAlphaComponent(0.7).setFill()
            for k in 0..<3 {
                NSRect(
                    x: side * 0.1, y: side * (0.14 + CGFloat(k) * 0.07),
                    width: side * (0.5 - CGFloat(k) * 0.12), height: side * 0.025
                ).fill()
            }
            return true
        }
    }

    /// DI's own words, so the demo carries nobody's lyrics.
    private static var stageDemoSheet: Lyrics {
        let script: [(start: Double, singing: Double, text: String, translation: String?)] = [
            (1.0, 2.6, "刘海里住着一座小岛", nil),
            (5.0, 2.8, "它记得每一首歌的名字", nil),
            (9.2, 3.0, "Light leaks through the edge of the screen", "光从屏幕的边缘漏进来"),
            (13.6, 2.6, "唱到哪一个字 它就亮起来", nil),
            (22.0, 3.2, "We keep the music where the notch is", "我们把音乐放在刘海里"),
            (26.6, 4.2, "再长的句子也会拆成几行 一行一行慢慢说完", nil),
            (32.4, 2.4, "然后安静地 收回黑色里", nil),
        ]
        let lines = script.enumerated().map { index, entry -> LyricLine in
            let next = index + 1 < script.count ? script[index + 1].start : 39.5
            return LyricLine(
                id: index, start: entry.start,
                end: entry.start + entry.singing + 0.6 < next ? entry.start + entry.singing + 0.6 : next,
                text: entry.text,
                words: LyricParser.estimateWords(
                    for: entry.text, start: entry.start, singing: entry.singing),
                translation: entry.translation)
        }
        return Lyrics(lines: lines, source: .netease, wordTimed: true)
    }

    static func trayDemo() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.active = true

        guard let screen = islandDemoScreen else {
            NSLog("DI: --tray-demo found no display")
            exit(1)
        }

        let state = AppState()
        let controller = NotchWindowController(state: state, trayDemoFiles: trayDemoFiles())
        controller.show(on: screen)
        app.run()
    }

    private static func trayDemoFiles() -> [URL] {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DI Tray Demo", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        func image(_ name: String, _ colors: [NSColor]) -> URL {
            let url = folder.appendingPathComponent(name)
            let size = NSSize(width: 240, height: 180)
            let image = NSImage(size: size)
            image.lockFocus()
            NSGradient(colors: colors)?.draw(in: NSRect(origin: .zero, size: size), angle: 35)
            image.unlockFocus()
            if let tiff = image.tiffRepresentation,
                let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            {
                try? png.write(to: url)
            }
            return url
        }

        let notes = folder.appendingPathComponent("会议纪要.txt")
        try? "托盘演示\n".write(to: notes, atomically: true, encoding: .utf8)
        let quote = folder.appendingPathComponent("报价单.pdf")
        let page = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        page.string = "报价单\n\n托盘演示"
        try? page.dataWithPDF(inside: page.bounds).write(to: quote)
        return [
            image("海报.png", [.systemOrange, .systemPink]),
            notes,
            quote,
            image("封面草图.png", [.systemTeal, .systemIndigo]),
        ]
    }

    /// Replays the compact Focus confirmation without changing the user's real Focus
    /// state. This drives the production NotchView for visual inspection and recording.
    static func focusDemo() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        RenderMode.active = true

        guard let screen = islandDemoScreen else {
            NSLog("DI: --focus-demo found no display")
            exit(1)
        }

        let state = AppState()
        let controller = NotchWindowController(state: state)
        controller.show(on: screen)

        let modes = [
            ("com.apple.focus.sleep", "睡眠", "bed.double.fill"),
            ("com.apple.focus.work", "工作", "briefcase.fill"),
            ("com.apple.focus.fitness", "健身", "figure.run")
        ]
        var modeIndex = 0
        func present(_ enabled: Bool) {
            let mode = modes[modeIndex % modes.count]
            state.playFocusAnnouncement(
                modeIdentifier: mode.0,
                modeName: mode.1,
                modeSymbol: mode.2,
                enabled: enabled)
            if !enabled { modeIndex += 1 }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { present(true) }
        var enabled = true
        Timer.scheduledTimer(withTimeInterval: 3.2, repeats: true) { _ in
            MainActor.assumeIsolated {
                enabled.toggle()
                present(enabled)
            }
        }
        app.run()
    }
}
