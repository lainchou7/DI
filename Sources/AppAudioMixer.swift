import AppKit
import CoreAudio
import Synchronization

/// One app's place in the mixer, saved under its bundle identifier.
///
/// FineTune's model, which is what Lain used before DI took it over: a slider, a boost on
/// top of it for apps that are simply too quiet (he ran WeChat and Tencent Meeting at ×4),
/// mute, and a device of the app's own. An app left at all four defaults is not touched at
/// all — no tap, no aggregate, its audio never passes through DI.
struct AppAudioSetting: Codable, Equatable {
    /// The slider, 0…1.
    var volume: Double = 1
    /// Multiplies the slider. One of `boosts`.
    var boost: Double = 1
    var muted = false
    /// The output this app plays on; nil follows the system's.
    var deviceUID: String?

    static let boosts: [Double] = [1, 2, 3, 4]

    var isNeutral: Bool { volume >= 0.999 && boost == 1 && !muted && deviceUID == nil }

    /// The level is untouched: only the device can differ from the app's own.
    var isUnityGain: Bool { volume >= 0.999 && boost == 1 && !muted }

    var gain: Float { muted ? 0 : Float(max(0, min(1, volume)) * boost) }
}

/// Per-app volume and output routing on Core Audio process taps.
///
/// For every app that has a setting, a private tap mutes the app's own output and a
/// private aggregate device — the chosen output plus that tap — plays it again at the
/// app's gain. DI's own implementation: FineTune is GPL-3.0, and none of its code is here.
///
/// Keeping a rerouted app in step with its own picture is most of the work (Lain,
/// 2026-10-02: 你来做优化). Measured with a test tone whose timing is known, the first
/// version played rerouted audio 235ms after the app meant it to be heard on the very
/// same speakers, and 511ms after on a Bluetooth speaker. Three things, all in
/// `AppAudioRoute`: the tap is read 2048 frames behind its writer instead of a whole ring
/// buffer behind; the aggregate's own alignment to a slow output is taken back off; and
/// the route is reading before the app starts to play, which is what makes the first of
/// those land. See the playbook, "App 音量与分路".
@MainActor
final class AppAudioMixer: ObservableObject {
    static let shared = AppAudioMixer()

    /// An app connected to the audio server.
    struct App: Identifiable, Equatable {
        /// The bundle identifier of the app responsible for the audio — Chrome, not its
        /// helper; Safari, not WebKit's media process.
        let id: String
        let name: String
        let pid: pid_t
        var isPlaying: Bool

        var icon: NSImage {
            NSRunningApplication(processIdentifier: pid)?.icon
                ?? NSWorkspace.shared.icon(for: .application)
        }
    }

    /// An output an app can be sent to.
    struct Device: Identifiable, Equatable {
        let uid: String
        let name: String
        let symbol: String
        var id: String { uid }
    }

    /// Apps making sound now, then apps that are set up and running but quiet.
    @Published private(set) var apps: [App] = []
    @Published private(set) var settings: [String: AppAudioSetting]
    @Published private(set) var devices: [Device] = []
    @Published private(set) var systemDeviceUID: String?
    /// Another per-app audio tool is running. Two tools re-playing the same app play it
    /// twice, so DI stands aside until it quits.
    @Published private(set) var conflictingTool: String?
    /// The last tap could not be created — in practice, the system-audio permission.
    @Published private(set) var captureBlocked = false
    /// Routes with an active system audio tap, including apps between sounds.
    @Published private(set) var routedAppIDs: Set<String> = []
    /// How much later than the app expects its sound is heard, for routes where that is
    /// enough to see against a picture and DI cannot take it back: an output slower than
    /// the one the app is playing to, which is a Bluetooth speaker in practice. Seconds.
    @Published private(set) var lateBy: [String: Double] = [:]

    private static let settingsKey = "DIAppAudioSettings"
    /// Tools that reroute apps the same way. Bundle identifier → the name to show.
    private static let conflictingTools = [
        "com.finetuneapp.FineTune": "FineTune",
        "com.rogueamoeba.soundsource": "SoundSource",
    ]
    /// Players with no picture to fall out of step with; a late route there is not news.
    private static let audioOnlyApps: Set<String> = [
        "com.apple.Music", "com.netease.163music", "com.spotify.client",
        "com.tencent.QQMusicMac",
    ]
    /// Late audio is noticed against a picture somewhere past ~125ms (ITU-R BT.1359), and
    /// sooner in speech; DI says so from a tenth of a second.
    static let noticeableLateness = 0.1

