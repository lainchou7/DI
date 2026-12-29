import AppKit
import CoreImage
import Foundation

/// What the system says is playing, in the only shape the island cares about.
///
/// Artwork arrives as a ~600×600 JPEG. Handing that straight to SwiftUI means it is
/// resampled on every frame of a morph, so the derived sizes the island actually
/// draws are prepared once, here, when the track changes.
struct NowPlaying: Equatable {
    var title = ""
    var artist = ""
    var album = ""
    /// Bundle id of the app that owns the session (com.apple.Music, com.netease.163music…).
    var bundleID = ""
    var isPlaying = false
    /// MediaRemote's explicit answer to whether the session belongs to a music app.
    /// `nil` means the player did not publish the field, not "probably music".
    var isMusicApp: Bool?
    /// A secondary hint for players that omit `isMusicApp`.
    var mediaType = ""
    var duration: Double = 0
    /// Playback position at `sampledAt`; the live value is extrapolated from there so
    /// the progress bar moves without re-asking the source.
    var elapsed: Double = 0
    var sampledAt = Date()
    /// The player's own `playbackRate`; nil until it publishes one. `playing` alone does not
    /// say the position moves: MediaRemote reads it as `elapsedTime + rate × elapsed time`,
    /// and a track Apple Music is still fetching reports `playing` at rate 0 — measured
    /// 2026-09-27, a song that never loaded ran up to 0:03 on the island at 0:00 in Music.
    var rate: Double?

    /// Whether the position is moving: playing, and not held at rate 0 by the player.
    var advancing: Bool { isPlaying && (rate ?? 1) > 0 }

    var coverSmall: NSImage?  // wing-sized
    var coverLarge: NSImage?  // panel-sized
    var backdrop: NSImage?  // pre-blurred panel background
    /// The artwork as it arrived (~600×600), for the lyric stage's sleeve-sized drawings
    /// (D-086). The island never draws it.
    var artwork: NSImage?
    /// The artwork's overall tone, clamped to stay legible on the island's black.
    var tint: NSColor = .white
    /// What the waveform draws with — the same tone, a shade brighter. Apple's bars
    /// are a muted mid-tone of the record, neither white nor vivid.
    var waveTint: NSColor = .white

    var hasTrack: Bool { !title.isEmpty }

    private var isNeteaseMusic: Bool { bundleID == "com.netease.163music" }

    /// The process of a mixed-use player can keep making sound after its music
    /// session disappears. Only retain a tap without session metadata for music apps.
    var canVerifyMusicByProcess: Bool {
        isMusicApp == true || isNeteaseMusic || bundleID == "com.apple.Music"
    }

    var isMusic: Bool {
        guard !bundleID.isEmpty else { return false }
        let type = mediaType.lowercased()
        // An app such as NetEase serves music and video under the same bundle ID.
        // A specific non-music type takes precedence over the app-level hint.
        guard ["", "music", "mrmediaremotemediatypemusic",
               "kmrmediaremotenowplayinginfotypeaudio"].contains(type)
        else { return false }
        if let isMusicApp { return isMusicApp }
        // "Audio" only describes the output; some video players also send it.
        // NetEase's song sessions can omit a more specific classification.
        return type == "music" || type == "mrmediaremotemediatypemusic" || isNeteaseMusic
    }

    var liveElapsed: Double {
        guard advancing else { return elapsed }
        return min(duration > 0 ? duration : .greatestFiniteMagnitude,
                   elapsed + Date().timeIntervalSince(sampledAt))
    }

    /// Moves the anchor to now and keeps the position.
    ///
    /// `liveElapsed` reads the anchor under whatever `advancing` says at the moment, so a
    /// flip has to settle the position under the state it is leaving. Flipped first, a
    /// resume ran a paused song's old anchor forward by the whole pause.
    mutating func reanchor() {
        elapsed = liveElapsed
        sampledAt = Date()
    }

    var progress: Double {
        guard duration > 0 else { return 0 }
        return max(0, min(1, liveElapsed / duration))
    }

    static func == (lhs: NowPlaying, rhs: NowPlaying) -> Bool {
        lhs.title == rhs.title && lhs.artist == rhs.artist && lhs.bundleID == rhs.bundleID
            && lhs.isPlaying == rhs.isPlaying && lhs.isMusicApp == rhs.isMusicApp
            && lhs.mediaType == rhs.mediaType && lhs.duration == rhs.duration
            && lhs.elapsed == rhs.elapsed && lhs.rate == rhs.rate
            && lhs.coverSmall === rhs.coverSmall
    }

    /// Nearest-fit redraw at the exact point size the island uses, at 2×.
    static func scaled(_ image: NSImage, to points: CGFloat) -> NSImage {
        let pixels = points * 2
        let target = NSImage(size: NSSize(width: points, height: points))
        target.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(
            in: NSRect(x: 0, y: 0, width: points, height: points),
            from: .zero, operation: .copy, fraction: 1)
        target.unlockFocus()
        target.size = NSSize(width: points, height: points)
        _ = pixels
        return target
    }

