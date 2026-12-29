import AppKit
import ApplicationServices

/// The keyboard's brightness keys, for the display under the pointer (D-085).
///
/// macOS sends them to the built-in panel wherever the pointer is. With the pointer on an
/// external display DI takes the press instead and moves that display — over DDC, through
/// DisplayServices for Apple's own, or in software — and that display's island shows the
/// level, because the system's own HUD knows nothing about it. On the built-in panel the
/// press goes on to macOS untouched.
///
/// Taking a key away from the system needs an event tap, and an event tap needs
/// Accessibility. Off by default; switched on from the 显示器 window. The approach, and the
/// care around a revoked grant, follow Crisp's brightness keys (MIT).
@MainActor
final class BrightnessKeys: ObservableObject {
    static let shared = BrightnessKeys()

    @Published private(set) var enabled: Bool
    @Published private(set) var trusted = AXIsProcessTrusted()
    @Published private(set) var armed = false

    private static let enabledKey = "DIBrightnessKeysEnabled"
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// While waiting for the grant, how often to look; while armed, how often to make sure
    /// it is still there.
    private var trustTimer: Timer?
    /// A press can arrive as both a media-key event and a raw key; only the first counts.
    private var lastStep: TimeInterval = 0
    private let log = DiagnosticLog("display")

    private init() {
        enabled = DIAppEnvironment.defaults.bool(forKey: Self.enabledKey)
    }

    var statusText: String {
        if !enabled { return "关闭时，亮度键照常只调内建屏" }
        if !trusted {
            return "需要在系统设置 › 隐私与安全性 › 辅助功能里允许 \(DIAppEnvironment.displayName)"
        }
        return armed ? "指针在外接屏上时，亮度键调那块屏幕，岛上显示亮度" : "正在启用…"
    }

    func start() {
        guard enabled, !RenderMode.active else { return }
        arm()
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        DIAppEnvironment.defaults.set(on, forKey: Self.enabledKey)
        if on {
            if !AXIsProcessTrusted() {
                // The system's own prompt, once; after that the switch lives in Settings.
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            }
            arm()
        } else {
            disarm()
            trustTimer?.invalidate()
            trustTimer = nil
        }
    }

    func refreshTrust() {
        trusted = AXIsProcessTrusted()
    }

    static func openAccessibilitySettings() {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - the tap

    private func arm() {
        refreshTrust()
        guard tap == nil else { return }
        guard trusted else {
            watchTrust(every: 2)
            return
        }
        // Media keys arrive as NX_SYSDEFINED (14). Some keyboards, and a closed lid, send
        // the brightness pair as plain key-downs instead.
        let mask = CGEventMask(1 << 14) | CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let created = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: brightnessKeyCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            log.write("brightness keys tap refused")
            watchTrust(every: 2)
            return
        }
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, created, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: created, enable: true)
        tap = created
        source = runLoopSource
        armed = true
        log.write("brightness keys armed")
        // A tap left in place after its grant is revoked stalls input across the system
        // until WindowServer gives up on it, so the grant is checked faster than that.
        watchTrust(every: 0.5)
    }

    private func disarm() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
            log.write("brightness keys disarmed")
        }
        tap = nil
        source = nil
        armed = false
    }

    private func watchTrust(every interval: TimeInterval) {
        trustTimer?.invalidate()
        trustTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) {
            [weak self] _ in
            MainActor.assumeIsolated { self?.checkTrust() }
        }
    }

    private func checkTrust() {
        let now = AXIsProcessTrusted()
        if now != trusted { trusted = now }
        guard enabled else { return }
        if armed, !now {
            disarm()
            watchTrust(every: 2)
        } else if !armed, now {
            arm()
        }
    }

    /// Runs on the main run loop, where the tap's source was added.
    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap, AXIsProcessTrusted() { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }

        let up: Bool
        if type.rawValue == 14 {
            guard let media = NSEvent(cgEvent: event), media.subtype.rawValue == 8 else {
                return pass
            }
            let code = (media.data1 & 0xFFFF_0000) >> 16
            // NX_KEYTYPE_BRIGHTNESS_UP and _DOWN.
            guard code == 2 || code == 3 else { return pass }
            // 0xA is the key going down; the key coming back up is left alone.
            guard (media.data1 & 0xFF00) >> 8 == 0xA else { return pass }
            up = code == 2
        } else if type == .keyDown {
            switch event.getIntegerValueField(.keyboardEventKeycode) {
            case 144: up = true
            case 145: up = false
            default: return pass
            }
        } else {
            return pass
        }

        guard let display = externalDisplayUnderPointer() else { return pass }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastStep < 0.03 { return nil }
        lastStep = now
        if let level = DisplayBrightness.shared.step(display, up: up) {
            IslandHUD.shared.show(
                display: display, symbol: level < 0.5 ? "sun.min.fill" : "sun.max.fill",
                level: level)
        }
        return nil
    }

    /// Only a display DI can actually move, and never the built-in panel, which macOS
    /// already handles with its own HUD.
    private func externalDisplayUnderPointer() -> CGDirectDisplayID? {
        let pointer = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(pointer, $0.frame, false) }),
            let id = screen.displayID,
            let display = DisplayBrightness.shared.displays.first(where: { $0.id == id }),
            !display.isBuiltin
        else { return nil }
        return id
    }
}

private func brightnessKeyCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let keys = Unmanaged<BrightnessKeys>.fromOpaque(userInfo).takeUnretainedValue()
    return MainActor.assumeIsolated { keys.handle(type: type, event: event) }
}

/// A level shown for a moment on one display's island: what the brightness keys did to a
/// display the system's own HUD does not cover.
@MainActor
final class IslandHUD: ObservableObject {
    static let shared = IslandHUD()

    struct Reading: Equatable {
        let display: CGDirectDisplayID
        let symbol: String
        /// 0…1.
        let level: Double
    }

    @Published private(set) var reading: Reading?
    private var hideTask: Task<Void, Never>?

    /// Held keys repeat, so the reading stays up until they have been still for a moment.
    func show(display: CGDirectDisplayID, symbol: String, level: Double) {
        reading = Reading(display: display, symbol: symbol, level: level)
        hideTask?.cancel()
        hideTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            guard !Task.isCancelled else { return }
            self?.reading = nil
        }
    }
}
