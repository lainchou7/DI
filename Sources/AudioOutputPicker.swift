import AppKit
import CoreAudio
import SwiftUI

/// The expanded island's real system-output picker.
///
/// The glyph always describes the current route. Selecting a route is not a popover any
/// more: the island itself grows a list under the transport row, so the whole choice
/// happens inside the one surface the user already opened.
@MainActor
struct AudioOutputToggle: View {
    let isOpen: Bool
    let action: () -> Void

    @State private var hovering = false

    private var backdrop: some Shape {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            // Re-read the real default route on its own timer rather than off the
            // island's state: the route can change from Control Center or a headphone
            // being plugged in while DI is showing, and this must not redraw the island.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let device = AudioOutputDevices.defaultDevice()
                Image(systemName: device?.symbol ?? "speaker.wave.2")
                    .font(.system(size: 16))
                    .foregroundStyle(HUD.ink)
                    .help(device.map { "播放设备：\($0.name)" } ?? "选择播放设备")
                    .accessibilityLabel(
                        device.map { "播放设备：\($0.name)" } ?? "选择播放设备")
            }
            .frame(width: 34, height: 34)
            .background(
                ZStack {
                    if isOpen { backdrop.fill(.white.opacity(0.16)) }
                    backdrop.fill(.white.opacity(hovering ? 0.10 : 0))
                }
            )
            .animation(.easeOut(duration: 0.18), value: isOpen)
            .contentShape(backdrop)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.14), value: hovering)
        .accessibilityAddTraits(isOpen ? [.isButton, .isSelected] : .isButton)
    }
}

/// One route inside the island's own list.
@MainActor
struct AudioOutputRow: View {
    let device: AudioOutputDevices.Device
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: device.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.white.opacity(selected ? 0.95 : 0.7))
                    .frame(width: 22)

                Text(device.name)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(.white.opacity(selected ? 0.96 : 0.78))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                // A filled mark for the live route, an empty well for the others — the
                // same "one of these is on" reading Control Center uses. An icon that
                // simply disappears when unselected leaves the row looking unfinished.
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.white)
                } else {
                    Circle()
                        .fill(.white.opacity(0.18))
                        .frame(width: 14, height: 14)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(.white.opacity(hovering ? 0.22 : (selected ? 0.18 : 0))))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(device.name)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

enum AudioOutputDevices {
    struct Device {
        let id: AudioDeviceID
        let name: String
        let transport: UInt32?

        var symbol: String {
            let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .lowercased()

            if folded.contains("airpods max") { return "airpodsmax" }
            if folded.contains("airpods pro") { return "airpodspro" }
            if folded.contains("airpods") { return "airpods" }
            if folded.contains("beats") { return "beats.headphones" }
            if folded.contains("homepod") { return "homepod.fill" }
            if folded.contains("耳机") || folded.contains("headphone") { return "headphones" }
            if folded.contains("iphone") { return "iphone" }
            if folded.contains("macbook") { return "laptopcomputer" }

            switch transport {
            case kAudioDeviceTransportTypeBuiltIn:
                return "laptopcomputer"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
                return "headphones"
            case kAudioDeviceTransportTypeAirPlay:
                return "airplayaudio"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
                return "display"
            case kAudioDeviceTransportTypeVirtual:
                return "waveform"
            case kAudioDeviceTransportTypeUSB:
                return "speaker.wave.2.fill"
            default:
                return "hifispeaker.fill"
            }
        }
    }

    static func available() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var byteCount: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &byteCount) == noErr,
            byteCount >= UInt32(MemoryLayout<AudioDeviceID>.size)
        else { return [] }

        var ids = [AudioDeviceID](
            repeating: kAudioObjectUnknown,
            count: Int(byteCount) / MemoryLayout<AudioDeviceID>.size)
        let status = ids.withUnsafeMutableBufferPointer { buffer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                &byteCount, buffer.baseAddress!)
        }
        guard status == noErr else { return [] }

        return ids.compactMap { id in
            // DI's own aggregates (per-app routes) are visible to DI and are not outputs.
            guard hasOutputStreams(id), canBeDefaultOutput(id), !AudioDeviceUID.isOwn(id),
                let name = name(of: id)
            else { return nil }
            return Device(id: id, name: name, transport: transportType(of: id))
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func defaultDevice() -> Device? {
        guard let id = defaultDeviceID(), let name = name(of: id) else { return nil }
        return Device(id: id, name: name, transport: transportType(of: id))
    }

    static func defaultDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(kAudioObjectUnknown)
        var byteCount = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &byteCount, &id) == noErr,
            id != kAudioObjectUnknown
        else { return nil }
        return id
    }

    static func select(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var selected = id
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &selected) == noErr
    }

    /// macOS's own output list is not "every device with an output stream": it also
    /// skips anything that declares it cannot become the default output. Conferencing
    /// and screen-share drivers install exactly such a device — Tencent Meeting's
    /// `WeMeet Audio Device` reports 0 here — so honouring the flag is what keeps this
    /// list identical to the system's instead of a superset of it.
    ///
    /// This is deliberately not a filter on "virtual": ordinary loopback devices report
    /// 1 and are genuinely selectable, and hiding them would break routing DI has no
    /// business overriding. It is also the honest test for THIS picker, whose only job
    /// is to set the default output — a device that refuses that role cannot be offered.
    private static func canBeDefaultOutput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceCanBeDefaultDevice,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &byteCount, &value) == noErr
        else {
            // A driver that does not answer at all is treated as selectable, the same
            // way it behaves today; only an explicit "no" removes a route.
            return true
        }
        return value != 0
    }

    private static func hasOutputStreams(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        var byteCount: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &byteCount) == noErr
            && byteCount >= UInt32(MemoryLayout<AudioStreamID>.size)
    }

    private static func name(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var byteCount = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &byteCount, &value) == noErr,
              let value
        else { return nil }
        return value.takeUnretainedValue() as String
    }

    private static func transportType(of id: AudioDeviceID) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var byteCount = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &byteCount, &value) == noErr
        else { return nil }
        return value
    }
}
