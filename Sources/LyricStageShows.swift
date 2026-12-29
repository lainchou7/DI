import AppKit
import SwiftUI

// The stage's showpiece themes (D-086): 商籁, 凝彩, 绘光 and 花火, the ones Folia builds like a
// music video — the song cut into paragraphs and shots, each shot composed, lit and cut to.
// As with the others, each is drawn again from how Folia's looks and moves (Folia is
// AGPL-3.0; none of its code is here), and every frame follows from the song's position.

/// A song cut the way Folia's music-video themes cut it: paragraphs separated by pauses, each
/// a run of shots of one line — or two, when both are short and follow on closely.
struct StageProgram {
    struct Shot {
        /// Indices into the sheet; never an interlude line.
        let lines: [Int]
        /// When it takes the stage, a moment before its first line.
        let start: Double
        /// When the next shot takes over or, at the end of a paragraph, when it has stood
        /// long enough after its last line.
        let end: Double
        let paragraph: Int
        let opensParagraph: Bool
    }

    let shots: [Shot]

    init(_ lyrics: Lyrics, pairing: Bool) {
        let lines = lyrics.lines
        var groups: [(lines: [Int], paragraph: Int, opens: Bool)] = []
        var paragraph = -1
        var inParagraph = 0
        var previousEnd = -Double.infinity
        for (index, line) in lines.enumerated() where !line.isInterlude {
            let gap = line.start - previousEnd
            let opens = paragraph < 0 || gap >= 2.2 || inParagraph >= 6
            if opens {
                paragraph += 1
                inParagraph = 0
            }
            if pairing, !opens, let last = groups.last, last.lines.count == 1,
                gap < 0.5, Self.compact(lines[last.lines[0]]) <= 9, Self.compact(line) <= 9
            {
                groups[groups.count - 1].lines.append(index)
            } else {
                groups.append(([index], paragraph, opens))
            }
            inParagraph += 1
            previousEnd = line.end
        }
        var shots: [Shot] = []
        for (k, group) in groups.enumerated() {
            let first = lines[group.lines[0]]
            let last = lines[group.lines[group.lines.count - 1]]
            let start = first.start - 0.12
            var end = last.end + 3
            if k + 1 < groups.count {
                let next = lines[groups[k + 1].lines[0]].start - 0.12
                end = groups[k + 1].opens ? min(next, last.end + 1.6) : next
            }
            shots.append(
                Shot(
                    lines: group.lines, start: start, end: max(end, start + 0.3),
                    paragraph: group.paragraph, opensParagraph: group.opens))
        }
        self.shots = shots
    }

    /// The last shot to have begun by `time`.
    func index(at time: Double) -> Int? {
        var low = 0
        var high = shots.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if shots[mid].start <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }

    static func compact(_ line: LyricLine) -> Int {
        line.text.filter { !$0.isWhitespace }.count
    }
}

/// Printed dots, a manga screentone: white so they take any colour (through a colour-multiply
/// filter), at four densities.
enum StageScreen {
    static let tiles: [NSImage] = [0.9, 1.4, 1.9, 2.4].map { (radius: Double) in
        NSImage(size: NSSize(width: 10, height: 10), flipped: false) { _ in
            NSColor.white.setFill()
            NSBezierPath(
                ovalIn: NSRect(x: 2.5 - radius, y: 2.5 - radius, width: radius * 2, height: radius * 2)
            ).fill()
            NSBezierPath(
                ovalIn: NSRect(x: 7.5 - radius, y: 7.5 - radius, width: radius * 2, height: radius * 2)
            ).fill()
            return true
        }
    }
}

/// Exponential ease-out: most of the way at once, then a long settle — the snap of a PV cut.
private func expoOut(_ t: Double) -> Double {
    let t = StageMotion.clamp(t)
    return t >= 1 ? 1 : 1 - pow(2, -10 * t)
}

// MARK: - 商籁 (sonnet)

