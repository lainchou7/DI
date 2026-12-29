import AppKit
import Combine
import SwiftUI
import WebKit

// The Folia-code stage (D-086, 2026-10-29 起 Lain 要求直接用 Folia 的代码): the vendored
// Folia visualizer (Folia/, AGPL-3.0 — see Folia/VENDORED.md) rendered in a WKWebView,
// fed from DI. The window, keys and lifetime stay in LyricStage.swift; this file only
// bridges state: track, cover, clock anchors, lyrics and the chosen theme.
//
// 桥的形状与 Folia/di-stage/main.tsx 一一对应：Swift 把 JSON 塞进
// window.__diStage.dispatch，页面挂好后由 diReady 消息通知这边重推全量快照。

@MainActor
final class FoliaStageController: NSObject, WKScriptMessageHandler {
    private(set) var webView: WKWebView?
    /// First paint after the initial track snapshot, for the native stage entrance.
    var onFirstFrame: (() -> Void)?
    private var chrome: NSView?
    private var ready = false
    private var subscriptions: [AnyCancellable] = []
    private var mouseMonitor: Any?
    private var clockTimer: Timer?
    private var audioTimer: Timer?
    private weak var state: AppState?
    private weak var model: LyricStageModel?

    private var pushedTrackKey = ""
    private var pushedArtwork: NSImage?
    private var pushedLyricsKey: String?
    /// 这个 key 上已经推过真实歌词（非占位）：占位内容不许再覆盖它。
    private var pushedRealLyricsKey: String?
    private var coverCache: (key: String, artwork: NSImage, url: String)?
    /// 页面最后一次心跳的时间：页面里的 rAF 循环死了（WebView 挂起、渲染进程崩了），
    /// 画面会就那么定住不动，从外面看就是「卡住了」。这里盯着心跳，超时就重载页面。
    private var lastHeartbeat = Date.distantPast
    private var heartbeatTimer: Timer?
    /// 对账计时器：核页面上的歌词是不是当前这首歌的。
    private var reconcileTimer: Timer?

    /// The bridge's own development-only log. The unified log is unreadable from inside
    /// some restricted environments, so DI Dev also appends here while it is brought up.
    private func diag(_ message: @autoclosure () -> String) {
        guard DIAppEnvironment.isDevelopment else { return }
        let line = message()
        NSLog("DI stage: %@", line)
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let text = "\(stamp) \(line)\n"
        guard let handle = DIAppEnvironment.openDiagnosticLog("stage") else { return }
        if let data = text.data(using: .utf8) { handle.write(data) }
        try? handle.close()
    }

    // MARK: bundle