    private var routes: [String: AppAudioRoute] = [:]
    private var processes: [AudioProcess] = []
    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    /// The device each app was last seen playing to. While an app is quiet its process
    /// reports no device, and the one it used last is a better guess than the system's.
    private var lastOutput: [String: AudioDeviceID] = [:]
    /// Every output's latency and format are watched: a Bluetooth headset changes both
    /// when it switches codec, or to its hands-free profile for a call, and every route
    /// timed against it has to follow.
    private var deviceListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]
    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var refreshScheduled = false
    private var started = false
    private var levelTimer: Timer?
    private var onsetTimer: Timer?
    private let log = DiagnosticLog("mixer")

    private init() {
        if let data = DIAppEnvironment.defaults.data(forKey: Self.settingsKey),
            let saved = try? JSONDecoder().decode([String: AppAudioSetting].self, from: data)
        {
            settings = saved.filter { !$0.value.isNeutral }
        } else {
            settings = [:]
        }
    }

    /// Starts following the audio server. Idempotent. Development harnesses stay off it
    /// unless one asks, as the control page's own does.
    func start(evenInHarness: Bool = false) {
        guard !started, !RenderMode.active || evenInHarness else { return }
        started = true
        let system = AudioObjectID(kAudioObjectSystemObject)
        // A route reads its tap for as long as its app is open, playing or not (see
        // `AppAudioRoute`). That must not keep the Mac awake: running IO otherwise has
        // coreaudiod hold PreventUserIdleSystemSleep, and whenever the app itself is
        // playing, its own IO already holds one.
        var sleepingAllowed: UInt32 = 1
        var sleepAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertySleepingIsAllowed,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(
            system, &sleepAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &sleepingAllowed)
        for selector in [
            kAudioHardwarePropertyProcessObjectList,
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
        ] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            if AudioObjectAddPropertyListenerBlock(system, &address, .main, block) == noErr {
                systemListeners.append((address, block))
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ] {
            workspaceObservers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scheduleRefresh() }
                })
        }
        log.write("started settings=\(settings.count)")
        // DI Dev only: lets a test move an app to another output mid-playback through the
        // same `setDevice` the control page calls — "bundle|deviceUID", or "bundle|" for
        // the system output.
        if DIAppEnvironment.isDevelopment {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.lainchou.di.mixer.setDevice"), object: nil,
                queue: .main
            ) { [weak self] note in
                guard let parts = (note.object as? String)?.split(
                    separator: "|", omittingEmptySubsequences: false), parts.count == 2
                else { return }
                MainActor.assumeIsolated {
                    self?.setDevice(parts[1].isEmpty ? nil : String(parts[1]), for: String(parts[0]))
                }
            }
        }
        // DI Dev only: what each route heard and played, and when a sound that starts after
        // a silence went in and came out — so a gain, or a route's timing against a test
        // tone, can be checked in the log instead of by ear.
        if DIAppEnvironment.isDevelopment {
            levelTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.logLevels() }
            }
            onsetTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.logOnsets() }
            }
        }
        refresh()
    }

    /// Takes every route down, so every app plays as it would without DI.
    func stop() {
        guard started else { return }
        started = false
        let system = AudioObjectID(kAudioObjectSystemObject)
        for (address, block) in systemListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(system, &address, .main, block)
        }
        systemListeners.removeAll()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
        levelTimer?.invalidate()
        levelTimer = nil
        onsetTimer?.invalidate()
        onsetTimer = nil
        observeProcesses([])
        observeDevices([])
        routes.values.forEach { $0.teardown() }
        routes.removeAll()
        if !routedAppIDs.isEmpty { routedAppIDs = [] }
        log.write("stopped")
    }

    private func logLevels() {
        for route in routes.values where route.isRunning {
            let levels = route.takeLevels()
            guard levels.input > 0 else { continue }
            log.write(
                "route \(route.bundleID) peak in=\(levels.input) out=\(levels.output) "
                    + "gain=\(route.gain)")
        }
    }

    private func logOnsets() {
        for route in routes.values where route.isRunning {
            guard let onset = route.takeOnset() else { continue }
            log.write("route \(route.bundleID) onset in=\(onset.input) out=\(onset.output)")
        }
    }

    // MARK: - settings

    func setting(for bundleID: String) -> AppAudioSetting {
        settings[bundleID] ?? AppAudioSetting()
    }

    /// The output currently used, while retaining an unavailable preferred device so
    /// reconnecting it restores the app's routing. Presentation must show the fallback,
    /// not treat a remembered, disconnected device as an audio failure.
    func outputDevice(for bundleID: String) -> Device? {
        if let uid = setting(for: bundleID).deviceUID,
            let device = devices.first(where: { $0.uid == uid })
        {
            return device
        }
        return devices.first(where: { $0.uid == systemDeviceUID })
    }

    func isOutputUnavailable(for bundleID: String) -> Bool {
        guard let uid = setting(for: bundleID).deviceUID else { return false }
        return !devices.contains(where: { $0.uid == uid })
    }

    func outputDescription(for bundleID: String) -> String {
        let name = outputDevice(for: bundleID)?.name ?? "系统输出"
        if isOutputUnavailable(for: bundleID) {
            return "临时使用 \(name)；原设备未连接，重连后自动切回"
        }
        return setting(for: bundleID).deviceUID == nil ? "跟随系统：\(name)" : name
    }

    func setVolume(_ volume: Double, for bundleID: String) {
        update(bundleID) { $0.volume = max(0, min(1, volume)) }
    }

    func setMuted(_ muted: Bool, for bundleID: String) {
        update(bundleID) { $0.muted = muted }
    }

    func setBoost(_ boost: Double, for bundleID: String) {
        guard AppAudioSetting.boosts.contains(boost) else { return }
        update(bundleID) { $0.boost = boost }
    }

    /// nil sends the app back to the system output.
    func setDevice(_ uid: String?, for bundleID: String) {
        update(bundleID) { $0.deviceUID = uid }
    }

    func reset(_ bundleID: String) {
        update(bundleID) { $0 = AppAudioSetting() }
    }

    /// Makes `uid` the system output. Offered where a route is late against a picture: an
    /// app playing to the system output hears its own device's latency and allows for it,
    /// which is the one way to take a Bluetooth speaker's ~150ms back.
    func useAsSystemOutput(_ uid: String) {
        guard let device = AudioDeviceUID.device(for: uid), AudioOutputDevices.select(device)
        else { return }
        log.write("system output -> \(uid)")
        scheduleRefresh()
    }

    private func update(_ bundleID: String, _ change: (inout AppAudioSetting) -> Void) {
        let before = setting(for: bundleID)
        var setting = before
        change(&setting)
        guard setting != before else { return }
        if setting.isNeutral {
            settings[bundleID] = nil
        } else {
            settings[bundleID] = setting
        }
        if let data = try? JSONEncoder().encode(settings) {
            DIAppEnvironment.defaults.set(data, forKey: Self.settingsKey)
        }
        // A slider being dragged changes only the gain: it goes straight to the running
        // route's atomic, and nothing about the processes or devices needs looking at —
        // unless the gain crossed unity, which decides whether a route is needed at all.
        if let route = routes[bundleID], !setting.isNeutral,
            setting.deviceUID == before.deviceUID,
            setting.isUnityGain == before.isUnityGain
        {
            route.gain = setting.gain
            return
        }
        scheduleRefresh()
    }

    // MARK: - importing FineTune

    /// Where FineTune keeps its settings, when it has any.
    static var fineTuneSettingsURL: URL? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/FineTune/settings.json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Copies FineTune's per-app volumes, mutes, boosts and devices. Only what DI also
    /// does: EQ, its device priorities and everything else are left where they are.
    /// Returns how many apps came across.
    @discardableResult
    func importFineTuneSettings() -> Int {
        guard let url = Self.fineTuneSettingsURL,
            let data = try? Data(contentsOf: url),
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return 0 }
        let volumes = root["appVolumes"] as? [String: Double] ?? [:]
        let mutes = root["appMutes"] as? [String: Bool] ?? [:]
        let boosts = root["appBoosts"] as? [String: Double] ?? [:]
        let routing = root["appDeviceRouting"] as? [String: String] ?? [:]
        let ownBundles = [DIAppEnvironment.bundleIdentifier]
        var imported = 0
        for bundleID in Set(volumes.keys).union(mutes.keys).union(boosts.keys)
            .union(routing.keys) where !ownBundles.contains(bundleID)
        {
            var setting = AppAudioSetting()
            if let volume = volumes[bundleID] { setting.volume = max(0, min(1, volume)) }
            if let muted = mutes[bundleID] { setting.muted = muted }
            if let boost = boosts[bundleID] {
                setting.boost = AppAudioSetting.boosts.min(by: {
                    abs($0 - boost) < abs($1 - boost)
                }) ?? 1
            }
            setting.deviceUID = routing[bundleID]
            guard !setting.isNeutral else { continue }
            settings[bundleID] = setting
            imported += 1
        }
        if let data = try? JSONEncoder().encode(settings) {
            DIAppEnvironment.defaults.set(data, forKey: Self.settingsKey)
        }
        log.write("imported from FineTune apps=\(imported)")
        refresh()
        return imported
    }

    // MARK: - following the audio server

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        // Process lists and device lists change in bursts; one pass after the burst.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            MainActor.assumeIsolated {
                self?.refreshScheduled = false
                self?.refresh()
            }
        }
    }

    private func refresh() {
        guard started else { return }
        processes = AudioProcess.scan()
        observeProcesses(processes.map(\.object))
        refreshDevices()
        refreshApps()
        refreshConflicts()
        reconcileRoutes()
    }

    private func refreshDevices() {
        let outputs = AudioOutputDevices.available()
        let available = outputs.compactMap { device -> Device? in
            guard let uid = AudioDeviceUID.uid(of: device.id) else { return nil }
            return Device(uid: uid, name: device.name, symbol: device.symbol)
        }
        if available != devices { devices = available }
        observeDevices(outputs.map(\.id))
        let system = AudioOutputDevices.defaultDeviceID().flatMap(AudioDeviceUID.uid(of:))
        if system != systemDeviceUID { systemDeviceUID = system }
    }

    private func refreshApps() {
        var byApp: [String: App] = [:]
        for process in processes {
            var app = byApp[process.appBundleID]
                ?? App(id: process.appBundleID, name: process.appName, pid: process.appPID,
                       isPlaying: false)
            app.isPlaying = app.isPlaying || process.isRunningOutput
            byApp[process.appBundleID] = app
        }
        let listed = byApp.values
            .filter { $0.isPlaying || settings[$0.id] != nil }
            .sorted {
                if $0.isPlaying != $1.isPlaying { return $0.isPlaying }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        if listed != apps { apps = listed }
    }

    private func refreshConflicts() {
        let running = NSWorkspace.shared.runningApplications.compactMap { app in
            app.bundleIdentifier.flatMap { Self.conflictingTools[$0] }
        }.first
        if running != conflictingTool {
            conflictingTool = running
            log.write("conflicting tool=\(running ?? "none")")
        }
    }

    /// Brings the live routes in line with the settings, the processes and the devices.
    private func reconcileRoutes() {
        var wanted: [String: [AudioProcess]] = [:]
        if conflictingTool == nil {
            for process in processes where settings[process.appBundleID] != nil {
                wanted[process.appBundleID, default: []].append(process)
            }
        }
        let systemDevice = AudioOutputDevices.defaultDeviceID()
        var late: [String: Double] = [:]

        for (bundleID, members) in wanted {
            guard let setting = settings[bundleID] else { continue }
            // A device that has gone away is not forgotten: the app plays on the system
            // output until it comes back, and returns to it then.
            let target = setting.deviceUID.flatMap { uid in
                devices.contains(where: { $0.uid == uid }) ? uid : nil
            } ?? systemDeviceUID
            guard let target else { continue }
            // Where the app itself is playing: the device its processes are using; while it
            // is quiet, the one it last played to, or the system output.
            let playing = AudioProcess.outputDevice(of: members.map(\.object))
            if let playing { lastOutput[bundleID] = playing }
            let native = playing ?? lastOutput[bundleID] ?? systemDevice
            let nativeUID = native.flatMap(AudioDeviceUID.uid(of:))

            // Already on the right device at its own level: there is nothing to do, and
            // not rerouting is the one route with no delay at all.
            if setting.isUnityGain, nativeUID == target {
                if let route = routes.removeValue(forKey: bundleID) {
                    route.teardown()
                    log.write("route \(bundleID) not needed: already on \(target)")
                }
                continue
            }

            let objects = members.map(\.object).sorted()
            let route: AppAudioRoute
            if let existing = routes[bundleID] {
                route = existing
            } else {
                route = AppAudioRoute(bundleID: bundleID, log: log)
                routes[bundleID] = route
            }
            route.gain = setting.gain
            do {
                try route.configure(processes: objects, deviceUID: target)
                if captureBlocked { captureBlocked = false }
            } catch {
                log.write("route failed \(bundleID): \(error)")
                if case AppAudioRoute.RouteError.tap = error, !captureBlocked {
                    captureBlocked = true
                }
                route.teardown()
                routes[bundleID] = nil
                continue
            }

            // The app times its picture to its own device's latency; the route plays each
            // sample when the output device's latency makes it heard at that same moment.
            // Only an output slower than the app's own can leave it late — by the
            // difference between the two, which DI can report but not take back.
            let nativeLatency = native.map(AudioDeviceUID.outputLatency(of:)) ?? 0
            let targetLatency = AudioDeviceUID.device(for: target)
                .map(AudioDeviceUID.outputLatency(of:)) ?? 0
            route.setTiming(native: nativeLatency, target: targetLatency)
            let lateness = targetLatency - nativeLatency + route.minimumLead
            if lateness >= Self.noticeableLateness, !Self.audioOnlyApps.contains(bundleID) {
                late[bundleID] = lateness
            }
        }

        for (bundleID, route) in routes where wanted[bundleID] == nil {
            route.teardown()
            routes[bundleID] = nil
            log.write("route removed \(bundleID)")
        }
        let routed = Set(routes.keys)
        if routed != routedAppIDs { routedAppIDs = routed }
        if late != lateBy { lateBy = late }
    }

    /// Process lists change when apps connect and disconnect; whether a process is
    /// playing is watched on each one, for the list of apps and for its device.
    ///
    /// It is watched through `kAudioProcessPropertyIsRunning`: measured on macOS 27, a
    /// listener on `…IsRunningOutput` itself never fires, although its value changes with
    /// the process's IO. `…IsRunning` fires on the same edges, and the output flag is read
    /// when it does. The process's device list is watched too, and looked at again a moment
    /// after a start: at the instant IO starts it can still be empty, and a route timed for
    /// the wrong device stayed 74ms off for a whole test run.
    private func observeProcesses(_ objects: [AudioObjectID]) {
        let current = Set(objects)
        for (object, block) in processListeners where !current.contains(object) {
            for address in Self.processAddresses {
                var address = address
                AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
            }
            processListeners[object] = nil
        }
        for object in current where processListeners[object] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.scheduleRefresh()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        MainActor.assumeIsolated { self?.scheduleRefresh() }
                    }
                }
            }
            var added = false
            for address in Self.processAddresses {
                var address = address
                if AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr {
                    added = true
                }
            }
            if added { processListeners[object] = block }
        }
    }

    private func observeDevices(_ ids: [AudioDeviceID]) {
        let current = Set(ids)
        for (device, block) in deviceListeners where !current.contains(device) {
            for address in Self.deviceAddresses {
                var address = address
                AudioObjectRemovePropertyListenerBlock(device, &address, .main, block)
            }
            deviceListeners[device] = nil
        }
        for device in current where deviceListeners[device] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            for address in Self.deviceAddresses {
                var address = address
                AudioObjectAddPropertyListenerBlock(device, &address, .main, block)
            }
            deviceListeners[device] = block
        }
    }

    private static let deviceAddresses = [
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyLatency, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain),
    ]

    private static let processAddresses = [
        AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunning,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain),
        AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyDevices,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain),
    ]
}