    /// The artwork's prevailing colour.
    ///
    /// Averaging every pixel in RGB looks reasonable and is wrong: a sleeve holding
    /// warm skin tones and a cool sky averages to grey, because opposing hues cancel.
    /// One cover measured S0.66 in its browns and came out at S0.16 — which is why the
    /// bars read as beige rather than tan. So the pixels are grouped by hue first, the
    /// heaviest group wins, and the average is taken inside that group, where nothing
    /// is left to cancel.
    static func dominantColor(of image: NSImage) -> NSColor {
        let side = 16
        // Draw into a bitmap of a KNOWN size. `NSImage.lockFocus()` gives the backing
        // store the display's scale, so a 16×16 image became a 32×32 bitmap and reading
        // rows 0..<16 sampled only the top-left quarter of the sleeve — which is why a
        // cover of blue sky over a golden field kept coming back blue.
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: rep)
        else { return .white }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .medium
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()

        var usable: [NSColor] = []
        for x in 0..<side {
            for y in 0..<side {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                // Only near-black and blown white are dropped outright; they carry no
                // colour of their own.
                if c.brightnessComponent > 0.10, c.brightnessComponent < 0.98 {
                    usable.append(c)
                }
            }
        }
        guard !usable.isEmpty else { return .white }

        // Which pixels count as "colourful" depends on the sleeve. A fixed threshold
        // gutted pastel artwork — one cover had four pixels left out of 256 — so the
        // cut comes from this cover's own median saturation.
        let saturations = usable.map(\.saturationComponent).sorted()
        let cut = max(0.05, saturations[saturations.count / 2])
        var colourful = usable.filter { $0.saturationComponent >= cut }
        if colourful.count < usable.count / 5 { colourful = usable }

        let group = dominantHueGroup(colourful) ?? usable
        let count = CGFloat(group.count)
        let mean = NSColor(
            srgbRed: group.map(\.redComponent).reduce(0, +) / count,
            green: group.map(\.greenComponent).reduce(0, +) / count,
            blue: group.map(\.blueComponent).reduce(0, +) / count, alpha: 1)

        // Keep the cover's hue, borrow a little of its saturation, and normalise
        // brightness to a narrow band rather than scaling it. Scaling was a bug of its
        // own: a dark sleeve needed lifting, but a pale one got pushed to near-white.
        //
        // Letting saturation run free was tried and rejected — vivid sleeves produced
        // bars that read as a coloured object sitting in the island rather than part of
        // it. Apple's restraint turns out to be the point: the record tints the bars, it
        // does not colour them, and holding every album to the same narrow band is what
        // keeps the island looking like one thing.
        return NSColor(
            hue: mean.hueComponent,
            saturation: min(0.22, mean.saturationComponent),
            brightness: 0.78 + mean.brightnessComponent * 0.08, alpha: 1)
    }

    /// Pixels sharing the record's prevailing hue.
    ///
    /// Twelve 30° bins, each weighted by how vivid and how bright its pixels are, so a
    /// small area of real colour outvotes a large muddy one. The winning bin is taken
    /// together with its two neighbours: a hue cluster often straddles a bin edge, and
    /// reds sit right on the 0°/360° seam.
    private static func dominantHueGroup(_ pixels: [NSColor]) -> [NSColor]? {
        guard !pixels.isEmpty else { return nil }
        let bins = 12
        var weight = [CGFloat](repeating: 0, count: bins)
        var buckets = [[NSColor]](repeating: [], count: bins)
        for c in pixels {
            let index = min(bins - 1, Int(c.hueComponent * CGFloat(bins)))
            buckets[index].append(c)
            weight[index] += c.saturationComponent * c.brightnessComponent
        }
        guard let best = weight.indices.max(by: { weight[$0] < weight[$1] }),
            weight[best] > 0
        else { return nil }
        let neighbours = [(best + bins - 1) % bins, best, (best + 1) % bins]
        let group = neighbours.flatMap { buckets[$0] }
        return group.isEmpty ? nil : group
    }

    /// The bars sit a touch brighter than the cover's mean so they separate from the
    /// black without shifting hue. The restraint already lives in `dominantColor`.
    static func muted(_ color: NSColor) -> NSColor {
        guard let base = color.usingColorSpace(.sRGB) else { return .white }
        return NSColor(
            hue: base.hueComponent,
            saturation: base.saturationComponent,
            brightness: min(0.92, base.brightnessComponent * 1.06), alpha: 1)
    }

    /// One CIGaussianBlur pass into a bitmap — the view layer then only draws a
    /// finished image instead of running a filter every frame.
    static func blurred(_ image: NSImage) -> NSImage? {
        guard let tiff = image.tiffRepresentation, let input = CIImage(data: tiff),
            let filter = CIFilter(name: "CIGaussianBlur")
        else { return nil }
        filter.setValue(input, forKey: kCIInputImageKey)
        filter.setValue(26.0, forKey: kCIInputRadiusKey)
        // A blur grows the extent; crop back or the result letterboxes.
        guard let output = filter.outputImage,
            let cg = CIContext().createCGImage(output, from: input.extent)
        else { return nil }
        return NSImage(cgImage: cg, size: input.extent.size)
    }
}

