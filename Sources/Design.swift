import AppKit
import SwiftUI

/// Prevents development renders from starting live media observers and audio taps.
enum RenderMode {
    static var active = false
}

/// Shared adaptive colors for the black island and the ordinary settings window.
enum HUD {
    private static func dynamic(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(
            nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            })
    }

    static let ink = dynamic(
        .black.withAlphaComponent(0.85), .white.withAlphaComponent(0.92))
    static let inkDim = dynamic(
        .black.withAlphaComponent(0.42), .white.withAlphaComponent(0.40))
    static let trackOff = dynamic(
        .black.withAlphaComponent(0.16), .white.withAlphaComponent(0.22))
    static let on = Color(nsColor: .controlAccentColor)
}

/// A lightweight switch that keeps its intended color in DI's accessory windows.
struct HUDToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Capsule()
            .fill(isOn ? HUD.on : HUD.trackOff)
            .frame(width: 38, height: 22)
            .overlay(
                Circle()
                    .fill(.white)
                    .frame(width: 18, height: 18)
                    .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
                    .offset(x: isOn ? 8 : -8)
            )
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: isOn)
            .contentShape(Capsule())
            .onTapGesture { isOn.toggle() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("开关")
            .accessibilityValue(isOn ? "开" : "关")
            .accessibilityAddTraits(.isToggle)
            .accessibilityAction { isOn.toggle() }
    }
}