// MARK: - processes

/// One process connected to the audio server, with the app it belongs to.
struct AudioProcess {
    let object: AudioObjectID
    let pid: pid_t
    let appBundleID: String
    let appPID: pid_t
    let appName: String
    let isRunningOutput: Bool

    /// libsystem's answer to "which app is this helper working for": Chrome for its
    /// helpers, Safari for WebKit's media process. Not in the public headers, so looked
    /// up rather than linked; without it a helper stands for itself.
    private static let responsiblePID: (@convention(c) (pid_t) -> pid_t)? = {
        guard let symbol = dlsym(
            UnsafeMutableRawPointer(bitPattern: -2), // RTLD_DEFAULT
            "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (pid_t) -> pid_t).self)
    }()

    private static let ownBundles: Set<String> = [DIAppEnvironment.bundleIdentifier]

    /// Every process that belongs to an app a person would recognise. Daemons, the system's
    /// own agents and DI itself are left out: rerouting DI would feed it its own output.
    static func scan() -> [AudioProcess] {
        let own = getpid()
        return processObjects().compactMap { object in
            guard let pid = pid(of: object), pid > 0, pid != own else { return nil }
            var appPID = responsiblePID?(pid) ?? pid
            if appPID <= 0 { appPID = pid }
            guard let app = NSRunningApplication(processIdentifier: appPID),
                let bundleID = app.bundleIdentifier, !ownBundles.contains(bundleID)
            else { return nil }
            switch app.activationPolicy {
            case .regular: break
            case .accessory where !bundleID.hasPrefix("com.apple."): break
            default: return nil
            }
            return AudioProcess(
                object: object, pid: pid, appBundleID: bundleID, appPID: appPID,
                appName: app.localizedName ?? bundleID,
                isRunningOutput: flag(kAudioProcessPropertyIsRunningOutput, of: object))
        }
    }

    /// The output device these processes are playing to right now, if any of them is.
    static func outputDevice(of objects: [AudioObjectID]) -> AudioDeviceID? {
        for object in objects {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyDevices, mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
                size >= UInt32(MemoryLayout<AudioObjectID>.size)
            else { continue }
            var devices = [AudioObjectID](
                repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &devices) == noErr
            else { continue }
            if let device = devices.first(where: { $0 != kAudioObjectUnknown }) { return device }
        }
        return nil
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
            size > 0
        else { return [] }
        var objects = [AudioObjectID](
            repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr
        else { return [] }
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func pid(of object: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    private static func flag(_ selector: AudioObjectPropertySelector, of object: AudioObjectID)
        -> Bool
    {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
        else { return false }
        return value != 0
    }
}

enum AudioDeviceUID {
    /// DI's own aggregates are visible to DI, private or not, and are never a place to
    /// send anything.
    static let ownPrefix = "com.lainchou.di."

    static func uid(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
            let value
        else { return nil }
        return value.takeRetainedValue() as String
    }

    static func isOwn(_ id: AudioDeviceID) -> Bool {
        uid(of: id)?.hasPrefix(ownPrefix) ?? false
    }

    static func device(for uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var id = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), qualifier, &size, &id)
        }
        guard status == noErr, id != kAudioObjectUnknown else { return nil }
        return id
    }

    /// Between a sample leaving an app's IO and it being heard, as the device declares it:
    /// its own latency plus its first output stream's. Seconds. What a player allows for
    /// when it times its picture. 小爱音箱 declares 149ms; the MacBook Air's speakers 21ms.
    static func outputLatency(of id: AudioDeviceID) -> Double {
        let rate = nominalRate(of: id) ?? 48_000
        var frames = Double(value(kAudioDevicePropertyLatency, of: id, scope: kAudioObjectPropertyScopeOutput))
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
            size >= UInt32(MemoryLayout<AudioStreamID>.size)
        {
            var streams = [AudioStreamID](
                repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(id, &address, 0, nil, &size, &streams) == noErr,
                let first = streams.first
            {
                frames += Double(value(kAudioStreamPropertyLatency, of: first,
                                       scope: kAudioObjectPropertyScopeGlobal))
            }
        }
        return frames / rate
    }

    static func nominalRate(of device: AudioObjectID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr,
            rate > 0
        else { return nil }
        return rate
    }

    static func value(
        _ selector: AudioObjectPropertySelector, of object: AudioObjectID,
        scope: AudioObjectPropertyScope
    ) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var result: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result)
        return result
    }
}

