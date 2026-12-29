import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Local-only event trace for the system-to-island path. It is reset on every launch
/// and contains only Focus lifecycle markers and non-personal symbol identifiers.
enum FocusDiagnostics {
    private static let lock = NSLock()

    static func beginSession() {
        guard DIAppEnvironment.isDevelopment else { return }
        lock.lock()
        defer { lock.unlock() }
        let header = "\n=== DI Focus \(Date().timeIntervalSince1970) pid=\(getpid()) ===\n"
        if let handle = DIAppEnvironment.openDiagnosticLog("focus") {
            handle.write(Data(header.utf8))
            try? handle.close()
        }
    }

    static func record(_ message: String) {
        guard DIAppEnvironment.isDevelopment else { return }
        lock.lock()
        defer { lock.unlock() }
        let line = "\(Date().timeIntervalSince1970) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = DIAppEnvironment.openDiagnosticLog("focus") {
            defer { try? handle.close() }
            handle.write(data)
        }
    }
}

struct FocusModeSnapshot: Equatable {
    var identifier: String?
    var name: String?
    var symbol: String?

    static let generic = FocusModeSnapshot(
        identifier: "com.apple.focus.visible-status-item",
        name: nil,
        symbol: nil)
}

/// Receives StatusKit's Focus-domain updates. StatusKit provides the same mode name and
/// SF Symbol that Control Center is displaying, including the symbol chosen for a custom
/// Focus. The selectors are declared here instead of linking DI against a private SDK.
private final class FocusStatusDomainClient: NSObject {
    weak var monitor: FocusModeMonitor?

    @objc var preferredLocalizations: [String] {
        Array(Locale.preferredLanguages.prefix(3))
    }

    @objc var wantsUntransformedData: Bool { false }

    @objc(observeData:forDomain:withChangeContext:)
    func observeData(_ data: AnyObject?, forDomain domain: UInt64,
                     withChangeContext context: AnyObject?) {
        monitor?.receiveStatusDomainData(data)
    }

    @objc(observeDiff:forDomain:withChangeContext:)
    func observeDiff(_ diff: AnyObject?, forDomain domain: UInt64,
                     withChangeContext context: AnyObject?) {
        // Focus is a single small snapshot. StatusKit currently sends full data, but if a
        // future system sends only a diff, the WindowServer fallback still preserves on/off.
    }
}

/// Observes both the real Focus status item and StatusKit's Focus-domain description.
///
/// The WindowServer status item is the ordinary-app-safe source of truth for whether any
/// Focus is active. StatusKit adds the current mode's identifier, localized name and exact
/// system symbol. Keeping the two sources separate means a StatusKit change cannot invent
/// an active state, while the island can still fall back to a moon if StatusKit is absent.
final class FocusModeMonitor {
    typealias ChangeHandler = (_ previousMode: FocusModeSnapshot?,
                               _ currentMode: FocusModeSnapshot?) -> Void
    typealias StatusProvider = () -> Bool

    private static let focusDomain: UInt64 = 5
    private static let statusKitPath =
        "/System/Library/PrivateFrameworks/StatusKit.framework/StatusKit"

    private let queue = DispatchQueue(label: "com.lainchou.di.focus-monitor", qos: .utility)
    private let statusProvider: StatusProvider
    private let handler: ChangeHandler
    private var timer: DispatchSourceTimer?
    private var isActive: Bool
    private var currentMode: FocusModeSnapshot?
    private var didAnnounceActiveCycle: Bool
    private var pendingActivation: DispatchWorkItem?
    private var statusKitLibrary: UnsafeMutableRawPointer?
    private var statusKitHandle: AnyObject?
    private var statusKitClient: FocusStatusDomainClient?