/// A black-and-white lyric video. Each shot sets its line as a composition of big and small
/// type — one word as the hero, one or two as accents, the rest small — in one of five
/// arrangements: a ribbon, a stacked tableau, a poster, a cross, an orbit. Words snap in as
/// they are sung, the accents throwing off echoes; the camera punches in at the cut and
/// follows the singing; shots change with a blur, a glitch or a pull, over open frames,
/// staff lines, lead-in strokes and drifting marks.
final class SonnetStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private enum Composition: Int, CaseIterable { case ribbon, tableau, poster, cross, orbit }
    private enum Role { case hero, accent, support }
    private enum Cut: Int, CaseIterable { case blur, glitch, pull }

    private struct Word {
        let piece: StagePiece
        let role: Role
        let size: CGFloat
        let width: CGFloat
        /// Where it settles, from the shot's centre.
        let centre: CGPoint
        /// How far off it starts and how turned.
        let enter: CGVector
        let turn: Double
        /// Its settled angle, degrees.
        let tilt: Double
        /// Which way an accent's echoes split.
        let echo: CGVector
    }

    private struct Mark {
        let position: CGPoint
        let kind: Int
        let size: CGFloat
        let alpha: Double
        let depth: CGFloat
    }

    private struct Built {
        let words: [Word]
        let bounds: CGRect
        let composition: Composition
        let framed: Bool
        let staff: Bool
        let pan: CGVector
        let roll: Double
        let marks: [Mark]
        /// How hard the camera follows the singing: a ribbon runs off the screen, so hard.
        var follow: CGFloat { composition == .ribbon ? 0.85 : 0.18 }
    }

    /// Per-shot choices made once for the whole song, so no two neighbours repeat.
    private struct Plan {
        let composition: Composition
        let cut: Cut
        let framed: Bool
        let staff: Bool
    }

    private var programKey = "\u{0}"
    private var program = StageProgram(
        Lyrics(lines: [], source: .placeholder, wordTimed: false), pairing: true)
    private var plans: [Plan] = []
    private let cache = StageLayoutCache<Built>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        prepare(frame)
        let full = CGRect(origin: .zero, size: frame.size)
        let palette = frame.palette
        context.fill(Path(full), with: .color(StageRGB.mix(palette.deep, StageRGB(0, 0, 0), 0.7).color()))

        let t = frame.time
        if let current = program.index(at: t + 0.16) {
            let shot = program.shots[current]
            let into = t - (shot.start - 0.16)
            let cutting = current > 0 && into < 0.4 && program.shots[current - 1].end >= shot.start - 0.01
            if cutting {
                // A cut: the old shot leaves and the new one arrives the same way.
                let q = StageMotion.clamp(into / 0.4)
                let cut = plans[current].cut
                drawShot(&context, frame, current - 1, effect: Self.effect(cut, leaving: true, q))
                drawShot(&context, frame, current, effect: Self.effect(cut, leaving: false, q))
                if cut == .glitch {
                    let flash = max(0, 1 - abs(q - 0.4) / 0.12)
                    context.fill(Path(full), with: .color(palette.ink.color(0.09 * flash)))
                }
            } else if t < shot.end {
                // Into an empty stage: blur in. Out of a shot after the end of a paragraph:
                // blur away.
                let opening = StageMotion.clamp(into / 0.4)
                drawShot(&context, frame, current, effect: Self.effect(.blur, leaving: false, opening))
            } else if t < shot.end + 0.4 {
                drawShot(
                    &context, frame, current, effect: Self.effect(.blur, leaving: true, (t - shot.end) / 0.4))
            } else if frame.inInterlude {
                StageText.drawInterlude(&context, frame)
            }
        }

        drawHUD(&context, frame)
        // A print's vignette.
        context.fill(
            Path(full),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: .clear, location: 0.55), .init(color: .black.opacity(0.55), location: 1),
                ]),
                center: frame.centre, startRadius: 0, endRadius: hypot(frame.width, frame.height) / 2))
    }

    private struct Effect {
        var opacity = 1.0
        var blur: CGFloat = 0
        var scale: CGFloat = 1
        var glitch = 0.0
    }

    private static func effect(_ cut: Cut, leaving: Bool, _ q: Double) -> Effect {
        var effect = Effect()
        switch cut {
        case .blur:
            if leaving {
                effect.opacity = 1 - StageMotion.easeIn(q)
                effect.blur = 16 * CGFloat(q)
                effect.scale = 1 + 0.06 * CGFloat(q)
            } else {
                effect.opacity = StageMotion.easeOut(q)
                effect.blur = 12 * CGFloat(1 - q)
                effect.scale = 0.97 + 0.03 * CGFloat(q)
            }
        case .glitch:
            effect.glitch = leaving ? q : 1 - q
            effect.opacity = leaving ? (q < 0.5 ? 1 : 1 - (q - 0.5) * 2) : (q < 0.4 ? 0 : (q - 0.4) / 0.6)
        case .pull:
            if leaving {
                effect.scale = 1 - 0.25 * CGFloat(StageMotion.easeIn(q))
                effect.opacity = 1 - q
            } else {
                effect.scale = 1.25 - 0.25 * CGFloat(StageMotion.easeOut(q))
                effect.opacity = q
            }
        }
        return effect
    }

    // MARK: drawing

    private func drawShot(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int, effect: Effect
    ) {
        guard effect.opacity > 0.01, program.shots.indices.contains(index) else { return }
        let built = cache.value(index, frame) { build(context, frame, index) }
        let shot = program.shots[index]
        let unit = frame.unit
        let t = frame.time
        let local = t - shot.start

        // The camera: punches in at the cut, drifts on, follows the singing, and once the
        // line is all there breathes like a hand-held shot.
        let entry = expoOut(local / 0.7)
        let duration = max(1, shot.end - shot.start)
        let zoom =
            CGFloat(StageMotion.lerp(1.14, 1, entry))
            * (1 - 0.035 * CGFloat(StageMotion.clamp(local / duration)))
        let drift = CGFloat(1 - entry) * 40 * unit - CGFloat(StageMotion.clamp(local / duration)) * 18 * unit
        let focus = self.focus(built, at: t)
        let revealed = (built.words.map(\.piece.word.start).max() ?? shot.start) + 0.4
        let breath = CGFloat(StageMotion.clamp((t - revealed) / 1))
        let sway = CGPoint(
            x: (sin(frame.clock * 0.7) * 3 + sin(frame.clock * 1.31) * 1.5) * Double(unit * breath),
            y: (cos(frame.clock * 0.9) * 2.5 + sin(frame.clock * 0.43) * 1.2) * Double(unit * breath))

        var layer = context
        layer.opacity *= effect.opacity
        if effect.blur > 0.3 { layer.addFilter(.blur(radius: effect.blur * unit)) }
        layer.translateBy(x: frame.centre.x, y: frame.centre.y)
        layer.scaleBy(x: zoom * effect.scale, y: zoom * effect.scale)
        layer.rotate(
            by: .degrees(
                built.roll * (1 - entry) + built.roll * 0.25 + Double(breath) * sin(frame.clock * 0.5) * 0.3))
        layer.translateBy(
            x: built.pan.dx * drift - focus.x * built.follow + sway.x,
            y: built.pan.dy * drift - focus.y * built.follow + sway.y)

        guard effect.glitch > 0.01 else {
            drawContent(&layer, frame, built, local: local)
            return
        }
        // The glitch: the picture torn into bands slid sideways.
        var random = StageRandom(seed: UInt64(index) &* 7919 &+ UInt64(max(0, t * 30)))
        let bands = 7
        let height = frame.height * 1.6 / CGFloat(bands)
        for band in 0..<bands {
            let y = -frame.height * 0.8 + CGFloat(band) * height
            var slice = layer
            slice.clip(to: Path(CGRect(x: -frame.width, y: y, width: frame.width * 2, height: height)))
            slice.translateBy(x: CGFloat(random.signed() * 46 * effect.glitch) * unit, y: 0)
            if random.next() < 0.25 * effect.glitch { slice.opacity *= 0.4 }
            drawContent(&slice, frame, built, local: local)
        }
    }

    private func drawContent(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ built: Built, local: Double
    ) {
        let unit = frame.unit
        let palette = frame.palette
        let t = frame.time

        // Marks drifting at their own depths.
        for mark in built.marks {
            let p = CGPoint(
                x: mark.position.x + CGFloat(sin(frame.clock * 0.2 + Double(mark.position.y))) * 10 * unit
                    * mark.depth,
                y: mark.position.y - CGFloat(local) * 6 * unit * mark.depth)
            let s = mark.size
            let ink = GraphicsContext.Shading.color(palette.ink.color(mark.alpha))
            switch mark.kind {
            case 0:
                var cross = Path()
                cross.move(to: CGPoint(x: p.x - s, y: p.y))
                cross.addLine(to: CGPoint(x: p.x + s, y: p.y))
                cross.move(to: CGPoint(x: p.x, y: p.y - s))
                cross.addLine(to: CGPoint(x: p.x, y: p.y + s))
                context.stroke(cross, with: ink, lineWidth: 1)
            case 1:
                context.fill(
                    Path(
                        ellipseIn: CGRect(x: p.x - s * 0.3, y: p.y - s * 0.3, width: s * 0.6, height: s * 0.6)
                    ), with: ink)
            case 2:
                context.stroke(
                    Path(CGRect(x: p.x - s / 2, y: p.y - s / 2, width: s, height: s)), with: ink, lineWidth: 1
                )
            default:
                var slash = Path()
                slash.move(to: CGPoint(x: p.x - s, y: p.y + s))
                slash.addLine(to: CGPoint(x: p.x + s, y: p.y - s))
                context.stroke(slash, with: ink, lineWidth: 1)
            }
        }

        if built.framed { drawFrame(&context, frame, built, local: local) }
        if built.staff { drawStaff(&context, frame, built) }
        drawGuides(&context, frame, built)

        for word in built.words {
            let start = word.piece.word.start
            guard t >= start else { continue }
            let settle = word.role == .hero ? 0.55 : 0.42
            let p = expoOut((t - start) / settle)
            let alpha = 0.16 + 0.84 * p
            let scale = CGFloat(
                word.role == .hero && built.composition == .cross ? 0.52 + 0.48 * p : 0.86 + 0.14 * p)
            let point = CGPoint(
                x: word.centre.x + word.enter.dx * CGFloat(1 - p),
                y: word.centre.y + word.enter.dy * CGFloat(1 - p))
            let rotation = word.tilt + word.turn * (1 - p)
            let state = StageMotion.state(of: word.piece.word, at: t)
            let tone = state == .active ? 1 : (word.role == .support ? 0.72 : 0.88)
            let font = Self.font(word.role, word.size)
            let emphatic = word.role != .support

            if emphatic, p < 0.999 {
                // The impact: a red and a cyan copy split apart, closing as the word lands.
                let split = 5 * unit * CGFloat(1 - 0.8 * StageMotion.easeInOut(p))
                var additive = context
                additive.blendMode = .plusLighter
                for (offset, color) in [
                    (split, Color(.sRGB, red: 1, green: 0.2, blue: 0.25, opacity: 1)),
                    (-split, Color(.sRGB, red: 0.2, green: 0.9, blue: 1, opacity: 1)),
                ] {
                    StageText.draw(
                        &additive, word.piece.text, font: font, color: color,
                        at: CGPoint(x: point.x + offset, y: point.y - offset * 0.5),
                        scale: scale, rotation: rotation, opacity: alpha * 0.45 * (1 - p))
                }
            }
            if word.role == .accent {
                // Echoes split off either side as the accent lands, and die fast.
                let age = (t - start) / 0.7
                if age < 1 {
                    let envelope = age <= 0.2 ? age / 0.2 : pow(1 - (age - 0.2) / 0.8, 2)
                    let spread = CGFloat(1 - pow(1 - age, 3)) * 22 * unit
                    for sign in [-1.0, 1.0] {
                        StageText.draw(
                            &context, word.piece.text, font: font, color: palette.ink.color(),
                            at: CGPoint(
                                x: point.x + word.echo.dx * spread * CGFloat(sign),
                                y: point.y + word.echo.dy * spread * CGFloat(sign)),
                            scale: scale, rotation: rotation, opacity: 0.35 * envelope)
                    }
                }
            }
            StageText.draw(
                &context, word.piece.text, font: font, color: palette.ink.color(tone), at: point,
                scale: scale, rotation: rotation, opacity: alpha,
                glow: emphatic ? palette.ink.color(0.32 * (1 - 0.28 * p)) : nil,
                glowRadius: emphatic ? 14 * unit : 0)
        }
    }

    /// The open frame: four corners whose sides grow in and never meet, with a small diamond
    /// at each corner once they are drawn.
    private func drawFrame(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ built: Built, local: Double
    ) {
        let unit = frame.unit
        let rect = built.bounds.insetBy(dx: -40 * unit, dy: -34 * unit)
        let grow = CGFloat(expoOut((local - 0.1) / 0.6))
        guard grow > 0 else { return }
        let gap = 14 * unit
        let reach = min(rect.width, rect.height) * 0.34 * grow
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
        ]
        var lines = Path()
        for (k, corner) in corners.enumerated() {
            let next = corners[(k + 1) % 4]
            let length = hypot(next.x - corner.x, next.y - corner.y)
            guard length > 0 else { continue }
            let dx = (next.x - corner.x) / length
            let dy = (next.y - corner.y) / length
            lines.move(to: CGPoint(x: corner.x + dx * gap, y: corner.y + dy * gap))
            lines.addLine(to: CGPoint(x: corner.x + dx * (gap + reach), y: corner.y + dy * (gap + reach)))
            let previous = corners[(k + 3) % 4]
            let back = hypot(previous.x - corner.x, previous.y - corner.y)
            let bx = (previous.x - corner.x) / max(1, back)
            let by = (previous.y - corner.y) / max(1, back)
            lines.move(to: CGPoint(x: corner.x + bx * gap, y: corner.y + by * gap))
            lines.addLine(
                to: CGPoint(x: corner.x + bx * (gap + reach * 0.5), y: corner.y + by * (gap + reach * 0.5)))
        }
        context.stroke(lines, with: .color(frame.palette.ink.color(0.42)), lineWidth: 1)
        if grow > 0.9 {
            let d = 4 * unit
            for corner in corners {
                var diamond = Path()
                diamond.move(to: CGPoint(x: corner.x, y: corner.y - d))
                diamond.addLine(to: CGPoint(x: corner.x + d, y: corner.y))
                diamond.addLine(to: CGPoint(x: corner.x, y: corner.y + d))
                diamond.addLine(to: CGPoint(x: corner.x - d, y: corner.y))
                diamond.closeSubpath()
                context.fill(diamond, with: .color(frame.palette.ink.color(0.5 * Double((grow - 0.9) * 10))))
            }
        }
    }

    /// A staff under the words, a note on it for every word sung.
    private func drawStaff(_ context: inout GraphicsContext, _ frame: StageFrame, _ built: Built) {
        let unit = frame.unit
        let top = built.bounds.maxY + 46 * unit
        let span = max(built.bounds.width + 120 * unit, frame.width * 0.7)
        let left = built.bounds.midX - span / 2
        var lines = Path()
        for k in 0..<5 {
            let y = top + CGFloat(k) * 8 * unit
            lines.move(to: CGPoint(x: left, y: y))
            lines.addLine(to: CGPoint(x: left + span, y: y))
        }
        context.stroke(lines, with: .color(frame.palette.ink.color(0.16)), lineWidth: 1)
        for (index, word) in built.words.enumerated() {
            let age = frame.time - word.piece.word.start
            guard age >= 0 else { continue }
            let pop = StageMotion.easeOutBack(age / 0.25)
            let y = top + CGFloat(index * 5 % 9) * 4 * unit
            let head = CGRect(
                x: word.centre.x - 5 * unit, y: y - 3.5 * unit, width: 10 * unit, height: 7 * unit)
            var note = context
            note.opacity *= 0.55
            note.translateBy(x: head.midX, y: head.midY)
            note.rotate(by: .degrees(-20))
            note.scaleBy(x: CGFloat(pop), y: CGFloat(pop))
            note.fill(
                Path(ellipseIn: CGRect(x: -5 * unit, y: -3.5 * unit, width: 10 * unit, height: 7 * unit)),
                with: .color(frame.palette.ink.color()))
            var stem = Path()
            stem.move(to: CGPoint(x: head.maxX - 0.5, y: head.midY))
            stem.addLine(to: CGPoint(x: head.maxX - 0.5, y: head.midY - 26 * unit * CGFloat(min(1, pop))))
            context.stroke(stem, with: .color(frame.palette.ink.color(0.5)), lineWidth: 1)
        }
    }

    /// Lead-in strokes: just before an important word arrives, a curve draws itself to where
    /// it will land, a bright point at its tip; then it retracts.
    private func drawGuides(_ context: inout GraphicsContext, _ frame: StageFrame, _ built: Built) {
        let unit = frame.unit
        let t = frame.time
        for (index, word) in built.words.enumerated() where word.role != .support || index % 3 == 0 {
            let start = word.piece.word.start
            guard t > start - 0.45, t < start + 0.25 else { continue }
            let from = CGPoint(
                x: word.centre.x + word.enter.dx * 2.6 + word.enter.dy * 0.8,
                y: word.centre.y + word.enter.dy * 2.6 - word.enter.dx * 0.6 - 30 * unit)
            let control = CGPoint(
                x: (from.x + word.centre.x) / 2 + word.enter.dy * 0.9,
                y: (from.y + word.centre.y) / 2 - word.enter.dx * 0.5)
            var curve = Path()
            curve.move(to: from)
            curve.addQuadCurve(to: word.centre, control: control)
            let head = StageMotion.clamp(1 - (start - t) / 0.45)
            let tail = StageMotion.clamp((t - start) / 0.25)
            let shown = curve.trimmedPath(from: CGFloat(tail), to: CGFloat(head))
            context.stroke(
                shown, with: .color(frame.palette.ink.color(0.5)),
                style: StrokeStyle(lineWidth: 1, dash: [4 * unit, 3 * unit]))
            if tail < 1 {
                let tipT = Double(head)
                let a = 1 - tipT
                let tip = CGPoint(
                    x: a * a * Double(from.x) + 2 * a * tipT * Double(control.x) + tipT * tipT
                        * Double(word.centre.x),
                    y: a * a * Double(from.y) + 2 * a * tipT * Double(control.y) + tipT * tipT
                        * Double(word.centre.y))
                let r = (word.role == .hero ? 4.5 : 3) * unit
                context.fill(
                    Path(ellipseIn: CGRect(x: tip.x - r, y: tip.y - r, width: r * 2, height: r * 2)),
                    with: .color(.white.opacity(1 - Double(tail))))
            }
        }
    }

    /// Timecode, line count and rulers at the edges, like a cutting-room monitor.
    private func drawHUD(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let unit = frame.unit
        let ink = frame.palette.ink
        var ticks = Path()
        let step = 24 * unit
        var y = frame.height * 0.2
        var count = 0
        while y < frame.height * 0.8 {
            let long: CGFloat = count % 5 == 0 ? 12 : 6
            ticks.move(to: CGPoint(x: 18, y: y))
            ticks.addLine(to: CGPoint(x: 18 + long * unit, y: y))
            ticks.move(to: CGPoint(x: frame.width - 18, y: y))
            ticks.addLine(to: CGPoint(x: frame.width - 18 - long * unit, y: y))
            y += step
            count += 1
        }
        context.stroke(ticks, with: .color(ink.color(0.18)), lineWidth: 1)

        let time = max(0, frame.time)
        let code = String(format: "%02d:%02d.%02d", Int(time) / 60, Int(time) % 60, Int(time * 100) % 100)
        let total = frame.lyrics.lines.count
        let number = (frame.currentIndex ?? -1) + 1
        let font = Font.system(size: 11 * unit, weight: .medium).monospacedDigit()
        for (text, x, angle) in [
            (code, 44 * unit, -90.0),
            (String(format: "%02d / %02d", number, total), frame.width - 44 * unit, 90.0),
        ] {
            StageText.draw(
                &context, text, font: font, color: ink.color(0.32),
                at: CGPoint(x: x, y: frame.height / 2), rotation: angle)
        }
    }

    /// Where the camera looks: the word being sung, moving on from the one before it.
    private func focus(_ built: Built, at time: Double) -> CGPoint {
        var current = -1
        for (index, word) in built.words.enumerated() where word.piece.word.start <= time { current = index }
        guard current >= 0 else { return built.words.first?.centre ?? .zero }
        let to = built.words[current].centre
        guard current > 0 else { return to }
        let from = built.words[current - 1].centre
        let k = CGFloat(StageMotion.easeInOut((time - built.words[current].piece.word.start) / 0.35))
        return CGPoint(x: from.x + (to.x - from.x) * k, y: from.y + (to.y - from.y) * k)
    }

    private static func font(_ role: Role, _ size: CGFloat) -> Font {
        role == .support ? StageText.sans(size, .medium) : StageText.serif(size, .heavy)
    }

    // MARK: building

    private func prepare(_ frame: StageFrame) {
        guard frame.sheetID != programKey else { return }
        programKey = frame.sheetID
        program = StageProgram(frame.lyrics, pairing: true)
        var random = StageRandom(seed: StageRandom.hash(frame.sheetID + "sonnet"))
        var previous = Composition.allCases[Int(random.next() * 5) % 5]
        plans = program.shots.map { shot in
            let size = shot.lines.reduce(0) { $0 + frame.lyrics.lines[$1].words.count }
            var composition = Composition.allCases[(previous.rawValue + 1 + Int(random.next() * 4)) % 5]
            if size <= 3 {
                composition = random.next() < 0.6 ? .cross : .ribbon
            } else if size >= 14 {
                composition = random.next() < 0.6 ? .poster : .tableau
            }
            previous = composition
            return Plan(
                composition: composition,
                cut: Cut.allCases[Int(random.next() * 3) % 3],
                framed: random.next() < 0.3,
                staff: (composition == .ribbon || composition == .tableau) && random.next() < 0.5)
        }
    }

    private func build(_ context: GraphicsContext, _ frame: StageFrame, _ index: Int) -> Built {
        let shot = program.shots[index]
        let plan = plans[index]
        let unit = frame.unit
        var random = StageRandom(seed: StageRandom.hash("\(frame.sheetID)|sonnet|\(index)"))
        let pieces = shot.lines.flatMap { StageText.pieces(of: frame.lyrics.lines[$0], splitCJK: false) }
        guard !pieces.isEmpty else {
            return Built(
                words: [], bounds: .zero, composition: plan.composition, framed: false, staff: false,
                pan: .zero, roll: 0, marks: [])
        }

        // Roles: the word held longest is the hero; the next longest, apart from it and each
        // other, become accents when the line is long enough to need them.
        func weight(_ piece: StagePiece) -> Double {
            let letters = piece.text.filter { $0.isLetter || $0.isNumber }.count
            guard letters > 0 else { return -1 }
            return (piece.word.end - piece.word.start) * (1 + 0.15 * Double(min(4, letters)))
        }
        let ranked = pieces.indices.sorted { weight(pieces[$0]) > weight(pieces[$1]) }
        let hero = ranked.first ?? 0
        var accents: [Int] = []
        let accentCount = pieces.count >= 12 ? 2 : (pieces.count >= 6 ? 1 : 0)
        for candidate in ranked.dropFirst() where accents.count < accentCount {
            if abs(candidate - hero) >= 2, accents.allSatisfy({ abs($0 - candidate) >= 2 }),
                weight(pieces[candidate]) > 0
            {
                accents.append(candidate)
            }
        }
        let roles: [Role] = pieces.indices.map {
            $0 == hero ? .hero : (accents.contains($0) ? .accent : .support)
        }

        // Sizes, from widths measured once at 100 points.
        let safe = CGSize(width: frame.width * 0.84, height: frame.height * 0.6)
        let base = 30 * unit
        let measured = pieces.indices.map {
            StageText.width(context, pieces[$0].text, Self.font(roles[$0], 100)) / 100
        }
        var heroSize = base * 3.6
        heroSize = min(heroSize, safe.width * 0.8 / max(0.3, measured[hero]), safe.height * 0.42 / 1.12)
        var sizes = roles.map { role -> CGFloat in
            switch role {
            case .hero: return heroSize
            case .accent: return base * 1.9
            case .support: return base
            }
        }
        var widths = pieces.indices.map { measured[$0] * sizes[$0] }
        var centres = Self.arrange(
            plan.composition, sizes: sizes, widths: widths, hero: hero, base: base, limit: safe.width)

        // Fit: everything shrinks together, so the hierarchy survives. A ribbon may run long;
        // the camera follows it.
        var bounds = Self.bounds(centres, sizes, widths)
        let allowance =
            plan.composition == .ribbon
            ? CGSize(width: safe.width * 2.4, height: safe.height) : safe
        let fit = min(1, allowance.width / max(1, bounds.width), allowance.height / max(1, bounds.height))
        if fit < 1 {
            let scale = max(0.35, fit)
            sizes = sizes.map { $0 * scale }
            widths = widths.map { $0 * scale }
            centres = centres.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
            bounds = Self.bounds(centres, sizes, widths)
        }
        let middle = CGPoint(x: bounds.midX, y: bounds.midY)
        centres = centres.map { CGPoint(x: $0.x - middle.x, y: $0.y - middle.y) }
        bounds = bounds.offsetBy(dx: -middle.x, dy: -middle.y)

        let words: [Word] = pieces.indices.map { i in
            let role = roles[i]
            let c = centres[i]
            var enter = CGVector.zero
            switch plan.composition {
            case .ribbon:
                enter =
                    role == .hero
                    ? CGVector(dx: 0, dy: 30 * unit) : CGVector(dx: (i < hero ? -70 : 70) * unit, dy: 0)
            case .tableau:
                enter = CGVector(dx: 0, dy: (i < hero ? -44 : 44) * unit)
            case .poster:
                enter = CGVector(dx: -36 * unit, dy: 24 * unit)
            case .cross:
                if role == .hero {
                    enter = .zero
                } else if abs(c.x) > abs(c.y) {
                    enter = CGVector(dx: (c.x < 0 ? -60 : 60) * unit, dy: 0)
                } else {
                    enter = CGVector(dx: 0, dy: (c.y < 0 ? -60 : 60) * unit)
                }
            case .orbit:
                let length = max(1, hypot(c.x, c.y))
                enter =
                    role == .hero
                    ? .zero : CGVector(dx: c.x / length * 50 * unit, dy: c.y / length * 50 * unit)
            }
            let tilt: Double
            switch plan.composition {
            case .orbit: tilt = role == .hero ? 0 : random.signed() * 7
            case .poster: tilt = role == .accent ? random.signed() * 3 : 0
            default: tilt = 0
            }
            let lean = random.signed() * 0.3
            return Word(
                piece: pieces[i], role: role, size: sizes[i], width: widths[i], centre: c,
                enter: enter, turn: random.signed() * (role == .hero ? 4 : 9), tilt: tilt,
                echo: CGVector(dx: lean, dy: 1))
        }

        let marks = (0..<24).map { _ in
            Mark(
                position: CGPoint(
                    x: CGFloat(random.signed()) * frame.width * 0.7,
                    y: CGFloat(random.signed()) * frame.height * 0.6),
                kind: Int(random.next() * 4) % 4, size: CGFloat(4 + random.next() * 6) * unit,
                alpha: 0.12 + random.next() * 0.22, depth: CGFloat(0.3 + random.next() * 0.3))
        }
        let angle = random.next() * 2 * Double.pi
        return Built(
            words: words, bounds: bounds, composition: plan.composition,
            framed: plan.framed, staff: plan.staff,
            pan: CGVector(dx: cos(angle), dy: sin(angle) * 0.6), roll: random.signed() * 1.6,
            marks: marks)
    }

    private static func bounds(_ centres: [CGPoint], _ sizes: [CGFloat], _ widths: [CGFloat]) -> CGRect {
        var rect = CGRect.null
        for i in centres.indices {
            let h = sizes[i] * 1.12
            rect = rect.union(
                CGRect(x: centres[i].x - widths[i] / 2, y: centres[i].y - h / 2, width: widths[i], height: h))
        }
        return rect.isNull ? .zero : rect
    }

    /// Where each word's centre goes for a composition, before fitting. All five keep the
    /// reading order: the eye never has to go back.
    private static func arrange(
        _ composition: Composition, sizes: [CGFloat], widths: [CGFloat], hero: Int, base: CGFloat,
        limit: CGFloat
    ) -> [CGPoint] {
        let n = sizes.count
        let gap = min(28, max(10, base * 0.35))
        var centres = [CGPoint](repeating: .zero, count: n)
        func height(_ i: Int) -> CGFloat { sizes[i] * 1.12 }

        /// Words laid in rows no wider than `width`, each row centred or left-aligned, the rows
        /// stacked from `top`; returns the bottom.
        func rows(_ indices: [Int], width: CGFloat, top: CGFloat, centred: Bool) -> CGFloat {
            var y = top
            var row: [Int] = []
            var rowWidth: CGFloat = 0
            func flush() {
                guard !row.isEmpty else { return }
                let rowHeight = row.map(height).max() ?? 0
                var x = centred ? -rowWidth / 2 : -width / 2
                for i in row {
                    centres[i] = CGPoint(x: x + widths[i] / 2, y: y + rowHeight - height(i) / 2)
                    x += widths[i] + gap
                }
                y += rowHeight + gap * 0.5
                row = []
                rowWidth = 0
            }
            for i in indices {
                let add = (row.isEmpty ? 0 : gap) + widths[i]
                if !row.isEmpty, rowWidth + add > width { flush() }
                rowWidth += row.isEmpty ? widths[i] : gap + widths[i]
                row.append(i)
            }
            flush()
            return y
        }

        switch composition {
        case .ribbon:
            var x: CGFloat = 0
            for i in 0..<n {
                let lift: CGFloat = i == hero ? 0 : (i % 2 == 0 ? -1 : 1) * sizes[i] * 0.12
                centres[i] = CGPoint(x: x + widths[i] / 2, y: lift)
                x += widths[i] + gap
            }
        case .tableau:
            var y = rows(Array(0..<hero), width: limit * 0.55, top: 0, centred: true)
            y = rows([hero], width: limit, top: y, centred: true)
            _ = rows(Array((hero + 1)..<n), width: limit * 0.55, top: y, centred: true)
        case .poster:
            _ = rows(Array(0..<n), width: limit * 0.92, top: 0, centred: false)
        case .cross:
            let before = Array(0..<hero)
            let after = Array((hero + 1)..<n)
            let topCount = (before.count + 1) / 2
            let rightCount = (after.count + 1) / 2
            let heroHalf = CGSize(width: widths[hero] / 2, height: height(hero) / 2)
            // Top column, reading down to the hero.
            var y = -heroHalf.height - gap
            for i in before.prefix(topCount).reversed() {
                centres[i] = CGPoint(x: 0, y: y - height(i) / 2)
                y -= height(i) + gap * 0.4
            }
            // Left row, ending at the hero.
            var x = -heroHalf.width - gap
            for i in before.dropFirst(topCount).reversed() {
                centres[i] = CGPoint(x: x - widths[i] / 2, y: 0)
                x -= widths[i] + gap
            }
            x = heroHalf.width + gap
            for i in after.prefix(rightCount) {
                centres[i] = CGPoint(x: x + widths[i] / 2, y: 0)
                x += widths[i] + gap
            }
            y = heroHalf.height + gap
            for i in after.dropFirst(rightCount) {
                centres[i] = CGPoint(x: 0, y: y + height(i) / 2)
                y += height(i) + gap * 0.4
            }
        case .orbit:
            // Clockwise from the upper left, each word moved on until it clears the others.
            var placed = [
                CGRect(
                    x: -widths[hero] / 2 - gap, y: -height(hero) / 2 - gap, width: widths[hero] + gap * 2,
                    height: height(hero) + gap * 2)
            ]
            var angle = -150.0 * Double.pi / 180
            var rx = Double(widths[hero] / 2 + base * 1.6)
            var ry = Double(height(hero) / 2 + base * 1.3)
            for i in 0..<n where i != hero {
                var tries = 0
                while true {
                    let c = CGPoint(x: CGFloat(cos(angle) * rx), y: CGFloat(sin(angle) * ry))
                    let rect = CGRect(
                        x: c.x - widths[i] / 2, y: c.y - height(i) / 2, width: widths[i], height: height(i))
                    if !placed.contains(where: { $0.intersects(rect.insetBy(dx: -gap * 0.3, dy: -gap * 0.3)) }
                    ) || tries > 120 {
                        centres[i] = c
                        placed.append(rect)
                        angle += 0.14
                        break
                    }
                    angle += 0.14
                    tries += 1
                    if tries % 45 == 0 {
                        rx *= 1.22
                        ry *= 1.22
                    }
                }
            }
        }
        return centres
    }
}