// MARK: - one app's route

/// One app's route, in two halves that never wait on each other.
///
/// The reader is a private aggregate holding nothing but the tap that mutes the app. Every
/// sample it delivers carries a host timestamp, and measured against a test app that logs
/// when it plays each burst (2026-10-05, macOS 27, M3) that timestamp is the moment the app
/// itself put the sample on its device's IO, to within the test's own 4ms. The output is an
/// IO proc straight on the device the app is sent to. Between them is a ring buffer, and the
/// output plays the sample whose timestamp is its own IO time plus its device's latency minus
/// the app's — so it is heard exactly when the app expects it to be, on any device, as long
/// as the sample has arrived by then. Only an output slower than the app's own leaves a gap,
/// and only by the difference between the two devices.
///
/// The split is what makes Bluetooth workable. The first version played through one aggregate
/// with the output device inside it, which aligns the tap to that device: the aggregate added
/// the device's own latency to the tap (149ms for 小爱音箱, 160ms for AirPods), and it could not
/// be taken back while running — switching the output in place kept the tap's timing but added
/// the new device's latency, and the per-device compensation, `kAudioSubTapPropertyExtraLatency`
/// and the sub-device's own, either refused (`!obj`) or changed nothing. Rebuilding instead
/// re-read the tap while the app was playing, which lands a whole ring buffer (213ms) late.
/// Here a headset connecting, dropping out or changing codec only touches the output half.
///
/// Where the reader lands is decided when the app starts its IO: a reader already running
/// lands right behind it every time; one started while the app is already playing lands a
/// whole ring late, until the app next stops and starts. So the reader runs for as long as
/// the app is open (`kAudioHardwarePropertySleepingIsAllowed` keeps that from holding the Mac
/// awake). `kAudioSubTapExtraInputLatencyKey` is how far behind the app's own IO the reader
/// delivers: 0 delivered every burst 2–3ms before its own timestamp, each 512 frames added
/// 10ms; 256 is kept as a little room.
@MainActor
final class AppAudioRoute {
    enum RouteError: Error, CustomStringConvertible {
        case tap(OSStatus)
        case aggregate(OSStatus, String)
        case output(OSStatus, String)