    /// The built stage bundle directory (Resources/FoliaStage, containing di-stage/index.html
    /// and assets/), or the repo path during development via DI_FOLIA_STAGE_PATH.
    static var bundleRoot: URL? {
        if let path = ProcessInfo.processInfo.environment["DI_FOLIA_STAGE_PATH"] {
            let url = URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("di-stage/index.html").path) {
                return url
            }
        }
        if let resource = Bundle.main.resourceURL {
            let url = resource.appendingPathComponent("FoliaStage")
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("di-stage/index.html").path) {
                return url
            }
        }
        return nil
    }

    static var available: Bool { bundleRoot != nil }

    // MARK: setup

    /// Builds the web view that becomes the stage window's content. Returns nil when the
    /// bundle is missing, so LyricStage falls back to the SwiftUI stage.
    func makeView(state: AppState, model: LyricStageModel) -> NSView? {
        guard let root = Self.bundleRoot else { return nil }
        self.state = state
        self.model = model

        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(self, name: "diReady")
        configuration.userContentController.add(self, name: "diLog")
        configuration.userContentController.add(self, name: "diPresented")
        // file:// 加载会挡掉 ES module（黑屏的根因），所以 bundle 由自定义 scheme 供包。
        configuration.setURLSchemeHandler(FoliaStageSchemeHandler(root: root), forURLScheme: FoliaStageSchemeHandler.scheme)
        let view = WKWebView(frame: .zero, configuration: configuration)
        webView = view

        // 原生控制层（关闭、状态、播放条、主题选择）悬在 WebView 上面。用普通
        // NSHostingView：SwiftUI 对没有背景的空白区域天然不接收点击（穿透给下面的
        // WebView），chromeShown=false 时整棵树 allowsHitTesting(false)。不要写自定义
        // hitTest——它无法区分「按钮」和「空白」，会把按钮的点击一起吞掉。
        let chrome = NSHostingView(rootView: FoliaChromeOverlay(model: model, state: state))
        chrome.translatesAutoresizingMaskIntoConstraints = true

        let container = NSView(frame: .zero)
        view.frame = container.bounds
        view.autoresizingMask = [.width, .height]
        chrome.frame = container.bounds
        chrome.autoresizingMask = [.width, .height]
        container.addSubview(view)
        container.addSubview(chrome)
        self.chrome = chrome

        // 指针一动控件就该回来：SwiftUI 的 onContinuousHover 不在了，用事件监视器顶上。
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) {
            [weak self] event in
            MainActor.assumeIsolated {
                if event.window === self?.webView?.window {
                    self?.model?.pointerMoved()
                }
            }
            return event
        }

        subscribe(state: state, model: model)
        clockTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushClock(force: false) }
        }
        audioTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pushAudio() }
        }
        // 心跳看门狗：页面每 3 秒报一次。页面死了（渲染进程崩、WebView 挂起）画面
        // 就定住不动，看着像卡住——盯住心跳，超过 8 秒没动静就把页面重载一遍。
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkHeartbeat() }
        }
        // 对账：每隔一会儿核一次页面手上的歌词是不是当前这首歌的。推送是事件式的，
        // 漏掉一次画面就停在旧歌的词上——这里兜住漏掉的那一次。
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileLyrics() }
        }

        if let url = URL(string: "\(FoliaStageSchemeHandler.scheme)://stage/di-stage/index.html") {
            view.load(URLRequest(url: url))
        }
        return container
    }

    /// 页面还活着吗？心跳断了就重载——比重载整个 App 轻，也不会丢掉原生控制层。
    private func checkHeartbeat() {
        guard ready else { return }
        let silence = Date().timeIntervalSince(lastHeartbeat)
        // 页面刚挂好时还没报过心跳，给它一点时间。
        guard silence > 8 else { return }
        diag("heartbeat lost for \(Int(silence))s — reloading page")
        lastHeartbeat = Date()
        // 清掉记账，重载后 ready 消息会把全量快照推一遍。
        pushedTrackKey = ""
        pushedArtwork = nil
        pushedLyricsKey = nil
        pushedLyricsStamp = nil
        pushedRealLyricsKey = nil
        ready = false
        webView?.reload()
    }

    /// 页面上的歌词是不是当前这首歌的那一份？不是就重推一遍。
    ///
    /// 推送是事件式的：切歌、抓词完成、相位变化各推一次。任何一次被漏掉（页面还没
    /// 挂好、上一首歌的推送被占位挡掉、订阅的顺序赶巧错开），画面就会停在错的词上
    /// ——看着就是「卡住了」。这里按当前状态重新对一次账，把漏掉的补上。
    private func reconcileLyrics() {
        guard ready, let model, let state else { return }
        let track = state.nowPlaying
        guard track.hasTrack else { return }
        let key = LyricsStore.key(title: track.title, artist: track.artist)
        guard key == model.lyrics.trackKey else { return }
        let sheet: Lyrics
        switch model.lyrics.phase {
        case .found(let found): sheet = found
        case .instrumental: sheet = Lyrics(lines: [], source: .placeholder, wordTimed: false)
        default: sheet = .placeholder(title: track.title, artist: track.artist)
        }
        let isPlaceholder = sheet.source == .placeholder
        // 页面上的不是当前这首歌 → 重推。
        if pushedLyricsKey != key || pushedLyricsStamp != stamp(of: sheet) {
            // 但占位不许盖掉同一首歌已经推过的真歌词。
            if !(isPlaceholder && pushedRealLyricsKey == key) {
                pushLyrics()
            }
        }
    }

    /// The stage window is going away: stop pushing, tear everything down.
    func shutdown() {
        onFirstFrame = nil
        subscriptions.removeAll()
        clockTimer?.invalidate()
        clockTimer = nil
        audioTimer?.invalidate()
        audioTimer = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        reconcileTimer?.invalidate()
        reconcileTimer = nil
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        ready = false
        webView?.stopLoading()
        webView = nil
        chrome = nil
        state = nil
        model = nil
    }

    private func subscribe(state: AppState, model: LyricStageModel) {
        // 封面会晚于歌名到达， artwork 一变也要重推：比较指针而不是结构体相等。
        subscriptions.append(
            state.$nowPlaying.sink { [weak self] track in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.requestLyricsIfNeeded(for: track)
                    self.pushTrackAndClock(track)
                }
            })
        subscriptions.append(
            model.lyrics.$phase.sink { [weak self] _ in
                MainActor.assumeIsolated { self?.pushLyrics() }
            })
        subscriptions.append(
            model.lyrics.$trackKey.sink { [weak self] _ in
                MainActor.assumeIsolated { self?.pushLyrics() }
            })
        subscriptions.append(
            model.$theme.sink { [weak self] theme in
                MainActor.assumeIsolated { self?.push(["t": "mode", "mode": theme.rawValue]) }
            })
    }

    /// The SwiftUI stage asked for lyrics from `LyricStageView.onAppear`; the web stage
    /// has no view, so the bridge starts the fetch itself — otherwise nothing ever
    /// queries the network and the stage stays lyricless (the bug behind the first
    /// real-playback try).
    private func requestLyricsIfNeeded(for track: NowPlaying) {
        guard let model, track.hasTrack else { return }
        let key = LyricsStore.key(title: track.title, artist: track.artist)
        guard key != model.lyrics.trackKey else { return }
        diag("request lyrics: \(track.title) — \(track.artist)")
        model.lyrics.request(title: track.title, artist: track.artist, duration: track.duration)
    }

    // MARK: pushes

    private func push(_ payload: [String: Any]) {
        guard let webView, ready, !payload.isEmpty else { return }
        guard JSONSerialization.isValidJSONObject(payload) else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
            let text = String(data: data, encoding: .utf8)
        else { return }
        if DIAppEnvironment.isDevelopment {
            NSLog("DI stage: push %@ (%d bytes)", (payload["t"] as? String) ?? "?", data.count)
        }
        // 时钟每 0.5 秒推一次，不进诊断文件（否则日志无限增长），其余事件照记。
        if (payload["t"] as? String) != "clock" {
            diag("push \(payload["t"] as? String ?? "?") \(data.count)B")
        }
        webView.evaluateJavaScript("window.__diStage&&window.__diStage.dispatch(\(text))", completionHandler: nil)
    }

    private func nowPlaying() -> NowPlaying? {
        guard let state, state.nowPlaying.hasTrack else { return nil }
        return state.nowPlaying
    }

    private func pushTrackAndClock(_ snapshot: NowPlaying? = nil) {
        guard let track = snapshot ?? nowPlaying() else {
            clearStage()
            return
        }
        let key = LyricsStore.key(title: track.title, artist: track.artist)
        if key != pushedTrackKey || track.artwork !== pushedArtwork {
            pushedTrackKey = key
            pushedArtwork = track.artwork
            var payload: [String: Any] = [
                "t": "track",
                "name": track.title,
                "artist": track.artist,
                "album": track.album,
                "seed": key,
            ]
            if let cover = coverDataURL(for: track) {
                payload["cover"] = cover
            }
            push(payload)
        }
        pushClock(force: true, snapshot: track)
    }

    private func pushClock(force: Bool, snapshot: NowPlaying? = nil) {
        guard let track = snapshot ?? nowPlaying() else { return }
        // 锚点式时钟（与 Folia 的 WebLyricClock 同形）：页面自己按墙钟外插，
        // 这里每 0.5 秒校一次准，seek、暂停、换歌都在下一次推送内生效。
        if !force, !ready { return }
        push([
            "t": "clock",
            "pos": track.liveElapsed,
            "dur": track.duration,
            "playing": track.isPlaying,
            "at": Date().timeIntervalSince1970 * 1000,
        ])
    }

    private func clearStage() {
        guard pushedTrackKey.isEmpty == false || pushedArtwork != nil || pushedLyricsKey != nil
            || pushedRealLyricsKey != nil || pushedLyricsStamp != nil else { return }
        pushedTrackKey = ""
        pushedArtwork = nil
        pushedLyricsKey = nil
        pushedLyricsStamp = nil
        pushedRealLyricsKey = nil
        coverCache = nil
        push(["t": "clear"])
    }

    private func pushAudio() {
        guard ready else { return }
        let bars = AudioLevels.shared.isLive ? AudioLevels.shared.bars : Array(repeating: 0, count: 6)
        let values = bars + Array(repeating: CGFloat.zero, count: max(0, 6 - bars.count))
        let bands: [CGFloat] = [
            values[0],
            values[1],
            (values[2] + values[3]) / 2,
            values[3],
            (values[4] + values[5]) / 2,
        ]
        push([
            "t": "audio",
            "power": min(1, bands.max() ?? 0),
            "bands": bands.map { min(1, max(0, $0)) },
        ])
    }

    private func pushLyrics() {
        guard let model, let state else { return }
        let track = state.nowPlaying
        guard track.hasTrack else { return }
        let key = LyricsStore.key(title: track.title, artist: track.artist)
        guard key == model.lyrics.trackKey else { return }

        let sheet: Lyrics
        if case .found(let found) = model.lyrics.phase {
            sheet = found
        } else if case .instrumental = model.lyrics.phase {
            sheet = Lyrics(lines: [], source: .placeholder, wordTimed: false)
        } else {
            // 还在找、或没找到：歌名当唯一一句、歌手当字幕（与 D-086 的占位行为一致）。
            sheet = .placeholder(title: track.title, artist: track.artist)
        }
        // 状态提示由原生控制层（StageChrome 的状态胶囊）显示，这里不再重复推。
        if DIAppEnvironment.isDevelopment {
            NSLog("DI stage: lyrics phase %@ for %@", String(describing: model.lyrics.phase).split(separator: "(").first.map(String.init) ?? "?", track.title)
        }
        // 占位内容不许覆盖同一首歌已经推过的真歌词（真词被占位盖掉过一次）。
        let isPlaceholder = sheet.source == .placeholder
        if isPlaceholder {
            if pushedRealLyricsKey == key { return }
        } else {
            pushedRealLyricsKey = key
        }
        switch model.lyrics.phase {
        case .found(let found):
            diag("lyrics: found \(found.lines.count) lines (raw: \(found.raw != nil), word-timed: \(found.wordTimed))")
        case .instrumental:
            diag("lyrics: instrumental")
        case .missing:
            diag("lyrics: missing — placeholder for \(track.title)")
        case .searching:
            diag("lyrics: searching — placeholder for \(track.title)")
        case .idle:
            diag("lyrics: idle — placeholder for \(track.title)")
        }
        if pushedLyricsKey == key && pushedLyricsStamp == stamp(of: sheet) { return }
        pushedLyricsKey = key
        pushedLyricsStamp = stamp(of: sheet)

        var payload: [String: Any] = ["t": "lyrics", "key": key]
        if let raw = sheet.raw {
            // 原文转发：Folia 自己的解析器全流程（逐字、翻译、渲染提示）。
            if let ttml = raw.ttml {
                // AMLL TTML DB 的逐字原文：local 适配器认 formatHint 'ttml'。
                payload["raw"] = ["type": "local", "lrcContent": ttml, "formatHint": "ttml"]
            } else if raw.fromNetease {
                var netease: [String: Any] = [:]
                if let yrc = raw.yrc { netease["yrc"] = ["lyric": yrc] }
                if let lrc = raw.lrc { netease["lrc"] = ["lyric": lrc] }
                if let tlyric = raw.tlyric { netease["tlyric"] = ["lyric": tlyric] }
                payload["raw"] = ["type": "netease"].merging(netease) { current, _ in current }
            } else if let lrc = raw.lrc {
                var local: [String: Any] = ["type": "local", "lrcContent": lrc]
                if let tlyric = raw.tlyric { local["tLrcContent"] = tlyric }
                payload["raw"] = local
            }
        }
        if payload["raw"] == nil {
            // 兜底：没有原文（合成 sheet、占位页）就把 DI 已解析的行搬过去。
            payload["lines"] = sheet.lines.map { line -> [String: Any] in
                // 占位行的 end 是 .greatestFiniteMagnitude：钳成有限值再过 JSON。
                let end = min(line.end, max(60, track.duration * 4))
                var item: [String: Any] = [
                    "startTime": line.start,
                    "endTime": end,
                    "text": line.text,
                    "words": line.words.map { word -> [String: Any] in
                        ["text": word.text, "startTime": word.start, "endTime": word.end]
                    },
                ]
                if let translation = line.translation { item["translation"] = translation }
                return item
            }
            payload["wordTimed"] = sheet.wordTimed
        }
        push(payload)
    }

    private var pushedLyricsStamp: String?

    private func stamp(of sheet: Lyrics) -> String {
        "\(sheet.lines.count)|\(sheet.wordTimed)|\(sheet.source.rawValue)|"
            + sheet.lines.prefix(3).map { "\($0.start)-\($0.text)" }.joined(separator: "\u{1F}")
    }

    private func coverDataURL(for track: NowPlaying) -> String? {
        guard let artwork = track.artwork else { return nil }
        let key = LyricsStore.key(title: track.title, artist: track.artist)
        if let coverCache, coverCache.key == key, coverCache.artwork === artwork { return coverCache.url }
        guard let tiff = artwork.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff),
            let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { return nil }
        let url = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
        coverCache = (key, artwork, url)
        return url
    }

    // MARK: WKScriptMessageHandler

    nonisolated func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        MainActor.assumeIsolated {
            switch message.name {
            case "diReady":
                // 页面刚挂好：把当前快照整个重推一遍。先清掉「已推送」的记账——
                // 否则 ready 之前被丢弃的那次推送会挡住重发，封面就永远到不了页面。
                diag("page ready")
                ready = true
                lastHeartbeat = Date()
                pushedTrackKey = ""
                pushedArtwork = nil
                pushedLyricsKey = nil
                pushedLyricsStamp = nil
                pushedRealLyricsKey = nil
                pushTrackAndClock()
                pushLyrics()
                if let model {
                    push(["t": "mode", "mode": model.theme.rawValue])
                }
                // Let the pushed snapshot reach React and a painted frame before the
                // native colour wash reveals WebKit. No change to the vendored page.
                webView?.evaluateJavaScript("""
                    requestAnimationFrame(() => requestAnimationFrame(() => {
                        window.webkit.messageHandlers.diPresented.postMessage(null);
                    }));
                    """, completionHandler: nil)
            case "diPresented":
                let callback = onFirstFrame
                onFirstFrame = nil
                callback?()
            case "diLog":
                let text = String(describing: message.body)
                // 心跳（「tick ...」）不进诊断文件：它每 3 秒一条，文件会长到没法看。
                // 它只用来证明页面还活着。
                if text.hasPrefix("tick ") {
                    lastHeartbeat = Date()
                } else {
                    diag("page: \(text)")
                }
            default:
                break
            }
        }
    }
}