// MARK: - 凝彩 (tempera)

/// A screentone page. Each paragraph picks a composition of big flat masses — a slash, four
/// panels, a giant disc's shoulder, dropped slabs, strata, wedges, a wall, a waterline — in
/// solid colour, hatching and printed dots; each line re-deals it, the masses sliding in
/// along the page's flow. The words are lettered in ragged rows, one of them big, and where
/// they cross a light mass they print in the paper's colour instead. A slab wipes across
/// between paragraphs; crop marks, guide lines and the odd burst of speed lines dress it.
final class TemperaStage: StageRenderer {
    var drawsScenery: Bool { false }
    /// The translation is lettered under the words, where it flips colour with them.
    var showsSubtitle: Bool { false }

    private enum Kind: Int, CaseIterable { case slash, panels, disc, slabs, strata, wedges, wall, waterline }

    private enum Fill {
        case solid(StageRGB)
        case hatch(StageRGB, angle: Double, spacing: CGFloat)
        case dots(StageRGB, level: Int)
    }

    private struct Block {
        let path: Path
        let fill: Fill
        /// Light enough that type crossing it prints in the paper's colour.
        let inverts: Bool
        /// Where it slides in from, and how late in the stagger.
        let from: CGVector
        let delay: Double
    }

    private struct Letter {
        let piece: StagePiece
        let size: CGFloat
        let hero: Bool
        /// Leading end of its baseline.
        let point: CGPoint
        let rotation: Double
    }

    private struct Built {
        let kind: Kind
        let blocks: [Block]
        let letters: [Letter]
        let region: CGRect
        let speedLines: Bool
        let watermark: String
        let translation: (text: String, point: CGPoint, size: CGFloat, start: Double)?
    }

    private struct Colors {
        let paper: StageRGB
        let ink: StageRGB
        let tones: [StageRGB]
        let blockA: StageRGB
        let blockB: StageRGB
    }

    private var programKey = "\u{0}"
    private var program = StageProgram(
        Lyrics(lines: [], source: .placeholder, wordTimed: false), pairing: false)
    /// Per paragraph: the composition and the direction the page flows.
    private var paragraphs: [(kind: Kind, flow: CGVector)] = []
    private let cache = StageLayoutCache<Built>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        prepare(frame)
        let colors = Self.colors(frame.palette)
        let full = CGRect(origin: .zero, size: frame.size)
        context.fill(Path(full), with: .color(colors.paper.color()))
        drawGuides(&context, frame, colors)

