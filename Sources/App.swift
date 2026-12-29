import AppKit
import SwiftUI

/// Run a short AppleScript and keep both its output and exit status. Music.app is the
/// authority for shuffle/repeat, so a successful-looking MediaRemote request is not
/// enough — DI must verify the property after changing it.
private func runDIAppleScript(_ script: String) -> (output: String, succeeded: Bool) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", script]
    let outputPipe = Pipe()
    process.standardOutput = outputPipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        return ("", false)
    }
    let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (
        String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
        process.terminationStatus == 0)
}

@MainActor
final class AppState: ObservableObject {
    @Published var message: String?

    /// What the system is playing. Music is DI's resident island activity.
    @Published var nowPlaying = NowPlaying()
    /// Files parked on the island. Its own observable object, so a drop or a removal
    /// redraws the tray page and not everything that watches the music.
    let fileTray = FileTray()
    private var nowPlayingSource: NowPlayingSource?
    /// Drives the island's waveform from the current music app's audio; runs only while
    /// music is actually playing.
    private let audioMeter = AudioMeter()
    private var meterBundleID: String?
    private var meterStartWork: DispatchWorkItem?
    /// How long a paused track keeps its place on the island. For those seconds its sleeve
    /// dims, saying the music is only waiting; after them, the island gives the notch back
    /// instead of parking a paused song over the menu bar.
    private static let pausedGrace: TimeInterval = 10
    /// When playback was last known to be running — which, once it stops, is the moment
    /// it stopped. The paused grace is counted from here.
    private var lastPlayingAt = Date.distantPast
    private var graceTimer: Timer?
    /// The expanded player is opened and put away only by the user, never by a timer.
    /// While it is out, paused music stays where the user is looking; closing it after
    /// the grace has run out takes the island straight home. Every display carries its
    /// own island, so this holds while any one of their players is out.
    var musicPlayerOpen: Bool { !openMusicPlayers.isEmpty }
    private var openMusicPlayers = Set<ObjectIdentifier>()

    /// Written only by NotchView, and by its window controller when it takes the view
    /// away. The islands on other displays read the same music through `musicActive`, so a
    /// change here has to reach them too: paused music a player kept out past its grace
    /// leaves every island at once when that player is put away.
    func setMusicPlayer(open: Bool, island: ObjectIdentifier) {
        let wasOpen = musicPlayerOpen
        if open {
            openMusicPlayers.insert(island)
        } else {
            openMusicPlayers.remove(island)
        }
        guard musicPlayerOpen != wasOpen else { return }
        objectWillChange.send()
    }
    /// A two-finger swipe up on the resident island folds the whole island back into the
    /// physical notch even while the song keeps playing. The island comes back on the
    /// same two moments that bring a paused island out again — the next track or a
    /// resumed playback — so regaining it needs no extra UI.
    @Published private(set) var musicIslandDismissed = false
    /// MediaRemote reports an empty session both when a player merely yields focus and
    /// when it exits, so it cannot distinguish those cases by itself. Workspace
    /// termination is definitive: if the app owning the island goes away, its paused
    /// grace period must go with it.
    private var appTerminationObserver: NSObjectProtocol?
    /// A public AppKit overlay still participates in WindowServer's visual Space
    /// transition, just like the menu bar. When a frontmost window starts changing
    /// to/from exact full-screen bounds, briefly fold visible wings into the physical
    /// notch so there is no overlay content for that compositor animation to drag.
    @Published var concealsIslandForWindowTransition = false
    private var frontWindowMonitor: Timer?
    private var transitionReleaseWork: DispatchWorkItem?
    private struct FrontWindowSample {
        var pid: pid_t
        var bounds: CGRect
    }
    private var previousFrontWindow: FrontWindowSample?

    /// Music holds the island while it plays, for a few seconds after it stops, and for as
    /// long as its player is open. A browser video is excluded outright — this island is
    /// for music.
    var musicActive: Bool {
        guard nowPlaying.hasTrack, nowPlaying.isMusic else { return false }
        if nowPlaying.isPlaying || musicPlayerOpen { return true }
        return Date().timeIntervalSince(lastPlayingAt) < Self.pausedGrace
    }

    /// Keeps the grace window fresh: playing refreshes it, and stopping starts it.
    private func notePlaybackActivity(wasPlaying: Bool) {
        if nowPlaying.isPlaying {
            lastPlayingAt = Date()
        } else if wasPlaying, nowPlaying.hasTrack, nowPlaying.isMusic {
            // MediaRemote is silent for the whole of an uninterrupted song, so the payload
            // that reports the stop can be the first in minutes. A song playing until this
            // payload was playing until now: without this the grace would be counted from
            // the song's start, and pausing anything more than a few seconds in would drop
            // the island at once.
            lastPlayingAt = Date()
        }
        armPausedGrace()
    }