    init(statusProvider: @escaping StatusProvider = FocusModeMonitor.focusStatusItemIsVisible,
         handler: @escaping ChangeHandler) {
        self.statusProvider = statusProvider
        self.handler = handler
        self.isActive = statusProvider()
        self.didAnnounceActiveCycle = self.isActive
        FocusDiagnostics.beginSession()
        FocusDiagnostics.record("monitor baseline=\(isActive ? "on" : "off") source=FocusModes-window")

        startStatusKit()

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.12, repeating: 0.18, leeway: .milliseconds(35))
        timer.setEventHandler { [weak self] in self?.sample() }
        self.timer = timer
        timer.resume()
    }

    deinit {
        pendingActivation?.cancel()
        timer?.setEventHandler {}
        timer?.cancel()
        if let handle = statusKitHandle, let client = statusKitClient {
            Self.callClientDomain(
                object: handle,
                selector: NSSelectorFromString("removeClient:forDomain:"),
                client: client,
                domain: Self.focusDomain)
        }
        if let statusKitLibrary { dlclose(statusKitLibrary) }
    }

    fileprivate func receiveStatusDomainData(_ data: AnyObject?) {
        let snapshot = Self.snapshot(from: data)
        queue.async { [weak self] in self?.acceptStatusKitSnapshot(snapshot) }
    }

    private func startStatusKit() {
        guard let library = dlopen(Self.statusKitPath, RTLD_NOW),
              let handleClass = NSClassFromString("STStatusDomainXPCServerHandle"),
              let handle = Self.callClassNoArgument(
                cls: handleClass,
                selector: NSSelectorFromString("sharedMachServiceServerHandle"))
        else {
            FocusDiagnostics.record("statuskit unavailable")
            return
        }

        statusKitLibrary = library
        let client = FocusStatusDomainClient()
        client.monitor = self
        statusKitClient = client
        statusKitHandle = handle
        Self.callClientDomain(
            object: handle,
            selector: NSSelectorFromString("registerClient:forDomain:"),
            client: client,
            domain: Self.focusDomain)

        if let data = Self.callDomainClient(
            object: handle,
            selector: NSSelectorFromString("dataForDomain:client:"),
            domain: Self.focusDomain,
            client: client) {
            currentMode = Self.snapshot(from: data)
        }
        FocusDiagnostics.record(
            "statuskit registered initial-symbol=\(currentMode?.symbol ?? "none")")
    }

    private func acceptStatusKitSnapshot(_ snapshot: FocusModeSnapshot?) {
        guard let snapshot else {
            if !isActive { currentMode = nil }
            return
        }

        let previous = currentMode
        guard snapshot != previous else { return }
        currentMode = snapshot
        FocusDiagnostics.record("statuskit update symbol=\(snapshot.symbol ?? "none")")

        guard isActive else { return }
        pendingActivation?.cancel()
        pendingActivation = nil
        if didAnnounceActiveCycle {
            emit(previous: previous, current: snapshot)
        } else {
            didAnnounceActiveCycle = true
            emit(previous: nil, current: snapshot)
        }
    }

    private func sample() {
        let nextActive = statusProvider()
        guard nextActive != isActive else { return }
        isActive = nextActive
        FocusDiagnostics.record("monitor transition=\(nextActive ? "off->on" : "on->off")")

        if nextActive {
            didAnnounceActiveCycle = false
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isActive, !self.didAnnounceActiveCycle else { return }
                self.didAnnounceActiveCycle = true
                self.emit(previous: nil, current: self.currentMode ?? .generic)
            }
            pendingActivation?.cancel()
            pendingActivation = work
            // StatusKit and the visible menu-bar item are published independently. Give
            // the richer snapshot one animation frame to arrive before using the fallback.
            queue.asyncAfter(deadline: .now() + 0.24, execute: work)
        } else {
            pendingActivation?.cancel()
            pendingActivation = nil
            let previous = currentMode ?? .generic
            currentMode = nil
            didAnnounceActiveCycle = false
            emit(previous: previous, current: nil)
        }
    }

    private func emit(previous: FocusModeSnapshot?, current: FocusModeSnapshot?) {
        DispatchQueue.main.async { [handler] in handler(previous, current) }
    }

    private static func snapshot(from data: AnyObject?) -> FocusModeSnapshot? {
        guard let object = data as? NSObject else { return nil }
        let identifier = stringValue(of: object, selector: "modeIdentifier")
        let name = stringValue(of: object, selector: "modeName")
        let symbol = stringValue(of: object, selector: "modeSymbol")
        guard identifier != nil || name != nil || symbol != nil else { return nil }
        return FocusModeSnapshot(identifier: identifier, name: name, symbol: symbol)
    }

    private static func stringValue(of object: NSObject, selector name: String) -> String? {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector),
              let value = object.perform(selector)?.takeUnretainedValue()
        else { return nil }
        if let string = value as? String, !string.isEmpty { return string }
        let description = String(describing: value)
        return description.isEmpty ? nil : description
    }

    private static func callClassNoArgument(cls: AnyClass, selector: Selector) -> AnyObject? {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")
        else { return nil }
        typealias Function = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        return unsafeBitCast(pointer, to: Function.self)(cls, selector)?.takeUnretainedValue()
    }

    private static func callClientDomain(
        object: AnyObject, selector: Selector, client: AnyObject, domain: UInt64
    ) {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")
        else { return }
        typealias Function = @convention(c) (AnyObject, Selector, AnyObject, UInt64) -> Void
        unsafeBitCast(pointer, to: Function.self)(object, selector, client, domain)
    }

    private static func callDomainClient(
        object: AnyObject, selector: Selector, domain: UInt64, client: AnyObject
    ) -> AnyObject? {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")
        else { return nil }
        typealias Function = @convention(c)
            (AnyObject, Selector, UInt64, AnyObject) -> Unmanaged<AnyObject>?
        return unsafeBitCast(pointer, to: Function.self)(
            object, selector, domain, client)?.takeUnretainedValue()
    }

    private static func focusStatusItemIsVisible() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return false }

        return windows.contains { window in
            guard window[kCGWindowName as String] as? String == "FocusModes",
                  (window[kCGWindowLayer as String] as? Int) == 25,
                  (window[kCGWindowAlpha as String] as? Double ?? 0) > 0
            else { return false }
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue
            else { return false }
            return height <= 44 && width <= 80
        }
    }
}
