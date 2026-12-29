import AppKit
import QuartzCore

// Run from the repository root (no windows, player, network, or permission changes):
// swiftc -swift-version 5 -parse-as-library Sources/LyricStageTransition.swift \
//   scripts/check-lyric-stage-transition.swift -o /tmp/di-stage-transition-check
// /tmp/di-stage-transition-check

@main enum TransitionChecks {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var geometryChecks = 0
        for size in [CGSize(width: 1470, height: 956), CGSize(width: 2560, height: 1440),
                     CGSize(width: 3840, height: 2160), CGSize(width: 1080, height: 1920)] {
            for origin in [CGPoint.zero, CGPoint(x: size.width, y: size.height),
                           CGPoint(x: size.width * 0.6, y: size.height - 44),
                           CGPoint(x: size.width / 2, y: size.height / 2)] {
                let radius = LyricStageTransitionView.coveringRadius(size: size, origin: origin)
                for corner in [CGPoint.zero, CGPoint(x: size.width, y: 0),
                               CGPoint(x: 0, y: size.height), CGPoint(x: size.width, y: size.height)] {
                    precondition(hypot(corner.x - origin.x, corner.y - origin.y) <= radius * 0.72 + 1e-6)
                    geometryChecks += 1
                }
            }
        }
        func make(_ reduced: Bool = false) -> LyricStageTransitionView {
            LyricStageTransitionView(content: NSView(), size: CGSize(width: 1470, height: 956),
                origin: CGPoint(x: 860, y: 912), tint: .systemBlue, reducedMotion: reduced)
        }
        func pump(_ seconds: TimeInterval) {
            let until = Date().addingTimeInterval(seconds)
            while Date() < until {
                RunLoop.main.run(mode: .default, before: min(until, Date().addingTimeInterval(0.01)))
            }
        }
        func alpha(_ view: LyricStageTransitionView, at point: CGPoint) -> UInt8 {
            let width = Int(view.bounds.width), height = Int(view.bounds.height)
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            (view.layer!.mask as! CAGradientLayer).render(in: context)
            return context.data!.assumingMemoryBound(to: UInt8.self)[(height - 1 - Int(point.y)) * width * 4 + Int(point.x) * 4 + 3]
        }
        let normal = make()
        precondition(alpha(normal, at: CGPoint(x: 860, y: 912)) == 255, "aperture must draw at the waveform")
        precondition(alpha(normal, at: CGPoint(x: 0, y: 0)) == 0, "initial aperture must leave the desktop visible")
        normal.begin()
        precondition(normal.layer?.mask != nil)
        precondition((normal.layer!.mask as! CAGradientLayer).animation(forKey: "endPoint") != nil)
        for corner in [CGPoint(x: 0, y: 0), CGPoint(x: 1469, y: 0), CGPoint(x: 0, y: 955), CGPoint(x: 1469, y: 955)] {
            precondition(alpha(normal, at: corner) >= 254, "final mask must cover every corner")
        }
        normal.contentReady()
        normal.contentReady()
        pump(0.30)
        precondition(normal.subviews.first?.layer?.opacity == 1)
        pump(0.95)
        precondition(normal.layer?.mask == nil)
        let reduced = make(true)
        reduced.begin()
        reduced.contentReady()
        pump(0.06)
        precondition(reduced.layer?.mask == nil)
        precondition(reduced.subviews.first?.layer?.opacity == 1)
        precondition(reduced.subviews.first?.layer?.animation(forKey: "transform.scale") == nil)
        let cancelled = make()
        cancelled.begin()
        cancelled.contentReady()
        cancelled.cancel()
        pump(0.35)
        precondition(cancelled.subviews.first?.layer?.opacity == 0.001)
        precondition(cancelled.subviews.first?.layer?.animationKeys() == nil)
        let fallback = make()
        fallback.begin()
        pump(2.8)
        precondition(fallback.subviews.first?.layer?.opacity == 1)
        precondition(fallback.layer?.mask == nil)
        print("PASS: \(geometryChecks) corner-coverage checks; radial entrance, first-frame handoff, duplicate readiness, reduce motion, immediate cancellation and load timeout")
    }
}