        var description: String {
            switch self {
            case .tap(let status): return "create process tap: \(status)"
            case .aggregate(let status, let step): return "\(step): \(status)"
            case .output(let status, let step): return "\(step): \(status)"
            }
        }
    }

    /// How far behind the app the reader delivers, in frames at the tap's rate.
    static let tapMargin = 256
    /// Both halves' IO buffers.
    static let ioBufferFrames: UInt32 = 256

    let bundleID: String
    private let log: DiagnosticLog
    private var processes: [AudioObjectID] = []
    private var deviceUID = ""
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var readerID = AudioObjectID(kAudioObjectUnknown)
    private var readerProc: AudioDeviceIOProcID?
    private var outputID = AudioObjectID(kAudioObjectUnknown)
    private var outputProc: AudioDeviceIOProcID?
    private let engine = RouteEngine()

    var gain: Float {
        get { engine.targetGain }
        set { engine.targetGain = newValue }
    }

    var isRunning: Bool { readerProc != nil && outputProc != nil }

    /// The least it can be late by: the reader's margin, the output's buffer and safety
    /// offset, and the few frames the interpolation looks ahead. Seconds.
    private(set) var minimumLead: Double = 0.012

    init(bundleID: String, log: DiagnosticLog) {
        self.bundleID = bundleID
        self.log = log
    }

    func configure(processes: [AudioObjectID], deviceUID: String) throws {
        if processes != self.processes || tapID == kAudioObjectUnknown {
            try replaceReader(processes: processes)
        }
        if deviceUID != self.deviceUID || outputProc == nil {
            try replaceOutput(deviceUID: deviceUID)
        }
    }

    /// The device the app is sent to, minus the one it believes it is playing on, in
    /// seconds: how much earlier than its own IO time the output has to read.
    func setTiming(native: Double, target: Double) {
        engine.offsetSeconds = target - native
    }

    // MARK: reader