/// Where now-playing data comes from.
///
/// The system-wide read path is gated: since macOS 15.4 `mediaremoted` only answers
/// callers whose code-signing identifier starts with `com.apple.`, so DI asks through
/// the adapter running under Apple's own perl. If that door closes, another source
/// (per-app AppleScript, which reaches Apple Music but not 网易云音乐) can take its
/// place without the island knowing.
protocol NowPlayingSource: AnyObject {
    var onChange: ((NowPlaying) -> Void)? { get set }
    func start()
    func stop()
    /// Ask whatever owns the session to do something.
    func send(_ command: MediaCommand)
    /// Jump to a position, in seconds from the start.
    func seek(to seconds: Double)
    /// 1 = off, 3 = shuffle songs (2 shuffles albums, which is not what a single
    /// toggle should mean).
    func setShuffle(_ on: Bool)
    func setRepeat(_ mode: RepeatMode)
}

/// Repeat cycles the way Apple Music's does: off → the whole queue → this one track.
/// The adapter's modes were found by trying them against Music.app — 1 off, 2 one,
/// 3 all — since the tool documents only "mode: The repeat mode".
enum RepeatMode: Int, CaseIterable {
    case off = 1
    case one = 2
    case all = 3

    var next: RepeatMode {
        switch self {
        case .off: return .all
        case .all: return .one
        case .one: return .off
        }
    }
    var symbol: String { self == .one ? "repeat.1" : "repeat" }
    var isOn: Bool { self != .off }
}

/// The MRCommand ids the island uses. Writing is not gated the way reading is, but
/// it goes through the same adapter so there is one path to the media session.
enum MediaCommand: Int {
    case play = 0
    case pause = 1
    case togglePlayPause = 2
    case nextTrack = 4
    case previousTrack = 5
}

/// Streams the system session via `mediaremote-adapter.pl`, hosted by /usr/bin/perl.
final class MediaRemoteSource: NowPlayingSource {
    var onChange: ((NowPlaying) -> Void)?

    private let scriptURL: URL
    private let frameworkURL: URL
    private var process: Process?
    private var buffer = Data()
    private var current = NowPlaying()
    private let queue = DispatchQueue(label: "com.lainchou.di.nowplaying")

    /// The adapter ships inside the app bundle; nil when it is missing so the island
    /// simply never shows music rather than failing loudly.
    init?(bundle: Bundle = .main) {
        guard
            let script = bundle.url(
                forResource: "mediaremote-adapter", withExtension: "pl",
                subdirectory: "MediaRemoteAdapter"),
            let framework = bundle.url(
                forResource: "MediaRemoteAdapter", withExtension: "framework",
                subdirectory: "MediaRemoteAdapter")
        else { return nil }
        scriptURL = script
        frameworkURL = framework
    }

    func start() {
        guard process == nil else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [scriptURL.path, frameworkURL.path, "stream"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self else { return }
            self.queue.async { self.ingest(chunk) }
        }
        p.terminationHandler = { [weak self] _ in
            self?.process = nil
        }
        do {
            try p.run()
            process = p
        } catch {
            NSLog("DI: now-playing adapter failed to start: \(error)")
        }
    }

    func stop() {
        process?.terminate()
        process = nil
    }

    /// One short-lived perl invocation per command. These are user-initiated and rare,
    /// so a process is cheaper than keeping a second channel open.
    func send(_ command: MediaCommand) {
        run(["send", String(command.rawValue)])
    }

    func seek(to seconds: Double) {
        // The adapter takes microseconds.
        run(["seek", String(Int(max(0, seconds) * 1_000_000))])
    }

    func setShuffle(_ on: Bool) {
        run(["shuffle", on ? "3" : "1"])
    }

    func setRepeat(_ mode: RepeatMode) {
        run(["repeat", String(mode.rawValue)])
    }