/// The native controls hovering over the Folia web stage: close, status, the player
/// capsule and the theme picker — the same `StageChrome` the SwiftUI stage used.
struct FoliaChromeOverlay: View {
    @ObservedObject var model: LyricStageModel
    @ObservedObject var state: AppState

    var body: some View {
        let trackKey = LyricsStore.key(
            title: state.nowPlaying.title, artist: state.nowPlaying.artist)
        StageChrome(model: model, lyrics: model.lyrics, trackKey: trackKey)
            .opacity(model.chromeShown ? 1 : 0)
            .allowsHitTesting(model.chromeShown)
            .environmentObject(state)
    }
}

/// Serves the stage bundle to the web view under `distage://stage/…`. A custom scheme
/// keeps the web content at a real origin (ES modules and workers run; file:// would
/// refuse them, which is what black-screened the first attempt) without exposing the
/// bundle over localhost HTTP.
final class FoliaStageSchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "distage"

    private let root: URL

    init(root: URL) {
        self.root = root
    }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url, url.scheme == Self.scheme else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        // distage://stage/di-stage/index.html → di-stage/index.html under the bundle root.
        var relative = url.path
        if relative.hasPrefix("/") { relative.removeFirst() }
        let decoded = relative.removingPercentEncoding ?? relative
        guard !decoded.contains(".."), !decoded.hasPrefix("/") else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let fileURL = root.appendingPathComponent(decoded)
        guard let data = try? Data(contentsOf: fileURL) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = Self.mime(for: fileURL.pathExtension.lowercased())
        let response = URLResponse(
            url: url, mimeType: mime, expectedContentLength: data.count,
            textEncodingName: mime.hasPrefix("text") || mime == "application/javascript" ? "utf-8" : nil)
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    private static func mime(for ext: String) -> String {
        switch ext {
        case "html": return "text/html"
        case "js", "mjs": return "application/javascript"
        case "css": return "text/css"
        case "json": return "application/json"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        case "mp3": return "audio/mpeg"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        default: return "application/octet-stream"
        }
    }
}
