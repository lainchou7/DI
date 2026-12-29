import AppKit
import CoreGraphics
import IOKit

/// Brightness for every display, after Crisp — the external-monitor app Lain ran before DI
/// took the job over.
///
/// The built-in panel, and Apple's own displays, through DisplayServices: the private
/// framework Control Center itself uses. Any other monitor over DDC/CI, which moves its real
/// backlight. A monitor that refuses DDC is dimmed in software instead, by scaling the
/// display's gamma, which is the only thing left that can darken it.
@MainActor
final class DisplayBrightness: ObservableObject {
    static let shared = DisplayBrightness()

    enum Backend: Equatable {
        /// DisplayServices: the built-in panel and Apple's displays.
        case system
        /// DDC/CI over the display's I2C channel.
        case ddc
        /// Gamma, for a monitor that does not take DDC.
        case software
    }

    struct Display: Identifiable, Equatable {
        let id: CGDirectDisplayID
        let name: String
        let isBuiltin: Bool
        /// 0…1.
        var brightness: Double
        var backend: Backend
        /// Whether `brightness` is the display's real level. A monitor that has not yet
        /// answered a DDC read and has never been set from DI has no known level, and the
        /// page says so instead of showing a number it made up.
        var isKnown: Bool

        var symbol: String { isBuiltin ? "laptopcomputer" : "display" }
    }

    @Published private(set) var displays: [Display] = []

    /// Software dimming never goes to black: a display dimmed to nothing in software cannot
    /// be seen to be turned back up.
    static let softwareFloor = 0.12
    /// Three failed DDC writes in a row and a monitor is dimmed in software instead.
    private static let ddcFailureLimit = 3

    private var channels: [CGDirectDisplayID: DDCChannel] = [:]
    private var ddcFailures: [CGDirectDisplayID: Int] = [:]
    private var softwareTables: [CGDirectDisplayID: GammaTable] = [:]
    private var started = false
    private var observers = 0
    private var pollTimer: Timer?
    private let log = DiagnosticLog("display")

    private init() {}

    func start(evenInHarness: Bool = false) {
        guard !started, !RenderMode.active || evenInHarness else { return }
        started = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        rebuild()
    }