    private func replaceReader(processes: [AudioObjectID]) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processes)
        description.name = "DI Mixer \(bundleID)"
        description.isPrivate = true
        // Muted whether or not anything is reading it: the app is never heard on its own
        // device at its own volume while DI has it.
        description.muteBehavior = .muted
        var newTap = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &newTap)
        guard status == noErr else { throw RouteError.tap(status) }

        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DI Mixer",
            kAudioAggregateDeviceUIDKey: "\(AudioDeviceUID.ownPrefix)mixer.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapExtraInputLatencyKey: Self.tapMargin,
            ]],
        ]
        var reader = AudioObjectID(kAudioObjectUnknown)
        var created = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &reader)
        guard created == noErr else {
            AudioHardwareDestroyProcessTap(newTap)
            throw RouteError.aggregate(created, "create reader")
        }
        Self.setBufferSize(reader)
        let rate = AudioDeviceUID.nominalRate(of: reader) ?? 48_000
        var proc: AudioDeviceIOProcID?
        created = AudioDeviceCreateIOProcIDWithBlock(&proc, reader, nil, Self.readerBlock(engine))
        guard created == noErr, let proc else {
            AudioHardwareDestroyAggregateDevice(reader)
            AudioHardwareDestroyProcessTap(newTap)
            throw RouteError.aggregate(created, "create reader proc")
        }
        engine.readerRate = rate
        engine.measuresOnsets = DIAppEnvironment.isDevelopment
            && DIAppEnvironment.defaults.bool(forKey: "DIMixerMeasuresTiming")
        // Reading from now on, so that the app's next start is one it was already
        // listening for. The new tap holds the app muted before the old one lets go.
        let started = AudioDeviceStart(reader, proc)
        stopReader()
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = newTap
        readerID = reader
        readerProc = proc
        self.processes = processes
        log.write(
            "route \(bundleID) reader processes=\(processes.count) rate=\(Int(rate)) "
                + "start=\(started)")
    }

    private func stopReader() {
        guard readerID != kAudioObjectUnknown else { return }
        if let readerProc {
            AudioDeviceStop(readerID, readerProc)
            AudioDeviceDestroyIOProcID(readerID, readerProc)
        }
        AudioHardwareDestroyAggregateDevice(readerID)
        readerID = AudioObjectID(kAudioObjectUnknown)
        readerProc = nil
    }

    // MARK: output

    private func replaceOutput(deviceUID: String) throws {
        stopOutput()
        guard let device = AudioDeviceUID.device(for: deviceUID) else {
            throw RouteError.output(-1, "find \(deviceUID)")
        }
        Self.setBufferSize(device)
        var proc: AudioDeviceIOProcID?
        let created = AudioDeviceCreateIOProcIDWithBlock(
            &proc, device, nil, Self.outputBlock(engine))
        guard created == noErr, let proc else {
            throw RouteError.output(created, "create output proc")
        }
        disableInputs(of: device, proc: proc)
        let rate = AudioDeviceUID.nominalRate(of: device) ?? 48_000
        engine.outputRate = rate
        engine.resetOutput()
        let started = AudioDeviceStart(device, proc)
        outputID = device
        outputProc = proc
        self.deviceUID = deviceUID
        let buffer = Double(AudioDeviceUID.value(
            kAudioDevicePropertyBufferFrameSize, of: device, scope: kAudioObjectPropertyScopeGlobal))
        let safety = Double(AudioDeviceUID.value(
            kAudioDevicePropertySafetyOffset, of: device, scope: kAudioObjectPropertyScopeOutput))
        minimumLead = Double(Self.tapMargin) / engine.readerRate + (buffer + safety + 4) / rate
        log.write(
            "route \(bundleID) output=\(deviceUID) rate=\(Int(rate)) start=\(started) "
                + "lead=\(Int((minimumLead * 1000).rounded()))ms")
    }

    private func stopOutput() {
        guard outputID != kAudioObjectUnknown, let outputProc else { return }
        AudioDeviceStop(outputID, outputProc)
        AudioDeviceDestroyIOProcID(outputID, outputProc)
        outputID = AudioObjectID(kAudioObjectUnknown)
        self.outputProc = nil
        deviceUID = ""
    }

    /// A device the app is sent to may also have inputs — a USB headset is one device with
    /// both. The output proc must not open its microphone.
    private func disableInputs(of device: AudioObjectID, proc: AudioDeviceIOProcID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
            size >= UInt32(MemoryLayout<AudioHardwareIOProcStreamUsage>.size)
        else { return }
        // A variable-length C struct: the proc, a count, then one flag per stream.
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: Int(size))
        raw.storeBytes(
            of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self),
            toByteOffset: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mIOProc)!,
            as: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else {
            return
        }
        let count = Int(raw.load(
            fromByteOffset: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(
                of: \.mNumberStreams)!,
            as: UInt32.self))
        guard count > 0 else { return }
        let flags = raw.advanced(
            by: MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
        for index in 0..<count {
            flags.storeBytes(
                of: UInt32(0), toByteOffset: index * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        let status = AudioObjectSetPropertyData(device, &address, 0, nil, size, raw)
        log.write("route \(bundleID) device inputs off=\(count) status=\(status)")
    }

    private static func setBufferSize(_ device: AudioObjectID) {
        var frames = ioBufferFrames
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &frames)
    }

    /// Made outside the main actor, so nothing about the callbacks claims an isolation the
    /// real-time threads that call them cannot have.
    private nonisolated static func readerBlock(_ engine: RouteEngine) -> AudioDeviceIOBlock {
        { _, input, inputTime, _, _ in engine.write(input: input, time: inputTime) }
    }

    private nonisolated static func outputBlock(_ engine: RouteEngine) -> AudioDeviceIOBlock {
        { _, _, _, output, outputTime in engine.render(output: output, time: outputTime) }
    }

    func takeLevels() -> (input: Float, output: Float) { engine.takeLevels() }
    func takeOnset() -> (input: UInt64, output: UInt64)? { engine.takeOnset() }

    func teardown() {
        stopOutput()
        stopReader()
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        processes = []
    }
}