    /// Arms a single timer for the moment paused music loses the island — nothing else
    /// would tell the view to collapse, since no media event arrives once the player has
    /// gone quiet.
    private func armPausedGrace() {
        graceTimer?.invalidate()
        graceTimer = nil
        guard !nowPlaying.isPlaying, nowPlaying.hasTrack, nowPlaying.isMusic else { return }
        let remaining = Self.pausedGrace - Date().timeIntervalSince(lastPlayingAt)
        guard remaining > 0 else { return }
        graceTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) {
            [weak self] _ in
            Task { @MainActor in self?.pausedGraceTimerFired() }
        }
    }

    /// The run loop can deliver the timer a few milliseconds before the wall-clock deadline
    /// `musicActive` reads — measured at 2.6ms early on this machine. A view refreshed in
    /// that sliver still found the music active, and with no media event coming to ask
    /// again the paused island stayed for good. So re-arm for whatever is left, and only
    /// refresh the view once the grace has really run out.
    private func pausedGraceTimerFired() {
        armPausedGrace()
        guard graceTimer == nil else { return }
        objectWillChange.send()
    }
    /// True for a moment right after launch, so the island can say its own name.
    ///
    /// An accessory app has no Dock tile, and an idle island is by design invisible inside
    /// the physical notch — so without this, starting DI produced no evidence whatsoever
    /// that anything had happened. The island announcing itself is the same gesture it
    /// already makes for a new track, pointed at itself.
    @Published var greeting = false
    @Published var greetingTitle = "DI"
    @Published var greetingSubtitle: String?
    private var greetingTimer: Timer?

    struct UpdateAnnouncement: Equatable {
        let title: String
        let notes: String
    }

    /// A successful silent update gets one resident island announcement after relaunch.
    /// It is separate from the short launch greeting so the update copy can use a taller
    /// shell and remain visible while the user reads it.
    @Published var updateAnnouncement: UpdateAnnouncement?
    private var updateAnnouncementTimer: Timer?

    /// A Focus change is a brief system event, not another resident activity. It takes
    /// the island for a moment, says On/Off, then yields back to music or the hidden
    /// notch exactly as it found it.
    @Published var focusAnnouncement: FocusAnnouncement?
    private var focusAnnouncementTimer: Timer?
    private var focusModeMonitor: FocusModeMonitor?
    /// Retained for future exploration, but deliberately absent from the shipping runtime.
    /// The current StatusKit route is private and is not a stable product boundary.
    private static let focusModeIslandEnabled = false

    struct FocusAnnouncement: Equatable {
        var symbol: String
        var status: String
        var modeName: String?
    }

    func playFocusAnnouncement(
        modeIdentifier: String?, modeName: String? = nil, modeSymbol: String? = nil,
        enabled: Bool, duration: TimeInterval = 1.6
    ) {
        FocusDiagnostics.record(
            "appstate announce-request mode=\(modeIdentifier ?? "unknown") enabled=\(enabled) main=\(Thread.isMainThread)")
        focusAnnouncementTimer?.invalidate()
        focusAnnouncement = FocusAnnouncement(
            symbol: Self.focusSymbol(systemSymbol: modeSymbol, identifier: modeIdentifier),
            status: enabled ? "On" : "Off",
            modeName: modeName)
        FocusDiagnostics.record(
            "appstate announcement-set symbol=\(focusAnnouncement?.symbol ?? "nil") status=\(focusAnnouncement?.status ?? "nil")")
        focusAnnouncementTimer = Timer.scheduledTimer(
            withTimeInterval: duration, repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                FocusDiagnostics.record("appstate announcement-expired")
                self?.focusAnnouncement = nil
            }
        }
    }

    private static func focusSymbol(systemSymbol: String?, identifier: String?) -> String {
        if let systemSymbol,
           NSImage(systemSymbolName: systemSymbol, accessibilityDescription: nil) != nil {
            return systemSymbol
        }
        let identifier = identifier?.lowercased() ?? ""
        if identifier.contains("sleep") { return "bed.double.fill" }
        if identifier.contains("driving") { return "car.fill" }
        if identifier.contains("gaming") { return "gamecontroller.fill" }
        if identifier.contains("fitness") || identifier.contains("workout") {
            return "figure.run"
        }
        if identifier.contains("work") { return "briefcase.fill" }
        if identifier.contains("personal") { return "person.fill" }
        if identifier.contains("reading") { return "book.fill" }
        return "moon.fill"
    }

    func playLaunchGreeting(
        title: String = "DI",
        subtitle: String? = nil,
        duration: TimeInterval = 1.7
    ) {
        updateAnnouncementTimer?.invalidate()
        updateAnnouncementTimer = nil
        updateAnnouncement = nil
        greetingTimer?.invalidate()
        greetingTitle = title
        greetingSubtitle = subtitle
        greeting = true
        greetingTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) {
            [weak self] _ in
            Task { @MainActor in self?.greeting = false }
        }
    }

    private static func updateAnnouncementDuration(
        title: String,
        notes: String
    ) -> TimeInterval {
        let copy = "\(title)\n\(notes)"
        let characterCount = copy.filter { !$0.isWhitespace }.count
        let lineCount = copy.split(whereSeparator: \.isNewline).count
        let readingTime = 5.5 + Double(characterCount) / 8.5
            + Double(max(0, lineCount - 1)) * 0.35
        // Keep short notices readable without making the island linger, while giving
        // merged release histories enough time to read and scroll through.
        return min(30, max(8, ceil(readingTime)))
    }

    func playUpdateAnnouncement(
        title: String,
        notes: String,
        duration: TimeInterval? = nil
    ) {
        greetingTimer?.invalidate()
        greetingTimer = nil
        greeting = false
        updateAnnouncementTimer?.invalidate()
        updateAnnouncement = UpdateAnnouncement(title: title, notes: notes)
        let displayDuration = duration ?? Self.updateAnnouncementDuration(
            title: title, notes: notes)
        updateAnnouncementTimer = Timer.scheduledTimer(
            withTimeInterval: displayDuration, repeats: false
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateAnnouncement = nil
                self?.updateAnnouncementTimer = nil
            }
        }
    }

    /// True for a couple of seconds after the track changes, so the island can announce
    /// what came on — the Dynamic Island's signature move. It is an event, not a state,
    /// which is why it expires on its own rather than waiting to be dismissed.
    @Published var announcingTrack = false
    private var announceTimer: Timer?
    private var lastAnnouncedTrack = ""
    /// The first playable music payload keeps the same announcement state as a later
    /// track change. It is also used to give the first audio-meter query a little room
    /// after the shell has started moving.
    @Published var musicEntrying = false
    private var musicEntryReleaseWork: DispatchWorkItem?

    private func noteTrackChange() {
        let identity = nowPlaying.title + "\u{1}" + nowPlaying.artist
        guard nowPlaying.hasTrack, identity != lastAnnouncedTrack else { return }
        let isFirstSighting = lastAnnouncedTrack.isEmpty
        // 网易云 can publish the title before `playing` or its music classification.
        // Do not consume that identity until the same snapshot is genuinely eligible
        // for the island; otherwise the later playing/music diff has the same title and
        // gets mistaken for a duplicate, leaving the first announcement absent.
        guard musicActive else { return }
        lastAnnouncedTrack = identity
        // A two-finger swipe up hid the island while this song played; the next track is
        // the natural moment to offer it again.
        musicIslandDismissed = false
        // A first payload is announced only when it caused the 0→music transition.
        // This keeps a stale first snapshot from inventing a title, while a genuine
        // first playback gets exactly the same title-and-waveform presentation as a
        // later skip.
        guard !isFirstSighting || musicEntrying else { return }
        announcingTrack = true
        announceTimer?.invalidate()
        announceTimer = Timer.scheduledTimer(
            withTimeInterval: Self.announceDuration(for: nowPlaying.title), repeats: false
        ) { [weak self] _ in
            Task { @MainActor in self?.announcingTrack = false }
        }
    }

    /// How long the island announces a new track.
    ///
    /// A short name only needs long enough to be read. A long one scrolls, and cutting
    /// the announcement at a fixed 2.6s meant the marquee was still mid-title when the
    /// island collapsed — the reader never saw the end of the name it was scrolling to
    /// show them. So the window covers the scroll: its start delay, one full pass, and
    /// a beat to take in the tail.
    static func announceDuration(for title: String) -> TimeInterval {
        let base: TimeInterval = 2.6
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let width = ceil((title as NSString).size(withAttributes: [.font: font]).width) + 8
        let overflow = max(0, width - 150)
        guard overflow > 0 else { return base }
        // Matches MarqueeText: 0.9s before it starts, then 26pt per second.
        let scroll = 0.9 + Double(overflow) / 26
        return min(9, base + scroll)
    }

    init() {
        observeMusicAppTermination()
        startNowPlaying()
        startFrontWindowMonitor()
        if !RenderMode.active && Self.focusModeIslandEnabled {
            focusModeMonitor = FocusModeMonitor { [weak self] previous, current in
                MainActor.assumeIsolated {
                    let mode = current ?? previous
                    self?.playFocusAnnouncement(
                        modeIdentifier: mode?.identifier,
                        modeName: mode?.name,
                        modeSymbol: mode?.symbol,
                        enabled: current != nil)
                }
            }
        }
    }

    deinit {
        frontWindowMonitor?.invalidate()
        if let observer = appTerminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private func startFrontWindowMonitor() {
        guard !RenderMode.active else { return }
        frontWindowMonitor = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.sampleFrontWindowTransition() }
        }
    }

    private func sampleFrontWindowTransition() {
        guard let sample = currentFrontWindowSample() else {
            previousFrontWindow = nil
            return
        }
        defer { previousFrontWindow = sample }

        // An invisible idle island has nothing that can appear to slide, so keep the
        // window-list work dormant unless music or the launch greeting is on screen.
        guard musicActive || greeting || focusAnnouncement != nil else { return }
        guard let previous = previousFrontWindow else { return }

        let wasFullScreen = matchesPhysicalScreen(previous.bounds)
        let isFullScreen = matchesPhysicalScreen(sample.bounds)
        let sameApplication = previous.pid == sample.pid
        let changedFullScreenRole =
            sameApplication
                ? wasFullScreen != isFullScreen
                : isFullScreen
        guard changedFullScreenRole else { return }
        concealIslandDuringWindowTransition()
    }

    private func currentFrontWindowSample() -> FrontWindowSample? {
        guard let application = NSWorkspace.shared.frontmostApplication,
            let descriptions = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }

        let pid = application.processIdentifier
        return descriptions.compactMap { description -> FrontWindowSample? in
            guard (description[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                (description[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                let dictionary = description[kCGWindowBounds as String] as? [String: Any],
                let bounds = CGRect(
                    dictionaryRepresentation: dictionary as CFDictionary),
                bounds.width > 300, bounds.height > 200
            else { return nil }
            return FrontWindowSample(pid: pid, bounds: bounds)
        }
        .max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }

    private func matchesPhysicalScreen(_ bounds: CGRect) -> Bool {
        NSScreen.screens.contains { screen in
            abs(bounds.width - screen.frame.width) <= 4
                && abs(bounds.height - screen.frame.height) <= 4
        }
    }

    private func concealIslandDuringWindowTransition() {
        transitionReleaseWork?.cancel()
        concealsIslandForWindowTransition = true
        let work = DispatchWorkItem { [weak self] in
            self?.concealsIslandForWindowTransition = false
        }
        transitionReleaseWork = work
        // Native full-screen animation is about 0.7 s on this machine. A small tail
        // keeps the wings out until WindowServer has settled on the destination Space.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.82, execute: work)
    }

    private func observeMusicAppTermination() {
        appTerminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                let bundleID = application.bundleIdentifier
            else { return }
            Task { @MainActor in self?.musicAppDidTerminate(bundleID: bundleID) }
        }
    }

    private func musicAppDidTerminate(bundleID: String) {
        guard !nowPlaying.bundleID.isEmpty, nowPlaying.bundleID == bundleID else { return }
        clearMusicSession()
    }

    private func clearMusicSession() {
        graceTimer?.invalidate()
        graceTimer = nil
        announceTimer?.invalidate()
        announceTimer = nil
        announcingTrack = false
        lastPlayingAt = .distantPast
        lastAnnouncedTrack = ""
        musicIslandDismissed = false
        islandRestoring = false
        restoreReleaseWork?.cancel()
        restoreReleaseWork = nil
        nowPlaying = NowPlaying()
        syncBlindWatch()
        stopAudioMeter()
    }

    private func startNowPlaying() {
        guard !RenderMode.active else { return }
        guard let source = MediaRemoteSource() else { return }
        source.onChange = { [weak self] in self?.receiveMediaSession($0) }
        source.start()
        nowPlayingSource = source
    }

    private func receiveMediaSession(_ session: NowPlaying) {
        if sessionOwnerBundleID != session.bundleID {
            sessionOwnerBundleID = session.bundleID
            if DIAppEnvironment.isDevelopment {
                NSLog(
                    "DI: media session now held by %{public}@, island shows %{public}@",
                    session.bundleID.isEmpty ? "(none)" : session.bundleID,
                    nowPlaying.bundleID.isEmpty ? "(none)" : nowPlaying.bundleID)
            }
        }

        guard session.hasTrack, session.isMusic else {
            if ownsMediaSession {
                // The same app can switch from music to video. Drop its old track and tap.
                clearMusicSession()
            } else {
                syncAudioMeter()
                syncBlindWatch()
            }
            return
        }

        var candidate = session
        // Some pauses only arrive as playbackRate=0. A later rate update can resume
        // playback because MediaRemoteSource keeps the original playing flag.
        candidate.isPlaying = session.advancing
        guard candidate.isPlaying || ownsMediaSession else {
            syncAudioMeter()
            syncBlindWatch()
            return
        }
        if !musicActive, candidate.isPlaying { beginMusicEntry() }
        let wasPlaying = nowPlaying.isPlaying
        nowPlaying = candidate
        notePlaybackActivity(wasPlaying: wasPlaying)
        syncAudioMeter()
        noteTrackChange()
        noteNeteaseTrack()
        syncBlindWatch()
    }

    /// Whether a two-finger swipe down is bringing the island back out of the notch.
    ///
    /// The first reveal of a song gets a calmer, finer spring than a skip (`musicEntryAnimation`),
    /// and a recalled island is that same moment again — the shell opens to announcement
    /// width and settles, then lets the resident compact wings do their usual read-back.
    /// A plain widen would just pin the island in place like a window, with none of the
    /// dynamic-island elasticity the rest of the shell moves with.
    @Published private(set) var islandRestoring = false
    private var restoreReleaseWork: DispatchWorkItem?

    func dismissMusicIsland() {
        musicIslandDismissed = true
    }

    /// The swipe-down counterpart of `dismissMusicIsland()`: a folded island comes
    /// back in its resident compact form first; only the next swipe down opens the
    /// player panel. The return breathes open once before settling, so it reads as
    /// the island coming back rather than a bar snapping wide.
    func restoreMusicIsland() {
        musicIslandDismissed = false
        islandRestoring = true
        restoreReleaseWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.islandRestoring = false
            self.restoreReleaseWork = nil
        }
        restoreReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.96, execute: work)
    }

    func beginMusicEntry() {
        // Entry grows the announcement shell, so it must have a name to show. That holds
        // even for the song that was paused here before the island let it go: to an
        // island coming back out of the notch it is news again, not a duplicate.
        lastAnnouncedTrack = ""
        // Playback resuming is one of the two events that bring a user-dismissed island
        // back out of the notch (the other is a new track announcing itself).
        musicIslandDismissed = false
        musicEntryReleaseWork?.cancel()
        musicEntrying = true
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.musicEntrying = false
            self.musicEntryReleaseWork = nil
        }
        musicEntryReleaseWork = work
        // Hold this through the slow under-notch reveal. It only selects the opening
        // curve; later track changes use the normal compact-music motion.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.96, execute: work)
    }

    // MARK: - when another app owns the media session

    /// Which app MediaRemote currently calls the system session — "" when it reports
    /// none.
    ///
    /// Not necessarily the app on the island. macOS keeps exactly one now-playing slot
    /// and the app that started playing last holds it, so a video takes the slot the
    /// instant it starts while DI goes on showing the music that is still playing. Both
    /// fixes below need to know which of those two is true.
    @Published private(set) var sessionOwnerBundleID = ""

    /// True while the island's player is also the one MediaRemote would answer for.
    /// While it is false DI is deaf and mute towards its own player: no payload will
    /// describe it, and no command addressed to the session will reach it.
    var ownsMediaSession: Bool {
        // A demo harness synthesises a session MediaRemote never sees, so there is
        // nothing for another app to take and nothing to hold back from.
        if RenderMode.active { return true }
        return !nowPlaying.bundleID.isEmpty && sessionOwnerBundleID == nowPlaying.bundleID
    }

    private var isAppleMusicSession: Bool { nowPlaying.bundleID == "com.apple.Music" }

    /// Whether the island's transport can actually reach the player it is showing.
    ///
    /// An MRCommand has no target: it goes to whichever app owns the session. Measured on
    /// 2026-09-16 — with a QuickTime document playing behind Apple Music's island, the
    /// island's own pause button stopped the video and left the music running. So the
    /// controls are only live when DI can reach its player: through the session it owns,
    /// or through Music.app's dictionary. Any other player is left alone, and the panel
    /// dims its controls instead of steering something else by proxy.
    var canControlNowPlaying: Bool { ownsMediaSession || isAppleMusicSession }

    /// How long a player DI cannot hear from may stay quiet before the island stops
    /// calling it playing. Long enough that no gap inside a track reaches it.
    private static let blindSilenceGrace: TimeInterval = 8
    private var blindWatchTimer: Timer?
    /// Bumped each time the island goes blind, so a read begun in one such spell cannot
    /// land in the next one and report a pause that has already been undone.
    private var blindSpell = 0
    private var blindAppleMusicReading = false
    private var blindSince: TimeInterval = 0
    private var blindAppleMusicConfirmedAt = -Double.infinity

    /// Watches a player DI can no longer hear from.
    ///
    /// While another app owns the session, nothing will ever tell DI that the music it is
    /// showing has stopped — MediaRemote only describes the slot's owner. Measured on
    /// 2026-09-16: Apple Music was paused behind a playing QuickTime document and the
    /// stream stayed completely silent, so the island held a stopped song out over the
    /// menu bar with its progress bar still running, and went on holding it. Two sources
    /// answer what the stream no longer does — Music.app's own dictionary, and for every
    /// other player the process tap DI is already running on it.
    private func syncBlindWatch() {
        let watching = !ownsMediaSession && nowPlaying.hasTrack && nowPlaying.isMusic
            && nowPlaying.isPlaying
        guard watching else {
            blindWatchTimer?.invalidate()
            blindWatchTimer = nil
            return
        }
        guard nowPlaying.canVerifyMusicByProcess else {
            blindPlaybackStopped(stoppedAgo: 0)
            return
        }
        guard blindWatchTimer == nil else { return }
        blindSpell &+= 1
        blindSince = ProcessInfo.processInfo.systemUptime
        blindAppleMusicConfirmedAt = -.infinity
        blindWatchTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.checkBlindPlayback() }
        }
        checkBlindPlayback()
    }

    private func checkBlindPlayback() {
        guard !ownsMediaSession, nowPlaying.hasTrack, nowPlaying.isMusic,
            nowPlaying.isPlaying
        else {
            syncBlindWatch()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if isAppleMusicSession { pollAppleMusicWhileBlind() }
        // A direct, recent playing state also covers intentionally quiet music.
        guard now - blindAppleMusicConfirmedAt >= Self.blindSilenceGrace else { return }
        let quiet = audioMeter.quietSeconds(for: nowPlaying.bundleID) ?? (now - blindSince)
        guard quiet >= Self.blindSilenceGrace else { return }
        blindPlaybackStopped(stoppedAgo: quiet)
    }

    /// Apple Music can simply be asked, so ask it rather than infer from its audio. The
    /// read runs off the main thread, and only against an already running Music.app:
    /// `tell application "Music"` would otherwise launch the player DI merely observes.
    private func pollAppleMusicWhileBlind() {
        guard Self.isRunning("com.apple.Music"), !blindAppleMusicReading else { return }
        blindAppleMusicReading = true
        let spell = blindSpell
        Task.detached { [weak self] () -> Void in
            let result = runDIAppleScript(
                "tell application \"Music\" to return player state as text")
            guard let self else { return }
            await MainActor.run {
                self.blindAppleMusicReading = false
                guard result.succeeded, self.blindSpell == spell,
                    !self.ownsMediaSession, self.isAppleMusicSession,
                    self.nowPlaying.isPlaying
                else { return }
                if result.output.lowercased() == "playing" {
                    self.blindAppleMusicConfirmedAt = ProcessInfo.processInfo.systemUptime
                } else {
                    self.blindPlaybackStopped(stoppedAgo: 0)
                }
            }
        }
    }

    /// Treated as exactly what it is: a pause DI learned about late. The grace runs from
    /// when the music actually stopped, not from when the silence was finally noticed.
    private func blindPlaybackStopped(stoppedAgo: TimeInterval) {
        if DIAppEnvironment.isDevelopment {
            NSLog(
                "DI: %{public}@ stopped while another app held the media session",
                nowPlaying.bundleID)
        }
        nowPlaying.reanchor()
        nowPlaying.isPlaying = false
        lastPlayingAt = Date().addingTimeInterval(-stoppedAgo)
        armPausedGrace()
        syncAudioMeter()
        syncBlindWatch()
    }

    private static func isRunning(_ bundleID: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .contains { !$0.isTerminated }
    }

    private var meterStopWork: DispatchWorkItem?

    private func syncAudioMeter() {
        let bundleID = nowPlaying.bundleID
        if nowPlaying.isPlaying, ownsMediaSession {
            meterStopWork?.cancel()
            meterStopWork = nil
            guard meterBundleID != bundleID, meterStartWork == nil else { return }
            // Replace the old player's tap without waiting through the new entry.
            if meterBundleID != nil {
                setAudioMeterTarget(bundleID)
                return
            }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.meterStartWork = nil
                guard self.ownsMediaSession, self.nowPlaying.isPlaying else { return }
                self.setAudioMeterTarget(self.nowPlaying.bundleID)
            }
            meterStartWork = work
            // Give the shell time to open before Core Audio creates the tap.
            let delay = musicEntrying ? 0.52 : 0.28
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return
        }

        meterStartWork?.cancel()
        meterStartWork = nil
        guard let meterBundleID else { return }
        if !ownsMediaSession, nowPlaying.isPlaying, nowPlaying.canVerifyMusicByProcess,
            meterBundleID == bundleID, audioMeter.quietSeconds(for: bundleID) != nil
        {
            return // The existing music tap can still verify ongoing playback.
        }
        // NetEase can briefly report a pause between songs. Only keep its tap through
        // that gap while its music session still owns the slot.
        if ownsMediaSession, bundleID == "com.netease.163music", meterBundleID == bundleID {
            guard meterStopWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in self?.stopAudioMeter() }
            meterStopWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
        } else {
            stopAudioMeter()
        }
    }

    private func stopAudioMeter() {
        meterStartWork?.cancel()
        meterStartWork = nil
        meterStopWork?.cancel()
        meterStopWork = nil
        if meterBundleID != nil { setAudioMeterTarget(nil) }
    }

    private func setAudioMeterTarget(_ bundleID: String?) {
        meterBundleID = bundleID
        audioMeter.setTarget(bundleID) { [weak self] started in
            guard let self, bundleID != nil else { return }
            self.systemAudioBlocked = !started
            if !started { self.meterBundleID = nil }
        }
    }

    /// Shuffle and repeat are not part of the now-playing stream. Keep the latest value
    /// while a request is in flight, then replace it with Music.app's response. The
    /// revision prevents a slow hover-open read from overwriting a newer button tap.
    @Published var shuffleOn = false
    @Published var repeatMode: RepeatMode = .off
    private var playbackModeRevision = 0

    /// Shuffle and repeat can be read back from Apple Music, so their highlighted
    /// state is truthful there. Other players only accept a best-effort MediaRemote
    /// command and cannot confirm the result, so the island does not offer them.
    var supportsPlaybackModes: Bool {
        nowPlaying.bundleID == "com.apple.Music"
    }

    /// Ask the player directly. This is deliberately a fresh read on every panel open:
    /// Music.app can change these modes from its own controls while DI is hidden.
    func refreshPlaybackModes() {
        guard nowPlaying.bundleID == "com.apple.Music" else { return }
        playbackModeRevision &+= 1
        let revision = playbackModeRevision
        let bundleID = nowPlaying.bundleID
        Task.detached { [weak self] () -> Void in
            let result = runDIAppleScript(
                "tell application \"Music\" to return {shuffle enabled, song repeat}")
            guard result.succeeded, let modes = Self.playbackModes(from: result.output) else {
                return
            }
            guard let self else { return }
            await MainActor.run {
                guard self.playbackModeRevision == revision,
                    self.nowPlaying.bundleID == bundleID
                else { return }
                self.shuffleOn = modes.shuffle
                self.repeatMode = modes.repeatMode
            }
        }
    }

    func toggleShuffle() {
        guard supportsPlaybackModes else { return }
        requestPlaybackModeChange(
            """
            tell application "Music"
                set currentShuffle to shuffle enabled
                if currentShuffle then
                    set shuffle enabled to false
                else
                    set shuffle enabled to true
                end if
                delay 0.35
                return {shuffle enabled, song repeat}
            end tell
            """)
    }

    func cycleRepeat() {
        guard supportsPlaybackModes else { return }
        requestPlaybackModeChange(
            """
            tell application "Music"
                set currentRepeat to song repeat
                if currentRepeat is off then
                    set song repeat to all
                else if currentRepeat is all then
                    set song repeat to one
                else
                    set song repeat to off
                end if
                delay 0.35
                return {shuffle enabled, song repeat}
            end tell
            """)
    }

    /// Write through Music.app's own dictionary, then perform a fresh read. MediaRemote
    /// accepts the same request but does not report whether a player applied it; using
    /// both paths made the old optimistic value look successful while it could be
    /// immediately overwritten by the slower hover-open read.
    private func requestPlaybackModeChange(_ script: String) {
        playbackModeRevision &+= 1
        let revision = playbackModeRevision
        let bundleID = nowPlaying.bundleID
        Task { @MainActor [weak self] in
            let result = await Task.detached { runDIAppleScript(script) }.value
            guard let self, self.playbackModeRevision == revision,
                self.nowPlaying.bundleID == bundleID
            else { return }
            guard result.succeeded,
                let modes = Self.playbackModes(from: result.output)
            else {
                self.refreshPlaybackModes()
                return
            }
            self.shuffleOn = modes.shuffle
            self.repeatMode = modes.repeatMode
        }
    }

    private nonisolated static func playbackModes(from output: String)
        -> (shuffle: Bool, repeatMode: RepeatMode)?
    {
        let values = output.split(separator: ",", maxSplits: 1)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard values.count == 2 else { return nil }
        let mode: RepeatMode
        switch values[1] {
        case "one": mode = .one
        case "all": mode = .all
        case "off": mode = .off
        default: return nil
        }
        guard values[0] == "true" || values[0] == "false" else { return nil }
        return (values[0] == "true", mode)
    }

    /// 网易云's heart, in the leading slot where Apple Music keeps repeat. It is only ever
    /// what `NeteaseLike` last read from 网易云's own Controls menu: the tap is not shown
    /// until 网易云 reports the new state. The render harness sets it directly.
    @Published var neteaseLike: NeteaseLikeState = .unknown
    /// Bumped when a tap starts and ends, so a read begun before it cannot land after it.
    private var neteaseLikeRevision = 0
    private var neteaseLikeBusy = false
    /// The song the current `neteaseLike` belongs to.
    private var neteaseLikeTrack = ""
    private var accessibilityGrantObserver: NSObjectProtocol?
    private static let neteaseAccessRequestedKey = "neteaseLikeAccessRequested"
    private static let accessibilityTrustedBuildKey = "accessibilityTrustedBuild"
    /// The waveform needs the system-audio permission, and an update invalidates that one
    /// the same way it invalidates the heart's. A process tap that will not start is the
    /// only signal DI gets, so the settings page reports that rather than guessing.
    @Published private(set) var systemAudioBlocked = false
    /// Menu reads and presses are blocking IPC into 网易云; one serial queue keeps them off
    /// the main thread and out of each other's way.
    private let neteaseLikeQueue = DispatchQueue(label: "com.lainchou.di.netease-like")

    var supportsNeteaseLike: Bool {
        nowPlaying.bundleID == NeteaseLike.bundleID
    }

    private var neteaseTrackIdentity: String {
        nowPlaying.title + "\u{1}" + nowPlaying.artist
    }

    /// Read 网易云's like for the playing song. A different song first drops the old answer
    /// to unknown, so a heart never carries over to the next track.
    func refreshNeteaseLike(after delay: TimeInterval = 0) {
        guard supportsNeteaseLike, !RenderMode.active else { return }
        let identity = neteaseTrackIdentity
        if identity != neteaseLikeTrack {
            neteaseLikeTrack = identity
            neteaseLike = .unknown
        }
        guard NeteaseLike.isTrusted else {
            neteaseLike = accessibilityState
            return
        }
        DIAppEnvironment.defaults.set(Self.currentBuild, forKey: Self.accessibilityTrustedBuildKey)
        let revision = neteaseLikeRevision
        neteaseLikeQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            let reported = NeteaseLike.read()
            Task { @MainActor [weak self] in
                guard let self, !self.neteaseLikeBusy,
                    self.neteaseLikeRevision == revision,
                    self.neteaseTrackIdentity == identity
                else { return }
                self.neteaseLike = reported
            }
        }
    }

    /// 网易云 moves its menu to the next song's like before MediaRemote names that song
    /// (measured 0.26–0.39s ahead), so the new title can be read at once. The later read
    /// is only a net for a slow 网易云.
    private func noteNeteaseTrack() {
        guard supportsNeteaseLike, nowPlaying.hasTrack,
            neteaseTrackIdentity != neteaseLikeTrack
        else { return }
        refreshNeteaseLike(after: 0.1)
        refreshNeteaseLike(after: 1.2)
    }

    func toggleNeteaseLike() {
        guard supportsNeteaseLike, !RenderMode.active, !neteaseLikeBusy else { return }
        guard NeteaseLike.isTrusted else {
            neteaseLike = .needsAccess
            requestNeteaseLikeAccess()
            return
        }
        let expected = neteaseLike
        guard expected == .liked || expected == .notLiked else {
            refreshNeteaseLike()
            return
        }
        neteaseLikeBusy = true
        neteaseLikeRevision &+= 1
        let identity = neteaseTrackIdentity
        neteaseLikeQueue.async { [weak self] in
            let reported = NeteaseLike.toggle(from: expected)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.neteaseLikeBusy = false
                self.neteaseLikeRevision &+= 1
                guard self.neteaseTrackIdentity == identity else { return }
                self.neteaseLike = reported
                // 网易云 flips its mark before the request finishes; a failed request can
                // still take it back.
                self.refreshNeteaseLike(after: 1.5)
            }
        }
    }

    /// Which of the two "no permission" answers DI is looking at.
    ///
    /// DI records the build it was last trusted in. A different build means the permission
    /// was granted to a previous DI and macOS no longer applies it here — the entry in
    /// System Settings looks switched on and does nothing — so the only instruction that
    /// helps is to remove DI from that list and add it again.
    private var accessibilityState: NeteaseLikeState {
        guard let trusted = DIAppEnvironment.defaults.string(forKey: Self.accessibilityTrustedBuildKey)
        else { return .needsAccess }
        return trusted == Self.currentBuild ? .needsAccess : .accessLost
    }

    /// True in the shape an update leaves behind: trusted in an earlier build, not now.
    var accessibilityGrantIsStale: Bool {
        !NeteaseLike.isTrusted && accessibilityState == .accessLost
    }

    private static var currentBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    /// The system's own request appears only while DI has never been answered. Once an
    /// entry exists — including a stale one an update left behind — it never appears again,
    /// so the heart opens the list the user has to repair instead.
    private func requestNeteaseLikeAccess() {
        observeAccessibilityGrant()
        let defaults = DIAppEnvironment.defaults
        if accessibilityState == .accessLost || defaults.bool(forKey: Self.neteaseAccessRequestedKey) {
            NeteaseLike.openAccessibilitySettings()
        } else {
            defaults.set(true, forKey: Self.neteaseAccessRequestedKey)
            NeteaseLike.requestAccess()
        }
    }

    /// macOS announces changes to the Accessibility list on this distributed notification;
    /// the trust check itself can lag the announcement slightly.
    private func observeAccessibilityGrant() {
        guard accessibilityGrantObserver == nil else { return }
        accessibilityGrantObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.accessibility.api"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { self?.refreshNeteaseLike() }
            }
        }
    }

    func seekMusic(to seconds: Double) {
        guard canControlNowPlaying else { return }
        if ownsMediaSession {
            nowPlayingSource?.seek(to: seconds)
        } else {
            runAppleMusicScript(
                "set player position to " + String(format: "%.3f", max(0, seconds)))
        }
        // Reflect it at once; the stream confirms a moment later.
        nowPlaying.elapsed = seconds
        nowPlaying.sampledAt = Date()
    }

    /// Transport for the player on the island — which is not always the one that owns the
    /// media session. A command sent into a session a video has taken pauses the video,
    /// so it only goes out while DI owns the session; Music.app is reachable either way
    /// through its own dictionary, and any other player is left alone.
    func mediaCommand(_ command: MediaCommand) {
        guard canControlNowPlaying else { return }
        if ownsMediaSession {
            nowPlayingSource?.send(command)
        } else {
            runAppleMusicScript(Self.appleMusicVerb(for: command))
        }
        // The stream reports the new state, but reflecting the toggle straight away
        // keeps the button from feeling laggy over the adapter round-trip. It has to start
        // the paused grace too: the confirming payload will find playback already
        // stopped here and could no longer tell when it stopped. The position is settled
        // before the flip, or a resume starts the bar from the old anchor (`reanchor`).
        if command == .togglePlayPause {
            let wasPlaying = nowPlaying.isPlaying
            nowPlaying.reanchor()
            nowPlaying.isPlaying.toggle()
            notePlaybackActivity(wasPlaying: wasPlaying)
            if !nowPlaying.isPlaying, !RenderMode.active { syncAudioMeter() }
            syncBlindWatch()
        }
    }

    private static func appleMusicVerb(for command: MediaCommand) -> String {
        switch command {
        case .play: return "play"
        case .pause: return "pause"
        case .togglePlayPause: return "playpause"
        case .nextTrack: return "next track"
        case .previousTrack: return "previous track"
        }
    }

    /// Only ever sent to a Music.app that is already running: `tell application "Music"`
    /// launches it otherwise, and a stale island must never resurrect a player the user
    /// deliberately quit.
    private func runAppleMusicScript(_ body: String) {
        guard isAppleMusicSession, Self.isRunning("com.apple.Music") else { return }
        Task.detached { _ = runDIAppleScript("tell application \"Music\" to \(body)") }
    }

    /// Bring the app that owns the current media session to the front. Only an already
    /// running app is eligible: a stale album cover must never relaunch a player the
    /// user deliberately quit.
    ///
    /// `NSRunningApplication.activate` alone is insufficient from DI's accessory,
    /// non-activating panel: if the player is technically already active while another
    /// app's window is in front, AppKit can treat activation as a no-op and never raise
    /// the player's windows. Re-opening its existing bundle through NSWorkspace sends
    /// the proper reopen/activation request; the completion then raises every window.
    func activateNowPlayingApp() {
        guard !nowPlaying.bundleID.isEmpty,
            let application = NSRunningApplication.runningApplications(
                withBundleIdentifier: nowPlaying.bundleID
            ).first,
            let applicationURL = application.bundleURL
        else { return }

        // Let the non-activating panel finish dispatching its mouse-up before asking
        // Launch Services to switch applications.
        DispatchQueue.main.async {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            configuration.addsToRecentItems = false
            configuration.createsNewApplicationInstance = false
            NSWorkspace.shared.openApplication(
                at: applicationURL,
                configuration: configuration
            ) { reopened, _ in
                DispatchQueue.main.async {
                    let target = reopened ?? application
                    target.unhide()
                    target.activate(options: [.activateAllWindows])
                }
            }
        }
    }

    /// Human name for whatever app owns the media session.
    var nowPlayingSourceName: String {
        switch nowPlaying.bundleID {
        case "com.apple.Music": return "音乐"
        case "com.netease.163music": return "网易云音乐"
        case "com.spotify.client": return "Spotify"
        case "": return ""
        default:
            return NSRunningApplication.runningApplications(
                withBundleIdentifier: nowPlaying.bundleID
            ).first?.localizedName ?? nowPlaying.bundleID
        }
    }

}