    /// Puts every software-dimmed display back the way ColorSync had it.
    func stop() {
        guard started else { return }
        started = false
        NotificationCenter.default.removeObserver(
            self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if !softwareTables.isEmpty { CGDisplayRestoreColorSyncSettings() }
        softwareTables.removeAll()
    }

    /// The built-in panel is also moved by its own keys, Control Center and ambient light,
    /// none of which tell DI. While something showing brightness is on screen, it is read
    /// back once a second; the rest of the time nothing is polled.
    func beginObserving() {
        observers += 1
        guard observers == 1 else { return }
        refreshSystemLevels()
        rereadUnknownLevels()
        pollTimer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshSystemLevels() }
        }
        // The status menu's sliders show these levels too, and a menu tracks in an
        // event-tracking run-loop mode; .default would only cover the windows.
        if let pollTimer { RunLoop.main.add(pollTimer, forMode: .common) }
    }

    func endObserving() {
        observers = max(0, observers - 1)
        guard observers == 0 else { return }
        pollTimer?.invalidate()
        pollTimer = nil
    }

    @objc private func screensChanged() {
        rebuild()
    }

    // MARK: - displays

    private func rebuild() {
        let online = Self.onlineDisplays()
        let previous = Dictionary(uniqueKeysWithValues: displays.map { ($0.id, $0) })
        for id in online { displayGenerations[id, default: 0] += 1 }
        displayGenerations = displayGenerations.filter { online.contains($0.key) }
        // Display IDs are handed out again after a reconnect, so a channel is only trusted
        // for the display list it was paired against.
        channels = DDCChannel.pair(with: online.filter { CGDisplayIsBuiltin($0) == 0 })
        ddcFailures = ddcFailures.filter { online.contains($0.key) }
        for id in online where CGDisplayIsBuiltin(id) == 0 { ddcFailures[id] = 0 }
        displays = online.map { id in
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            // The built-in panel's own name comes back in English ("Built-in Retina
            // Display") whatever the system language; an external monitor's is its model.
            let name = isBuiltin
                ? "内建显示器"
                : NSScreen.screens.first(where: { $0.displayID == id })?.localizedName ?? "显示器"
            if DisplayServices.canChange(id) {
                let level = DisplayServices.brightness(id)
                return Display(
                    id: id, name: name, isBuiltin: isBuiltin, brightness: level ?? 1,
                    backend: .system, isKnown: level != nil)
            }
            let remembered = previous[id].flatMap { $0.isKnown ? $0.brightness : nil }
                ?? savedBrightness(for: id)
            let backend: Backend = channels[id] != nil
                && (ddcFailures[id] ?? 0) < Self.ddcFailureLimit ? .ddc : .software
            return Display(
                id: id, name: name, isBuiltin: isBuiltin, brightness: remembered ?? 1,
                backend: backend, isKnown: remembered != nil || backend == .software)
        }
        log.write(
            "displays "
                + displays.map { "\($0.id):\($0.name):\($0.backend):\($0.brightness)" }
                .joined(separator: " "))
        for display in displays where display.backend == .ddc {
            readDDC(display.id)
        }
    }

    private static func onlineDisplays() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        // Mirrored displays share one image; only the one actually drawing is listed.
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
    }

    /// A monitor's own reading is the truth, when it gives one. Many monitors answer DDC
    /// reads only now and then — Lain's AOC answered at launch, then went quiet for minutes —
    /// so a failed read is tried again a few times, further apart each time, and what was
    /// last set from DI stands in meanwhile.
    private func readDDC(_ id: CGDirectDisplayID, attempt: Int = 0, generation: Int? = nil) {
        guard let channel = channels[id] else { return }
        let generation = generation ?? displayGenerations[id, default: 0]
        lastDDCRead[id] = Date()
        channel.read(DDCChannel.brightness) { [weak self] reply in
            MainActor.assumeIsolated {
                guard let self, let index = self.displays.firstIndex(where: { $0.id == id }),
                    self.displays[index].backend == .ddc, self.channels[id] === channel,
                    self.displayGenerations[id] == generation
                else { return }
                guard let reply else {
                    self.log.write("ddc read \(id) failed attempt=\(attempt)")
                    let delays: [Double] = [2, 6, 20]
                    guard attempt < delays.count else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) {
                        [weak self] in
                        MainActor.assumeIsolated {
                            self?.readDDC(id, attempt: attempt + 1, generation: generation)
                        }
                    }
                    return
                }
                channel.maximum = reply.max
                self.displays[index].brightness = min(
                    1, max(0, Double(reply.current) / Double(reply.max)))
                self.displays[index].isKnown = true
                self.log.write("ddc read \(id) \(reply.current)/\(reply.max)")
            }
        }
    }

    private var lastDDCRead: [CGDirectDisplayID: Date] = [:]
    /// Every screen-parameter rebuild creates a new connection generation. Async DDC replies
    /// from a removed or reconnected channel must never mutate the new display with the same ID.
    private var displayGenerations: [CGDirectDisplayID: Int] = [:]

    /// Opening something that shows brightness is a good moment to ask a monitor that has
    /// not answered yet — but not more than every half minute.
    private func rereadUnknownLevels() {
        for display in displays where display.backend == .ddc && !display.isKnown {
            if let last = lastDDCRead[display.id], Date().timeIntervalSince(last) < 30 {
                continue
            }
            readDDC(display.id, attempt: 3)
        }
    }

    private func refreshSystemLevels() {
        for index in displays.indices where displays[index].backend == .system {
            if let level = DisplayServices.brightness(displays[index].id),
                abs(level - displays[index].brightness) > 0.004
            {
                displays[index].brightness = level
            }
        }
    }

    // MARK: - setting

    func setBrightness(_ value: Double, for id: CGDirectDisplayID) {
        guard let index = displays.firstIndex(where: { $0.id == id }) else { return }
        let level = min(1, max(0, value))
        displays[index].brightness = level
        displays[index].isKnown = true
        switch displays[index].backend {
        case .system:
            DisplayServices.setBrightness(level, for: id)
        case .ddc:
            guard let channel = channels[id] else { return }
            let generation = displayGenerations[id, default: 0]
            let target = UInt16((level * Double(channel.maximum)).rounded())
            channel.write(DDCChannel.brightness, value: target) { [weak self] ok in
                MainActor.assumeIsolated {
                    self?.ddcWriteFinished(id, generation: generation, ok: ok)
                }
            }
            saveBrightness(level, for: id)
        case .software:
            applySoftware(level, to: id)
            saveBrightness(level, for: id)
        }
    }

    /// One press of a brightness key: a sixteenth, the system's own step.
    @discardableResult
    func step(_ id: CGDirectDisplayID, up: Bool) -> Double? {
        guard let display = displays.first(where: { $0.id == id }) else { return nil }
        let steps = 16.0
        let current = (display.brightness * steps).rounded()
        let next = min(steps, max(0, current + (up ? 1 : -1))) / steps
        setBrightness(next, for: id)
        return next
    }

    private func ddcWriteFinished(_ id: CGDirectDisplayID, generation: Int, ok: Bool) {
        guard displayGenerations[id] == generation else { return }
        if ok {
            ddcFailures[id] = 0
            return
        }
        let failures = (ddcFailures[id] ?? 0) + 1
        ddcFailures[id] = failures
        log.write("ddc write failed \(id) count=\(failures)")
        guard failures >= Self.ddcFailureLimit,
            let index = displays.firstIndex(where: { $0.id == id })
        else { return }
        displays[index].backend = .software
        applySoftware(displays[index].brightness, to: id)
        log.write("ddc gave up on \(id), dimming in software")
    }

    private func applySoftware(_ level: Double, to id: CGDirectDisplayID) {
        if level >= 0.999 {
            // Undimmed: hand the display back to ColorSync rather than leave a copy of its
            // table in place.
            if softwareTables.removeValue(forKey: id) != nil {
                CGDisplayRestoreColorSyncSettings()
                for (other, table) in softwareTables { table.apply(to: other) }
            }
            return
        }
        if softwareTables[id] == nil {
            guard let table = GammaTable(display: id) else { return }
            softwareTables[id] = table
        }
        let floor = Self.softwareFloor
        softwareTables[id]?.scaled(by: floor + (1 - floor) * level).apply(to: id)
    }

    // MARK: - memory

    private static let savedKey = "DIDisplayBrightness"

    private func displayKey(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func savedBrightness(for id: CGDirectDisplayID) -> Double? {
        guard let key = displayKey(id),
            let saved = DIAppEnvironment.defaults.dictionary(forKey: Self.savedKey)?[key] as? Double
        else { return nil }
        return saved
    }

    private func saveBrightness(_ level: Double, for id: CGDirectDisplayID) {
        guard let key = displayKey(id) else { return }
        var saved = DIAppEnvironment.defaults.dictionary(forKey: Self.savedKey) ?? [:]
        saved[key] = level
        DIAppEnvironment.defaults.set(saved, forKey: Self.savedKey)
    }
}