        let t = frame.time
        if let current = program.index(at: t + 0.4) {
            let shot = program.shots[current]
            let flow = paragraphs[shot.paragraph].flow
            let wiping = shot.opensParagraph && current > 0 && t > shot.start - 0.4 && t < shot.start + 0.4
            if wiping {
                // A slab sweeps the page; the paragraphs swap under it.
                if t < shot.start {
                    drawShot(&context, frame, current - 1, colors, leaving: nil)
                } else {
                    drawShot(&context, frame, current, colors, leaving: nil)
                }
                drawWipe(&context, frame, colors, flow: flow, progress: (t - (shot.start - 0.4)) / 0.8)
            } else if t >= shot.start || current == 0 {
                // Within a paragraph the outgoing masses slide on as the new ones arrive.
                if current > 0, !shot.opensParagraph, t < shot.start + 0.35 {
                    drawShot(&context, frame, current - 1, colors, leaving: t - shot.start)
                }
                // The page stays up through a pause until the next paragraph's slab takes it;
                // only the song's last page leaves by itself.
                let last = current + 1 == program.shots.count
                if !last || t < shot.end + 0.4 {
                    drawShot(
                        &context, frame, current, colors, leaving: last && t > shot.end ? t - shot.end : nil)
                }
            } else if current > 0 {
                drawShot(&context, frame, current - 1, colors, leaving: nil)
            }
        }
        if frame.inInterlude { StageText.drawInterlude(&context, frame) }
        drawCornerMarks(&context, frame, colors)
    }

    // MARK: drawing

    /// One shot. `leaving` is how long it has been on its way out, nil while it stays.
    private func drawShot(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int, _ colors: Colors,
        leaving: Double?
    ) {
        guard program.shots.indices.contains(index) else { return }
        let built = cache.value(index, frame) { build(context, frame, index, colors) }
        let shot = program.shots[index]
        let flow = paragraphs[shot.paragraph].flow
        let unit = frame.unit
        let t = frame.time
        let local = t - shot.start
        let duration = max(0.6, shot.end - shot.start)
        let out = leaving.map { StageMotion.clamp($0 / 0.35) } ?? 0
        guard out < 1 else { return }

        // The camera eases back and drifts along the flow; the page breathes once the line
        // is all there.
        let progress = StageMotion.clamp(local / duration)
        let zoom = 1.04 - 0.04 * CGFloat(StageMotion.easeOut(progress))
        let lastLetter = built.letters.map(\.piece.word.start).max() ?? shot.start
        let breath = CGFloat(StageMotion.clamp((t - lastLetter - 0.4) / 1))
        let drift = CGPoint(
            x: flow.dx * 24 * unit * CGFloat(1 - progress) + CGFloat(sin(frame.clock * 0.6)) * 2.5 * unit
                * breath,
            y: flow.dy * 24 * unit * CGFloat(1 - progress) + CGFloat(cos(frame.clock * 0.8)) * 2 * unit
                * breath)

        var layer = context
        layer.translateBy(x: frame.centre.x + drift.x, y: frame.centre.y + drift.y)
        layer.scaleBy(x: zoom, y: zoom)
        layer.translateBy(x: -frame.centre.x, y: -frame.centre.y)

        // The watermark: the line's big word, huge and faint, slow behind everything.
        if !built.watermark.isEmpty {
            StageText.draw(
                &layer, built.watermark, font: StageText.sans(frame.height * 0.42, .black),
                color: colors.ink.color(0.035 * (1 - out)),
                at: CGPoint(x: frame.centre.x - drift.x * 0.5, y: frame.centre.y - drift.y * 0.5))
        }

        // The masses: in with a stagger, on along the flow when leaving.
        let enter = min(0.6, max(0.25, 0.3 * duration))
        // The light masses, and for a hatched one its bars: where type prints in paper colour.
        var light: [(path: Path, bars: Path?)] = []
        for block in built.blocks {
            let p = StageMotion.easeOut((local - block.delay * 0.18) / enter)
            let exit = CGFloat(StageMotion.easeIn(out))
            let dx = block.from.dx * CGFloat(1 - p) + flow.dx * 260 * unit * exit
            let dy = block.from.dy * CGFloat(1 - p) + flow.dy * 260 * unit * exit
            guard p > 0 else { continue }
            let path = block.path.offsetBy(dx: dx, dy: dy)
            var mass = layer
            mass.opacity *= min(1, p * 3) * (1 - out)
            Self.paint(&mass, path, block.fill, unit: unit)
            guard block.inverts else { continue }
            if case .hatch(_, let angle, let spacing) = block.fill {
                light.append((path, Self.bars(path.boundingRect, angle: angle, spacing: spacing, unit: unit)))
            } else {
                light.append((path, nil))
            }
        }

        if built.speedLines { drawSpeedLines(&layer, frame, colors, built.region, alpha: 1 - out) }

        // The words in ink, then again in the paper's colour wherever a light mass lies under
        // them, so a word crossing a mass or a hatch flips colour mid-stroke.
        let shown = 1 - StageMotion.easeIn(min(1, out * 1.6))
        var ink = layer
        ink.opacity *= shown
        drawLetters(&ink, frame, built, color: colors.ink, flow: flow)
        for region in light {
            var paper = layer
            paper.opacity *= shown
            paper.clip(to: region.path)
            if let bars = region.bars { paper.clip(to: bars) }
            drawLetters(&paper, frame, built, color: colors.paper, flow: flow)
        }
    }

    private func drawLetters(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ built: Built, color: StageRGB, flow: CGVector
    ) {
        let t = frame.time
        let unit = frame.unit
        for letter in built.letters {
            let start = letter.piece.word.start
            guard t >= start else { continue }
            let reveal = StageMotion.clamp((t - start) / 0.25)
            let p = StageMotion.easeOut((t - start) / 0.5)
            let travel = CGFloat(1 - p) * 90 * unit
            let font = StageText.sans(letter.size, letter.hero ? .black : .bold)
            // A motion echo trailing the letter in.
            if p < 0.999 {
                for (step, alpha) in [(1.25, 0.25), (1.5, 0.12)] {
                    StageText.draw(
                        &context, letter.piece.text, font: font, color: color.color(),
                        at: CGPoint(
                            x: letter.point.x - flow.dx * travel * CGFloat(step),
                            y: letter.point.y - flow.dy * travel * CGFloat(step)),
                        anchor: .leading, rotation: letter.rotation, opacity: alpha * (1 - p))
                }
            }
            StageText.draw(
                &context, letter.piece.text, font: font, color: color.color(),
                at: CGPoint(x: letter.point.x - flow.dx * travel, y: letter.point.y - flow.dy * travel),
                anchor: .leading, rotation: letter.rotation, opacity: reveal)
        }
        if let translation = built.translation {
            let appear = StageMotion.easeOut((t - translation.start) / 0.4)
            if appear > 0 {
                StageText.draw(
                    &context, translation.text, font: StageText.sans(translation.size, .semibold),
                    color: color.color(), at: translation.point, anchor: .leading, opacity: appear)
            }
        }
    }

    private static func paint(_ context: inout GraphicsContext, _ path: Path, _ fill: Fill, unit: CGFloat) {
        switch fill {
        case .solid(let color):
            context.fill(path, with: .color(color.color()))
        case .hatch(let color, let angle, let spacing):
            let bounds = path.boundingRect
            guard bounds.width > 0, bounds.height > 0 else { return }
            var layer = context
            layer.clip(to: path)
            layer.fill(bars(bounds, angle: angle, spacing: spacing, unit: unit), with: .color(color.color()))
        case .dots(let color, let level):
            var layer = context
            layer.clip(to: path)
            layer.addFilter(.colorMultiply(color.color()))
            layer.fill(
                path,
                with: .tiledImage(
                    Image(nsImage: StageScreen.tiles[min(3, max(0, level))]), scale: max(1, unit)))
        }
    }

    /// Hatching as filled bars across `bounds` rather than stroked lines, so type can be
    /// clipped to them as well as painted with them.
    private static func bars(_ bounds: CGRect, angle: Double, spacing: CGFloat, unit: CGFloat) -> Path {
        let reach = hypot(bounds.width, bounds.height) / 2 + 4
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        let dx = CGFloat(cos(angle))
        let dy = CGFloat(sin(angle))
        let half = max(0.5, 0.6 * unit)
        var bars = Path()
        var offset = -reach
        while offset <= reach {
            let a = CGPoint(x: centre.x - dy * offset - dx * reach, y: centre.y + dx * offset - dy * reach)
            let b = CGPoint(x: centre.x - dy * offset + dx * reach, y: centre.y + dx * offset + dy * reach)
            bars.move(to: CGPoint(x: a.x + dy * half, y: a.y - dx * half))
            bars.addLine(to: CGPoint(x: b.x + dy * half, y: b.y - dx * half))
            bars.addLine(to: CGPoint(x: b.x - dy * half, y: b.y + dx * half))
            bars.addLine(to: CGPoint(x: a.x - dy * half, y: a.y + dx * half))
            bars.closeSubpath()
            offset += max(3, spacing * unit)
        }
        return bars
    }

    /// Manga speed lines, closing in on the words.
    private func drawSpeedLines(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ colors: Colors, _ region: CGRect,
        alpha: Double
    ) {
        let centre = CGPoint(x: region.midX, y: region.midY)
        let inner = max(region.width, region.height) * 0.62
        let outer = hypot(frame.width, frame.height)
        var random = StageRandom(seed: StageRandom.hash("\(Int(region.minX))|\(Int(region.minY))"))
        var wedges = Path()
        let turn = frame.clock * 0.02
        for _ in 0..<90 {
            let a = random.next() * 2 * Double.pi + turn
            let width = 0.004 + random.next() * 0.01
            let start = inner * CGFloat(1 + random.next() * 0.35)
            let p0 = CGPoint(x: centre.x + CGFloat(cos(a)) * start, y: centre.y + CGFloat(sin(a)) * start)
            let p1 = CGPoint(
                x: centre.x + CGFloat(cos(a - width)) * outer, y: centre.y + CGFloat(sin(a - width)) * outer)
            let p2 = CGPoint(
                x: centre.x + CGFloat(cos(a + width)) * outer, y: centre.y + CGFloat(sin(a + width)) * outer)
            wedges.move(to: p0)
            wedges.addLine(to: p1)
            wedges.addLine(to: p2)
            wedges.closeSubpath()
        }
        context.fill(wedges, with: .color(colors.ink.color(0.16 * alpha)))
    }

    /// The paragraph change: a slab wider than the page crosses it along the flow, covering
    /// everything at the moment the paragraphs swap.
    private func drawWipe(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ colors: Colors, flow: CGVector,
        progress: Double
    ) {
        let q = StageMotion.clamp(progress)
        let diagonal = hypot(frame.width, frame.height)
        let travel = CGFloat(StageMotion.easeInOut(q) * 2 - 1) * diagonal * 1.25
        var layer = context
        layer.translateBy(x: frame.centre.x + flow.dx * travel, y: frame.centre.y + flow.dy * travel)
        layer.rotate(by: .radians(atan2(Double(flow.dy), Double(flow.dx))))
        let slab = CGRect(x: -diagonal * 0.65, y: -diagonal, width: diagonal * 1.3, height: diagonal * 2)
        layer.fill(Path(slab), with: .color(colors.blockA.color()))
        let edge = CGRect(x: slab.maxX, y: slab.minY, width: 70 * frame.unit, height: slab.height)
        Self.paint(
            &layer, Path(edge), .hatch(colors.blockA, angle: Double.pi / 2, spacing: 6), unit: frame.unit)
        let trail = CGRect(
            x: slab.minX - 50 * frame.unit, y: slab.minY, width: 50 * frame.unit, height: slab.height)
        Self.paint(&layer, Path(trail), .dots(colors.blockA, level: 2), unit: frame.unit)
    }

    private func drawGuides(_ context: inout GraphicsContext, _ frame: StageFrame, _ colors: Colors) {
        var lines = Path()
        for y in [0.24, 0.79] {
            let y0 = frame.height * CGFloat(y)
            lines.move(to: CGPoint(x: -20, y: y0 + frame.width * 0.035))
            lines.addLine(to: CGPoint(x: frame.width + 20, y: y0 - frame.width * 0.035))
        }
        context.stroke(lines, with: .color(colors.ink.color(0.1)), lineWidth: 1)
    }

    /// Crop marks in the corners, as on a printer's proof.
    private func drawCornerMarks(_ context: inout GraphicsContext, _ frame: StageFrame, _ colors: Colors) {
        let unit = frame.unit
        let inset = 40 * unit
        let arm = 16 * unit
        var marks = Path()
        for (x, y, sx, sy) in [
            (inset, inset, 1.0, 1.0), (frame.width - inset, inset, -1.0, 1.0),
            (inset, frame.height - inset, 1.0, -1.0), (frame.width - inset, frame.height - inset, -1.0, -1.0),
        ] {
            marks.move(to: CGPoint(x: x, y: y + arm * CGFloat(sy)))
            marks.addLine(to: CGPoint(x: x, y: y))
            marks.addLine(to: CGPoint(x: x + arm * CGFloat(sx), y: y))
            let c = CGPoint(x: x + arm * 1.6 * CGFloat(sx), y: y + arm * 1.6 * CGFloat(sy))
            let r = 5 * unit
            marks.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            marks.move(to: CGPoint(x: c.x - r * 1.6, y: c.y))
            marks.addLine(to: CGPoint(x: c.x + r * 1.6, y: c.y))
            marks.move(to: CGPoint(x: c.x, y: c.y - r * 1.6))
            marks.addLine(to: CGPoint(x: c.x, y: c.y + r * 1.6))
        }
        context.stroke(marks, with: .color(colors.ink.color(0.3)), lineWidth: 1)
    }

    // MARK: building

    /// Paper and ink from the sleeve: the paper is its deep tone, the ink its near-white, and
    /// between them a ladder of four tones for the dots and hatching.
    private static func colors(_ palette: StagePalette) -> Colors {
        let paper = StageRGB.mix(palette.deep, palette.ground, 0.5)
        let ink = palette.ink
        return Colors(
            paper: paper, ink: ink,
            tones: [0.12, 0.3, 0.52, 0.72].map { StageRGB.mix(paper, ink, $0) },
            blockA: StageRGB.mix(paper, palette.accent, 0.82),
            blockB: StageRGB.mix(paper, palette.subtitle, 0.7))
    }

    private func prepare(_ frame: StageFrame) {
        guard frame.sheetID != programKey else { return }
        programKey = frame.sheetID
        program = StageProgram(frame.lyrics, pairing: false)
        var random = StageRandom(seed: StageRandom.hash(frame.sheetID + "tempera"))
        let flows = [
            CGVector(dx: 0, dy: 1), CGVector(dx: 0.6, dy: 0.8), CGVector(dx: -0.6, dy: 0.8),
            CGVector(dx: 1, dy: 0), CGVector(dx: -1, dy: 0.15),
        ]
        var previous = -1
        let count = (program.shots.last?.paragraph ?? -1) + 1
        paragraphs = (0..<count).map { _ in
            var kind = Int(random.next() * Double(Kind.allCases.count)) % Kind.allCases.count
            if kind == previous { kind = (kind + 1) % Kind.allCases.count }
            previous = kind
            return (
                kind: Kind(rawValue: kind) ?? .slash,
                flow: flows[Int(random.next() * Double(flows.count)) % flows.count]
            )
        }
    }

    private func build(
        _ context: GraphicsContext, _ frame: StageFrame, _ index: Int, _ colors: Colors
    ) -> Built {
        let shot = program.shots[index]
        let kind = paragraphs[shot.paragraph].kind
        let flow = paragraphs[shot.paragraph].flow
        let unit = frame.unit
        var random = StageRandom(seed: StageRandom.hash("\(frame.sheetID)|tempera|\(index)"))
        // Each line deals the paragraph's composition again, mirrored every other line.
        let mirrored = index % 2 == 1
        let w = Double(frame.width)
        let h = Double(frame.height)
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: (mirrored ? 1 - x : x) * w, y: y * h)
        }
        func polygon(_ points: [(Double, Double)]) -> Path {
            var path = Path()
            for (k, p) in points.enumerated() {
                if k == 0 { path.move(to: point(p.0, p.1)) } else { path.addLine(to: point(p.0, p.1)) }
            }
            path.closeSubpath()
            return path
        }
        func band(centre: (Double, Double), angle: Double, length: Double, thickness: Double) -> Path {
            let c = point(centre.0, centre.1)
            let a = mirrored ? Double.pi - angle : angle
            let ux = CGFloat(cos(a))
            let uy = CGFloat(sin(a))
            let half = CGFloat(length * w / 2)
            let side = CGFloat(thickness * h / 2)
            var path = Path()
            path.move(to: CGPoint(x: c.x - ux * half - uy * side, y: c.y - uy * half + ux * side))
            path.addLine(to: CGPoint(x: c.x + ux * half - uy * side, y: c.y + uy * half + ux * side))
            path.addLine(to: CGPoint(x: c.x + ux * half + uy * side, y: c.y + uy * half - ux * side))
            path.addLine(to: CGPoint(x: c.x - ux * half + uy * side, y: c.y - uy * half - ux * side))
            path.closeSubpath()
            return path
        }
        let upstream = CGVector(dx: -flow.dx * 260 * unit, dy: -flow.dy * 260 * unit)
        func from(_ x: Double, _ y: Double) -> CGVector {
            CGVector(dx: CGFloat(mirrored ? -x : x) * 240 * unit, dy: CGFloat(y) * 240 * unit)
        }
        let jitter = random.signed() * 0.04
        var blocks: [Block] = []
        var region: (Double, Double, Double, Double)
        switch kind {
        case .slash:
            blocks.append(
                Block(
                    path: band(centre: (0.5, 0.5), angle: 0.35 + jitter, length: 2.2, thickness: 0.6),
                    fill: .hatch(colors.tones[1], angle: -1.2, spacing: 9), inverts: false, from: upstream,
                    delay: 0))
            blocks.append(
                Block(
                    path: band(centre: (0.5, 0.52 + jitter), angle: -0.28, length: 2.2, thickness: 0.34),
                    fill: .solid(colors.blockA), inverts: true, from: upstream, delay: 1))
            region = (0.14, 0.3, 0.72, 0.4)
        case .panels:
            let cx = 0.56 + jitter
            let cy = 0.5
            blocks.append(
                Block(
                    path: polygon([(0, 0), (cx, 0), (cx, cy), (0, cy)]),
                    fill: .dots(colors.tones[2], level: 1), inverts: false, from: from(-1, -1), delay: 0))
            blocks.append(
                Block(
                    path: polygon([(cx, 0), (1, 0), (1, cy), (cx, cy)]), fill: .solid(colors.blockB),
                    inverts: true, from: from(1, -1), delay: 1))
            blocks.append(
                Block(
                    path: polygon([(0, cy), (cx, cy), (cx, 1), (0, 1)]), fill: .solid(colors.blockA),
                    inverts: true, from: from(-1, 1), delay: 2))
            blocks.append(
                Block(
                    path: polygon([(cx, cy), (1, cy), (1, 1), (cx, 1)]),
                    fill: .hatch(colors.tones[2], angle: 0.785, spacing: 8), inverts: true, from: from(1, 1),
                    delay: 3))
            region = (0.18, 0.32, 0.64, 0.36)
        case .disc:
            let c = point(1.02, 1.06 + jitter)
            let outer = CGFloat(0.8 * h)
            let inner = CGFloat(0.6 * h)
            blocks.append(
                Block(
                    path: Path(
                        ellipseIn: CGRect(x: c.x - outer, y: c.y - outer, width: outer * 2, height: outer * 2)
                    ),
                    fill: .dots(colors.tones[2], level: 2), inverts: false, from: from(1, 1), delay: 0))
            blocks.append(
                Block(
                    path: Path(
                        ellipseIn: CGRect(x: c.x - inner, y: c.y - inner, width: inner * 2, height: inner * 2)
                    ),
                    fill: .solid(colors.blockA), inverts: true, from: from(1, 1), delay: 1))
            region = mirrored ? (0.34, 0.26, 0.52, 0.42) : (0.14, 0.26, 0.52, 0.42)
        case .slabs:
            blocks.append(
                Block(
                    path: band(centre: (0.42, 0.5), angle: -0.12, length: 0.64, thickness: 0.32),
                    fill: .solid(colors.blockA), inverts: true, from: CGVector(dx: 0, dy: -220 * unit),
                    delay: 0))
            blocks.append(
                Block(
                    path: band(centre: (0.62, 0.4 + jitter), angle: 0.09, length: 0.52, thickness: 0.26),
                    fill: .hatch(colors.tones[1], angle: 0.5, spacing: 8), inverts: false,
                    from: CGVector(dx: 0, dy: -220 * unit), delay: 1))
            blocks.append(
                Block(
                    path: band(centre: (0.5, 0.64), angle: -0.03, length: 0.56, thickness: 0.2),
                    fill: .solid(colors.blockB), inverts: true, from: CGVector(dx: 0, dy: -220 * unit),
                    delay: 2))
            region = (0.16, 0.3, 0.68, 0.4)
        case .strata:
            let top = 0.56 + jitter
            blocks.append(
                Block(
                    path: polygon([(0, top), (1, top), (1, top + 0.08), (0, top + 0.08)]),
                    fill: .dots(colors.tones[0], level: 0), inverts: false,
                    from: CGVector(dx: 0, dy: 160 * unit), delay: 0))
            blocks.append(
                Block(
                    path: polygon([(0, top + 0.08), (1, top + 0.08), (1, top + 0.18), (0, top + 0.18)]),
                    fill: .hatch(colors.tones[2], angle: 0, spacing: 9), inverts: true,
                    from: CGVector(dx: 0, dy: 160 * unit), delay: 1))
            blocks.append(
                Block(
                    path: polygon([(0, top + 0.18), (1, top + 0.18), (1, top + 0.3), (0, top + 0.3)]),
                    fill: .hatch(colors.tones[3], angle: 0, spacing: 6), inverts: true,
                    from: CGVector(dx: 0, dy: 160 * unit), delay: 2))
            blocks.append(
                Block(
                    path: polygon([(0, top + 0.3), (1, top + 0.3), (1, 1), (0, 1)]),
                    fill: .solid(colors.blockA), inverts: true, from: CGVector(dx: 0, dy: 160 * unit),
                    delay: 3))
            region = (0.14, 0.34, 0.72, 0.4)
        case .wedges:
            blocks.append(
                Block(
                    path: polygon([(0, 0), (0.62 + jitter, 0), (0, 0.78)]), fill: .solid(colors.blockA),
                    inverts: true, from: from(-1, -1), delay: 0))
            blocks.append(
                Block(
                    path: polygon([(1, 1), (0.38 + jitter, 1), (1, 0.22)]), fill: .solid(colors.blockB),
                    inverts: true, from: from(1, 1), delay: 1))
            blocks.append(
                Block(
                    path: polygon([(0.62 + jitter, 0), (0.7 + jitter, 0), (0, 0.9), (0, 0.78)]),
                    fill: .hatch(colors.tones[2], angle: 1.0, spacing: 7), inverts: true, from: from(-1, -1),
                    delay: 1))
            region = (0.22, 0.3, 0.56, 0.4)
        case .wall:
            let edge = 0.42 + jitter
            blocks.append(
                Block(
                    path: polygon([(0, 0), (edge, 0), (edge - 0.06, 1), (0, 1)]), fill: .solid(colors.blockA),
                    inverts: true, from: from(-1.3, 0), delay: 0))
            blocks.append(
                Block(
                    path: polygon([(edge, 0), (edge + 0.06, 0), (edge, 1), (edge - 0.06, 1)]),
                    fill: .dots(colors.tones[3], level: 2), inverts: false, from: from(-1.3, 0), delay: 1))
            region = mirrored ? (0.06, 0.26, 0.44, 0.46) : (0.5, 0.26, 0.44, 0.46)
        case .waterline:
            var below = Path()
            let level = 0.62 + jitter
            below.move(to: point(0, level))
            for step in 1...40 {
                let x = Double(step) / 40
                below.addLine(to: point(x, level + 0.025 * sin(x * 9 + Double(index))))
            }
            below.addLine(to: point(1, 1))
            below.addLine(to: point(0, 1))
            below.closeSubpath()
            blocks.append(
                Block(
                    path: below, fill: .hatch(colors.tones[3], angle: 0, spacing: 7), inverts: true,
                    from: CGVector(dx: 0, dy: 180 * unit), delay: 0))
            blocks.append(
                Block(
                    path: polygon([(0, 0.86), (1, 0.86), (1, 1), (0, 1)]), fill: .solid(colors.blockA),
                    inverts: true, from: CGVector(dx: 0, dy: 180 * unit), delay: 1))
            region = (0.14, 0.38, 0.72, 0.38)
        }
        if mirrored, kind != .disc, kind != .wall {
            region = (1 - region.0 - region.2, region.1, region.2, region.3)
        }
        let area = CGRect(x: region.0 * w, y: region.1 * h, width: region.2 * w, height: region.3 * h)

        // The lettering: ragged rows, one big word per line, each row and word a little off.
        let pieces = shot.lines.flatMap { StageText.pieces(of: frame.lyrics.lines[$0], splitCJK: false) }
        var hero = 0
        var longest = -1.0
        for (k, piece) in pieces.enumerated()
        where piece.word.end - piece.word.start > longest && piece.text.contains(where: { $0.isLetter }) {
            longest = piece.word.end - piece.word.start
            hero = k
        }
        var base = 58 * unit
        var letters: [Letter] = []
        var bottom = area.midY
        for _ in 0..<5 {
            letters = []
            let sizes = pieces.indices.map { k -> CGFloat in
                k == hero ? base * 1.9 : base * CGFloat(0.9 + random.next() * 0.25)
            }
            let widths = pieces.indices.map { k in
                StageText.width(context, pieces[k].text, StageText.sans(sizes[k], k == hero ? .black : .bold))
            }
            var rows: [[Int]] = [[]]
            var budget = area.width * CGFloat(0.7 + random.next() * 0.3)
            var running: CGFloat = 0
            for k in pieces.indices {
                let gap = pieces[max(0, k - 1)].spaced ? base * 0.3 : base * 0.06
                if !rows[rows.count - 1].isEmpty, running + gap + widths[k] > budget {
                    rows.append([])
                    running = 0
                    budget = area.width * CGFloat(0.7 + random.next() * 0.3)
                }
                running += (rows[rows.count - 1].isEmpty ? 0 : gap) + widths[k]
                rows[rows.count - 1].append(k)
            }
            let heights = rows.map { row in (row.map { sizes[$0] }.max() ?? base) * 1.08 }
            let total = heights.reduce(0, +)
            var y = area.midY - total / 2
            for (r, row) in rows.enumerated() {
                y += heights[r]
                var x = area.minX + area.width * CGFloat(random.next() * 0.12)
                let rowTurn = random.signed() * 2
                for k in row {
                    let shift = CGFloat(random.signed()) * sizes[k] * 0.08
                    letters.append(
                        Letter(
                            piece: pieces[k], size: sizes[k], hero: k == hero,
                            point: CGPoint(x: x, y: y - sizes[k] * 0.35 + shift),
                            rotation: rowTurn + random.signed() * 3))
                    x += widths[k] + (pieces[k].spaced ? base * 0.3 : base * 0.06)
                }
            }
            bottom = y
            if total <= area.height * 1.15 || base < 18 * unit { break }
            base *= 0.85
        }
        let first = frame.lyrics.lines[shot.lines[0]]
        var translation: (text: String, point: CGPoint, size: CGFloat, start: Double)?
        if let text = first.translation, !text.isEmpty {
            translation = (
                text, CGPoint(x: area.minX + area.width * 0.02, y: bottom + base * 0.6), base * 0.42,
                first.start + 0.3
            )
        }
        return Built(
            kind: kind, blocks: blocks, letters: letters, region: area,
            speedLines: shot.opensParagraph ? random.next() < 0.5 : random.next() < 0.2,
            watermark: pieces.indices.contains(hero) ? pieces[hero].text : "", translation: translation)
    }
}