    private func run(_ arguments: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [scriptURL.path, frameworkURL.path] + arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    private func ingest(_ chunk: Data) {
        buffer.append(chunk)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[buffer.startIndex..<newline])
            buffer = buffer[buffer.index(after: newline)...]
            guard let object = try? JSONSerialization.jsonObject(with: line)
                as? [String: Any]
            else { continue }
            let payload = object["payload"] as? [String: Any] ?? object
            let isDiff = object["diff"] as? Bool ?? false
            apply(payload, isDiff: isDiff)
        }
    }

    /// The stream sends one full snapshot, then diffs — absent keys mean "unchanged",
    /// so state is merged rather than replaced.
    ///
    /// A non-diff payload is a replacement, not an update. Starting it from the old
    /// value made a missing `mediaType` inherit "music" from the previous session.
    /// Diff keys can also explicitly become null, which removes their previous value.
    private func apply(_ payload: [String: Any], isDiff: Bool) {
        var next = isDiff ? current : NowPlaying()
        if payload.keys.contains("title") {
            next.title = payload["title"] as? String ?? ""
        }
        if payload.keys.contains("artist") {
            next.artist = payload["artist"] as? String ?? ""
        }
        if payload.keys.contains("album") {
            next.album = payload["album"] as? String ?? ""
        }
        if payload.keys.contains("bundleIdentifier") {
            next.bundleID = payload["bundleIdentifier"] as? String ?? ""
        }
        if payload.keys.contains("playing") {
            next.isPlaying = payload["playing"] as? Bool ?? false
        }
        if payload.keys.contains("duration") {
            next.duration = payload["duration"] as? Double ?? 0
        }
        if payload.keys.contains("playbackRate") {
            next.rate = payload["playbackRate"] as? Double
        }
        if payload.keys.contains("elapsedTime") {
            next.elapsed = payload["elapsedTime"] as? Double ?? 0
            next.sampledAt = Self.anchor(for: payload, playing: next.isPlaying)
        }
        if payload.keys.contains("mediaType") {
            next.mediaType = payload["mediaType"] as? String ?? ""
        }
        if payload.keys.contains("isMusicApp") {
            // Browsers may expose a generic audio type for videos. Keep the app's
            // explicit classification so that audio alone cannot override it.
            next.isMusicApp = payload["isMusicApp"] as? Bool
        }
        if let base64 = payload["artworkData"] as? String,
            let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
            let image = NSImage(data: data)
        {
            next.coverSmall = NowPlaying.scaled(image, to: 24)
            next.coverLarge = NowPlaying.scaled(image, to: 56)
            next.backdrop = NowPlaying.blurred(image)
            next.artwork = image
            let dominant = NowPlaying.dominantColor(of: image)
            next.tint = dominant
            next.waveTint = NowPlaying.muted(dominant)
        }
        // A new title usually arrives a beat before its artwork. Clearing the cover in
        // that gap flashed a placeholder note under the new name; holding the previous
        // one is the smaller lie, and it is corrected as soon as the image lands.
        if next.isPlaying != current.isPlaying || next.advancing != current.advancing {
            // The adapter sends a `playing` flip on its own line, and the player's new
            // position, if it moved, a round trip later (about 170ms for Apple Music). So a
            // flip goes on from where the session was, read under the state it is leaving.
            // Read under the new one, it ran the old anchor forward: measured 2026-09-27,
            // Apple Music refused seven plays of a track it could not load, each refusal
            // flipped `playing` there and back, and each left the bar further along — 0:18
            // up to 0:27, the seconds since it had stopped, on a song that never left 0:00.
            // A rate change with no position is the player restating its last one, which
            // stands. A payload with its own position only has its anchor moved to now.
            if isDiff, !payload.keys.contains("elapsedTime") {
                if next.isPlaying != current.isPlaying { next.elapsed = current.liveElapsed }
            } else {
                next.elapsed = next.liveElapsed
            }
            next.sampledAt = Date()
        }
        current = next
        DispatchQueue.main.async { [onChange] in onChange?(next) }
    }

    /// When the payload's `elapsedTime` was true.
    ///
    /// Normally that is a few milliseconds ago, and arrival is the better anchor: the
    /// adapter's `timestamp` has only second resolution, so trusting it would make the
    /// progress bar tick unevenly for no gain. But MediaRemote replays a cached snapshot
    /// when a video hands the system session back, and that one can be minutes old —
    /// measured on 2026-09-16 at 90 seconds, which anchored to arrival put the bar 90
    /// seconds behind the song for the rest of the track. Such a payload is extrapolated
    /// from its own timestamp instead, and only when it says it was still advancing:
    /// the same replay for a paused player carries `playbackRate: 0`, and its position
    /// is simply where the player stopped.
    private static func anchor(for payload: [String: Any], playing: Bool) -> Date {
        let arrival = Date()
        guard let text = payload["timestamp"] as? String,
            let stamped = isoTimestamps.date(from: text),
            arrival.timeIntervalSince(stamped) > 2,
            (payload["playbackRate"] as? Double ?? (playing ? 1 : 0)) != 0
        else { return arrival }
        return stamped
    }

    private static let isoTimestamps = ISO8601DateFormatter()
}
