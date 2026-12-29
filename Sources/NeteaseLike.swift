import AppKit
import ApplicationServices

/// What the expanded player's heart can say about 网易云's playing song.
enum NeteaseLikeState: Equatable {
    /// DI has never been allowed to use accessibility, so it can neither read nor press.
    case needsAccess
    /// DI was allowed in an earlier build and is not allowed now. macOS identifies a build
    /// that carries no signing certificate by that build's own hash, so an update looks
    /// like a different app: the switch in System Settings still says DI, and no longer
    /// applies to the DI that is running. Only removing that entry and adding it again
    /// fixes it, which is a different instruction from "allow DI".
    case accessLost
    /// Permitted, but no answer: the menu has not been read for this song yet, 网易云 did
    /// not reply, or the item is missing or disabled.
    case unknown
    case liked
    case notLiked
}

/// 网易云's like (its 红心), read and switched through its own Controls menu.
///
/// Nothing else 网易云 exposes carries the like. Its MediaRemote session registers only
/// play, pause, skip and seek — no like, shuffle or repeat commands — it has no AppleScript
/// dictionary, and its interface is a Chromium view that publishes no accessibility tree.
/// The native Controls menu is kept honest, though: 网易云 pushes the like mark it gives
/// its mini player into the ⌘L item too, which reads 喜欢歌曲 while the playing song is not
/// liked and 取消喜欢 once it is, and pressing that item toggles the like exactly as the
/// shortcut does. One menu item is therefore both the switch and the read-back, and the
/// heart only ever shows what 网易云 itself last reported.
///
/// 网易云 pushes the mark once a song is loaded into its native player. Straight after
/// launch, before anything has played, the item reads 喜欢歌曲 even for a liked song; the
/// island never shows 网易云 before it plays, so that window does not reach the heart.
///
/// Every call here is synchronous IPC into 网易云: keep it off the main thread.
enum NeteaseLike {
    static let bundleID = "com.netease.163music"

    /// The item's two titles in each of 网易云's localizations (zh-Hans, en).
    private static let notLikedTitles: Set<String> = ["喜欢歌曲", "Like"]
    private static let likedTitles: Set<String> = ["取消喜欢", "Dislike"]

    /// A busy 网易云 must not hold DI's queue for the system's six-second default. DI makes
    /// no other accessibility calls, so the global timeout is this one's to set.
    private static let shortTimeout: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
    }()

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system's own request. macOS presents it only while DI's entry has never
    /// been answered; after that the switch lives in System Settings.
    static func requestAccess() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        else { return }
        NSWorkspace.shared.open(url)
    }

    /// The like 网易云 reports for its playing song right now.
    static func read() -> NeteaseLikeState {
        guard isTrusted else { return .needsAccess }
        guard let item = likeItem() else { return .unknown }
        return state(of: item)
    }

    /// Presses the item, then waits for 网易云 to report the other state.
    ///
    /// The press is skipped when 网易云 no longer reports `expected`: the like changed
    /// underneath — in 网易云 itself, or by its global shortcut — and pressing would undo
    /// that. Returns whatever 网易云 reports at the end, which is the old state again if
    /// it never switched (a failed request, or a login prompt).
    static func toggle(from expected: NeteaseLikeState) -> NeteaseLikeState {
        guard isTrusted else { return .needsAccess }
        guard let item = likeItem() else { return .unknown }
        let before = state(of: item)
        guard before == expected, before == .liked || before == .notLiked else { return before }
        guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
            return before
        }
        var now = before
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.08)
            now = state(of: item)
            if now != before { break }
        }
        return now
    }

    /// Found by title rather than by the menu's name or position, checking 控制 / Controls
    /// first. The Apple menu is never 网易云's to fill, so it is skipped.
    private static func likeItem() -> AXUIElement? {
        _ = shortTimeout
        guard
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { !$0.isTerminated }),
            let bar = element(
                AXUIElementCreateApplication(app.processIdentifier), kAXMenuBarAttribute)
        else { return nil }
        let menus = children(bar).dropFirst()
        let controlsFirst =
            menus.filter { ["控制", "Controls"].contains(string($0, kAXTitleAttribute)) }
            + menus.filter { !["控制", "Controls"].contains(string($0, kAXTitleAttribute)) }
        for top in controlsFirst {
            for menu in children(top) {
                for item in children(menu) {
                    guard let title = string(item, kAXTitleAttribute) else { continue }
                    if likedTitles.contains(title) || notLikedTitles.contains(title) {
                        return item
                    }
                }
            }
        }
        return nil
    }

    private static func state(of item: AXUIElement) -> NeteaseLikeState {
        guard let title = string(item, kAXTitleAttribute) else { return .unknown }
        if bool(item, kAXEnabledAttribute) == false { return .unknown }
        if likedTitles.contains(title) { return .liked }
        if notLikedTitles.contains(title) { return .notLiked }
        return .unknown
    }

    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value
    }

    private static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copy(element, attribute),
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        (copy(element, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }

    private static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        copy(element, attribute) as? Bool
    }
}