// MARK: - 绘光 (lumiere)

/// Light in a dark room. Each shot hangs a rig of beams in drifting smoke — light from the
/// zenith, stage spots, window light, searchlights, a prism's spectrum, or only fireflies —
/// over stars that pour down and settle as a paragraph opens, an optical diagram tracing
/// itself in thin gold, and dust that shows only where the light falls. The words are
/// engraved in a window and each lights as it is sung, with a halo and a glint; some burst
/// into a cross of light. Viewfinder marks frame it all.
final class LumiereStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private enum Rig: Int, CaseIterable { case zenith, spots, window, searchlights, prism, fireflies }
    private enum Diagram: Int, CaseIterable { case lens, prism, orbit, protractor, window, constellation }

    private struct Beam {
        /// Where it comes from, in fractions of the screen.
        let source: CGPoint
        let angle: Double
        let spread: Double
        /// Reach, in screen heights.
        let length: Double
        let color: StageRGB
        let strength: Double
        let sweep: Double
        let phase: Double
        /// Whether a glare marks where it comes from. Not for beams that leave a prism: the
        /// light they share has already been drawn.
        var glare = true
    }

    private struct Glyph {
        let piece: StagePiece
        let centre: CGPoint
        let size: CGFloat
        let width: CGFloat
        let line: Int
    }

    private struct Built {
        let rig: Rig
        let beams: [Beam]
        let diagram: Diagram
        let glyphs: [Glyph]
        /// Pieces that burst into a cross when sung.
        let bursts: Set<Int>
        let vertical: Bool
    }

    private struct Star {
        let x: Double
        let y: Double
        let size: Double
        let delay: Double
        let drop: Double
        let twinkle: Double
        let phase: Double
    }

    private var programKey = "\u{0}"
    private var program = StageProgram(
        Lyrics(lines: [], source: .placeholder, wordTimed: false), pairing: true)
    private var rigs: [Rig] = []
    private var stars: [Star] = []
    private var motes: [(x: Double, y: Double, vx: Double, vy: Double, size: Double, phase: Double)] = []
    private var bokeh: [(x: Double, y: Double, r: Double, phase: Double)] = []
    private let cache = StageLayoutCache<Built>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        prepare(frame)
        let palette = frame.palette
        let full = CGRect(origin: .zero, size: frame.size)
        // The dark field: the sleeve's colour pressed almost to black.
        context.fill(Path(full), with: .color(StageRGB.mix(palette.deep, StageRGB(0, 0, 0), 0.6).color()))

        let t = frame.time
        let index = program.index(at: t)
        let shot = index.map { program.shots[$0] }
        // A paragraph opens in the dark: stars pour down, and the light comes up halfway
        // through, a little before the first line. Once a paragraph has ended the lights go out.
        let ahead = program.index(at: t + 1.2)
        let opening =
            ahead.map { paragraphStart($0) } ?? (program.shots.first.map { $0.start - 1.2 } ?? -1000)
        var lighting = index ?? ahead
        var lightsOut = 0.0
        if let ahead, let index, program.shots[ahead].paragraph != program.shots[index].paragraph {
            lighting = ahead
        } else if let shot, let index,
            index + 1 >= program.shots.count || program.shots[index + 1].opensParagraph
        {
            lightsOut = StageMotion.clamp((t - shot.end) / 0.5)
        }
        let lit = StageMotion.easeInOut((t - opening - 0.8) / 0.6)
        let light = lit * (1 - lightsOut)

        // A slow push in over each paragraph.
        var stage = context
        let push = 1 + 0.04 * CGFloat(StageMotion.clamp((t - opening) / 30))
        stage.translateBy(x: frame.centre.x, y: frame.centre.y)
        stage.scaleBy(x: push, y: push)
        stage.translateBy(x: -frame.centre.x, y: -frame.centre.y)

        drawStars(&stage, frame, opening: opening, dim: lightsOut)

        // The light: this shot's rig, crossing over from the last shot's.
        var active: [(Beam, Double)] = []
        if let lighting {
            let lit = program.shots[lighting]
            let fade = lit.opensParagraph ? 1 : StageMotion.easeInOut((t - lit.start) / 0.6)
            let built = cache.value(lighting, frame) { build(context, frame, lighting) }
            for beam in built.beams { active.append((beam, light * fade)) }
            if lighting > 0, !lit.opensParagraph, fade < 1 {
                let previous = cache.value(lighting - 1, frame) { build(context, frame, lighting - 1) }
                for beam in previous.beams { active.append((beam, light * (1 - fade))) }
            }
        }
        drawBeams(&stage, frame, active)
        drawMotes(&stage, frame, active)

        // The words and diagram of the shot being sung; not once the next paragraph has begun
        // to open in the dark.
        if let index, let shot, lighting == index {
            let built = cache.value(index, frame) { build(context, frame, index) }
            let trace = StageMotion.clamp((t - shot.start - 0.2) / 1.4)
            drawDiagram(
                &stage, frame, built.diagram, progress: trace, alpha: (1 - lightsOut) * min(1, lit + 0.3))
            if index > 0, !shot.opensParagraph, t - shot.start < 0.6 {
                let previous = cache.value(index - 1, frame) { build(context, frame, index - 1) }
                drawDiagram(&stage, frame, previous.diagram, progress: 1, alpha: 1 - (t - shot.start) / 0.6)
                drawWords(&stage, frame, previous, active, leaving: (t - shot.start) / 0.4)
            }
            if t < shot.end + 0.6 {
                drawWords(&stage, frame, built, active, leaving: t > shot.end ? (t - shot.end) / 0.6 : 0)
            }
        }
        if frame.inInterlude, light < 0.5 { StageText.drawInterlude(&stage, frame) }

        drawBokeh(&context, frame)
        drawViewfinder(&context, frame)
    }

    /// When the paragraph of shot `index` opens: its starfall begins a moment before its first line.
    private func paragraphStart(_ index: Int) -> Double {
        var first = index
        while first > 0, !program.shots[first].opensParagraph { first -= 1 }
        return program.shots[first].start - 1.2
    }

    // MARK: light

    private func beamGeometry(
        _ beam: Beam, _ frame: StageFrame
    ) -> (source: CGPoint, angle: Double, reach: CGFloat) {
        let source = CGPoint(x: beam.source.x * frame.width, y: beam.source.y * frame.height)
        let angle = beam.angle + beam.sweep * sin(frame.clock * 0.15 + beam.phase)
        return (source, angle, CGFloat(beam.length) * frame.height)
    }

    private func cone(_ source: CGPoint, _ angle: Double, _ spread: Double, _ reach: CGFloat) -> Path {
        var path = Path()
        path.move(to: source)
        path.addLine(
            to: CGPoint(
                x: source.x + CGFloat(cos(angle - spread)) * reach,
                y: source.y + CGFloat(sin(angle - spread)) * reach))
        path.addLine(
            to: CGPoint(
                x: source.x + CGFloat(cos(angle + spread)) * reach,
                y: source.y + CGFloat(sin(angle + spread)) * reach))
        path.closeSubpath()
        return path
    }

    /// Beams as nested cones of light fading along their reach, smoke moving inside them,
    /// a glare where each starts.
    private func drawBeams(_ context: inout GraphicsContext, _ frame: StageFrame, _ beams: [(Beam, Double)]) {
        var light = context
        light.blendMode = .plusLighter
        for (beam, level) in beams where level > 0.01 {
            let (source, angle, reach) = beamGeometry(beam, frame)
            let end = CGPoint(
                x: source.x + CGFloat(cos(angle)) * reach, y: source.y + CGFloat(sin(angle)) * reach)
            let strength = beam.strength * level * (0.85 + 0.3 * frame.energy)
            // Five nested cones, so the beam's edge falls off rather than stepping.
            for (scale, alpha) in [(1.0, 0.04), (0.78, 0.05), (0.56, 0.06), (0.36, 0.075), (0.18, 0.09)] {
                light.fill(
                    cone(source, angle, beam.spread * scale, reach),
                    with: .linearGradient(
                        Gradient(colors: [beam.color.color(alpha * strength), beam.color.color(0)]),
                        startPoint: source, endPoint: end))
            }
            // Smoke: soft patches drifting through the beam.
            var smoke = light
            smoke.clip(to: cone(source, angle, beam.spread, reach))
            for k in 0..<3 {
                let along = CGFloat(0.3 + 0.25 * Double(k)) * reach
                let across =
                    CGFloat(sin(frame.clock * 0.1 + Double(k) * 2.1 + beam.phase)) * along
                    * CGFloat(beam.spread)
                let c = CGPoint(
                    x: source.x + CGFloat(cos(angle)) * along - CGFloat(sin(angle)) * across,
                    y: source.y + CGFloat(sin(angle)) * along + CGFloat(cos(angle)) * across)
                let r = frame.height * 0.2
                smoke.fill(
                    Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                    with: .radialGradient(
                        Gradient(colors: [beam.color.color(0.06 * strength), beam.color.color(0)]),
                        center: c, startRadius: 0, endRadius: r))
            }
            // The glare at the source and its streak.
            guard beam.glare else { continue }
            let glare = frame.height * 0.08
            light.fill(
                Path(
                    ellipseIn: CGRect(
                        x: source.x - glare, y: source.y - glare, width: glare * 2, height: glare * 2)),
                with: .radialGradient(
                    Gradient(colors: [beam.color.color(0.5 * strength), beam.color.color(0)]),
                    center: source, startRadius: 0, endRadius: glare))
            let streak = CGRect(
                x: source.x - frame.width * 0.25, y: source.y - 1.5 * frame.unit, width: frame.width * 0.5,
                height: 3 * frame.unit)
            light.fill(
                Path(ellipseIn: streak),
                with: .linearGradient(
                    Gradient(colors: [
                        beam.color.color(0), beam.color.color(0.22 * strength), beam.color.color(0),
                    ]),
                    startPoint: CGPoint(x: streak.minX, y: streak.midY),
                    endPoint: CGPoint(x: streak.maxX, y: streak.midY)))
        }
    }

    /// How brightly the beams light a point: strongest on a beam's axis, fading to its edges
    /// and along its reach.
    private func illumination(at point: CGPoint, _ frame: StageFrame, _ beams: [(Beam, Double)]) -> Double {
        var total = 0.0
        for (beam, level) in beams where level > 0.01 {
            let (source, angle, reach) = beamGeometry(beam, frame)
            let dx = Double(point.x - source.x)
            let dy = Double(point.y - source.y)
            let distance = (dx * dx + dy * dy).squareRoot()
            guard distance < Double(reach), distance > 1 else { continue }
            var off = atan2(dy, dx) - angle
            while off > Double.pi { off -= 2 * Double.pi }
            while off < -Double.pi { off += 2 * Double.pi }
            guard abs(off) < beam.spread else { continue }
            total +=
                beam.strength * level * pow(1 - abs(off) / beam.spread, 0.6) * (1 - distance / Double(reach))
        }
        return min(1, total)
    }

    /// Dust: drifting everywhere, seen only in the light. Fireflies blink by themselves.
    private func drawMotes(_ context: inout GraphicsContext, _ frame: StageFrame, _ beams: [(Beam, Double)]) {
        var dots = StageDots()
        let fireflies = beams.isEmpty || beams.allSatisfy { $0.1 < 0.05 }
        for mote in motes {
            var x = (mote.x + mote.vx * frame.clock + 0.01 * sin(frame.clock * 0.7 + mote.phase))
                .truncatingRemainder(dividingBy: 1)
            var y = (mote.y + mote.vy * frame.clock + 0.01 * cos(frame.clock * 0.5 + mote.phase))
                .truncatingRemainder(dividingBy: 1)
            if x < 0 { x += 1 }
            if y < 0 { y += 1 }
            let point = CGPoint(x: CGFloat(x) * frame.width, y: CGFloat(y) * frame.height)
            var alpha = 0.06 + 0.9 * illumination(at: point, frame, beams)
            if fireflies { alpha = max(alpha, 0.5 * max(0, sin(frame.clock * 1.3 + mote.phase * 5))) }
            dots.add(point, radius: CGFloat(mote.size) * frame.unit, alpha: alpha)
        }
        var glowing = context
        glowing.addFilter(.shadow(color: frame.palette.accent.color(0.6), radius: 4 * frame.unit))
        dots.fill(&glowing, StageRGB.mix(frame.palette.ink, frame.palette.accent, 0.3))
    }

    /// The stars: falling from above the top when a paragraph opens, slowing as they settle,
    /// flashing once as they land, then twinkling where they stopped — dense above, sparse below.
    private func drawStars(
        _ context: inout GraphicsContext, _ frame: StageFrame, opening: Double, dim: Double
    ) {
        let t = frame.time - opening
        guard t > 0 else { return }
        var dots = StageDots()
        var trails = Path()
        for star in stars {
            let age = t - star.delay
            guard age > 0 else { continue }
            let fall = StageMotion.clamp(age / 0.9)
            let eased = 1 - pow(1 - fall, 3)
            let x = CGFloat(star.x) * frame.width
            let y = CGFloat(star.y - star.drop * (1 - eased)) * frame.height
            let landed = age - 0.9
            var alpha = star.twinkle * (0.6 + 0.4 * sin(frame.clock * (1 + star.phase) + star.phase * 9))
            if landed > 0, landed < 0.25 { alpha += 0.8 * (1 - landed / 0.25) }
            if fall < 1 {
                let before = 1 - pow(1 - StageMotion.clamp((age - 0.07) / 0.9), 3)
                let tail = CGFloat(star.y - star.drop * (1 - before)) * frame.height
                trails.move(to: CGPoint(x: x, y: tail))
                trails.addLine(to: CGPoint(x: x, y: y))
            }
            dots.add(
                CGPoint(x: x, y: y), radius: CGFloat(star.size) * frame.unit, alpha: min(1, alpha) * (1 - dim)
            )
        }
        context.stroke(trails, with: .color(frame.palette.ink.color(0.3)), lineWidth: 1)
        dots.fill(&context, frame.palette.ink)
    }

    private func drawBokeh(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let color = StageRGB.mix(frame.palette.accent, frame.palette.ink, 0.5)
        for spot in bokeh {
            let r = CGFloat(spot.r) * frame.unit
            let x =
                CGFloat(spot.x) * frame.width + CGFloat(sin(frame.clock * 0.05 + spot.phase)) * 40
                * frame.unit
            let y =
                CGFloat(spot.y) * frame.height + CGFloat(cos(frame.clock * 0.04 + spot.phase)) * 30
                * frame.unit
            let circle = Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            context.fill(circle, with: .color(color.color(0.025)))
            context.stroke(circle, with: .color(color.color(0.045)), lineWidth: 1)
        }
    }

    /// A viewfinder's marks in faint champagne: corner brackets, two registration crosses and
    /// dashes along the top.
    private func drawViewfinder(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let unit = frame.unit
        let inset = CGPoint(x: frame.width * 0.05, y: frame.height * 0.07)
        let arm = 22 * unit
        var marks = Path()
        for (x, y, sx, sy) in [
            (inset.x, inset.y, 1.0, 1.0), (frame.width - inset.x, inset.y, -1.0, 1.0),
            (inset.x, frame.height - inset.y, 1.0, -1.0),
            (frame.width - inset.x, frame.height - inset.y, -1.0, -1.0),
        ] {
            marks.move(to: CGPoint(x: x, y: y + arm * CGFloat(sy)))
            marks.addLine(to: CGPoint(x: x, y: y))
            marks.addLine(to: CGPoint(x: x + arm * CGFloat(sx), y: y))
        }
        for x in [inset.x, frame.width - inset.x] {
            let c = CGPoint(x: x, y: frame.height / 2)
            let r = 7 * unit
            marks.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))
            marks.move(to: CGPoint(x: c.x - r * 1.8, y: c.y))
            marks.addLine(to: CGPoint(x: c.x + r * 1.8, y: c.y))
            marks.move(to: CGPoint(x: c.x, y: c.y - r * 1.8))
            marks.addLine(to: CGPoint(x: c.x, y: c.y + r * 1.8))
        }
        let gold = StageRGB.mix(frame.palette.accent, frame.palette.ink, 0.55)
        context.stroke(marks, with: .color(gold.color(0.24)), lineWidth: 1)
        var dashes = Path()
        for (from, to) in [(0.3, 0.42), (0.58, 0.7)] {
            dashes.move(to: CGPoint(x: frame.width * CGFloat(from), y: inset.y))
            dashes.addLine(to: CGPoint(x: frame.width * CGFloat(to), y: inset.y))
        }
        context.stroke(
            dashes, with: .color(gold.color(0.2)),
            style: StrokeStyle(lineWidth: 1, dash: [3 * unit, 5 * unit]))
    }

    // MARK: line art

    /// One optical diagram, traced in over `progress`, with glints at its nodes as the trace
    /// passes them.
    private func drawDiagram(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ diagram: Diagram, progress: Double,
        alpha: Double
    ) {
        guard alpha > 0.01, progress > 0 else { return }
        let unit = frame.unit
        let c = CGPoint(x: frame.width * 0.5, y: frame.height * 0.36)
        let s = frame.height * 0.2
        var main = Path()
        var guide = Path()
        var nodes: [CGPoint] = []
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: c.x + x * s, y: c.y + y * s) }
        switch diagram {
        case .lens:
            main.move(to: p(0, -1))
            main.addQuadCurve(to: p(0, 1), control: p(0.35, 0))
            main.addQuadCurve(to: p(0, -1), control: p(-0.35, 0))
            for y in [-0.6, 0.0, 0.6] as [CGFloat] {
                main.move(to: p(-2.2, y))
                main.addLine(to: p(0, y))
                main.addLine(to: p(1.6, 0))
            }
            guide.move(to: p(-2.6, 0))
            guide.addLine(to: p(2.6, 0))
            nodes = [p(1.6, 0), p(0, -1), p(0, 1)]
        case .prism:
            main.move(to: p(-0.2, -0.9))
            main.addLine(to: p(0.6, 0.6))
            main.addLine(to: p(-1, 0.6))
            main.closeSubpath()
            main.move(to: p(-2.4, 0.1))
            main.addLine(to: p(-0.6, 0.05))
            for k in 0..<5 {
                main.move(to: p(0.25, 0))
                main.addLine(to: p(2.4, -0.3 + CGFloat(k) * 0.22))
            }
            guide.move(to: p(-0.2, -1.3))
            guide.addLine(to: p(-0.2, 1.0))
            nodes = [p(-0.6, 0.05), p(0.25, 0), p(-0.2, -0.9)]
        case .orbit:
            for k in 1...3 {
                let r = CGFloat(k) * 0.55
                main.addEllipse(
                    in: CGRect(
                        x: c.x - r * s * 1.6, y: c.y - r * s * 0.6, width: r * s * 3.2, height: r * s * 1.2))
                nodes.append(
                    p(CGFloat(cos(Double(k) * 1.7)) * r * 1.6, CGFloat(sin(Double(k) * 1.7)) * r * 0.6))
            }
            guide.move(to: p(-2.4, 0))
            guide.addLine(to: p(2.4, 0))
            guide.move(to: p(0, -1.1))
            guide.addLine(to: p(0, 1.1))
        case .protractor:
            main.addArc(
                center: p(0, 0.6), radius: s * 1.4, startAngle: .degrees(180), endAngle: .degrees(360),
                clockwise: false)
            main.move(to: p(-1.4, 0.6))
            main.addLine(to: p(1.4, 0.6))
            for k in 0...18 {
                let a = Double.pi + Double(k) / 18 * Double.pi
                let long: CGFloat = k % 3 == 0 ? 0.16 : 0.08
                main.move(to: p(CGFloat(cos(a)) * 1.4, 0.6 + CGFloat(sin(a)) * 1.4))
                main.addLine(to: p(CGFloat(cos(a)) * (1.4 - long), 0.6 + CGFloat(sin(a)) * (1.4 - long)))
            }
            guide.move(to: p(0, 0.6))
            guide.addLine(to: p(CGFloat(cos(-1.0)) * 1.6, 0.6 + CGFloat(sin(-1.0)) * 1.6))
            nodes = [p(0, 0.6), p(-1.4, 0.6), p(1.4, 0.6)]
        case .window:
            main.addRect(CGRect(x: c.x - s * 0.9, y: c.y - s * 1.1, width: s * 1.8, height: s * 2.2))
            main.move(to: p(0, -1.1))
            main.addLine(to: p(0, 1.1))
            main.move(to: p(-0.9, 0))
            main.addLine(to: p(0.9, 0))
            for k in 0..<3 {
                let y = -0.9 + CGFloat(k) * 0.8
                guide.move(to: p(-0.9, y))
                guide.addLine(to: p(1.8, y + 1.1))
            }
            nodes = [p(-0.9, -1.1), p(0.9, 1.1)]
        case .constellation:
            let points: [CGPoint] = [
                p(-2, 0.4), p(-1.2, -0.3), p(-0.4, 0.1), p(0.5, -0.6), p(1.3, -0.1), p(2, 0.5), p(0.9, 0.7),
            ]
            main.move(to: points[0])
            for point in points.dropFirst() { main.addLine(to: point) }
            for point in points {
                main.addEllipse(
                    in: CGRect(
                        x: point.x - 3 * unit, y: point.y - 3 * unit, width: 6 * unit, height: 6 * unit))
            }
            nodes = points
        }
        let gold = StageRGB.mix(frame.palette.accent, frame.palette.ink, 0.55)
        context.stroke(
            main.trimmedPath(from: 0, to: CGFloat(progress)), with: .color(gold.color(0.38 * alpha)),
            lineWidth: 1.3)
        context.stroke(
            guide.trimmedPath(from: 0, to: CGFloat(progress)), with: .color(gold.color(0.22 * alpha)),
            style: StrokeStyle(lineWidth: 1, dash: [5 * unit, 4 * unit]))
        for (k, node) in nodes.enumerated() {
            let at = Double(k + 1) / Double(nodes.count + 1)
            let age = (progress - at) * 1.4
            guard age > 0 else { continue }
            let flare = age < 0.4 ? 1 - age / 0.4 : 0
            drawGlint(
                &context, node, size: (5 + 9 * CGFloat(flare)) * unit, color: gold,
                alpha: (0.35 + 0.65 * flare) * alpha)
        }
    }

    /// A four-pointed glint.
    private func drawGlint(
        _ context: inout GraphicsContext, _ point: CGPoint, size: CGFloat, color: StageRGB, alpha: Double
    ) {
        guard alpha > 0.01 else { return }
        var star = Path()
        let thin = size * 0.12
        star.move(to: CGPoint(x: point.x, y: point.y - size))
        star.addLine(to: CGPoint(x: point.x + thin, y: point.y - thin))
        star.addLine(to: CGPoint(x: point.x + size, y: point.y))
        star.addLine(to: CGPoint(x: point.x + thin, y: point.y + thin))
        star.addLine(to: CGPoint(x: point.x, y: point.y + size))
        star.addLine(to: CGPoint(x: point.x - thin, y: point.y + thin))
        star.addLine(to: CGPoint(x: point.x - size, y: point.y))
        star.addLine(to: CGPoint(x: point.x - thin, y: point.y - thin))
        star.closeSubpath()
        var light = context
        light.blendMode = .plusLighter
        light.fill(star, with: .color(color.color(alpha)))
    }

    // MARK: words

    /// The words in their window: faintly engraved until sung, lit with a halo as they are,
    /// glowing on afterwards; a trace of light runs under the line to where the singing is.
    private func drawWords(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ built: Built, _ beams: [(Beam, Double)],
        leaving: Double
    ) {
        let out = StageMotion.clamp(leaving)
        guard out < 1 else { return }
        let t = frame.time
        let unit = frame.unit
        let palette = frame.palette
        let gold = StageRGB.mix(palette.accent, palette.ink, 0.55)
        var layer = context
        layer.opacity *= 1 - out
        layer.translateBy(x: 0, y: -14 * unit * CGFloat(out))

        // The trace under each line, up to the piece being sung.
        if !built.vertical {
            for line in 0..<2 {
                let glyphs = built.glyphs.filter { $0.line == line }
                guard let first = glyphs.first, first.piece.word.start <= t else { continue }
                let reached = glyphs.last(where: { $0.piece.word.start <= t }) ?? first
                let along = StageMotion.clamp(
                    (t - reached.piece.word.start)
                        / max(0.1, reached.piece.word.end - reached.piece.word.start))
                let head = reached.centre.x - reached.width / 2 + reached.width * CGFloat(along)
                let y = first.centre.y + first.size * 0.62
                let fadeOut = 1 - StageMotion.clamp((t - (glyphs.last?.piece.word.end ?? t) - 0.6) / 1)
                var trace = Path()
                trace.move(to: CGPoint(x: first.centre.x - first.width / 2, y: y))
                trace.addLine(to: CGPoint(x: head, y: y))
                var light = layer
                light.blendMode = .plusLighter
                light.stroke(
                    trace,
                    with: .linearGradient(
                        Gradient(colors: [gold.color(0), gold.color(0.5 * fadeOut)]),
                        startPoint: CGPoint(x: first.centre.x - first.width / 2, y: y),
                        endPoint: CGPoint(x: head, y: y)),
                    lineWidth: 1.2)
                light.fill(
                    Path(
                        ellipseIn: CGRect(
                            x: head - 2.5 * unit, y: y - 2.5 * unit, width: 5 * unit, height: 5 * unit)),
                    with: .color(gold.color(0.9 * fadeOut)))
            }
        }

        for (index, glyph) in built.glyphs.enumerated() {
            let word = glyph.piece.word
            let state = StageMotion.state(of: word, at: t)
            let lit = illumination(at: glyph.centre, frame, beams)
            let font = StageText.serif(glyph.size, .regular)
            switch state {
            case .waiting:
                StageText.draw(
                    &layer, glyph.piece.text, font: font, color: palette.ink.color(), at: glyph.centre,
                    opacity: 0.12 + 0.18 * lit)
            case .active, .passed:
                let since = t - word.start
                let afterglow = state == .active ? 1 : max(0.25, 1 - (t - StageMotion.activeEnd(word)) / 1.5)
                let rise = StageMotion.easeOut(since / 0.3)
                StageText.draw(
                    &layer, glyph.piece.text, font: font,
                    color: StageRGB.mix(palette.ink, StageRGB(1, 1, 1), state == .active ? 1 : 0.4).color(),
                    at: glyph.centre, scale: CGFloat(0.96 + 0.04 * rise),
                    opacity: min(1, (state == .active ? 1 : 0.86) + 0.2 * lit),
                    glow: gold.color(0.75 * afterglow), glowRadius: 14 * unit * CGFloat(afterglow))
                if since < 0.5 {
                    drawGlint(
                        &layer,
                        CGPoint(
                            x: glyph.centre.x + glyph.width * 0.42, y: glyph.centre.y - glyph.size * 0.42),
                        size: 10 * unit * CGFloat(1 - since / 0.5) + 3 * unit, color: StageRGB(1, 1, 1),
                        alpha: 1 - since / 0.5)
                }
                if built.bursts.contains(index), since < 0.7 {
                    drawBurst(
                        &layer, glyph.centre, age: since, unit: unit,
                        color: StageRGB.mix(palette.accent, StageRGB(1, 1, 1), 0.6))
                }
            }
        }
    }

    /// A cross of light: a white flash, a pillar shooting up and down, a bar opening sideways
    /// and a small shock ring, all gone in under a second.
    private func drawBurst(
        _ context: inout GraphicsContext, _ centre: CGPoint, age: Double, unit: CGFloat, color: StageRGB
    ) {
        var light = context
        light.blendMode = .plusLighter
        let fade = 1 - StageMotion.clamp(age / 0.7)
        if age < 0.15 {
            let r = 44 * unit
            light.fill(
                Path(ellipseIn: CGRect(x: centre.x - r, y: centre.y - r, width: r * 2, height: r * 2)),
                with: .radialGradient(
                    Gradient(colors: [
                        StageRGB(1, 1, 1).color(0.6 * (1 - age / 0.15)), StageRGB(1, 1, 1).color(0),
                    ]),
                    center: centre, startRadius: 0, endRadius: r))
        }
        let pillar = 300 * unit * CGFloat(StageMotion.easeOut(age / 0.25))
        let bar = 200 * unit * CGFloat(StageMotion.easeOut(age / 0.3))
        light.fill(
            Path(CGRect(x: centre.x - 1.5 * unit, y: centre.y - pillar / 2, width: 3 * unit, height: pillar)),
            with: .linearGradient(
                Gradient(colors: [color.color(0), color.color(0.8 * fade), color.color(0)]),
                startPoint: CGPoint(x: centre.x, y: centre.y - pillar / 2),
                endPoint: CGPoint(x: centre.x, y: centre.y + pillar / 2)))
        light.fill(
            Path(CGRect(x: centre.x - bar / 2, y: centre.y - 1 * unit, width: bar, height: 2 * unit)),
            with: .linearGradient(
                Gradient(colors: [color.color(0), color.color(0.7 * fade), color.color(0)]),
                startPoint: CGPoint(x: centre.x - bar / 2, y: centre.y),
                endPoint: CGPoint(x: centre.x + bar / 2, y: centre.y)))
        let ring = (20 + 50 * CGFloat(StageMotion.easeOut(age / 0.5))) * unit
        light.stroke(
            Path(
                ellipseIn: CGRect(x: centre.x - ring, y: centre.y - ring, width: ring * 2, height: ring * 2)),
            with: .color(color.color(0.5 * (1 - StageMotion.clamp(age / 0.5)))), lineWidth: 1.2)
    }

    // MARK: building

    private func prepare(_ frame: StageFrame) {
        guard frame.sheetID != programKey else { return }
        programKey = frame.sheetID
        program = StageProgram(frame.lyrics, pairing: true)
        var random = StageRandom(seed: StageRandom.hash(frame.sheetID + "lumiere"))
        var previous: Rig?
        rigs = program.shots.map { shot in
            var rig =
                shot.opensParagraph && random.next() < 0.5
                ? Rig.zenith
                : Rig.allCases[Int(random.next() * Double(Rig.allCases.count)) % Rig.allCases.count]
            if rig == previous { rig = Rig.allCases[(rig.rawValue + 1) % Rig.allCases.count] }
            previous = rig
            return rig
        }
        stars = (0..<220).map { _ in
            let depth = random.next()
            return Star(
                x: random.next(), y: depth * depth * 0.85, size: 0.5 + random.next() * 1.3,
                delay: random.next() * 1.2, drop: 0.35 + random.next() * 0.4,
                twinkle: 0.25 + random.next() * 0.55, phase: random.next())
        }
        motes = (0..<90).map { _ in
            (
                x: random.next(), y: random.next(), vx: random.signed() * 0.004,
                vy: -0.002 - random.next() * 0.006,
                size: 0.8 + random.next() * 1.4, phase: random.next() * 6.28
            )
        }
        bokeh = (0..<7).map { _ in
            (x: random.next(), y: random.next(), r: 30 + random.next() * 60, phase: random.next() * 6.28)
        }
    }

    private func build(_ context: GraphicsContext, _ frame: StageFrame, _ index: Int) -> Built {
        let shot = program.shots[index]
        let rig = rigs[index]
        let palette = frame.palette
        var random = StageRandom(seed: StageRandom.hash("\(frame.sheetID)|lumiere|\(index)"))
        let white = StageRGB.mix(palette.ink, StageRGB(1, 1, 1), 0.5)
        let warm = StageRGB.mix(palette.accent, StageRGB(1, 1, 1), 0.55)
        var beams: [Beam] = []
        let diagram: Diagram
        switch rig {
        case .zenith:
            let count = 1 + Int(random.next() * 3)
            for k in 0..<count {
                let x = 0.5 + (Double(k) - Double(count - 1) / 2) * 0.16 + random.signed() * 0.04
                beams.append(
                    Beam(
                        source: CGPoint(x: x, y: -0.05), angle: Double.pi / 2 + random.signed() * 0.12,
                        spread: 0.12 + random.next() * 0.08, length: 1.25, color: k == 0 ? warm : white,
                        strength: 1, sweep: 0.04, phase: random.next() * 6))
            }
            diagram = random.next() < 0.5 ? .protractor : .orbit
        case .spots:
            for x in [0.08, 0.92] {
                let angle = atan2((0.64 + 0.05) * Double(frame.height), (0.5 - x) * Double(frame.width))
                beams.append(
                    Beam(
                        source: CGPoint(x: x, y: -0.05), angle: angle, spread: 0.09, length: 1.3,
                        color: x < 0.5 ? warm : white, strength: 0.9, sweep: 0.1, phase: random.next() * 6))
            }
            beams.append(
                Beam(
                    source: CGPoint(x: 0.5, y: 1.05), angle: -Double.pi / 2, spread: 0.3, length: 0.9,
                    color: StageRGB.mix(palette.subtitle, white, 0.4), strength: 0.3, sweep: 0, phase: 0))
            diagram = .lens
        case .window:
            for k in 0..<3 {
                beams.append(
                    Beam(
                        source: CGPoint(x: -0.05, y: 0.05 + Double(k) * 0.07), angle: 0.45, spread: 0.045,
                        length: 1.5, color: warm, strength: 0.85, sweep: 0.02, phase: Double(k)))
            }
            diagram = .window
        case .searchlights:
            for (k, x) in [0.2, 0.5, 0.8].enumerated() {
                beams.append(
                    Beam(
                        source: CGPoint(x: x, y: 1.05), angle: -Double.pi / 2 + (Double(k) - 1) * 0.25,
                        spread: 0.05,
                        length: 1.3, color: white, strength: 0.8, sweep: 0.35, phase: Double(k) * 2.1))
            }
            diagram = .constellation
        case .prism:
            // White light into the prism drawn by the diagram, its spectrum fanning out.
            let aspect = Double(frame.width / max(1, frame.height))
            beams.append(
                Beam(
                    source: CGPoint(x: -0.05, y: 0.37), angle: 0.0, spread: 0.03, length: 0.47 * aspect,
                    color: white, strength: 0.9, sweep: 0, phase: 0))
            let spectrum = [
                StageRGB(1, 0.35, 0.35), StageRGB(1, 0.65, 0.3), StageRGB(1, 0.92, 0.4),
                StageRGB(0.45, 0.95, 0.55), StageRGB(0.4, 0.6, 1),
            ]
            for (k, color) in spectrum.enumerated() {
                var ray = Beam(
                    source: CGPoint(x: 0.5 + 0.05 / aspect, y: 0.36), angle: -0.12 + Double(k) * 0.07,
                    spread: 0.022,
                    length: 0.9, color: StageRGB.mix(color, palette.ink, 0.35), strength: 0.75, sweep: 0,
                    phase: 0)
                ray.glare = false
                beams.append(ray)
            }
            diagram = .prism
        case .fireflies:
            diagram = .constellation
        }

        // The window of words: a line or two across the lower middle, or in columns when the
        // line is short Chinese.
        let lines = shot.lines.map { frame.lyrics.lines[$0] }
        let piecesByLine = lines.map { StageText.pieces(of: $0, splitCJK: true) }
        let allCJK = piecesByLine.allSatisfy {
            $0.allSatisfy { $0.cjk && $0.text.count == 1 } && $0.count <= 12
        }
        let vertical = allCJK && random.next() < 0.35
        var glyphs: [Glyph] = []
        let unit = frame.unit
        if vertical {
            let size = 44 * unit
            for (line, pieces) in piecesByLine.enumerated() {
                let x = frame.width * 0.62 - CGFloat(line) * size * 1.6
                let top = frame.height * 0.5 - CGFloat(pieces.count) * size * 1.1 / 2
                for (k, piece) in pieces.enumerated() {
                    glyphs.append(
                        Glyph(
                            piece: piece, centre: CGPoint(x: x, y: top + CGFloat(k) * size * 1.1 + size / 2),
                            size: size, width: size, line: line))
                }
            }
        } else {
            for (line, pieces) in piecesByLine.enumerated() {
                var size = 46 * unit
                var measured = StageText.measure(
                    context, pieces, font: StageText.serif(size, .regular), size: size)
                var total = measured.widths.reduce(0, +) + measured.gaps.dropLast().reduce(0, +)
                if total > frame.width * 0.8 {
                    size *= frame.width * 0.8 / total
                    measured = StageText.measure(
                        context, pieces, font: StageText.serif(size, .regular), size: size)
                    total = measured.widths.reduce(0, +) + measured.gaps.dropLast().reduce(0, +)
                }
                var x = frame.centre.x - total / 2
                let y = frame.height * 0.64 + CGFloat(line) * 70 * unit
                for (k, piece) in pieces.enumerated() {
                    glyphs.append(
                        Glyph(
                            piece: piece, centre: CGPoint(x: x + measured.widths[k] / 2, y: y),
                            size: size, width: measured.widths[k], line: line))
                    x += measured.widths[k] + measured.gaps[k]
                }
            }
        }
        var bursts = Set<Int>()
        for k in glyphs.indices
        where glyphs[k].piece.text.contains(where: { $0.isLetter }) && random.next() < 0.3 {
            bursts.insert(k)
        }
        return Built(
            rig: rig, beams: beams, diagram: diagram, glyphs: glyphs, bursts: bursts, vertical: vertical)
    }
}