/// Gives both DI surfaces the residency of a system overlay rather than an ordinary
/// app window. `canJoinAllSpaces` covers desktop Spaces; `fullScreenAuxiliary` lets
/// an auxiliary panel accompany a full-screen app; macOS 26's
/// `canJoinAllApplications` additionally covers other applications and Stage Manager.
/// The caller still has to be a non-activating panel (or panel-like window): collection
/// behavior alone does not make a regular foreground window eligible for that Space.
@MainActor
func configureSystemOverlayWindow(_ window: NSWindow) {
    window.level = .screenSaver
    window.hidesOnDeactivate = false
    window.isExcludedFromWindowsMenu = true
    if #available(macOS 26.0, *) {
        // `canJoinAllApplications` is the macOS 26 full-screen/Stage Manager role
        // for system overlays. Apple documents it as mutually exclusive with the
        // older auxiliary role; combining both leaves WindowServer with competing
        // Space membership during the full-screen transition.
        window.collectionBehavior = [
            .canJoinAllSpaces, .canJoinAllApplications, .stationary, .ignoresCycle,
        ]
    } else {
        window.collectionBehavior = [
            .canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle,
        ]
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// Shared by SwiftUI controls hosted in AppKit panels and the menu-bar item.
    private(set) static weak var shared: AppDelegate?

    let state = AppState()
    /// One island per display, keyed by display: fused with the cutout on a notched
    /// screen, floating under the top edge of any other.
    private var islands: [CGDirectDisplayID: NotchWindowController] = [:]
    /// Permanent menu-bar presence; the app intentionally has no Dock tile.
    private var statusItem: NSStatusItem?
    private var menuBarCollisionProtector: MenuBarCollisionProtector?
    private var statusMenu: NSMenu?
    /// True from the moment the status menu is built until it closes, so the brightness
    /// observation is begun and ended exactly once per open.
    private var observingDisplaysForMenu = false
    private var updateManager: UpdateManager?
    private var settingsWindowController: SettingsWindowController?
    private var soundWindowController: ControlWindowController?
    private var displaysWindowController: ControlWindowController?
    private var didStartRuntime = false
    private var launchConflictAttempts = 0
    private var appToRestore: URL?
    override init() {
        super.init()
        AppDelegate.shared = self
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A regular foreground application is not eligible to layer its own window
        // above another application's native full-screen Space. DI behaves like a
        // system utility instead: no Dock tile, no activation stealing.
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        resolveSameIdentityAndStart()
    }

    /// Only one DI process may own the notch. Development mode pauses another DI process,
    /// then restores its exact URL when the development process exits.
    private func resolveSameIdentityAndStart() {
        let otherApps = NSRunningApplication.runningApplications(
            withBundleIdentifier: DIAppEnvironment.bundleIdentifier)
            .filter { !$0.isTerminated && $0.processIdentifier != getpid() }
        guard !otherApps.isEmpty else {
            startRuntimeOnce()
            return
        }

        let developmentApps = otherApps.filter { app in
            app.bundleURL?.path.contains("/Build/Dev/") == true
        }
        guard DIAppEnvironment.isDevelopment else {
            guard !developmentApps.isEmpty else {
                startRuntimeOnce()
                return
            }
            modeLog("launch yielded-to-development-mode")
            NSApp.terminate(nil)
            return
        }

        if launchConflictAttempts == 0 {
            let normalApps = otherApps.filter { !developmentApps.contains($0) }
            appToRestore = normalApps.first?.bundleURL
            otherApps.forEach { _ = $0.terminate() }
            modeLog("development paused-existing-di count=\(otherApps.count)")
        }
        launchConflictAttempts += 1
        if launchConflictAttempts <= 30 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.resolveSameIdentityAndStart()
            }
            return
        }

        appToRestore = nil
        let alert = NSAlert()
        alert.messageText = "无法启动开发模式"
        alert.informativeText = "请先从菜单栏退出正在运行的 DI，再重新打开开发模式。"
        alert.alertStyle = .warning
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func startRuntimeOnce() {
        guard !didStartRuntime else { return }
        didStartRuntime = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        installStatusItem()
        AppAudioMixer.shared.start()
        DisplayBrightness.shared.start()
        BrightnessKeys.shared.start()
        let updateDemoEnabled = DIAppEnvironment.isDevelopment
            && CommandLine.arguments.contains("--update-demo")
        let postUpdateAnnouncement: UpdateManager.PostUpdateAnnouncement?
        if DIAppEnvironment.updatesEnabled {
            updateManager = UpdateManager()
            updateManager?.start()
            postUpdateAnnouncement = updateManager?.takePostUpdateAnnouncement()
        } else {
            postUpdateAnnouncement = nil
        }
        DispatchQueue.main.async { [weak self] in
            self?.updatePresentationMode()
            // Once the panel is actually on screen — greeting while the island is still
            // being built would have it appear already open instead of growing out of
            // the notch, which is the whole point of the gesture.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let self else { return }
                if updateDemoEnabled {
                    self.state.playUpdateAnnouncement(
                        title: "DI 0.14-0.15 已更新",
                        notes: "0.14\n优化了更新检查和后台下载流程。\n\n0.15\n修复了一些已知问题，戏弄了一些小广\n\n合并多个版本的更新内容会继续按版本顺序显示。")
                } else if let postUpdateAnnouncement {
                    self.state.playUpdateAnnouncement(
                        title: postUpdateAnnouncement.title,
                        notes: postUpdateAnnouncement.notes)
                } else if DIAppEnvironment.isDevelopment {
                    self.state.playLaunchGreeting(
                        title: "DI Dev", subtitle: "开发版本", duration: 2.1)
                } else {
                    self.state.playLaunchGreeting()
                }
            }
        }
    }

    @objc private func screensChanged() {
        updatePresentationMode()
    }

    /// Every display carries an island: the notched built-in display in its cutout, an
    /// external display — or a built-in one without a notch — as a capsule floating under
    /// its top edge. With the lid open beside an external screen there are two, the way
    /// Lain once put the two surfaces: 一个在外接屏一个MacBook屏幕.
    func updatePresentationMode() {
        let screens = NSScreen.screens
        let notched = screens.filter { $0.safeAreaInsets.top > 0 }.count
        modeLog("arbitrate screens=\(screens.count) notched=\(notched)")
        var present = Set<CGDirectDisplayID>()
        for screen in screens {
            guard let display = screen.displayID else { continue }
            present.insert(display)
            let island = islands[display] ?? NotchWindowController(state: state)
            islands[display] = island
            island.show(on: screen)
        }
        for (display, island) in islands where !present.contains(display) {
            island.hide()
            islands[display] = nil
        }
    }

    private func hideIslands() {
        islands.values.forEach { $0.hide() }
    }

    /// Temporary diagnostics for the presentation arbiter.
    private func modeLog(_ line: String) {
        guard let handle = DIAppEnvironment.openDiagnosticLog("mode") else { return }
        let stamped = "\(Date().timeIntervalSince1970) \(line)\n"
        handle.write(Data(stamped.utf8))
        try? handle.close()
    }

    /// The menu-bar entry opens the app's one ordinary settings window.
    func showSettings() {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                state: state,
                updateManager: updateManager)
        }
        settingsWindowController?.show()
    }

    /// The one permanent, always-visible sign that DI is running.
    ///
    /// It used to appear only while the capsule was hidden by its own ✕, which meant that
    /// on a bare notched MacBook — where the arbiter hides the capsule anyway and the idle
    /// island is invisible by design — a running DI showed nothing at all, anywhere. An
    /// accessory app has no Dock tile to fall back on, so this is it.
    func installStatusItem() {
        guard statusItem == nil else { return }
        let autosaveName = DIAppEnvironment.statusItemAutosaveName
        let positionKey = "NSStatusItem Preferred Position \(autosaveName)"
        if DIAppEnvironment.defaults.object(forKey: positionKey) == nil {
            DIAppEnvironment.defaults.set(CGFloat(0), forKey: positionKey)
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = autosaveName
        item.button?.image = makeStatusItemImage()
        item.button?.toolTip = DIAppEnvironment.displayName
        item.button?.target = self
        item.button?.action = #selector(statusItemClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        modeLog(
            "statusItem button=\(item.button != nil) image=\(item.button?.image != nil) "
                + "visible=\(item.isVisible) window=\(item.button?.window?.frame ?? .zero)")
        let menu = NSMenu()
        // Built fresh each time so future state-dependent commands cannot go stale.
        menu.delegate = self
        statusMenu = menu
        statusItem = item
        if MenuBarCollisionProtector.enabled {
            menuBarCollisionProtector = MenuBarCollisionProtector(item: item, state: state)
        }
    }

    private func makeStatusItemImage() -> NSImage? {
        let displayName = DIAppEnvironment.displayName
        let capsule = NSImage(systemSymbolName: "capsule.fill", accessibilityDescription: displayName)
        guard DIAppEnvironment.isDevelopment, let capsule else { return capsule }

        let size = NSSize(width: capsule.size.width + 5, height: capsule.size.height + 2)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            defer { context.endTransparencyLayer() }
            capsule.draw(in: rect)

            let center = CGPoint(x: rect.midX, y: rect.midY + 0.25)
            let prompt = CGMutablePath()
            prompt.move(to: CGPoint(x: center.x - 4.5, y: center.y + 2.5))
            prompt.addLine(to: CGPoint(x: center.x - 1, y: center.y))
            prompt.addLine(to: CGPoint(x: center.x - 4.5, y: center.y - 2.5))
            prompt.move(to: CGPoint(x: center.x + 1, y: center.y - 2.5))
            prompt.addLine(to: CGPoint(x: center.x + 4.5, y: center.y - 2.5))

            context.setBlendMode(.destinationOut)
            context.setStrokeColor(NSColor.black.cgColor)
            context.setLineWidth(1.75)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.addPath(prompt)
            context.strokePath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = displayName
        return image
    }

    @objc private func statusItemClicked() {
        showStatusMenu()
    }

    private func showStatusMenu() {
        guard let item = statusItem, let menu = statusMenu else { return }
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // BetterDisplay-style: the sliders live in the menu itself, in a 声音 section of
        // apps and a 显示器 section of displays; the windows keep the devices, the boost
        // and the brightness keys, and open from the end of each section.
        StatusMenuControls.appendSound(to: menu, target: self, openWindow: #selector(openSoundFromMenu))
        StatusMenuControls.appendDisplays(
            to: menu, target: self, openWindow: #selector(openDisplaysFromMenu))
        if !observingDisplaysForMenu {
            // The menu shows brightness levels, so it observes like the windows do.
            DisplayBrightness.shared.beginObserving()
            observingDisplaysForMenu = true
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "设置…", action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        if DIAppEnvironment.updatesEnabled {
            if let updateStatus = updateManager?.statusMenuTitle {
                let statusItem = menu.addItem(withTitle: updateStatus, action: nil, keyEquivalent: "")
                statusItem.isEnabled = false
            }
            if updateManager?.hasDeferredUpdate == true {
                menu.addItem(withTitle: "安装更新…", action: #selector(installDeferredUpdateFromMenu), keyEquivalent: "")
            }
            let checkItem = menu.addItem(
                withTitle: updateManager?.manualCheckMenuTitle ?? "检查更新…",
                action: #selector(checkForUpdatesFromMenu),
                keyEquivalent: "")
            checkItem.isEnabled = updateManager?.canStartManualCheck ?? true
        }
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "退出 \(DIAppEnvironment.displayName)",
            action: #selector(quitFromMenu), keyEquivalent: "q")
        menu.items.forEach { $0.target = self }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard observingDisplaysForMenu else { return }
        observingDisplaysForMenu = false
        DisplayBrightness.shared.endObserving()
    }

    @objc private func openSettingsFromMenu() {
        showSettings()
    }

    @objc private func openSoundFromMenu() {
        if soundWindowController == nil {
            soundWindowController = ControlWindowController(kind: .sound)
        }
        soundWindowController?.show()
    }

    @objc private func openDisplaysFromMenu() {
        if displaysWindowController == nil {
            displaysWindowController = ControlWindowController(kind: .displays)
        }
        displaysWindowController?.show()
    }

    @objc private func checkForUpdatesFromMenu() {
        updateManager?.checkForUpdates(userInitiated: true)
    }

    @objc private func installDeferredUpdateFromMenu() {
        updateManager?.installDeferredUpdate()
    }

    @objc private func quitFromMenu() {
        NSApp.terminate(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Re-launch via Finder/Spotlight: re-arbitrate, and say hello again — with no Dock
        // tile that greeting is the only acknowledgement a second launch attempt gets.
        updatePresentationMode()
        state.playLaunchGreeting()
        return true
    }

    /// DI is a menu-bar/island utility; closing settings must not terminate it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let updateManager,
           !updateManager.shouldAllowApplicationTermination() {
            return .terminateCancel
        }
        scheduleAppRestoreIfNeeded()
        updateManager?.stop()
        // Hand every rerouted app back to its own output before the process goes. The
        // system would tear the taps down with the process anyway; this is just cleaner.
        AppAudioMixer.shared.stop()
        DisplayBrightness.shared.stop()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Fallback for termination paths that do not ask the delegate first.
        updateManager?.stop()
        scheduleAppRestoreIfNeeded()
    }

    private func scheduleAppRestoreIfNeeded() {
        guard DIAppEnvironment.isDevelopment, let appToRestore else { return }
        guard let helper = Bundle.main.url(forResource: "restore-user-build", withExtension: "sh") else {
            modeLog("development restore-helper-missing")
            return
        }
        self.appToRestore = nil
        let process = Process()
        process.executableURL = helper
        process.arguments = [appToRestore.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            modeLog("development scheduled-di-restore")
        } catch {
            modeLog("development restore-helper-failed")
        }
    }

}

extension NSScreen {
    /// The display behind this screen, which outlives the `NSScreen` object AppKit hands
    /// out again after every rearrangement.
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

/// Development harnesses dispatch before the ordinary menu-bar/island app starts.
@main
enum AppEntry {
    static func main() {
        if CommandLine.arguments.contains("--render") {
            RenderHarness.main()
        } else if CommandLine.arguments.contains("--music-demo") {
            RenderHarness.musicDemo()
        } else if CommandLine.arguments.contains("--hover-demo") {
            RenderHarness.hoverDemo()
        } else if CommandLine.arguments.contains("--tray-demo") {
            RenderHarness.trayDemo()
        } else if CommandLine.arguments.contains("--control-demo") {
            RenderHarness.controlDemo()
        } else if CommandLine.arguments.contains("--focus-demo") {
            RenderHarness.focusDemo()
        } else if CommandLine.arguments.contains("--panel-shapes") {
            RenderHarness.panelShapes()
        } else if CommandLine.arguments.contains("--stage-demo") {
            RenderHarness.stageDemo()
        } else if CommandLine.arguments.contains("--stage-render") {
            RenderHarness.stageRender()
        } else {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }
}