/// The real-time half of a route: a ring buffer the reader fills and the output plays from,
/// by timestamp. It touches nothing but its own memory and atomics: no locks, no allocation,
/// no Objective-C.
final class RouteEngine: @unchecked Sendable {
    /// 1.36s at 48kHz: room for the longest delay a route could need and then some. A power
    /// of two, so positions wrap with a mask.
    private static let capacity = 1 << 16
    private static let mask = capacity - 1
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)

    /// Frames ever written. Released after the samples, so the output never reads past it.
    private let written = Atomic<Int>(0)
    /// The newest reader callback's first frame and its host time, published under a
    /// sequence number so the output never sees half of one and half of the next.
    private let anchorSequence = Atomic<UInt64>(0)
    private let anchorFrame = Atomic<Int>(0)
    private let anchorHost = Atomic<UInt64>(0)
    private let anchorTicksPerFrame = Atomic<UInt64>(0)

    private let offset = Atomic<Int64>(0)
    private let reset = Atomic<Bool>(true)
    private let readerRateBits = Atomic<UInt64>(Double(48_000).bitPattern)
    private let outputRateBits = Atomic<UInt64>(Double(48_000).bitPattern)
    private let target = Atomic<UInt32>(Float(1).bitPattern)

    // Owned by the output thread.
    private var readPosition = 0.0
    private var lag = 0.0
    private var current: Float = 1
    private var primed = false

    private let inputPeak = Atomic<UInt32>(0)
    private let outputPeak = Atomic<UInt32>(0)

    static let ticksPerSecond: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return 1e9 * Double(timebase.denom) / Double(timebase.numer)
    }()

    init() {
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    var targetGain: Float {
        get { Float(bitPattern: target.load(ordering: .relaxed)) }
        set { target.store(newValue.bitPattern, ordering: .relaxed) }
    }

    var offsetSeconds: Double {
        get { Double(offset.load(ordering: .relaxed)) / Self.ticksPerSecond }
        set { offset.store(Int64(newValue * Self.ticksPerSecond), ordering: .relaxed) }
    }

    var readerRate: Double {
        get { Double(bitPattern: readerRateBits.load(ordering: .relaxed)) }
        set { readerRateBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    var outputRate: Double {
        get { Double(bitPattern: outputRateBits.load(ordering: .relaxed)) }
        set { outputRateBits.store(newValue.bitPattern, ordering: .relaxed) }
    }

    /// The output starts over from wherever the timestamps say, rather than gliding there.
    func resetOutput() { reset.store(true, ordering: .relaxed) }

    func takeLevels() -> (input: Float, output: Float) {
        (Float(bitPattern: inputPeak.exchange(0, ordering: .relaxed)),
         Float(bitPattern: outputPeak.exchange(0, ordering: .relaxed)))
    }

    private static func ticksPerFrame(_ time: UnsafePointer<AudioTimeStamp>, rate: Double) -> Double {
        let flags = time.pointee.mFlags
        let scalar = flags.contains(.rateScalarValid) && time.pointee.mRateScalar > 0
            ? time.pointee.mRateScalar : 1
        return ticksPerSecond / (rate * scalar)
    }

    // MARK: reader thread

    func write(input: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first(where: { $0.mData != nil }), let data = first.mData else {
            return
        }
        let channels = max(1, Int(first.mNumberChannels))
        let samples = data.assumingMemoryBound(to: Float.self)
        let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
        guard frames > 0 else { return }
        // A second mono buffer carries the right channel when the tap is not interleaved.
        let second = channels == 1
            ? buffers.dropFirst().first(where: { $0.mData != nil })?.mData?
                .assumingMemoryBound(to: Float.self)
            : nil

        let start = written.load(ordering: .relaxed)
        var peak: Float = 0
        for frame in 0..<frames {
            let l = samples[frame * channels]
            let r = channels > 1 ? samples[frame * channels + 1] : (second?[frame] ?? l)
            let index = (start + frame) & Self.mask
            left[index] = l
            right[index] = r
            peak = max(peak, abs(l), abs(r))
            if measuresOnsets { noteOnset(max(abs(l), abs(r)), frame: start + frame, time: time, offset: frame) }
        }
        let tpf = Self.ticksPerFrame(time, rate: readerRate)
        anchorSequence.wrappingAdd(1, ordering: .acquiringAndReleasing)
        anchorFrame.store(start, ordering: .relaxed)
        anchorHost.store(time.pointee.mHostTime, ordering: .relaxed)
        anchorTicksPerFrame.store(tpf.bitPattern, ordering: .relaxed)
        anchorSequence.wrappingAdd(1, ordering: .acquiringAndReleasing)
        written.store(start + frames, ordering: .releasing)
        if peak > Float(bitPattern: inputPeak.load(ordering: .relaxed)) {
            inputPeak.store(peak.bitPattern, ordering: .relaxed)
        }
    }

    // MARK: output thread

    func render(output: UnsafeMutablePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>) {
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        // Where the left and right channels go: the first output stream's first two
        // channels, or two mono streams, or one mono stream taking the mix.
        var leftOut: (UnsafeMutablePointer<Float>, Int)?
        var rightOut: (UnsafeMutablePointer<Float>, Int)?
        var frames = Int.max
        for buffer in outputs {
            guard let data = buffer.mData else { continue }
            let channels = max(1, Int(buffer.mNumberChannels))
            let samples = data.assumingMemoryBound(to: Float.self)
            frames = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))
            if leftOut == nil {
                leftOut = (samples, channels)
                if channels > 1 { rightOut = (samples + 1, channels) }
            } else if rightOut == nil {
                rightOut = (samples, channels)
            }
            if leftOut != nil, rightOut != nil { break }
        }
        guard let leftOut, frames > 0, frames != Int.max else { return }

        // The newest anchor, read whole.
        var frame0 = 0
        var host0: UInt64 = 0
        var sourceTicks = 0.0
        for _ in 0..<4 {
            let before = anchorSequence.load(ordering: .acquiring)
            guard before & 1 == 0 else { continue }
            frame0 = anchorFrame.load(ordering: .relaxed)
            host0 = anchorHost.load(ordering: .relaxed)
            sourceTicks = Double(bitPattern: anchorTicksPerFrame.load(ordering: .relaxed))
            if anchorSequence.load(ordering: .acquiring) == before { break }
            host0 = 0
        }
        let available = written.load(ordering: .acquiring)
        let outputTicks = Self.ticksPerFrame(time, rate: outputRate)
        let now = time.pointee.mHostTime
        // Nothing yet, or the reader has stopped delivering: silence, and start over when
        // it comes back.
        guard host0 != 0, sourceTicks > 0,
            now < host0 &+ UInt64(Self.ticksPerSecond * 0.5)
        else {
            reset.store(true, ordering: .relaxed)
            return
        }

        // The source frame due at this buffer's first output frame: its IO time, moved by
        // the difference between the two devices' latencies, read off the reader's clock.
        let wanted = Double(frame0)
            + (Double(now) + Double(offset.load(ordering: .relaxed)) - Double(host0)) / sourceTicks
        let step = outputTicks / sourceTicks
        // Late: what is due has not arrived. The route then runs as far behind as it has to
        // and no further — up at once, back down half a frame a buffer, which the drift
        // correction below can follow without a sound.
        let shortfall = wanted + step * Double(frames) + 3 - Double(available)
        if shortfall > lag {
            lag = shortfall + 48
        } else if shortfall + 48 < lag - 96 {
            lag = max(0, lag - 0.5)
        }
        var due = wanted - lag
        var advance = step
        // More than 2ms off is not drift: the source's timeline moved — the app started,
        // stopped or changed device, or the output was just switched. Start over from the
        // timestamps, need included. Anything less is two clocks drifting apart, and is
        // glided back onto the timestamps instead.
        if reset.exchange(false, ordering: .relaxed)
            || abs(due - readPosition) > 96 * step
        {
            lag = max(0, shortfall + 48)
            due = wanted - lag
            readPosition = due
        } else {
            let correction = max(-0.003, min(0.003, (due - readPosition) / (Double(frames) * 16)))
            advance = step * (1 + correction)
        }

        let goal = targetGain
        if !primed {
            current = goal
            primed = true
        }
        let gainStep = (goal - current) / Float(frames)
        let limits = max(current, goal) > 1
        var gain = current
        var peak: Float = 0
        let oldest = Double(available - Self.capacity + 4)
        let newest = Double(available - 3)
        for index in 0..<frames {
            gain += gainStep
            let position = readPosition + Double(index) * advance
            var outL: Float = 0
            var outR: Float = 0
            if position >= oldest, position <= newest {
                let whole = Int(position.rounded(.down))
                let fraction = Float(position - Double(whole))
                outL = Self.cubic(left, whole, fraction) * gain
                outR = Self.cubic(right, whole, fraction) * gain
                if limits {
                    outL = Self.softLimit(outL)
                    outR = Self.softLimit(outR)
                }
                if measuresOnsets { noteOutput(whole, index: index, time: time, ticks: outputTicks) }
            }
            if let rightOut {
                leftOut.0[index * leftOut.1] = outL
                rightOut.0[index * rightOut.1] = outR
            } else {
                leftOut.0[index * leftOut.1] = (outL + outR) * 0.5
            }
            peak = max(peak, abs(outL), abs(outR))
        }
        readPosition += Double(frames) * advance
        current = goal
        if peak > Float(bitPattern: outputPeak.load(ordering: .relaxed)) {
            outputPeak.store(peak.bitPattern, ordering: .relaxed)
        }
    }

    /// Catmull-Rom between the four frames around a fractional position: smooth enough that
    /// a drift correction or a 48→44.1kHz output is not heard as grit.
    private static func cubic(_ ring: UnsafeMutablePointer<Float>, _ whole: Int, _ t: Float) -> Float {
        let p0 = ring[(whole - 1) & mask]
        let p1 = ring[whole & mask]
        let p2 = ring[(whole + 1) & mask]
        let p3 = ring[(whole + 2) & mask]
        return p1 + 0.5 * t * (p2 - p0 + t * (2 * p0 - 5 * p1 + 4 * p2 - p3
            + t * (3 * (p1 - p2) + p3 - p0)))
    }

    /// Boost past unity would clip hard at full scale. Below the knee nothing changes;
    /// above it the sample bends smoothly towards full scale instead of being cut off.
    private static func softLimit(_ sample: Float) -> Float {
        let knee: Float = 0.8
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let bent = knee + (1 - knee) * tanh((magnitude - knee) / (1 - knee))
        return sample < 0 ? -bent : bent
    }

    // MARK: timing measurement (DI Dev)

    /// DI Dev only, and only when asked: for the first sample of every sound that starts
    /// after a silence, its timestamp as the reader delivered it and the host time the
    /// output played it at — what a sync measurement compares with the time the app itself
    /// expected that sample to be heard.
    var measuresOnsets = false
    private var silentRun = 0
    private let onsetFrame = Atomic<Int>(-1)
    private let onsetInput = Atomic<UInt64>(0)
    private let onsetOutput = Atomic<UInt64>(0)

    private func noteOnset(
        _ level: Float, frame: Int, time: UnsafePointer<AudioTimeStamp>, offset: Int
    ) {
        guard level > 0.003 else {
            silentRun += 1
            return
        }
        defer { silentRun = 0 }
        guard silentRun > Int(readerRate * 0.2) else { return }
        let tpf = Self.ticksPerFrame(time, rate: readerRate)
        onsetInput.store(time.pointee.mHostTime &+ UInt64(Double(offset) * tpf), ordering: .relaxed)
        onsetFrame.store(frame, ordering: .relaxed)
    }

    private func noteOutput(_ whole: Int, index: Int, time: UnsafePointer<AudioTimeStamp>, ticks: Double) {
        let frame = onsetFrame.load(ordering: .relaxed)
        guard frame >= 0, whole >= frame else { return }
        onsetFrame.store(-1, ordering: .relaxed)
        onsetOutput.store(time.pointee.mHostTime &+ UInt64(Double(index) * ticks), ordering: .relaxed)
    }

    /// The last onset's host times, once each.
    func takeOnset() -> (input: UInt64, output: UInt64)? {
        let output = onsetOutput.exchange(0, ordering: .relaxed)
        let input = onsetInput.load(ordering: .relaxed)
        return output == 0 ? nil : (input, output)
    }
}

/// A line-per-event log kept only for DI Dev in the user's private log directory.
struct DiagnosticLog {
    let component: String

    init(_ component: String) {
        self.component = component
    }

    func write(_ line: String) {
        guard let handle = DIAppEnvironment.openDiagnosticLog(component) else { return }
        let stamped = "\(Date().timeIntervalSince1970) \(line)\n"
        handle.write(Data(stamped.utf8))
        try? handle.close()
    }
}