// MARK: - 花火 (hanabi)

/// A festival night. The sky runs from deep indigo through violet to a peach glow at the
/// horizon, and the world rises as the song goes on: each line hangs a little higher and the
/// camera climbs to it, the night's printed dots and a film strip down the left edge sliding
/// past. As each line arrives a shell climbs on its trail and bursts — a peony, a
/// chrysanthemum, a willow, a ring — and every word sung sets off a small one by it. The words
/// pop onto coloured plates with a hard shadow, jump when sung and fly up when the line is
/// done. A red seal marks the corner.
final class HanabiStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { true }

    private enum Shell: Int, CaseIterable { case peony, chrysanthemum, willow, ring }

    private struct Burst {
        let at: Double
        /// Across, as a fraction of the width; up, in screen heights of the rising world.
        let x: Double
        let y: Double
        let shell: Shell
        /// Its final radius, in screen heights.
        let radius: Double
        let colors: [StageRGB]
        let seed: UInt64
        /// How long the shell climbs before it bursts; 0 for the small ones.
        let climb: Double
        let count: Int
    }

    private struct Glyph {
        let piece: StagePiece
        /// From the line's anchor, in points.
        let offset: CGPoint
        let size: CGFloat
        let width: CGFloat
        let order: Int
        let tint: StageRGB
        let turn: Double
    }

    private struct Built {
        let glyphs: [Glyph]
        let bursts: [Burst]
        /// Where the line hangs in the rising world, in screen heights.
        let height: Double
        let plate: Int
        let entrance: Int
        let tilt: Double
    }

    private static let pastels = [
        StageRGB(1, 0.62, 0.74), StageRGB(0.55, 0.9, 0.78), StageRGB(1, 0.88, 0.45),
        StageRGB(0.74, 0.66, 1), StageRGB(0.5, 0.8, 1), StageRGB(1, 0.7, 0.5),
    ]

    private var programKey = "\u{0}"
    private var program = StageProgram(
        Lyrics(lines: [], source: .placeholder, wordTimed: false), pairing: false)
    /// When each shot's climb begins.
    private var climbs: [Double] = []
    private let cache = StageLayoutCache<Built>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        prepare(frame)
        let t = frame.time
        let rise = self.rise(at: t)
        drawSky(&context, frame)
        drawBackdrop(&context, frame, rise: rise)

        let current = program.index(at: t + 0.45)
        var bursts: [Burst] = []
        if let current {
            for index in max(0, current - 2)...min(program.shots.count - 1, current + 1) {
                bursts += cache.value(index, frame) { build(context, frame, index) }.bursts
            }
        }
        bursts += interludeBursts(frame)
        for burst in bursts { drawBurst(&context, frame, burst, rise: rise) }

        if let current {
            for index in max(0, current - 1)...current {
                let built = cache.value(index, frame) { build(context, frame, index) }
                drawWords(&context, frame, index, built, rise: rise)
            }
        }
        drawOverlay(&context, frame)
    }

    // MARK: world

    /// How far the camera has climbed, in screen heights: one for every line, eased over the
    /// first second of its shot, and a slow drift on through the rest of it.
    private func rise(at t: Double) -> Double {
        var low = 0
        var high = climbs.count - 1
        var last = -1
        while low <= high {
            let mid = (low + high) / 2
            if climbs[mid] <= t {
                last = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        var total = 0.0
        var j = last
        while j >= 0 {
            let p = StageMotion.clamp((t - climbs[j]) / 0.9)
            let span = j + 1 < climbs.count ? max(0.9, climbs[j + 1] - climbs[j]) : 8
            let slow = StageMotion.clamp((t - climbs[j]) / span)
            total += 0.96 * StageMotion.easeInOut(p) + 0.04 * slow
            if p >= 1, slow >= 1 {
                total += Double(j)
                break
            }
            j -= 1
        }
        return total
    }

    private func screen(_ frame: StageFrame, x: CGFloat, height: Double, rise: Double) -> CGPoint {
        CGPoint(x: x, y: frame.height * CGFloat(0.5 + rise - height))
    }

    // MARK: sky and dressing

    private func drawSky(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let palette = frame.palette
        let top = StageRGB.mix(StageRGB(0.04, 0.05, 0.16), palette.deep, 0.3)
        let middle = StageRGB.mix(StageRGB(0.17, 0.1, 0.3), palette.ground, 0.3)
        let glow = StageRGB.mix(StageRGB(0.95, 0.55, 0.55), palette.accent, 0.25)
        let full = CGRect(origin: .zero, size: frame.size)
        context.fill(
            Path(full),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: top.color(), location: 0),
                    .init(color: middle.color(), location: 0.72),
                    .init(color: StageRGB.mix(middle, glow, 0.45).color(), location: 1),
                ]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: frame.height)))
        context.fill(
            Path(full),
            with: .radialGradient(
                Gradient(colors: [glow.color(0.28), glow.color(0)]),
                center: CGPoint(x: frame.width / 2, y: frame.height * 1.15), startRadius: 0,
                endRadius: frame.height * 0.6))
    }

    /// Printed dots drifting down behind everything at a third of the climb, and a film strip
    /// down the left edge moving with it.
    private func drawBackdrop(_ context: inout GraphicsContext, _ frame: StageFrame, rise: Double) {
        let unit = frame.unit
        let full = CGRect(origin: .zero, size: frame.size)
        let climbed = CGFloat(rise) * frame.height
        var dots = context
        dots.addFilter(.colorMultiply(frame.palette.ink.color(0.07)))
        dots.fill(
            Path(full),
            with: .tiledImage(
                Image(nsImage: StageScreen.tiles[1]),
                origin: CGPoint(x: 0, y: (climbed * 0.35).truncatingRemainder(dividingBy: 20 * unit)),
                scale: 2 * unit))

        let left = 18 * unit
        let width = 70 * unit
        context.fill(
            Path(CGRect(x: left, y: 0, width: width, height: frame.height)),
            with: .color(.black.opacity(0.42)))
        let period = 52 * unit
        let shift = climbed.truncatingRemainder(dividingBy: period)
        var holes = Path()
        var y = shift - period
        var k = Int((climbed / period).rounded(.down))
        while y < frame.height + period {
            for hy in [y + 6 * unit, y + 32 * unit] {
                holes.addRoundedRect(
                    in: CGRect(x: left + 5 * unit, y: hy, width: 8 * unit, height: 12 * unit),
                    cornerSize: CGSize(width: 2 * unit, height: 2 * unit))
                holes.addRoundedRect(
                    in: CGRect(x: left + width - 13 * unit, y: hy, width: 8 * unit, height: 12 * unit),
                    cornerSize: CGSize(width: 2 * unit, height: 2 * unit))
            }
            let tint = Self.pastels[((k % Self.pastels.count) + Self.pastels.count) % Self.pastels.count]
            context.fill(
                Path(
                    CGRect(
                        x: left + 19 * unit, y: y + 5 * unit, width: width - 38 * unit,
                        height: period - 10 * unit)),
                with: .color(tint.color(0.32)))
            y += period
            k -= 1
        }
        context.fill(holes, with: .color(frame.palette.ink.color(0.5)))
    }

    /// A vermilion seal reading 花火, HANABI down the right edge, three coloured dots and a
    /// corner mark low down.
    private func drawOverlay(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let unit = frame.unit
        let ink = frame.palette.ink
        var seal = context
        seal.translateBy(x: 128 * unit, y: frame.height * 0.16)
        seal.rotate(by: .degrees(-4))
        let box = CGRect(x: -20 * unit, y: -26 * unit, width: 40 * unit, height: 52 * unit)
        seal.fill(
            Path(roundedRect: box, cornerRadius: 6 * unit),
            with: .color(Color(.sRGB, red: 0.86, green: 0.22, blue: 0.2, opacity: 0.85)))
        for (k, character) in ["花", "火"].enumerated() {
            StageText.draw(
                &seal, character, font: StageText.serif(17 * unit, .bold), color: .white,
                at: CGPoint(x: 0, y: CGFloat(k) * 20 * unit - 10 * unit))
        }
        for (k, letter) in "HANABI".enumerated() {
            StageText.draw(
                &context, String(letter), font: .system(size: 11 * unit, weight: .semibold),
                color: ink.color(0.4),
                at: CGPoint(x: frame.width - 34 * unit, y: frame.height * 0.38 + CGFloat(k) * 17 * unit))
        }
        let low = frame.height - max(150, frame.height * 0.2)
        for k in 0..<3 {
            let c = CGPoint(x: 128 * unit + CGFloat(k) * 14 * unit, y: low)
            context.fill(
                Path(
                    ellipseIn: CGRect(x: c.x - 4 * unit, y: c.y - 4 * unit, width: 8 * unit, height: 8 * unit)
                ),
                with: .color(Self.pastels[[0, 2, 4][k]].color(0.85)))
        }
        var line = Path()
        line.move(to: CGPoint(x: 128 * unit + 40 * unit, y: low))
        line.addLine(to: CGPoint(x: 128 * unit + 130 * unit, y: low))
        line.move(to: CGPoint(x: frame.width - 60 * unit, y: low - 18 * unit))
        line.addLine(to: CGPoint(x: frame.width - 60 * unit, y: low))
        line.addLine(to: CGPoint(x: frame.width - 78 * unit, y: low))
        context.stroke(line, with: .color(ink.color(0.4)), lineWidth: 1)
    }

    // MARK: fireworks

    private static func life(_ shell: Shell) -> Double {
        switch shell {
        case .peony: return 1.8
        case .chrysanthemum: return 2.2
        case .willow: return 3.2
        case .ring: return 1.6
        }
    }

    /// A shell, worked out from its age alone: each star flies out against drag and sinks
    /// under gravity, trailing a streak and fading; before it bursts, the shell climbs on its
    /// trail.
    private func drawBurst(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ burst: Burst, rise: Double
    ) {
        let age = frame.time - burst.at
        let life = Self.life(burst.shell)
        guard age > -burst.climb, age < life else { return }
        let unit = frame.unit
        let h = frame.height
        let origin = screen(frame, x: CGFloat(burst.x) * frame.width, height: burst.y, rise: rise)
        var light = context
        light.blendMode = .plusLighter

        if age < 0 {
            // Climbing: fast off the ground, slowing toward the top.
            let p = 1 + age / burst.climb
            func height(_ q: Double) -> Double { burst.y - 0.85 * pow(1 - StageMotion.clamp(q), 2) }
            let head = screen(
                frame, x: origin.x + CGFloat(sin(age * 31)) * 1.5 * unit, height: height(p), rise: rise)
            let tail = screen(frame, x: origin.x, height: height(p - 0.14), rise: rise)
            var trail = Path()
            trail.move(to: tail)
            trail.addLine(to: head)
            let color = burst.colors[0]
            light.stroke(
                trail,
                with: .linearGradient(
                    Gradient(colors: [color.color(0), color.color(0.9)]), startPoint: tail, endPoint: head),
                lineWidth: 2 * unit)
            var sparks = StageDots(levels: 4)
            var random = StageRandom(seed: burst.seed &+ UInt64(max(0, (frame.time * 20).rounded())))
            for _ in 0..<6 {
                let back = CGFloat(random.next()) * (tail.y - head.y)
                sparks.add(
                    CGPoint(x: head.x + CGFloat(random.signed()) * 4 * unit, y: head.y + back),
                    radius: 1 * unit, alpha: random.next())
            }
            sparks.fill(&light, color)
            return
        }

        let drag = 2.2
        let gravity = burst.shell == .willow ? 0.3 : 0.13
        let streak = burst.shell == .peony || burst.shell == .ring ? 0.07 : 0.2
        // Bright for most of its life, then gone quickly.
        let fade = pow(1 - age / life, 0.75)
        func offset(_ direction: (x: Double, y: Double), _ speed: Double, _ tau: Double) -> CGPoint {
            let travel = speed * (1 - exp(-drag * tau)) / drag
            return CGPoint(
                x: CGFloat(direction.x * travel) * h,
                y: CGFloat(-direction.y * travel + gravity * tau * tau / 2) * h)
        }
        var random = StageRandom(seed: burst.seed)
        let tilt = random.next() * Double.pi
        var trails = [Path(), Path()]
        var heads = [StageDots(levels: 6), StageDots(levels: 6)]
        for i in 0..<burst.count {
            var direction: (x: Double, y: Double)
            var speed = burst.radius * drag
            let spin = random.next()
            let depth = random.signed()
            let jitter = random.next()
            let second = random.next() < 0.3
            switch burst.shell {
            case .ring:
                let a = Double(i) / Double(burst.count) * 2 * Double.pi
                let x = cos(a)
                let y = sin(a) * 0.45
                direction = (x * cos(tilt) - y * sin(tilt), x * sin(tilt) + y * cos(tilt))
            default:
                // Directions spread over a sphere, seen from the side.
                let a = spin * 2 * Double.pi
                let r = (1 - depth * depth).squareRoot()
                direction = (cos(a) * r, sin(a) * r)
                speed *= burst.shell == .willow ? 0.7 + 0.3 * jitter : 0.85 + 0.3 * jitter
            }
            let now = offset(direction, speed, age)
            let before = offset(direction, speed, max(0, age - streak))
            let index = second ? 1 : 0
            trails[index].move(to: CGPoint(x: origin.x + before.x, y: origin.y + before.y))
            trails[index].addLine(to: CGPoint(x: origin.x + now.x, y: origin.y + now.y))
            let flicker = burst.shell == .peony ? 1 : 0.65 + 0.35 * sin(age * 40 + Double(i))
            heads[index].add(
                CGPoint(x: origin.x + now.x, y: origin.y + now.y), radius: 2 * unit, alpha: fade * flicker)
        }
        for index in 0..<2 {
            let color = burst.colors[min(index, burst.colors.count - 1)]
            light.stroke(trails[index], with: .color(color.color(0.8 * fade)), lineWidth: 1.6 * unit)
            heads[index].fill(&light, StageRGB.mix(color, StageRGB(1, 1, 1), 0.4))
        }
        if age < 0.3 {
            let r = CGFloat(burst.radius) * h * 0.45
            light.fill(
                Path(ellipseIn: CGRect(x: origin.x - r, y: origin.y - r, width: r * 2, height: r * 2)),
                with: .radialGradient(
                    Gradient(colors: [burst.colors[0].color(0.5 * (1 - age / 0.3)), burst.colors[0].color(0)]
                    ),
                    center: origin, startRadius: 0, endRadius: r))
        }
    }

    /// With nothing sung for a while, the show goes on: a shell every couple of seconds.
    private func interludeBursts(_ frame: StageFrame) -> [Burst] {
        guard frame.inInterlude || frame.lyrics.lines.isEmpty else { return [] }
        let slot = 1.8
        let now = Int((frame.time / slot).rounded(.down))
        var bursts: [Burst] = []
        for n in (now - 2)...now {
            var random = StageRandom(seed: StageRandom.hash("\(frame.sheetID)|hanabi-interlude|\(n)"))
            let at = Double(n) * slot + random.next() * 0.6
            bursts.append(
                Burst(
                    at: at, x: 0.18 + random.next() * 0.64, y: rise(at: at) + 0.1 + random.next() * 0.25,
                    shell: Shell.allCases[Int(random.next() * 4) % 4], radius: 0.16 + random.next() * 0.14,
                    colors: [
                        Self.pastels[Int(random.next() * 6) % 6], Self.pastels[Int(random.next() * 6) % 6],
                    ],
                    seed: StageRandom.hash("\(n)|burst"), climb: 0.7, count: 70))
        }
        return bursts
    }

    // MARK: words

    private func drawWords(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int, _ built: Built, rise: Double
    ) {
        let shot = program.shots[index]
        let t = frame.time
        let unit = frame.unit
        let anchor = screen(frame, x: frame.width / 2, height: built.height, rise: rise)
        let palette = frame.palette
        let shadow = StageRGB.mix(palette.deep, StageRGB(0, 0, 0), 0.4)

        // One long band behind the whole line, for that plate style.
        if built.plate == 1, let first = built.glyphs.first, let last = built.glyphs.last {
            let grow = StageMotion.easeOut((t - shot.start) / 0.5)
            let leave = StageMotion.clamp((t - (shot.end - 0.35)) / 0.4)
            if grow > 0, leave < 1 {
                let minX = built.glyphs.map { $0.offset.x - $0.width / 2 }.min() ?? first.offset.x
                let maxX = built.glyphs.map { $0.offset.x + $0.width / 2 }.max() ?? last.offset.x
                let minY = built.glyphs.map { $0.offset.y - $0.size * 0.6 }.min() ?? 0
                let maxY = built.glyphs.map { $0.offset.y + $0.size * 0.6 }.max() ?? 0
                let pad = first.size * 0.35
                let band = CGRect(
                    x: minX - pad, y: minY - pad * 0.4, width: (maxX - minX + pad * 2) * CGFloat(grow),
                    height: maxY - minY + pad * 0.8)
                var plate = context
                plate.opacity *= 1 - leave
                plate.translateBy(x: anchor.x, y: anchor.y - 60 * unit * CGFloat(StageMotion.easeIn(leave)))
                plate.rotate(by: .degrees(built.tilt))
                plate.fill(
                    Path(roundedRect: band.offsetBy(dx: 5 * unit, dy: 5 * unit), cornerRadius: 6 * unit),
                    with: .color(shadow.color(0.6)))
                plate.fill(
                    Path(roundedRect: band, cornerRadius: 6 * unit), with: .color(first.tint.color(0.92)))
            }
        }

        for glyph in built.glyphs {
            let enterAt = shot.start + Double(glyph.order) * 0.035
            let e = StageMotion.clamp((t - enterAt) / 0.45)
            guard e > 0 else { continue }
            let leaveAt = shot.end - 0.35 + Double(glyph.order) * 0.02
            let leave = StageMotion.clamp((t - leaveAt) / 0.4)
            guard leave < 1 else { continue }

            var scale: CGFloat = 1
            var dx: CGFloat = 0
            var dy: CGFloat = 0
            var rotation = glyph.turn
            var opacity = 1.0
            switch built.entrance {
            case 0:
                scale = CGFloat(StageMotion.easeOutBack(e))
            case 1:
                dy = -40 * unit * CGFloat(1 - StageMotion.easeOutBack(e))
                opacity = min(1, e * 3)
            case 2:
                rotation += -90 * (1 - StageMotion.easeOut(e))
                scale = CGFloat(StageMotion.easeOut(e))
            case 3:
                dx = -30 * unit * CGFloat(1 - StageMotion.easeOut(e))
                opacity = e
            default:
                scale = 1.6 - 0.6 * CGFloat(StageMotion.easeOut(e))
                opacity = min(1, e * 3)
                if e >= 1 {
                    let shake = max(0, 1 - (t - enterAt - 0.45) / 0.2)
                    dx = CGFloat(sin(t * 90)) * 2 * unit * CGFloat(shake)
                }
            }
            // Sung: a jump and the accent colour.
            let state = StageMotion.state(of: glyph.piece.word, at: t)
            let since = t - glyph.piece.word.start
            if state != .waiting, since < 0.35 {
                dy -= 12 * unit * CGFloat(sin(Double.pi * since / 0.35))
                scale *= 1 + 0.12 * CGFloat(sin(Double.pi * since / 0.35))
            }
            dy -= 70 * unit * CGFloat(StageMotion.easeIn(leave))
            rotation += 20 * leave
            opacity *= 1 - leave

            let centre = CGPoint(x: anchor.x + glyph.offset.x + dx, y: anchor.y + glyph.offset.y + dy)
            var layer = context
            layer.opacity *= opacity
            layer.translateBy(x: centre.x, y: centre.y)
            layer.rotate(by: .degrees(rotation))
            layer.scaleBy(x: scale, y: scale)
            let side = glyph.size * 1.22
            let plateRect = CGRect(
                x: -max(side, glyph.width + glyph.size * 0.3) / 2, y: -side / 2,
                width: max(side, glyph.width + glyph.size * 0.3), height: side)
            let tint = state == .active ? StageRGB.mix(glyph.tint, palette.accent, 0.6) : glyph.tint
            switch built.plate {
            case 0:
                layer.fill(
                    Path(
                        roundedRect: plateRect.offsetBy(dx: 4 * unit, dy: 4 * unit), cornerRadius: side * 0.22
                    ), with: .color(shadow.color(0.6)))
                layer.fill(
                    Path(roundedRect: plateRect, cornerRadius: side * 0.22), with: .color(tint.color(0.95)))
            case 2:
                // A round sticker for a character, a pill for a longer word.
                let pill = plateRect.height / 2
                layer.fill(
                    Path(roundedRect: plateRect.offsetBy(dx: 4 * unit, dy: 4 * unit), cornerRadius: pill),
                    with: .color(shadow.color(0.6)))
                layer.fill(Path(roundedRect: plateRect, cornerRadius: pill), with: .color(tint.color(0.95)))
            case 3:
                layer.stroke(
                    Path(roundedRect: plateRect, cornerRadius: 4 * unit), with: .color(tint.color()),
                    lineWidth: 2.5 * unit)
            default:
                break
            }
            let font = Font.system(size: glyph.size, weight: .heavy, design: .rounded)
            StageText.draw(
                &layer, glyph.piece.text, font: font, color: shadow.color(0.85),
                at: CGPoint(x: 3 * unit, y: 3 * unit))
            StageText.draw(
                &layer, glyph.piece.text, font: font,
                color: built.plate == 3 ? tint.color() : .white, at: .zero)
        }
    }

    // MARK: building

    private func prepare(_ frame: StageFrame) {
        guard frame.sheetID != programKey else { return }
        programKey = frame.sheetID
        program = StageProgram(frame.lyrics, pairing: false)
        climbs = program.shots.map { $0.start - 0.45 }
    }

    private func build(_ context: GraphicsContext, _ frame: StageFrame, _ index: Int) -> Built {
        let shot = program.shots[index]
        let unit = frame.unit
        var random = StageRandom(seed: StageRandom.hash("\(frame.sheetID)|hanabi|\(index)"))
        // Where the line hangs: the height the camera reaches for it, less half its drift.
        let height = Double(index + 1) - 0.02
        let palette = frame.palette
        let festival = Self.pastels + [StageRGB.mix(palette.accent, StageRGB(1, 1, 1), 0.3)]

        let pieces = shot.lines.flatMap { StageText.pieces(of: frame.lyrics.lines[$0], splitCJK: true) }
        let vertical =
            pieces.count <= 10 && pieces.allSatisfy { $0.cjk && $0.text.count == 1 } && random.next() < 0.3
        var size = 54 * unit
        var glyphs: [Glyph] = []
        let base = Int(random.next() * Double(Self.pastels.count))
        func tint(_ k: Int) -> StageRGB { Self.pastels[(base + k) % Self.pastels.count] }
        if vertical {
            let step = size * 1.3
            let top = -CGFloat(pieces.count - 1) * step / 2
            for (k, piece) in pieces.enumerated() {
                glyphs.append(
                    Glyph(
                        piece: piece, offset: CGPoint(x: 0, y: top + CGFloat(k) * step), size: size,
                        width: size,
                        order: k, tint: tint(k), turn: random.signed() * 6))
            }
        } else {
            var measured = StageText.measure(
                context, pieces, font: .system(size: size, weight: .heavy, design: .rounded), size: size)
            var rows = StageText.wrap(
                measured.widths.map { $0 + size * 0.3 }, gaps: measured.gaps, limit: frame.width * 0.78)
            if rows.count > 2 {
                size *= 0.75
                measured = StageText.measure(
                    context, pieces, font: .system(size: size, weight: .heavy, design: .rounded), size: size)
                rows = StageText.wrap(
                    measured.widths.map { $0 + size * 0.3 }, gaps: measured.gaps, limit: frame.width * 0.78)
            }
            let rowStep = size * 1.5
            for (r, range) in rows.enumerated() {
                let widths = range.map { measured.widths[$0] + size * 0.3 }
                let total = widths.reduce(0, +) + CGFloat(max(0, range.count - 1)) * size * 0.12
                var x = -total / 2
                let y = (CGFloat(r) - CGFloat(rows.count - 1) / 2) * rowStep
                for k in range {
                    let w = measured.widths[k] + size * 0.3
                    glyphs.append(
                        Glyph(
                            piece: pieces[k],
                            offset: CGPoint(x: x + w / 2, y: y + CGFloat(random.signed()) * size * 0.06),
                            size: size, width: measured.widths[k], order: k, tint: tint(k),
                            turn: random.signed() * 5))
                    x += w + size * 0.12
                }
            }
        }

        // The line's own shell, launched to burst as it arrives, and a small one for every word.
        var bursts: [Burst] = []
        let main = Shell.allCases[Int(random.next() * 4) % 4]
        bursts.append(
            Burst(
                at: shot.start + 0.35, x: 0.28 + random.next() * 0.44, y: height + 0.22,
                shell: main, radius: 0.26 + random.next() * 0.08,
                colors: [
                    festival[Int(random.next() * Double(festival.count)) % festival.count],
                    festival[Int(random.next() * Double(festival.count)) % festival.count],
                ],
                seed: StageRandom.hash("\(frame.sheetID)|shell|\(index)"), climb: 0.8,
                count: main == .ring ? 64 : 90))
        for glyph in glyphs where glyph.piece.text.contains(where: { $0.isLetter }) {
            guard glyph.order % 2 == 0 || !glyph.piece.cjk else { continue }
            let x = Double((frame.width / 2 + glyph.offset.x) / frame.width) + random.signed() * 0.03
            bursts.append(
                Burst(
                    at: glyph.piece.word.start, x: x,
                    y: height - Double(glyph.offset.y / frame.height) + 0.12 + random.next() * 0.05,
                    shell: random.next() < 0.5 ? .peony : .ring, radius: 0.05 + random.next() * 0.03,
                    colors: [glyph.tint, StageRGB(1, 1, 1)],
                    seed: StageRandom.hash("\(frame.sheetID)|spark|\(index)|\(glyph.order)"),
                    climb: 0, count: 22))
        }
        return Built(
            glyphs: glyphs, bursts: bursts, height: height,
            plate: Int(random.next() * 4) % 4, entrance: Int(random.next() * 5) % 5, tilt: random.signed() * 3
        )
    }
}