// MARK: - DisplayServices

/// The private framework behind the system's own brightness controls. Looked up at run
/// time; on a system without it, nothing here claims a display.
enum DisplayServices {
    private static let handle = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)

    private static let canChangeFunction: (@convention(c) (CGDirectDisplayID) -> Bool)? =
        symbol("DisplayServicesCanChangeBrightness")
    private static let getFunction:
        (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32)? =
        symbol("DisplayServicesGetBrightness")
    private static let setFunction: (@convention(c) (CGDirectDisplayID, Float) -> Int32)? =
        symbol("DisplayServicesSetBrightness")

    private static func symbol<T>(_ name: String) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    static func canChange(_ id: CGDirectDisplayID) -> Bool {
        canChangeFunction?(id) ?? false
    }

    static func brightness(_ id: CGDirectDisplayID) -> Double? {
        var value: Float = 0
        guard let getFunction, getFunction(id, &value) == 0 else { return nil }
        return Double(value)
    }

    /// An IPC round trip to the display daemon, so it is sent from a queue of its own, in
    /// order, and never waited on.
    static func setBrightness(_ level: Double, for id: CGDirectDisplayID) {
        guard let setFunction else { return }
        queue.async { _ = setFunction(id, Float(level)) }
    }

    private static let queue = DispatchQueue(label: "com.lainchou.di.displayservices")
}

// MARK: - DDC/CI

/// One external monitor's DDC/CI channel on Apple Silicon: `IOAVService` I2C to the
/// display's `DCPAVServiceProxy`.
///
/// Two field observations shape it, both learned from Crisp (MIT, © 2026 Didrik Galteland)
/// and MonitorControl: a reply is only believed when its header and checksum hold, because
/// monitors ack a read and hand back zeros or stale bytes; and a request is sent twice
/// before reading, which some monitors need before they answer at all. Lain's AOC 2369
/// answered a single request with zeros every time, and the doubled one with 76/100.
///
/// Every transaction runs on the channel's own serial queue — a monitor that blocks for
/// seconds holds up only itself — and writes are coalesced: while one is on the wire, a
/// slider drag replaces the next one rather than queueing every step it passed.
final class DDCChannel: @unchecked Sendable {
    static let brightness: UInt8 = 0x10

