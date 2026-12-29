import AppKit
import QuartzCore

/// The stage arrives as light spreading from the island's waveform. All drawing is
/// local: two colour gradients and the stage's own view, never a desktop snapshot.
@MainActor
final class LyricStageTransitionView: NSView {
    private let scene = NSView()
    private let glow = CAGradientLayer()
    private let aperture = CAGradientLayer()
    private let origin: CGPoint
    private let reducedMotion: Bool
    private var work: [DispatchWorkItem] = []
    private var startedAt: CFTimeInterval?
    private var revealScheduled = false
    private var cancelled = false

    static let spreadDuration: TimeInterval = 0.92

    /// Radius includes the soft edge, so removing the mask never reveals a last strip.
    static func coveringRadius(size: CGSize, origin: CGPoint) -> CGFloat {
        let farthestX = max(origin.x, size.width - origin.x)
        let farthestY = max(origin.y, size.height - origin.y)
        return hypot(farthestX, farthestY) / 0.72
    }

    init(content: NSView, size: CGSize, origin: CGPoint, tint: NSColor,
         reducedMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        self.origin = CGPoint(x: min(size.width, max(0, origin.x)),
                              y: min(size.height, max(0, origin.y)))
        self.reducedMotion = reducedMotion
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true
        autoresizingMask = [.width, .height]
        guard let layer else { return }

        let colour = tint.usingColorSpace(.deviceRGB) ?? .systemBlue
        var hue: CGFloat = 0, saturation: CGFloat = 0
        colour.getHue(&hue, saturation: &saturation, brightness: nil, alpha: nil)
        if saturation < 0.12 { hue = 0.62 }
        let light = NSColor(calibratedHue: hue, saturation: max(0.35, saturation * 0.7),
                            brightness: 0.72, alpha: 1)
        layer.backgroundColor = NSColor(
            calibratedHue: hue, saturation: 0.4, brightness: 0.075, alpha: 1).cgColor

        let glowRadius = hypot(size.width, size.height) * 0.8
        glow.type = .radial
        glow.colors = [light.withAlphaComponent(0.52).cgColor,
                       light.withAlphaComponent(0.12).cgColor, NSColor.clear.cgColor]
        glow.locations = [0, 0.38, 1]
        glow.frame = bounds
        glow.startPoint = CGPoint(x: 0.5, y: 0.55)
        glow.endPoint = CGPoint(x: 0.5 + glowRadius / size.width,
                               y: 0.55 + glowRadius / size.height)
        layer.addSublayer(glow)

        scene.frame = bounds
        scene.autoresizingMask = [.width, .height]
        scene.wantsLayer = true
        content.frame = scene.bounds
        content.autoresizingMask = [.width, .height]
        scene.addSubview(content)
        addSubview(scene)
        // Keep WebKit eligible to draw while its first frame is concealed by the wash.
        scene.layer?.opacity = 0.001

        if !reducedMotion {
            aperture.type = .radial
            aperture.colors = [NSColor.white.cgColor, NSColor.white.cgColor,
                               NSColor.clear.cgColor]
            aperture.locations = [0, 0.72, 1]
            // Radial endPoint specifies BOTH ellipse radii. A zero y-radius draws
            // nothing. Equal radii in points make a circle on a non-square display.
            aperture.frame = bounds
            aperture.startPoint = CGPoint(x: self.origin.x / size.width,
                                          y: self.origin.y / size.height)
            aperture.endPoint = CGPoint(x: (self.origin.x + 22) / size.width,
                                        y: (self.origin.y + 22) / size.height)
            layer.mask = aperture
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func begin() {
        guard startedAt == nil, !cancelled else { return }
        startedAt = CACurrentMediaTime()
        let curve = CAMediaTimingFunction(controlPoints: 0.30, 0.06, 0.22, 1)
        animate(layer, key: "opacity", from: Float(0), to: Float(1), duration: 0.22)
        if !reducedMotion {
            let radius = Self.coveringRadius(size: bounds.size, origin: origin)
            let expanded = CGPoint(x: (origin.x + radius) / bounds.width,
                                   y: (origin.y + radius) / bounds.height)
            // Animate gradient coordinates, keeping both layers screen-sized even on
            // Retina/5K displays rather than allocating a huge offscreen circle.
            animate(aperture, key: "endPoint", from: NSValue(point: aperture.endPoint),
                    to: NSValue(point: expanded), duration: Self.spreadDuration, curve: curve)
            let start = CGPoint(x: origin.x / bounds.width, y: origin.y / bounds.height)
            let glowRadius = hypot(bounds.width, bounds.height) * 0.8
            let end = CGPoint(x: (origin.x + glowRadius) / bounds.width,
                              y: (origin.y + glowRadius) / bounds.height)
            animate(glow, key: "startPoint", from: NSValue(point: start),
                    to: NSValue(point: glow.startPoint), duration: 1.1, curve: curve)
            animate(glow, key: "endPoint", from: NSValue(point: end),
                    to: NSValue(point: glow.endPoint), duration: 1.1, curve: curve)
            after(Self.spreadDuration) { [weak self] in self?.layer?.mask = nil }
        }
        // Do not keep the wash up forever if WebKit misses its first-paint acknowledgement.
        after(2.5) { [weak self] in self?.contentReady() }
    }

    /// Called after WebKit has painted the initial track, or immediately for SwiftUI.
    func contentReady() {
        guard let startedAt, !revealScheduled, !cancelled else { return }
        revealScheduled = true
        let lead = reducedMotion ? 0 : 0.24
        after(max(0, lead - (CACurrentMediaTime() - startedAt))) { [weak self] in
            guard let self else { return }
            let duration = self.reducedMotion ? 0.22 : 0.64
            self.animate(self.scene.layer, key: "opacity", from: Float(0.001), to: Float(1),
                         duration: duration)
            if !self.reducedMotion {
                self.animate(self.scene.layer, key: "transform.scale", from: 1.035, to: 1.0,
                             duration: 0.9,
                             curve: CAMediaTimingFunction(controlPoints: 0.16, 0.8, 0.2, 1))
            }
        }
    }

    /// Stop pending readiness work without jumping an unfinished aperture to its end.
    /// This also makes Escape followed by an immediate reopen safe.
    func cancel() {
        cancelled = true
        work.forEach { $0.cancel() }
        work.removeAll()
        for layer in [layer, scene.layer, aperture, glow].compactMap({ $0 }) {
            if let visible = layer.presentation() {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.opacity = visible.opacity
                layer.bounds = visible.bounds
                layer.position = visible.position
                layer.transform = visible.transform
                if let gradient = layer as? CAGradientLayer,
                   let visible = visible as? CAGradientLayer {
                    gradient.startPoint = visible.startPoint
                    gradient.endPoint = visible.endPoint
                }
                CATransaction.commit()
            }
            layer.removeAllAnimations()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = bounds
        aperture.frame = bounds
        CATransaction.commit()
    }

    private func after(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                action()
            }
        }
        work.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func animate(_ layer: CALayer?, key: String, from: Any, to: Any,
                         duration: TimeInterval, curve: CAMediaTimingFunction? = nil) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setValue(to, forKeyPath: key)
        CATransaction.commit()
        let animation = CABasicAnimation(keyPath: key)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = curve ?? CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: key)
    }
}