    private let service: CFTypeRef
    private let queue: DispatchQueue
    /// The monitor's scale, once it has said; 100 is what nearly all of them use.
    var maximum: UInt16 {
        get { lock.withLock { storedMaximum } }
        set { lock.withLock { storedMaximum = newValue } }
    }
    private var storedMaximum: UInt16 = 100
    private var pendingWrite: (code: UInt8, value: UInt16, done: (Bool) -> Void)?
    private var writing = false
    private let lock = NSLock()

    private init(service: CFTypeRef, display: CGDirectDisplayID) {
        self.service = service
        queue = DispatchQueue(label: "com.lainchou.di.ddc.\(display)")
    }

    // MARK: transactions

    func read(_ code: UInt8, completion: @escaping @Sendable ((current: UInt16, max: UInt16)?) -> Void) {
        queue.async { [self] in
            var reply: (UInt16, UInt16)?
            for attempt in 0..<4 where reply == nil {
                if attempt > 0 { usleep(30_000) }
                reply = readOnce(code)
            }
            let result = reply.map { (current: $0.0, max: $0.1) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func write(_ code: UInt8, value: UInt16, completion: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        pendingWrite = (code, value, completion)
        let idle = !writing
        writing = true
        lock.unlock()
        guard idle else { return }
        queue.async { [self] in drainWrites() }
    }

    private func drainWrites() {
        while true {
            lock.lock()
            guard let next = pendingWrite else {
                writing = false
                lock.unlock()
                return
            }
            pendingWrite = nil
            lock.unlock()
            let ok = writeOnce(next.code, value: next.value)
            DispatchQueue.main.async { next.done(ok) }
            // Monitors drop commands that arrive faster than they apply them.
            usleep(50_000)
        }
    }

    private func writeOnce(_ code: UInt8, value: UInt16) -> Bool {
        var packet: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 0xFF)]
        packet.append(Self.checksum(packet, seed: 0x6E ^ 0x51))
        var acked = false
        for _ in 0..<2 {
            usleep(10_000)
            if DDCChannel.writeI2C?(service, 0x37, 0x51, &packet, UInt32(packet.count))
                == kIOReturnSuccess
            {
                acked = true
            }
        }
        return acked
    }

    private func readOnce(_ code: UInt8) -> (UInt16, UInt16)? {
        guard let writeI2C = DDCChannel.writeI2C, let readI2C = DDCChannel.readI2C else {
            return nil
        }
        var request: [UInt8] = [0x82, 0x01, code]
        request.append(Self.checksum(request, seed: 0x6E ^ 0x51))
        for _ in 0..<2 {
            usleep(10_000)
            guard writeI2C(service, 0x37, 0x51, &request, UInt32(request.count))
                == kIOReturnSuccess
            else { return nil }
        }
        usleep(50_000)
        var reply = [UInt8](repeating: 0, count: 12)
        guard readI2C(service, 0x37, 0x51, &reply, UInt32(reply.count)) == kIOReturnSuccess
        else { return nil }
        // Source address, "get VCP reply", no error, the code asked about, and a checksum
        // over the first ten bytes seeded with the host's address.
        guard reply[0] == 0x6E, reply[2] == 0x02, reply[3] == 0x00, reply[4] == code,
            Self.checksum(Array(reply[0...9]), seed: 0x50) == reply[10]
        else { return nil }
        let maximum = UInt16(reply[6]) << 8 | UInt16(reply[7])
        let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
        guard maximum > 0 else { return nil }
        return (current, maximum)
    }

    private static func checksum(_ bytes: [UInt8], seed: UInt8) -> UInt8 {
        bytes.reduce(seed, ^)
    }

    // MARK: pairing

    /// Which channel drives which display.
    ///
    /// A channel and the identity of the display behind it sit in sibling branches of the
    /// I/O Registry, so one depth-first walk pairs each `DCPAVServiceProxy` with the display
    /// identity seen just before it — Crisp's and MonitorControl's approach. The identities
    /// are then matched to the online displays: vendor, product and serial first, vendor and
    /// product next, and whatever is left in the order both lists came in.
    static func pair(with displays: [CGDirectDisplayID]) -> [CGDirectDisplayID: DDCChannel] {
        guard !displays.isEmpty, let create = DDCChannel.createService else { return [:] }
        var iterator: io_iterator_t = 0
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard IORegistryEntryCreateIterator(
            root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator)
            == KERN_SUCCESS
        else { return [:] }
        defer { IOObjectRelease(iterator) }

        struct Identity: Equatable { let vendor: UInt32, product: UInt32, serial: UInt32 }
        var found: [(service: CFTypeRef, identity: Identity?)] = []
        var lastIdentity: Identity?
        var entry = IOIteratorNext(iterator)
        while entry != IO_OBJECT_NULL {
            if let attributes = IORegistryEntryCreateCFProperty(
                entry, "DisplayAttributes" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                let product = attributes["ProductAttributes"] as? [String: Any],
                let vendor = uint32(product["LegacyManufacturerID"]),
                let model = uint32(product["ProductID"])
            {
                lastIdentity = Identity(
                    vendor: vendor, product: model,
                    serial: uint32(product["SerialNumber"]) ?? 0)
            }
            if className(of: entry) == "DCPAVServiceProxy" {
                let location = IORegistryEntryCreateCFProperty(
                    entry, "Location" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
                if location == nil || location == "External",
                    let service = create(kCFAllocatorDefault, entry)?.takeRetainedValue()
                {
                    found.append((service, lastIdentity))
                }
            }
            IOObjectRelease(entry)
            entry = IOIteratorNext(iterator)
        }

        let identities = displays.map {
            Identity(
                vendor: CGDisplayVendorNumber($0), product: CGDisplayModelNumber($0),
                serial: CGDisplaySerialNumber($0))
        }
        var paired: [CGDirectDisplayID: DDCChannel] = [:]
        var usedServices = Set<Int>()
        let rules: [(Identity, Identity) -> Bool] = [
            { $0 == $1 && $0.serial != 0 },
            { $0.vendor == $1.vendor && $0.product == $1.product },
        ]
        for rule in rules {
            for (index, display) in displays.enumerated() where paired[display] == nil {
                guard let match = found.indices.first(where: { candidate in
                    !usedServices.contains(candidate)
                        && found[candidate].identity.map { rule($0, identities[index]) } == true
                }) else { continue }
                usedServices.insert(match)
                paired[display] = DDCChannel(service: found[match].service, display: display)
            }
        }
        let leftovers = found.indices.filter { !usedServices.contains($0) }
        for (display, index) in zip(displays.filter { paired[$0] == nil }, leftovers) {
            paired[display] = DDCChannel(service: found[index].service, display: display)
        }
        return paired
    }

    private static func uint32(_ value: Any?) -> UInt32? {
        if let number = value as? NSNumber {
            return UInt32(truncatingIfNeeded: number.int64Value)
        }
        return nil
    }

    private static func className(of entry: io_registry_entry_t) -> String {
        var name = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(entry, &name) == KERN_SUCCESS else { return "" }
        return String(cString: name)
    }

    // MARK: IOAVService

    private typealias CreateFunction =
        @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias I2CFunction =
        @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY)
    private static let createService: CreateFunction? = symbol("IOAVServiceCreateWithService")
    private static let readI2C: I2CFunction? = symbol("IOAVServiceReadI2C")
    private static let writeI2C: I2CFunction? = symbol("IOAVServiceWriteI2C")

    private static func symbol<T>(_ name: String) -> T? {
        guard let iokit, let pointer = dlsym(iokit, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}

// MARK: - software dimming

/// A display's gamma table, captured once so dimming scales what ColorSync set up — a
/// calibrated profile stays calibrated, only darker.
struct GammaTable {
    var red: [CGGammaValue]
    var green: [CGGammaValue]
    var blue: [CGGammaValue]

    init?(display: CGDirectDisplayID) {
        let capacity = CGDisplayGammaTableCapacity(display)
        guard capacity > 0 else { return nil }
        var red = [CGGammaValue](repeating: 0, count: Int(capacity))
        var green = red
        var blue = red
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(display, capacity, &red, &green, &blue, &count)
            == .success, count > 0
        else { return nil }
        self.red = Array(red.prefix(Int(count)))
        self.green = Array(green.prefix(Int(count)))
        self.blue = Array(blue.prefix(Int(count)))
    }

    func scaled(by factor: Double) -> GammaTable {
        var copy = self
        let f = CGGammaValue(factor)
        copy.red = red.map { $0 * f }
        copy.green = green.map { $0 * f }
        copy.blue = blue.map { $0 * f }
        return copy
    }

    func apply(to display: CGDirectDisplayID) {
        _ = CGSetDisplayTransferByTable(display, UInt32(red.count), red, green, blue)
    }
}
