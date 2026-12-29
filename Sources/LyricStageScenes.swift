import AppKit
import SwiftUI

// More of the stage's themes (D-086): the ones built around a composition — a ring, a
// poster, a clockwork, a chat, a flight through space. Like the first six, each is Folia's
// animation of the same name drawn again from how it looks and moves (Folia is AGPL-3.0;
// none of its code is here), and each frame is decided by the song's position alone.

// MARK: - 回环 (claddagh)

/// The lyrics run round a tilted ring, every character turned along it, the one being sung
/// at the front. Each new line arrives on the far side and the ring swings it round by half
/// a turn; the line before goes to the back and fades. A short axis through the ring's
/// centre brightens and stretches with the bass.
final class CladdaghStage: StageRenderer {
    var drawsScenery: Bool { true }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private struct Layout {
        let pieces: [StagePiece]
        /// Angle of each piece from the line's first, along the ring.
        let offsets: [Double]
        let size: CGFloat
    }

    private let cache = StageLayoutCache<Layout>()
    private let tilt = -11.0 * Double.pi / 180

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let unit = frame.unit
        let rx = min(frame.width * 0.42, 560 * unit)
        let ry = rx * 0.36
        drawRing(&context, frame, rx: rx, ry: ry)

        guard let index = frame.shownIndex else {
            drawAxis(&context, frame, ry: ry)
            return
        }
        let lines = frame.lyrics.lines
        let t = frame.time

        // The ring turns half a revolution for each line, with a little overshoot as it lands.
        let turn = StageMotion.easeOutBack((t - lines[index].start) / 0.9)
        let spin = Double.pi * (Double(index) - 1 + turn)

        var glyphs: [(depth: Double, draw: (inout GraphicsContext) -> Void)] = []
        for lineIndex in [index - 1, index, index + 1] where lines.indices.contains(lineIndex) {
            let line = lines[lineIndex]
            let layout = cache.value(line.id, frame) { makeLayout(context, line, frame, rx: rx) }
            guard !layout.pieces.isEmpty else { continue }

            var presence = 1.0
            var focus: Double
            if lineIndex < index {
                focus = Double(layout.pieces.count)
                presence = 1 - StageMotion.easeIn(turn)
            } else if lineIndex > index {
                // The next line shows on the far side shortly before it is reached.
                focus = -0.5
                presence = StageMotion.progress(t, from: line.start - 0.6, to: line.start - 0.1)
            } else {
                focus = Self.focus(of: layout.pieces, at: t)
            }
            guard presence > 0.01 else { continue }
            let focusOffset = Self.interpolate(layout.offsets, at: focus)
            let base = Double(lineIndex) * Double.pi - spin

            for (pieceIndex, piece) in layout.pieces.enumerated() {
                let theta = Double.pi / 2 + base - (layout.offsets[pieceIndex] - focusOffset)
                let depth = sin(theta)
                let near = (depth + 1) / 2
                let local = CGPoint(x: CGFloat(cos(theta)) * rx, y: CGFloat(sin(theta)) * ry)
                let point = CGPoint(
                    x: frame.centre.x + local.x * CGFloat(cos(tilt)) - local.y * CGFloat(sin(tilt)),
                    y: frame.centre.y + local.x * CGFloat(sin(tilt)) + local.y * CGFloat(cos(tilt)))
                // Along the ring in reading order, kept the right way up.
                var angle = atan2(-Double(ry) * cos(theta), Double(rx) * sin(theta)) + tilt
                if angle > Double.pi / 2 { angle -= Double.pi }
                if angle < -Double.pi / 2 { angle += Double.pi }

                let state =
                    lineIndex == index
                    ? StageMotion.state(of: piece.word, at: t, minimum: 0.2)
                    : (lineIndex < index ? StagePieceState.passed : .waiting)
                let palette = frame.palette
                let color: StageRGB
                var glow = 0.0
                var opacity = (0.22 + 0.78 * pow(near, 1.6)) * presence
                switch state {
                case .waiting:
                    color = palette.ink
                    opacity *= 0.42
                case .active:
                    color = palette.accent
                    glow = 1
                case .passed:
                    color = palette.ink
                }
                let scale = CGFloat(0.5 + 0.5 * near)
                // Where the ring turns away the type is seen edge on: as narrow as the ring's
                // own spacing there, so neighbours never run into each other.
                let squash = CGFloat(
                    (pow(sin(theta), 2) + pow(Double(ry / rx) * cos(theta), 2)).squareRoot())
                let font = StageText.serif(layout.size)
                let text = piece.text
                let rotation = angle * 180 / Double.pi
                let glowColor = palette.accent.color(0.85)
                let glowRadius = 18 * unit * CGFloat(glow)
                let paint: (inout GraphicsContext) -> Void = { context in
                    StageText.draw(
                        &context, text, font: font, color: color.color(), at: point,
                        scale: scale, rotation: rotation, opacity: opacity,
                        glow: glow > 0 ? glowColor : nil, glowRadius: glowRadius, squash: squash)
                }
                glyphs.append((depth: depth, draw: paint))
            }
        }

        // Far side first, the axis between the halves, the near side on top.
        let sorted = glyphs.sorted { $0.depth < $1.depth }
        for glyph in sorted where glyph.depth < 0 { glyph.draw(&context) }
        drawAxis(&context, frame, ry: ry)
        for glyph in sorted where glyph.depth >= 0 { glyph.draw(&context) }
    }

    /// The fractional piece being sung: whole numbers at each piece's start, moving
    /// smoothly through it, so the ring rolls rather than steps.
    static func focus(of pieces: [StagePiece], at time: Double) -> Double {
        guard let first = pieces.first else { return 0 }
        if time < first.word.start {
            return -0.5 + 0.5 * StageMotion.progress(time, from: first.word.start - 0.6, to: first.word.start)
        }
        for (index, piece) in pieces.enumerated().reversed() where time >= piece.word.start {
            let next = index + 1 < pieces.count ? pieces[index + 1].word.start : piece.word.end
            let span = max(0.05, next - piece.word.start)
            return Double(index) + min(1, (time - piece.word.start) / span)
        }
        return 0
    }

    static func interpolate(_ values: [Double], at position: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        if position <= 0 {
            let step = values.count > 1 ? values[1] - values[0] : 0.1
            return values[0] + position * step
        }
        let lower = min(values.count - 1, Int(position))
        let upper = min(values.count - 1, lower + 1)
        let fraction = position - Double(lower)
        if lower == upper {
            let step = values.count > 1 ? values[lower] - values[lower - 1] : 0.1
            return values[lower] + fraction * step
        }
        return values[lower] + (values[upper] - values[lower]) * fraction
    }

    private func makeLayout(
        _ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame, rx: CGFloat
    ) -> Layout {
        let pieces = StageText.pieces(of: line, splitCJK: true)
        var size = min(68 * frame.unit, max(40, frame.width * 0.046))
        var offsets: [Double] = []
        // Keep the line within about two thirds of the ring, smaller type if it must.
        for _ in 0..<4 {
            let font = StageText.serif(size)
            let measured = StageText.measure(context, pieces, font: font, size: size)
            offsets = []
            var along: CGFloat = 0
            for index in pieces.indices {
                offsets.append(Double((along + measured.widths[index] / 2) / rx))
                along += measured.widths[index] + measured.gaps[index] + size * 0.04
            }
            if Double(along / rx) <= 4.25 { break }
            size *= 0.82
        }
        return Layout(pieces: pieces, offsets: offsets, size: size)
    }

    private func drawRing(_ context: inout GraphicsContext, _ frame: StageFrame, rx: CGFloat, ry: CGFloat) {
        var layer = context
        layer.translateBy(x: frame.centre.x, y: frame.centre.y)
        layer.rotate(by: .radians(tilt))
        layer.stroke(
            Path(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)),
            with: .color(frame.palette.ink.color(0.07)), lineWidth: 1)
    }

    private func drawAxis(_ context: inout GraphicsContext, _ frame: StageFrame, ry: CGFloat) {
        let bass = frame.band(0) * frame.band(0)
        let power = max(frame.band(0), frame.band(3))
        let ratio = StageMotion.clamp((power - 0.02) / 0.58)
        let color = StageRGB.mix(frame.palette.ink, frame.palette.accent, ratio).color(0.2 + 0.75 * ratio)
        let half = ry * 1.05 * CGFloat(1 + bass * 1.5)
        let width = 2 * CGFloat(1 + bass * 0.5)
        var layer = context
        layer.translateBy(x: frame.centre.x, y: frame.centre.y)
        layer.rotate(by: .radians(tilt + Double.pi / 2))
        layer.fill(
            Path(CGRect(x: -half, y: -width / 2, width: half * 2, height: width)),
            with: .linearGradient(
                Gradient(stops: [
                    .init(color: color.opacity(0), location: 0),
                    .init(color: color, location: 0.2),
                    .init(color: color, location: 0.8),
                    .init(color: color.opacity(0), location: 1),
                ]),
                startPoint: CGPoint(x: -half, y: 0), endPoint: CGPoint(x: half, y: 0)))
    }
}

// MARK: - 莫奈 (monet)

/// A poster: the sleeve blurred into a painted ground, the song's name set large at the top
/// left, the sleeve itself on the right, and the words in a rail that scrolls the way Apple
/// Music's does — the line being sung full size and filling in as it is sung, the others
/// smaller, fainter and softer the further away they are.
final class MonetStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { false }

    private struct Row {
        let range: Range<Int>
        let width: CGFloat
    }

    private struct Layout {
        let pieces: [StagePiece]
        let widths: [CGFloat]
        let gaps: [CGFloat]
        let rows: [Row]
        let height: CGFloat
    }

    private let cache = StageLayoutCache<Layout>()
    private var decorKey = ""
    private var dabs: [(x: Double, y: Double, r: Double, phase: Double, hue: Bool)] = []

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let unit = frame.unit
        let palette = frame.palette
        let full = CGRect(origin: .zero, size: frame.size)

        // The painted ground: the blurred sleeve, darkened toward the text side.
        if let backdrop = frame.track.backdrop ?? frame.track.artwork {
            StageArt.draw(&context, backdrop, filling: full.insetBy(dx: -40, dy: -40))
            context.fill(Path(full), with: .color(palette.deep.color(0.5)))
        }
        context.fill(
            Path(full),
            with: .linearGradient(
                Gradient(colors: [palette.deep.color(0.8), palette.deep.color(0.15)]),
                startPoint: CGPoint(x: 0, y: frame.height / 2),
                endPoint: CGPoint(x: frame.width, y: frame.height / 2)))
        drawDabs(&context, frame)

        // The sleeve on the right, a little turned, as a print laid on the poster.
        let margin = frame.width * 0.07
        if let artwork = frame.track.artwork {
            let side = min(frame.height * 0.46, frame.width * 0.3)
            let rect = CGRect(
                x: frame.width - margin - side, y: frame.height * 0.42 - side / 2, width: side, height: side)
            var print = context
            print.translateBy(x: rect.midX, y: rect.midY)
            print.rotate(by: .degrees(-2.5 + sin(frame.clock * 0.3) * 0.6))
            let local = CGRect(x: -side / 2, y: -side / 2, width: side, height: side)
            print.addFilter(.shadow(color: .black.opacity(0.45), radius: 24 * unit, y: 10 * unit))
            StageArt.draw(
                &print, artwork, filling: local, clip: Path(roundedRect: local, cornerRadius: 10 * unit))
        }

        // The poster's heading.
        let titleSize = min(64 * unit, frame.width * 0.045)
        let headingTop = frame.height * 0.11
        StageText.draw(
            &context, frame.track.artist.uppercased(), font: StageText.sans(15 * unit, .semibold),
            color: palette.ink.color(0.7), at: CGPoint(x: margin, y: headingTop), anchor: .topLeading)
        StageText.draw(
            &context, frame.track.title, font: StageText.serif(titleSize, .bold),
            color: palette.ink.color(0.96), at: CGPoint(x: margin, y: headingTop + 24 * unit),
            anchor: .topLeading)
        if !frame.track.album.isEmpty {
            StageText.draw(
                &context, frame.track.album, font: StageText.sans(13 * unit),
                color: palette.ink.color(0.5),
                at: CGPoint(x: margin, y: headingTop + 34 * unit + titleSize * 1.15), anchor: .topLeading)
        }

        drawRail(&context, frame, left: margin, width: frame.width * 0.5)
    }

    private func drawRail(
        _ context: inout GraphicsContext, _ frame: StageFrame, left: CGFloat, width: CGFloat
    ) {
        let lines = frame.lyrics.lines
        guard !lines.isEmpty else { return }
        let unit = frame.unit
        let palette = frame.palette
        let size = 40 * unit
        let t = frame.time
        let index = frame.currentIndex ?? -1
        // The rail eases up a line's height when a new line begins.
        let move = index >= 0 ? StageMotion.easeOut((t - lines[index].start) / 0.6) : 1
        let anchorY = frame.height * 0.6

        // Heights of the lines around the current one, then their places.
        var items: [(index: Int, offset: Int)] = []
        for offset in -4...4 {
            let lineIndex = index + offset
            if lines.indices.contains(lineIndex) { items.append((lineIndex, offset)) }
        }
        var heights: [Int: CGFloat] = [:]
        for item in items {
            let layout = cache.value(lines[item.index].id, frame) {
                makeLayout(context, lines[item.index], frame, width: width, size: size)
            }
            let scale =
                item.offset == 0 ? 1 : max(0.68, min(0.92, 0.92 * pow(0.9, Double(abs(item.offset) - 1))))
            let translationHeight: CGFloat = lines[item.index].translation == nil ? 0 : size * 0.7
            heights[item.index] = layout.height * CGFloat(scale) + translationHeight * CGFloat(scale)
        }
        func gap(_ a: Int, _ b: Int) -> CGFloat { (a == 0 || b == 0) ? size * 0.49 : size * 0.38 }

        var tops: [Int: CGFloat] = [:]
        if index >= 0 {
            tops[index] = anchorY - (heights[index] ?? 0) / 2
        }
        var cursor = index >= 0 ? (tops[index] ?? anchorY) : anchorY
        for offset in stride(from: -1, through: -4, by: -1) {
            let lineIndex = index + offset
            guard let height = heights[lineIndex] else { break }
            cursor -= gap(offset, offset + 1) + height
            tops[lineIndex] = cursor
        }
        cursor = index >= 0 ? (tops[index] ?? anchorY) + (heights[index] ?? 0) : anchorY
        for offset in 1...4 {
            let lineIndex = index + offset
            guard let height = heights[lineIndex] else { break }
            cursor += gap(offset - 1, offset)
            tops[lineIndex] = cursor
            cursor += height
        }
        // Before the move completes, everything sits where it was: one line lower.
        let previousHeight = index >= 1 ? (heights[index - 1] ?? 0) + gap(-1, 0) : 0
        let shift = previousHeight * CGFloat(1 - move)

        for item in items {
            guard let top = tops[item.index] else { continue }
            let line = lines[item.index]
            let layout = cache.value(line.id, frame) {
                makeLayout(context, line, frame, width: width, size: size)
            }
            let distance = abs(item.offset)
            let active = item.offset == 0
            let waiting = item.offset > 0
            let scale = CGFloat(active ? 1 : max(0.68, min(0.92, 0.92 * pow(0.9, Double(distance - 1)))))
            let opacity: Double
            let blur: CGFloat
            if active {
                opacity = 1
                blur = 0
            } else if waiting {
                opacity = max(0.36, 0.72 - Double(distance - 1) * 0.18)
                blur = distance == 1 ? 0.7 : CGFloat(1.8 + Double(distance - 2) * 0.8)
            } else {
                opacity = max(0.28, 0.52 - Double(distance - 1) * 0.12)
                blur = CGFloat(1.1 + Double(distance - 1) * 0.7)
            }
            // Fade the rail out toward its top and bottom edges.
            let y = top + shift
            let edge = StageMotion.clamp(
                Double(min(y - frame.height * 0.24, frame.height * 0.95 - y) / (size * 2)))
            guard edge > 0.01 else { continue }

            var layer = context
            layer.opacity = opacity * edge
            if blur > 0.3 { layer.addFilter(.blur(radius: blur)) }
            layer.translateBy(x: left, y: y)
            layer.scaleBy(x: scale, y: scale)
            let font = StageText.sans(size, active ? .semibold : .medium)
            var rowY: CGFloat = 0
            for row in layout.rows {
                var x: CGFloat = 0
                for pieceIndex in row.range {
                    let piece = layout.pieces[pieceIndex]
                    let point = CGPoint(x: x, y: rowY + size * 0.6)
                    if active {
                        let progress = StageMotion.progress(t, from: piece.word.start, to: piece.word.end)
                        let sung = StageMotion.state(of: piece.word, at: t) != .waiting
                        StageText.drawSweep(
                            &layer, piece.text, font: font, width: layout.widths[pieceIndex],
                            base: palette.ink.color(0.34), lit: palette.ink.color(),
                            progress: sung ? max(progress, 0.02) : 0, at: point,
                            glow: palette.ink.color(0.35), glowRadius: 6)
                    } else {
                        StageText.draw(
                            &layer, piece.text, font: font,
                            color: palette.ink.color(waiting ? 0.46 : 0.36), at: point, anchor: .leading)
                    }
                    x += layout.widths[pieceIndex] + layout.gaps[pieceIndex]
                }
                rowY += size * 1.2
            }
            if let translation = line.translation {
                StageText.draw(
                    &layer, translation, font: StageText.sans(size * 0.48, .medium),
                    color: palette.subtitle.color(active ? 0.85 : 0.5),
                    at: CGPoint(x: 0, y: rowY + size * 0.42), anchor: .leading)
            }
        }
    }

    private func makeLayout(
        _ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame, width: CGFloat, size: CGFloat
    ) -> Layout {
        let pieces = StageText.pieces(of: line, splitCJK: true)
        let measured = StageText.measure(context, pieces, font: StageText.sans(size, .semibold), size: size)
        let ranges = StageText.wrap(measured.widths, gaps: measured.gaps, limit: width)
        let rows = ranges.map { range -> Row in
            var rowWidth: CGFloat = 0
            for index in range {
                rowWidth +=
                    measured.widths[index] + (index == range.upperBound - 1 ? 0 : measured.gaps[index])
            }
            return Row(range: range, width: rowWidth)
        }
        return Layout(
            pieces: pieces, widths: measured.widths, gaps: measured.gaps, rows: rows,
            height: CGFloat(max(1, rows.count)) * size * 1.2)
    }

    /// Soft dabs of colour drifting over the ground, as the brushwork the name promises.
    private func drawDabs(_ context: inout GraphicsContext, _ frame: StageFrame) {
        if decorKey != frame.track.title {
            decorKey = frame.track.title
            var random = StageRandom(seed: StageRandom.hash(frame.track.title + "monet"))
            dabs = (0..<14).map { _ in
                (
                    x: random.next(), y: random.next(), r: 30 + random.next() * 90,
                    phase: random.next() * 6.28, hue: random.next() > 0.5
                )
            }
        }
        let unit = frame.unit
        for dab in dabs {
            let drift = CGFloat(sin(frame.clock * 0.13 + dab.phase)) * 24 * unit
            let r = CGFloat(dab.r) * unit
            let x = CGFloat(dab.x) * frame.width + drift
            let y = CGFloat(dab.y) * frame.height - drift * 0.6
            let color = dab.hue ? frame.palette.accent : frame.palette.subtitle
            context.fill(
                Path(ellipseIn: CGRect(x: x - r, y: y - r * 0.7, width: r * 2, height: r * 1.4)),
                with: .radialGradient(
                    Gradient(colors: [color.color(0.12), color.color(0)]),
                    center: CGPoint(x: x, y: y), startRadius: 0, endRadius: r))
        }
    }
}

// MARK: - 时计 (pendolo)

/// Clockwork: a great escapement wheel at the left with the sleeve in its window, gears and a
/// hairspring around it, and the lyrics fanned out from it like the hours of a dial. Each new
/// line steps the wheel on by one notch — a ratchet's quick turn and small recoil — and an
/// arrow from the wheel points at the line being sung, which fills in as it is sung.
final class PendoloStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { false }

    private struct Layout {
        let pieces: [StagePiece]
        let widths: [CGFloat]
        let gaps: [CGFloat]
        let width: CGFloat
    }

    private let cache = StageLayoutCache<Layout>()
    private var starKey = ""
    private var stars: [(x: Double, y: Double, r: Double, phase: Double)] = []
    /// One notch of the wheel per line, in degrees.
    private let notch = 12.0

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let unit = frame.unit
        let palette = frame.palette
        let full = CGRect(origin: .zero, size: frame.size)
        context.fill(Path(full), with: .color(StageRGB.mix(palette.deep, StageRGB(0, 0, 0), 0.55).color()))
        drawStars(&context, frame)

        let radius = min(frame.height * 0.4, frame.width * 0.26)
        let centre = CGPoint(x: frame.width * 0.16, y: frame.height * 0.5)
        let lines = frame.lyrics.lines
        let t = frame.time
        let index = frame.currentIndex ?? -1
        // The escapement: a quick step with a little recoil when a line begins.
        let step =
            index >= 0 && lines.indices.contains(index)
            ? StageMotion.easeOutBack((t - lines[index].start) / 0.5) : 1
        let position = Double(index) - 1 + step
        let wheelTurn = position * notch * 0.5

        drawWheel(&context, frame, centre: centre, radius: radius, turn: wheelTurn)

        // The lyrics, fanned out from the wheel like the hours of a dial, one row each. The
        // line being sung shrinks into the room on the right if it must; the others may run
        // off the edge.
        let textRadius = radius + frame.width * 0.05
        let size = min(56 * unit, frame.width * 0.038)
        let room = frame.width - (centre.x + textRadius) - frame.width * 0.04
        for lineIndex in (index - 6)...(index + 6) where lines.indices.contains(lineIndex) {
            let line = lines[lineIndex]
            guard !line.isInterlude else { continue }
            let angle = (Double(lineIndex) - position) * notch
            let edgeFade = StageMotion.clamp((55 - abs(angle)) / 28)
            guard edgeFade > 0.01 else { continue }
            let current = lineIndex == index
            let lineSize = current ? size : size * 0.55
            let layout = cache.value(line.id * 2 + (current ? 1 : 0), frame) {
                makeLayout(context, line, size: lineSize, weight: .light)
            }
            let fit = current ? max(0.55, min(1, room / max(1, layout.width))) : 1
            var layer = context
            layer.translateBy(x: centre.x, y: centre.y)
            layer.rotate(by: .degrees(angle))
            layer.translateBy(x: textRadius, y: 0)
            layer.scaleBy(x: fit, y: fit)
            layer.opacity = edgeFade * (current ? 1 : max(0.18, 0.55 - abs(angle) / 140))
            let font = StageText.sans(lineSize, .light)
            var x: CGFloat = 0
            for (pieceIndex, piece) in layout.pieces.enumerated() {
                if current {
                    let sung = StageMotion.state(of: piece.word, at: t) != .waiting
                    let progress = StageMotion.progress(t, from: piece.word.start, to: piece.word.end)
                    StageText.drawSweep(
                        &layer, piece.text, font: font, width: layout.widths[pieceIndex],
                        base: palette.ink.color(0.38), lit: palette.ink.color(),
                        progress: sung ? max(0.02, progress) : 0, at: CGPoint(x: x, y: 0),
                        glow: palette.accent.color(0.5), glowRadius: 8 * unit)
                } else {
                    StageText.draw(
                        &layer, piece.text, font: font, color: palette.ink.color(0.8),
                        at: CGPoint(x: x, y: 0), anchor: .leading)
                }
                x += layout.widths[pieceIndex] + layout.gaps[pieceIndex]
            }
            if let translation = line.translation {
                StageText.draw(
                    &layer, translation, font: StageText.sans(lineSize * (current ? 0.4 : 0.42)),
                    color: palette.subtitle.color(current ? 0.7 : 0.5),
                    at: CGPoint(x: 0, y: lineSize * 0.95), anchor: .leading)
            }
        }

        // The arrow from the wheel to the line being sung.
        if index >= 0 {
            let arrive = StageMotion.easeOut((t - lines[index].start) / 0.5)
            let from = CGPoint(x: centre.x + radius * 0.98, y: centre.y)
            let to = CGPoint(x: centre.x + textRadius - 12 * unit, y: centre.y)
            let tip = CGPoint(x: from.x + (to.x - from.x) * CGFloat(arrive), y: centre.y)
            var arrow = Path()
            arrow.move(to: from)
            arrow.addLine(to: tip)
            arrow.move(to: CGPoint(x: tip.x - 9 * unit, y: tip.y - 5 * unit))
            arrow.addLine(to: tip)
            arrow.addLine(to: CGPoint(x: tip.x - 9 * unit, y: tip.y + 5 * unit))
            context.stroke(arrow, with: .color(palette.ink.color(0.75)), lineWidth: 1.4)
        }
    }

    private func makeLayout(
        _ context: GraphicsContext, _ line: LyricLine, size: CGFloat, weight: Font.Weight
    ) -> Layout {
        let pieces = StageText.pieces(of: line, splitCJK: true)
        let measured = StageText.measure(context, pieces, font: StageText.sans(size, weight), size: size)
        let width = measured.widths.reduce(0, +) + measured.gaps.dropLast().reduce(0, +)
        return Layout(pieces: pieces, widths: measured.widths, gaps: measured.gaps, width: width)
    }

    private func drawWheel(
        _ context: inout GraphicsContext, _ frame: StageFrame, centre: CGPoint, radius: CGFloat, turn: Double
    ) {
        let palette = frame.palette
        let line = palette.ink.color(0.5)
        let faint = palette.ink.color(0.22)

        // The window with the sleeve in it.
        let window = radius * 0.86
        let windowRect = CGRect(
            x: centre.x - window, y: centre.y - window, width: window * 2, height: window * 2)
        if let artwork = frame.track.artwork {
            StageArt.draw(
                &context, artwork, filling: windowRect, clip: Path(ellipseIn: windowRect), opacity: 0.9)
            context.fill(Path(ellipseIn: windowRect), with: .color(palette.ground.color(0.35)))
        } else {
            context.fill(
                Path(ellipseIn: windowRect),
                with: .radialGradient(
                    Gradient(colors: [palette.shape.color(0.6), palette.deep.color(0.9)]),
                    center: centre, startRadius: 0, endRadius: window))
        }

        var wheel = context
        wheel.translateBy(x: centre.x, y: centre.y)
        wheel.rotate(by: .degrees(turn))
        // The rim with its teeth.
        wheel.stroke(
            Self.gear(radius: radius, teeth: 60, depth: radius * 0.045), with: .color(line), lineWidth: 1.4)
        wheel.stroke(
            Path(
                ellipseIn: CGRect(
                    x: -radius * 0.9, y: -radius * 0.9, width: radius * 1.8, height: radius * 1.8)),
            with: .color(line), lineWidth: 1)
        wheel.stroke(
            Path(ellipseIn: CGRect(x: -window, y: -window, width: window * 2, height: window * 2)),
            with: .color(faint), lineWidth: 1)
        // Spokes and the hub.
        var spokes = Path()
        for spoke in 0..<5 {
            let angle = Double(spoke) / 5 * 2 * Double.pi
            spokes.move(
                to: CGPoint(x: CGFloat(cos(angle)) * radius * 0.22, y: CGFloat(sin(angle)) * radius * 0.22))
            spokes.addLine(to: CGPoint(x: CGFloat(cos(angle)) * window, y: CGFloat(sin(angle)) * window))
        }
        wheel.stroke(spokes, with: .color(faint), lineWidth: 1)
        wheel.stroke(
            Self.gear(radius: radius * 0.22, teeth: 16, depth: radius * 0.03), with: .color(line),
            lineWidth: 1.2)
        // Lightening holes between the spokes.
        for hole in 0..<5 {
            let angle = (Double(hole) + 0.5) / 5 * 2 * Double.pi
            let r = radius * 0.15
            let c = CGPoint(x: CGFloat(cos(angle)) * radius * 0.56, y: CGFloat(sin(angle)) * radius * 0.56)
            wheel.stroke(
                Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                with: .color(faint), lineWidth: 1)
        }

        // Two small gears turning against the wheel, and a hairspring.
        let spin = frame.clock * 18 + turn * 3
        for (angleDeg, scale, teeth, direction) in [
            (-58.0, 0.3, 18, -1.0), (52.0, 0.34, 22, -1.0), (68.0, 0.16, 12, 1.0),
        ] {
            let angle = angleDeg * Double.pi / 180
            let c = CGPoint(
                x: centre.x + CGFloat(cos(angle)) * radius * 0.92,
                y: centre.y + CGFloat(sin(angle)) * radius * 0.92)
            let r = radius * CGFloat(scale)
            var gear = context
            gear.translateBy(x: c.x, y: c.y)
            gear.rotate(by: .degrees(spin * direction / scale * 0.3))
            gear.fill(
                Path(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2)),
                with: .color(palette.deep.color(0.55)))
            gear.stroke(
                Self.gear(radius: r, teeth: teeth, depth: r * 0.12), with: .color(line), lineWidth: 1.2)
            gear.stroke(
                Path(ellipseIn: CGRect(x: -r * 0.55, y: -r * 0.55, width: r * 1.1, height: r * 1.1)),
                with: .color(faint), lineWidth: 1)
            gear.stroke(
                Path(ellipseIn: CGRect(x: -r * 0.12, y: -r * 0.12, width: r * 0.24, height: r * 0.24)),
                with: .color(line), lineWidth: 1)
        }
        var spring = Path()
        let springCentre = CGPoint(x: centre.x + radius * 0.48, y: centre.y - radius * 0.78)
        let breathe = 1 + 0.06 * sin(frame.clock * 2.6)
        for step in 0...160 {
            let a = Double(step) / 160 * 6 * Double.pi
            let r = CGFloat(2 + a * 2.1 * breathe) * frame.unit
            let p = CGPoint(x: springCentre.x + CGFloat(cos(a)) * r, y: springCentre.y + CGFloat(sin(a)) * r)
            if step == 0 { spring.move(to: p) } else { spring.addLine(to: p) }
        }
        context.stroke(spring, with: .color(faint), lineWidth: 1)
    }

    /// A gear outline: `teeth` trapezoidal teeth standing `depth` proud of a circle.
    static func gear(radius: CGFloat, teeth: Int, depth: CGFloat) -> Path {
        var path = Path()
        let count = max(3, teeth)
        for tooth in 0..<count {
            let a0 = Double(tooth) / Double(count) * 2 * Double.pi
            let pitch = 2 * Double.pi / Double(count)
            let points: [(Double, CGFloat)] = [
                (a0, radius), (a0 + pitch * 0.18, radius + depth), (a0 + pitch * 0.48, radius + depth),
                (a0 + pitch * 0.66, radius), (a0 + pitch, radius),
            ]
            for (index, point) in points.enumerated() {
                let p = CGPoint(x: CGFloat(cos(point.0)) * point.1, y: CGFloat(sin(point.0)) * point.1)
                if tooth == 0 && index == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
        }
        path.closeSubpath()
        return path
    }

    private func drawStars(_ context: inout GraphicsContext, _ frame: StageFrame) {
        if starKey != frame.sheetID {
            starKey = frame.sheetID
            var random = StageRandom(seed: StageRandom.hash(frame.sheetID + "pendolo"))
            stars = (0..<110).map { _ in
                (
                    x: 0.35 + random.next() * 0.65, y: random.next(), r: 0.5 + random.next() * 1.4,
                    phase: random.next() * 6.28
                )
            }
        }
        for star in stars {
            let twinkle = 0.35 + 0.65 * (sin(frame.clock * 1.3 + star.phase) + 1) / 2
            let r = CGFloat(star.r) * frame.unit
            let x = CGFloat(star.x) * frame.width
            let y = CGFloat(star.y) * frame.height
            context.fill(
                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                with: .color(frame.palette.ink.color(0.7 * twinkle)))
        }
    }
}

// MARK: - 群唱 (cappella)

/// A group chat. Every line is a message from one of the members — their faces are ninths of
/// the sleeve — or from "me" on the right, who opened the chat by sending the song's name.
/// A message types itself out as the line is sung, the one being sung larger with light
/// running across it, and settles smaller once the next arrives. The chat fills from the top
/// and scrolls once it is full; a pause in the singing shows as somebody typing.
final class CappellaStage: StageRenderer {
    var drawsScenery: Bool { true }
    var showsSubtitle: Bool { false }

    private struct Sender: Equatable {
        let right: Bool
        /// Which ninth of the sleeve is this member's face.
        let cell: Int
    }

    /// A message set at one size.
    private struct Bubble {
        let pieces: [StagePiece]
        let xs: [CGFloat]
        let rows: [Int]
        let widths: [CGFloat]
        let gaps: [CGFloat]
        /// Each row as one string, with its natural width, for drawing a finished message whole.
        let rowTexts: [String]
        let rowWidths: [CGFloat]
        let size: CGFloat
        let padX: CGFloat
        let padY: CGFloat
        let minHeight: CGFloat
        let translation: String?
        let translationSize: CGSize

        var lineHeight: CGFloat { size * 1.45 }
        var translationGap: CGFloat { size * 0.3 }
    }

    /// A bubble's size, the height of everything in it, and of its words alone.
    private struct Extent {
        var size = CGSize.zero
        var content: CGFloat = 0
        var text: CGFloat = 0
    }

    /// The room a message takes in the chat, and how to draw it once it is placed.
    private struct Item {
        let height: CGFloat
        let draw: (inout GraphicsContext, CGFloat) -> Void
    }

    private struct Metrics {
        let unit: CGFloat
        let left: CGFloat
        let panel: CGFloat
        let maxText: CGFloat
        let avatar: CGFloat
        let base: CGFloat
        var spacing: CGFloat { 14 * unit }
        var avatarGap: CGFloat { 12 * unit }
    }

    private static let leftCells = [0, 3, 6, 1, 4]
    private static let me = Sender(right: true, cell: 8)
    /// Who speaks next when nothing else decides it: true is "me".
    private static let turns = [false, true, false, true, true]

    private let cache = StageLayoutCache<Bubble>()

    /// The theme's serif, as Folia sets its messages in the lyrics' own font.
    private static func font(_ size: CGFloat) -> Font { StageText.serif(size, .regular) }
    private var sendersKey = "\u{0}"
    private var senders: [Int: Sender] = [:]
    private var titleKey = ""
    private var titleBubble: Bubble?

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        assignSenders(frame)
        let unit = frame.unit
        let panel = min(frame.width - 96, 960 * unit)
        let metrics = Metrics(
            unit: unit, left: (frame.width - panel) / 2, panel: panel,
            maxText: max(160, panel * 0.62 - 56 * unit), avatar: 44 * unit, base: 22 * unit)
        let top = max(84, frame.height * 0.1)
        let bottom = frame.height - max(130, frame.height * 0.15)
        let usable = bottom - top
        let lines = frame.lyrics.lines

        // Newest first, until there is more than a screenful.
        var items: [Item] = []
        var filled: CGFloat = 0
        if let typing = typingItem(frame, metrics) {
            items.append(typing)
            filled += typing.height
        }
        var reachedStart = true
        if let current = frame.currentIndex {
            for index in stride(from: current, through: 0, by: -1) {
                if filled > usable + 200 * unit {
                    reachedStart = false
                    break
                }
                guard !lines[index].isInterlude,
                    let item = messageItem(context, frame, metrics, index)
                else { continue }
                items.append(item)
                filled += item.height
            }
        }
        if reachedStart {
            let title = titleItem(context, frame, metrics)
            items.append(title)
            filled += title.height
        }

        // Down from the top while it fits; after that the newest stays at the bottom and the
        // oldest leave over the top.
        var y = filled <= usable ? top : bottom - filled
        for item in items.reversed() {
            let fade = StageMotion.clamp(Double((y - top + 60 * unit) / (60 * unit)))
            if fade > 0.01, y < frame.height + 40 {
                var layer = context
                layer.opacity *= fade
                item.draw(&layer, y)
            }
            y += item.height
        }
    }

    // MARK: messages

    private func messageItem(
        _ context: GraphicsContext, _ frame: StageFrame, _ m: Metrics, _ index: Int
    ) -> Item? {
        let lines = frame.lyrics.lines
        let line = lines[index]
        let t = frame.time
        guard let sender = senders[index] else { return nil }
        let enter = StageMotion.easeOut((t - line.start) / 0.32)
        guard enter > 0 else { return nil }
        // Large while it is being sung; it settles when the next line comes or the singing
        // has stopped for a while.
        let next = index + 1 < lines.count ? lines[index + 1].start : Double.infinity
        let settle = min(next, line.end + 1.5)
        let active = 1 - StageMotion.easeOut((t - settle) / 0.3)

        let pieces = StageText.pieces(of: line, splitCJK: true)
        let small = cache.value(line.id * 2, frame) {
            makeBubble(
                context, pieces, translation: line.translation, size: m.base * 0.94,
                padX: 16 * m.unit, padY: 12 * m.unit, minHeight: 44 * m.unit, maxText: m.maxText)
        }
        let smallExtent = Self.wholeExtent(small)
        var large: Bubble?
        var largeExtent = Extent()
        if active > 0.001 {
            let made = cache.value(line.id * 2 + 1, frame) {
                makeBubble(
                    context, pieces, translation: line.translation, size: m.base * 1.34,
                    padX: 20 * m.unit, padY: 16 * m.unit, minHeight: 64 * m.unit, maxText: m.maxText)
            }
            large = made
            largeExtent = Self.typedExtent(made, at: t, translation: Self.translationShown(made, at: t))
        }
        let size = CGSize(
            width: StageMotion.lerp(smallExtent.size.width * 0.92, largeExtent.size.width * 1.12, active),
            height: StageMotion.lerp(smallExtent.size.height * 0.92, largeExtent.size.height * 1.12, active))
        let height = (max(size.height, m.avatar) + m.spacing) * CGFloat(enter)
        let lastReveal = pieces.map(\.word.start).max() ?? line.start
        let stamp = StageMotion.easeOut((t - lastReveal - 0.15) / 0.3)
        let time = Self.timestamp(line.start)

        return Item(height: height) { context, top in
            self.drawMessage(
                &context, frame, m, sender: sender, top: top, size: size, enter: enter,
                active: active, small: small, smallExtent: smallExtent, large: large,
                largeExtent: largeExtent, stamp: stamp > 0 ? (time, stamp) : nil)
        }
    }

    /// The first message: the song's name, from "me".
    private func titleItem(_ context: GraphicsContext, _ frame: StageFrame, _ m: Metrics) -> Item {
        let title = frame.track.title.isEmpty ? "DI" : frame.track.title
        let key = "\(title)|\(Int(frame.width))x\(Int(frame.height))"
        let bubble: Bubble
        if key == titleKey, let titleBubble {
            bubble = titleBubble
        } else {
            let words = title.split(separator: " ").map {
                LyricWord(text: String($0) + " ", start: -1000, end: -999)
            }
            let line = LyricLine(
                id: -1, start: -1000, end: -999, text: title, words: words, translation: nil)
            bubble = makeBubble(
                context, StageText.pieces(of: line, splitCJK: true), translation: nil,
                size: m.base, padX: 16 * m.unit, padY: 12 * m.unit, minHeight: 44 * m.unit,
                maxText: m.maxText)
            titleKey = key
            titleBubble = bubble
        }
        let shape = Self.wholeExtent(bubble)
        return Item(height: max(shape.size.height, m.avatar) + m.spacing) { context, top in
            self.drawMessage(
                &context, frame, m, sender: Self.me, top: top, size: shape.size, enter: 1,
                active: 0, small: bubble, smallExtent: shape, large: nil,
                largeExtent: Extent(), stamp: nil)
        }
    }

    /// Somebody typing: before a line that follows a pause, from whoever will send it.
    private func typingItem(_ frame: StageFrame, _ m: Metrics) -> Item? {
        let lines = frame.lyrics.lines
        let t = frame.time
        var nextIndex = (frame.currentIndex ?? -1) + 1
        while nextIndex < lines.count, lines[nextIndex].isInterlude { nextIndex += 1 }
        guard nextIndex < lines.count, let sender = senders[nextIndex] else { return nil }
        let start = lines[nextIndex].start
        var quietSince = 0.0
        if let previous = lines[..<nextIndex].lastIndex(where: { !$0.isInterlude }) {
            quietSince = lines[previous].end
        }
        guard start - quietSince >= 1.6 else { return nil }
        let from = max(quietSince + 0.5, start - 4)
        let presence = StageMotion.easeOut((t - from) / 0.25) * StageMotion.clamp((start - t) / 0.15)
        guard presence > 0.01 else { return nil }
        let size = CGSize(width: 80 * m.unit, height: 44 * m.unit)
        return Item(height: (max(size.height, m.avatar) + m.spacing) * CGFloat(presence)) { context, top in
            self.drawTyping(&context, frame, m, sender: sender, top: top, size: size, presence: presence)
        }
    }

    /// Folia's pattern of who speaks: "me" every fifth line, a short line often carried on
    /// by whoever spoke last, otherwise the turn order with the odd swap, and each new
    /// member on the left a different ninth of the sleeve.
    private func assignSenders(_ frame: StageFrame) {
        guard frame.sheetID != sendersKey else { return }
        sendersKey = frame.sheetID
        senders = [:]
        var turn = 0
        var leftTurn = 0
        var count = 0
        var last: Sender?
        for (index, line) in frame.lyrics.lines.enumerated() where !line.isInterlude {
            var random = StageRandom(line: line, salt: 41)
            let carry = random.next()
            let swap = random.next()
            count += 1
            let short = line.text.filter { !$0.isWhitespace }.count <= 12
            let sender: Sender
            if count % 5 == 0 {
                sender = Self.me
            } else if short, let last, carry <= 0.68 {
                sender = last
            } else {
                var right = Self.turns[turn % Self.turns.count]
                turn += 1
                if swap < 0.18 { right.toggle() }
                if right {
                    sender = Self.me
                } else {
                    sender = Sender(right: false, cell: Self.leftCells[leftTurn % Self.leftCells.count])
                    leftTurn += 1
                }
            }
            senders[index] = sender
            last = sender
        }
    }

    // MARK: drawing

    private func drawMessage(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ m: Metrics, sender: Sender,
        top: CGFloat, size: CGSize, enter: Double, active: Double,
        small: Bubble, smallExtent: Extent, large: Bubble?, largeExtent: Extent,
        stamp: (text: String, alpha: Double)?
    ) {
        let unit = m.unit
        let palette = frame.palette
        let rowHeight = max(size.height, m.avatar)
        let bottomY = top + rowHeight + 22 * unit * CGFloat(1 - enter)
        let rect = CGRect(
            x: sender.right
                ? m.left + m.panel - m.avatar - m.avatarGap - size.width
                : m.left + m.avatar + m.avatarGap,
            y: bottomY - size.height, width: size.width, height: size.height)

        var layer = context
        layer.opacity *= enter * (0.82 + 0.18 * active)
        // A new message rises into place, growing slightly from its sender's corner.
        let corner = CGPoint(x: sender.right ? m.left + m.panel : m.left, y: bottomY)
        let grow = 0.98 + 0.02 * CGFloat(enter)
        layer.translateBy(x: corner.x, y: corner.y)
        layer.scaleBy(x: grow, y: grow)
        layer.translateBy(x: -corner.x, y: -corner.y)

        drawAvatar(
            &layer, frame, cell: sender.cell,
            in: CGRect(
                x: sender.right ? m.left + m.panel - m.avatar : m.left, y: bottomY - m.avatar,
                width: m.avatar, height: m.avatar))

        let fill = Self.fill(for: sender, palette)
        let ink = sender.right ? palette.deep : palette.ink
        let path = Self.bubblePath(rect, right: sender.right, unit: unit)
        if active > 0.01 {
            var lifted = layer
            lifted.addFilter(
                .shadow(
                    color: palette.accent.color(0.34 * active), radius: 24 * unit, y: 9 * unit))
            lifted.fill(path, with: .color(fill.color(sender.right ? 0.94 : 1)))
        } else {
            layer.fill(path, with: .color(fill.color(sender.right ? 0.94 : 1)))
        }
        layer.stroke(path, with: .color(StageRGB.mix(fill, palette.ink, 0.3).color(0.3)), lineWidth: 1)

        if active > 0.01 {
            // Light running across the message being sung.
            let phase = (frame.clock / 1.8).truncatingRemainder(dividingBy: 1)
            let band = max(60 * unit, rect.width * 0.35)
            let x = rect.minX - band + (rect.width + band * 2) * CGFloat(phase)
            let alpha = (sender.right ? 0.15 : 0.08) * active
            var sheen = layer
            sheen.clip(to: path)
            sheen.fill(
                Path(rect),
                with: .linearGradient(
                    Gradient(stops: [
                        .init(color: .white.opacity(0), location: 0),
                        .init(color: .white.opacity(alpha), location: 0.5),
                        .init(color: .white.opacity(0), location: 1),
                    ]),
                    startPoint: CGPoint(x: x - band, y: rect.minY),
                    endPoint: CGPoint(x: x + band, y: rect.minY + band * 0.27)))
        }

        // The words: typed out while it is the line being sung, set whole once it has settled.
        // While the bubble changes size one hands over to the other rather than both showing at
        // half strength: two layouts of the same words never line up, and crossed they read
        // as doubled type.
        if let large, active > 0.4 {
            var typed = layer
            typed.opacity *= (active - 0.4) / 0.6
            let scale = rect.width / max(1, largeExtent.size.width)
            typed.translateBy(x: rect.minX, y: rect.minY)
            typed.scaleBy(x: scale, y: scale)
            let originY = (largeExtent.size.height - largeExtent.content) / 2
            let font = Self.font(large.size)
            let typedOut = (large.pieces.map(\.word.start).max() ?? 0) + 0.22
            if frame.time >= typedOut {
                // All typed: the rows as whole strings, set the way the settled message sets
                // them, so the hand-over to the smaller size lines up.
                for (row, text) in large.rowTexts.enumerated() {
                    StageText.draw(
                        &typed, text, font: font, color: ink.color(),
                        at: CGPoint(
                            x: large.padX, y: originY + CGFloat(row) * large.lineHeight + large.lineHeight / 2),
                        anchor: .leading)
                }
            } else {
                for (index, piece) in large.pieces.enumerated() {
                    let alpha = StageMotion.clamp((frame.time - piece.word.start) / 0.22)
                    guard alpha > 0 else { continue }
                    StageText.draw(
                        &typed, piece.text, font: font, color: ink.color(),
                        at: CGPoint(
                            x: large.padX + large.xs[index],
                            y: originY + CGFloat(large.rows[index]) * large.lineHeight + large.lineHeight / 2),
                        anchor: .leading, opacity: alpha)
                }
            }
            drawTranslation(
                &typed, large, ink: ink,
                at: CGPoint(x: large.padX, y: originY + largeExtent.text + large.translationGap),
                opacity: Self.translationShown(large, at: frame.time))
        }
        if active < 0.6 {
            var whole = layer
            whole.opacity *= (0.6 - active) / 0.6
            let scale = rect.width / max(1, smallExtent.size.width)
            whole.translateBy(x: rect.minX, y: rect.minY)
            whole.scaleBy(x: scale, y: scale)
            let originY = (smallExtent.size.height - smallExtent.content) / 2
            let font = Self.font(small.size)
            for (row, text) in small.rowTexts.enumerated() {
                StageText.draw(
                    &whole, text, font: font, color: ink.color(),
                    at: CGPoint(
                        x: small.padX, y: originY + CGFloat(row) * small.lineHeight + small.lineHeight / 2),
                    anchor: .leading)
            }
            drawTranslation(
                &whole, small, ink: ink,
                at: CGPoint(x: small.padX, y: originY + smallExtent.text + small.translationGap),
                opacity: 1)
        }

        if let stamp {
            StageText.draw(
                &layer, stamp.text, font: .system(size: 12.5 * unit, weight: .medium).monospacedDigit(),
                color: palette.ink.color(0.45),
                at: CGPoint(
                    x: sender.right ? rect.minX - 8 * unit : rect.maxX + 8 * unit, y: rect.maxY - 2 * unit),
                anchor: sender.right ? .bottomTrailing : .bottomLeading, opacity: stamp.alpha)
        }
    }

    private func drawTyping(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ m: Metrics, sender: Sender,
        top: CGFloat, size: CGSize, presence: Double
    ) {
        let unit = m.unit
        let bottomY = top + max(size.height, m.avatar)
        let rect = CGRect(
            x: sender.right
                ? m.left + m.panel - m.avatar - m.avatarGap - size.width
                : m.left + m.avatar + m.avatarGap,
            y: bottomY - size.height, width: size.width, height: size.height)
        var layer = context
        layer.opacity *= presence * 0.9
        drawAvatar(
            &layer, frame, cell: sender.cell,
            in: CGRect(
                x: sender.right ? m.left + m.panel - m.avatar : m.left, y: bottomY - m.avatar,
                width: m.avatar, height: m.avatar))
        let fill = Self.fill(for: sender, frame.palette)
        layer.fill(Self.bubblePath(rect, right: sender.right, unit: unit), with: .color(fill.color(0.9)))
        let ink = sender.right ? frame.palette.deep : frame.palette.ink
        for dot in 0..<3 {
            let wave = max(0, sin(frame.clock * 2 * Double.pi / 1.1 - Double(dot) * 0.55))
            let r = 3.6 * unit
            let x = rect.midX + CGFloat(dot - 1) * 13 * unit
            let y = rect.midY - 4 * unit * CGFloat(wave)
            layer.fill(
                Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)),
                with: .color(ink.color(0.45 + 0.45 * wave)))
        }
    }

    private func drawAvatar(
        _ context: inout GraphicsContext, _ frame: StageFrame, cell: Int, in rect: CGRect
    ) {
        let circle = Path(ellipseIn: rect)
        if let artwork = frame.track.artwork {
            StageArt.drawCell(&context, artwork, cell: cell, grid: 3, in: rect, clip: circle)
        } else {
            let palette = frame.palette
            let tone = Double(cell) / 8
            context.fill(
                circle,
                with: .linearGradient(
                    Gradient(colors: [
                        StageRGB.mix(palette.shape, palette.accent, 0.2 + 0.6 * tone).color(),
                        palette.deep.color(),
                    ]),
                    startPoint: CGPoint(x: rect.minX, y: rect.minY),
                    endPoint: CGPoint(x: rect.maxX, y: rect.maxY)))
        }
        context.stroke(circle, with: .color(.white.opacity(0.24)), lineWidth: 1)
    }

    private func drawTranslation(
        _ context: inout GraphicsContext, _ bubble: Bubble, ink: StageRGB, at point: CGPoint, opacity: Double
    ) {
        guard let translation = bubble.translation, opacity > 0.01 else { return }
        let text = context.resolve(
            Text(translation).font(Self.font(bubble.size * 0.62)).foregroundColor(ink.color(0.7)))
        var layer = context
        layer.opacity *= opacity
        layer.draw(
            text,
            in: CGRect(
                origin: point,
                size: CGSize(
                    width: bubble.translationSize.width + 2, height: bubble.translationSize.height + 2)))
    }

    // MARK: layout

    private func makeBubble(
        _ context: GraphicsContext, _ pieces: [StagePiece], translation: String?, size: CGFloat,
        padX: CGFloat, padY: CGFloat, minHeight: CGFloat, maxText: CGFloat
    ) -> Bubble {
        let font = Self.font(size)
        let measured = StageText.measure(context, pieces, font: font, size: size)
        let ranges = StageText.wrap(measured.widths, gaps: measured.gaps, limit: maxText)
        var xs = [CGFloat](repeating: 0, count: pieces.count)
        var rows = [Int](repeating: 0, count: pieces.count)
        var rowTexts: [String] = []
        var rowWidths: [CGFloat] = []
        for (row, range) in ranges.enumerated() {
            var x: CGFloat = 0
            var text = ""
            for index in range {
                xs[index] = x
                rows[index] = row
                x += measured.widths[index] + measured.gaps[index]
                text += pieces[index].text
                if pieces[index].spaced, index + 1 < range.upperBound { text += " " }
            }
            rowTexts.append(text)
            rowWidths.append(StageText.width(context, text, font))
        }
        if rowTexts.isEmpty {
            rowTexts = [""]
            rowWidths = [0]
        }
        let shown = translation.flatMap { $0.isEmpty ? nil : $0 }
        var translationSize = CGSize.zero
        if let shown {
            translationSize = context.resolve(Text(shown).font(Self.font(size * 0.62)))
                .measure(in: CGSize(width: maxText, height: 10_000))
        }
        return Bubble(
            pieces: pieces, xs: xs, rows: rows, widths: measured.widths, gaps: measured.gaps,
            rowTexts: rowTexts, rowWidths: rowWidths, size: size, padX: padX, padY: padY,
            minHeight: minHeight, translation: shown, translationSize: translationSize)
    }

    /// The finished message's bubble, and the height of the words in it.
    private static func wholeExtent(_ b: Bubble) -> Extent {
        var width = b.rowWidths.max() ?? 0
        let text = b.lineHeight * CGFloat(b.rowTexts.count)
        var content = text
        if b.translation != nil {
            width = max(width, b.translationSize.width)
            content += b.translationGap + b.translationSize.height
        }
        return Extent(
            size: CGSize(
                width: max(width + b.padX * 2, b.minHeight), height: max(b.minHeight, content + b.padY * 2)),
            content: content, text: text)
    }

    /// The bubble while it is being typed: each piece takes its room a fifth of a second
    /// before it appears, so the bubble widens just ahead of the characters, and a new row
    /// opens the same way.
    private static func typedExtent(_ b: Bubble, at time: Double, translation shown: Double) -> Extent {
        let rowCount = b.rowTexts.count
        var rowWidths = [CGFloat](repeating: 0, count: rowCount)
        var opened = [CGFloat](repeating: 0, count: rowCount)
        for index in b.pieces.indices {
            let grow = CGFloat(StageMotion.easeOut((time + 0.2 - b.pieces[index].word.start) / 0.2))
            guard grow > 0 else { continue }
            let row = b.rows[index]
            let rowEnd = index + 1 == b.pieces.count || b.rows[index + 1] != row
            rowWidths[row] += (b.widths[index] + (rowEnd ? 0 : b.gaps[index])) * grow
            opened[row] = max(opened[row], grow)
        }
        var width = rowWidths.max() ?? 0
        let text = b.lineHeight * (1 + opened.dropFirst().reduce(0, +))
        var content = text
        if b.translation != nil, shown > 0 {
            width = max(width, b.translationSize.width * CGFloat(shown))
            content += (b.translationGap + b.translationSize.height) * CGFloat(shown)
        }
        return Extent(
            size: CGSize(
                width: max(width + b.padX * 2, b.minHeight), height: max(b.minHeight, content + b.padY * 2)),
            content: content, text: text)
    }

    /// A translation shows under the words a little after they begin.
    private static func translationShown(_ b: Bubble, at time: Double) -> Double {
        StageMotion.easeOut((time - (b.pieces.first?.word.start ?? 0) - 0.3) / 0.35)
    }

    /// Round corners, except the one by the sender's face.
    private static func bubblePath(_ rect: CGRect, right: Bool, unit: CGFloat) -> Path {
        let radius = min(24 * unit, rect.height / 2)
        let tail = 6 * unit
        return UnevenRoundedRectangle(
            topLeadingRadius: radius, bottomLeadingRadius: right ? radius : tail,
            bottomTrailingRadius: right ? tail : radius, topTrailingRadius: radius,
            style: .continuous
        ).path(in: rect)
    }

    /// "Me" in the accent colour; the others in the sleeve's own darker tones, each a little
    /// different.
    private static func fill(for sender: Sender, _ palette: StagePalette) -> StageRGB {
        if sender.right { return StageRGB.mix(palette.accent, palette.ink, 0.18) }
        let tone = Double(sender.cell) / 8
        return StageRGB.mix(
            StageRGB.mix(palette.shape, palette.deep, 0.35), palette.accent, 0.08 + 0.22 * tone)
    }

    private static func timestamp(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }
}

// MARK: - 镜台 (diorama)

/// A flight through staged space. The lines stand one after another along a winding course,
/// each set a little off it, rolled and turned, with a set-piece of lit points behind — a
/// ring, a gate, a colonnade, arches, a helix, a lattice — inside a tunnel of faint rings.
/// The camera makes one move for each line (a push in, a pull back, an orbit, a crane, a
/// fly-by…) and glides on to the next as it begins. Fog takes what is far; a character that
/// has been sung lets a ghost of itself float up and away.
final class DioramaStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { true }

    typealias Vec = SIMD3<Double>

    private enum Shot: Int, CaseIterable {
        case pushIn, pullBack, orbit, track, crane, hold, swell, spiral, pendulum, flyby
    }

    /// Where a line stands, which way the course runs there, and how the line is shot.
    private struct Station {
        let position: Vec
        let forward: Vec
        let right: Vec
        let up: Vec
        /// The words' centre and their own axes, turned and rolled off the course's.
        let anchor: Vec
        let textRight: Vec
        let textUp: Vec
        let shot: Shot
        let side: Double
        /// Where the camera aims, a little off the words, for composition.
        let look: Vec
        /// The set-piece, in world space.
        let points: [Vec]
    }

    private struct Camera {
        let eye: Vec
        let right: Vec
        let up: Vec
        let forward: Vec
        let focal: Double
        let centre: CGPoint

        func project(_ point: Vec) -> (point: CGPoint, depth: Double)? {
            let d = point - eye
            let z = Space.dot(d, forward)
            guard z > 0.25 else { return nil }
            return (
                CGPoint(
                    x: centre.x + CGFloat(Space.dot(d, right) / z * focal),
                    y: centre.y - CGFloat(Space.dot(d, up) / z * focal)),
                z
            )
        }
    }

    private struct LineText {
        let pieces: [StagePiece]
        /// Each piece's centre along the line at the reference size, centred on zero.
        let offsets: [CGFloat]
        /// World units per point of the reference size; smaller for a long line.
        let worldPerPoint: Double
    }

    /// The course's spacing, the distance the camera frames a line from, and the size of
    /// one em of text, all in world units.
    private static let step = 8.0
    private static let hero = 5.2
    private static let em = 0.42
    private static let reference: CGFloat = 64
    private static let font = StageText.sans(reference, .thin)

    private var key = "\u{0}"
    private var stations: [Station] = []
    private var motes: [Vec] = []
    private let texts = StageLayoutCache<LineText>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        build(frame)
        guard !stations.isEmpty else { return }
        let (camera, focus) = self.camera(frame)
        let palette = frame.palette
        let near = Int(focus.rounded())
        let bass = frame.band(0)

        drawMotes(&context, frame, camera)

        // The tunnel: a faint ring round the course at every station.
        var tunnel = StageDots()
        for index in (near - 6)...(near + 7) where stations.indices.contains(index) {
            let station = stations[index]
            for k in 0..<18 {
                let a = Double(k) / 18 * 2 * Double.pi + Double(index) * 0.37 + frame.clock * 0.04
                let point = station.position + station.right * (cos(a) * 7.5) + station.up * (sin(a) * 5.5)
                guard let p = camera.project(point) else { continue }
                tunnel.add(
                    p.point, radius: CGFloat(min(2.2, max(0.5, camera.focal * 0.022 / p.depth))),
                    alpha: 0.3 * Self.fog(p.depth) * Self.shapeLife(p.depth))
            }
        }
        tunnel.fill(&context, StageRGB.mix(palette.shape, palette.ink, 0.3))

        // The set-pieces, the nearest line's brighter and swelling with the bass.
        var pieces = StageDots()
        for index in (near - 2)...(near + 4) where stations.indices.contains(index) {
            let presence = 1 - 0.45 * min(1, abs(Double(index) - focus))
            for point in stations[index].points {
                guard let p = camera.project(point) else { continue }
                let size = min(3.2, max(0.6, camera.focal * 0.03 / p.depth)) * (1 + 0.5 * bass)
                pieces.add(
                    p.point, radius: CGFloat(size),
                    alpha: min(
                        1, (0.42 + 0.4 * presence + 0.3 * bass) * Self.fog(p.depth) * Self.shapeLife(p.depth))
                )
            }
        }
        var glowing = context
        glowing.addFilter(.shadow(color: palette.subtitle.color(0.55), radius: 5 * frame.unit))
        pieces.fill(&glowing, StageRGB.mix(palette.subtitle, palette.accent, 0.25))

        // The words, furthest first.
        let lines = frame.lyrics.lines
        var order: [(index: Int, depth: Double)] = []
        for index in (near - 2)...(near + 3)
        where lines.indices.contains(index) && stations.indices.contains(index) {
            guard !lines[index].isInterlude else { continue }
            order.append((index, Space.dot(stations[index].anchor - camera.eye, camera.forward)))
        }
        for entry in order.sorted(by: { $0.depth > $1.depth }) {
            drawLine(
                &context, frame, camera, entry.index, opacity: Self.lineOpacity(Double(entry.index) - focus))
        }
    }

    // MARK: words

    private func drawLine(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ camera: Camera, _ index: Int, opacity: Double
    ) {
        guard opacity > 0.01 else { return }
        let line = frame.lyrics.lines[index]
        let station = stations[index]
        let layout = texts.value(line.id, frame) { makeText(context, line, frame, focal: camera.focal) }
        let palette = frame.palette
        let t = frame.time
        let current = frame.currentIndex
        let emWorld = layout.worldPerPoint * Double(Self.reference)

        for (k, piece) in layout.pieces.enumerated() {
            let along = Double(layout.offsets[k]) * layout.worldPerPoint
            let world = station.anchor + station.textRight * along
            guard let placed = glyph(camera, world, station, layout.worldPerPoint) else { continue }
            let alpha = opacity * Self.fog(placed.depth) * StageMotion.clamp((placed.depth - 0.9) / 1.1)
            guard alpha > 0.01 else { continue }

            var color = palette.ink
            var shown = alpha
            var glow = false
            let state: StagePieceState =
                index == current
                ? StageMotion.state(of: piece.word, at: t)
                : ((current.map { index < $0 } ?? false) ? .passed : .waiting)
            switch state {
            case .waiting:
                if index == current { shown *= 0.5 }
            case .active:
                color = palette.accent
                glow = true
            case .passed:
                break
            }
            drawGlyph(
                &context, piece.text, color: color, at: placed, opacity: shown,
                glow: glow ? palette.accent.color(0.8) : nil, glowRadius: 16 * frame.unit)

            // The ghost: hovering just off the character while it is sung, then rising,
            // swelling and fading once it has been.
            guard let current, index == current || index == current - 1 else { continue }
            let end = StageMotion.activeEnd(piece.word)
            var lift = 0.0
            var swell = 1.0
            var strength = 0.0
            if state == .active {
                lift = 0.05
                swell = 1.06
                strength = 0.2
            } else if state == .passed, t - end < 0.9 {
                let p = (t - end) / 0.9
                lift = 0.05 + 0.3 * StageMotion.easeOut(p)
                swell = 1.06 + 0.12 * p
                strength = 0.4 * (1 - p) * (1 - p)
            }
            guard strength > 0.01,
                let ghost = glyph(
                    camera, world + station.textUp * (lift * emWorld), station, layout.worldPerPoint)
            else { continue }
            var additive = context
            additive.blendMode = .plusLighter
            drawGlyph(
                &additive, piece.text, color: palette.accent,
                at: (ghost.point, ghost.angle, ghost.scale * CGFloat(swell), ghost.squash, ghost.depth),
                opacity: strength * alpha, glow: nil, glowRadius: 0)
        }
    }

    /// Where a character lands on screen: its centre, the angle of its baseline, its size
    /// against the reference type, how much the line's turn squeezes it, and its depth.
    private func glyph(
        _ camera: Camera, _ world: Vec, _ station: Station, _ worldPerPoint: Double
    ) -> (point: CGPoint, angle: Double, scale: CGFloat, squash: CGFloat, depth: Double)? {
        guard let centre = camera.project(world),
            let ahead = camera.project(world + station.textRight * 0.05)
        else { return nil }
        let dx = Double(ahead.point.x - centre.point.x)
        let dy = Double(ahead.point.y - centre.point.y)
        let flat = 0.05 * camera.focal / centre.depth
        let squash = CGFloat(min(1, max(0.25, (dx * dx + dy * dy).squareRoot() / flat)))
        return (
            centre.point, atan2(dy, dx), CGFloat(camera.focal * worldPerPoint / centre.depth), squash,
            centre.depth
        )
    }

    private func drawGlyph(
        _ context: inout GraphicsContext, _ text: String, color: StageRGB,
        at placed: (point: CGPoint, angle: Double, scale: CGFloat, squash: CGFloat, depth: Double),
        opacity: Double, glow: Color?, glowRadius: CGFloat
    ) {
        let resolved = context.resolve(Text(text).font(Self.font).foregroundColor(color.color()))
        var layer = context
        layer.opacity *= opacity
        if let glow {
            layer.addFilter(.shadow(color: glow, radius: glowRadius))
            layer.addFilter(.shadow(color: glow.opacity(0.6), radius: glowRadius * 0.4))
        }
        layer.translateBy(x: placed.point.x, y: placed.point.y)
        layer.rotate(by: .radians(placed.angle))
        layer.scaleBy(x: placed.scale * placed.squash, y: placed.scale)
        layer.draw(resolved, at: .zero, anchor: .center)
    }

    private func makeText(
        _ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame, focal: Double
    ) -> LineText {
        let pieces = StageText.pieces(of: line, splitCJK: true)
        let measured = StageText.measure(context, pieces, font: Self.font, size: Self.reference)
        var offsets: [CGFloat] = []
        var x: CGFloat = 0
        for index in pieces.indices {
            offsets.append(x + measured.widths[index] / 2)
            x += measured.widths[index] + (index + 1 < pieces.count ? measured.gaps[index] : 0)
        }
        let half = x / 2
        // Framed from the usual distance, a line spans at most 72% of the width.
        let base = Self.em / Double(Self.reference)
        let span = Double(x) * base * focal / Self.hero
        let fit = span > 0 ? min(1, max(0.28, Double(frame.width) * 0.72 / span)) : 1
        return LineText(pieces: pieces, offsets: offsets.map { $0 - half }, worldPerPoint: base * fit)
    }

    // MARK: camera

    /// The camera for this moment: the current line's move, gliding into the next line's
    /// opening framing just before it begins. Also how far along the course it is.
    private func camera(_ frame: StageFrame) -> (Camera, Double) {
        let lines = frame.lyrics.lines
        let t = frame.time
        var pose: (eye: Vec, target: Vec, up: Vec)
        var focus: Double
        if let index = frame.currentIndex, stations.indices.contains(index) {
            let line = lines[index]
            let next = index + 1 < lines.count ? lines[index + 1].start : line.end + 6
            let window = min(min(1.4, max(0.7, next - line.end)), max(0.3, (next - line.start) * 0.5))
            let leave = next - window
            pose = self.pose(index, StageMotion.progress(t, from: line.start, to: leave))
            focus = Double(index)
            if t > leave, index + 1 < stations.count {
                let blend = StageMotion.easeInOut((t - leave) / window)
                let to = self.pose(index + 1, 0)
                pose = (
                    Space.mix(pose.eye, to.eye, blend), Space.mix(pose.target, to.target, blend),
                    Space.normalized(Space.mix(pose.up, to.up, blend))
                )
                focus += blend
            }
        } else {
            // Before the first line: drifting in toward it from further down the course.
            pose = self.pose(0, 0)
            let away = min(1.5, max(0, (lines.first?.start ?? 0) - t) * 0.12)
            pose.eye -= stations[0].forward * (Self.hero * away)
            focus = -away * 0.5
        }
        let forward = Space.normalized(pose.target - pose.eye)
        let right = Space.normalized(Space.cross(pose.up, forward))
        let up = Space.cross(forward, right)
        // A hand-held drift, so even a held shot breathes.
        let eye = pose.eye + right * (0.06 * sin(frame.clock * 0.41)) + up * (0.05 * cos(frame.clock * 0.33))
        let camera = Camera(
            eye: eye, right: right, up: up, forward: forward,
            focal: Double(frame.height) * 0.95, centre: frame.centre)
        return (camera, focus)
    }

    /// The camera's place for line `index` at `p` (0…1) through its move.
    private func pose(_ index: Int, _ p: Double) -> (eye: Vec, target: Vec, up: Vec) {
        let s = stations[index]
        let e = p * p * (3 - 2 * p)
        var back = Self.hero
        var across = 0.0
        var rise = 0.5
        switch s.shot {
        case .pushIn:
            back = Self.hero * (1.3 - 0.45 * e)
        case .pullBack:
            back = Self.hero * (0.85 + 0.45 * e)
        case .orbit:
            let a = s.side * (-0.45 + 0.9 * e)
            across = sin(a) * Self.hero
            back = cos(a) * Self.hero
        case .track:
            across = s.side * (-1.4 + 2.8 * e)
        case .crane:
            rise = -1 + 2.2 * e
        case .hold:
            back = Self.hero * (1 - 0.05 * e)
        case .swell:
            back = Self.hero * (1.12 - 0.22 * e)
            rise = 0.5 + 0.4 * e
        case .spiral:
            let a = s.side * (0.6 - 1.2 * e)
            across = sin(a) * Self.hero * 0.92
            back = cos(a) * Self.hero * (1.15 - 0.3 * e)
            rise = 0.5 + 0.7 * (e - 0.5)
        case .pendulum:
            across = s.side * 0.9 * sin(p * 2 * Double.pi)
            rise = 0.5 + 0.2 * cos(p * 2 * Double.pi)
        case .flyby:
            across = s.side * (2.2 - 4.4 * e)
            back = Self.hero * (1.2 - 0.35 * e)
        }
        let eye = s.anchor - s.forward * back + s.right * across + s.up * rise
        return (eye, s.anchor + s.look, s.up)
    }

    // MARK: building

    /// Lays out the course for a sheet: a winding path one step per line, each line's
    /// placement and shot, and its set-piece. Seeded by the sheet, so it is the same course
    /// every time the song plays, and seeking simply moves along it.
    private func build(_ frame: StageFrame) {
        guard frame.sheetID != key else { return }
        key = frame.sheetID
        let seed = StageRandom.hash(key)
        var random = StageRandom(seed: seed)
        let phases = (0..<4).map { _ in random.next() * 2 * Double.pi }
        var position = Vec(0, 0, 0)
        var recent: [Shot] = []
        var made: [Station] = []
        for index in 0..<max(1, frame.lyrics.lines.count) {
            let i = Double(index)
            let yaw = 0.38 * sin(i * 0.37 + phases[0]) + 0.12 * sin(i * 0.13 + phases[1])
            let pitch = 0.18 * sin(i * 0.29 + phases[2]) + 0.05 * sin(i * 0.71 + phases[3])
            let forward = Vec(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch))
            let right = Space.normalized(Space.cross(Vec(0, 1, 0), forward))
            let up = Space.cross(forward, right)
            var r = StageRandom(seed: seed &+ UInt64(index + 1) &* 0x9E37_79B9_7F4A_7C15)
            // Alternate sides of the course, so the next line never stands right behind this one.
            let across = (index % 2 == 0 ? 1.0 : -1.0) * (0.9 + r.next() * 0.9)
            let anchor = position + right * across + up * (r.signed() * 0.9)
            let turn = r.signed() * 0.16
            let roll = r.signed() * 0.2
            let turned = right * cos(turn) - forward * sin(turn)
            var shot = Shot.allCases[Int(r.next() * Double(Shot.allCases.count)) % Shot.allCases.count]
            // Never the same move as either of the two before.
            while recent.suffix(2).contains(shot) {
                shot = Shot.allCases[(shot.rawValue + 1) % Shot.allCases.count]
            }
            recent.append(shot)
            let side: Double = r.next() < 0.5 ? -1 : 1
            let points = Self.formation(shot, side: side, random: &r).map {
                anchor + right * $0.x + up * $0.y + forward * $0.z
            }
            made.append(
                Station(
                    position: position, forward: forward, right: right, up: up, anchor: anchor,
                    textRight: turned * cos(roll) + up * sin(roll),
                    textUp: up * cos(roll) - turned * sin(roll),
                    shot: shot, side: side,
                    look: right * (r.signed() * 0.35) + up * (r.signed() * 0.25),
                    points: points))
            position += forward * Self.step
        }
        stations = made
        motes = (0..<200).map { _ in Vec(random.signed() * 16, random.signed() * 10, random.signed() * 16) }
    }

    /// The set-piece that suits each move, in the course's frame about the words (x right,
    /// y up, z ahead), always level with or behind them so it never covers a character.
    private static func formation(_ shot: Shot, side: Double, random: inout StageRandom) -> [Vec] {
        var points: [Vec] = []
        switch shot {
        case .orbit, .hold:
            // A ring round the words, a smaller one beyond it.
            for k in 0..<72 {
                let a = Double(k) / 72 * 2 * Double.pi
                points.append(Vec(cos(a) * 3.4, sin(a) * 2.7, 1.6))
            }
            for k in 0..<44 {
                let a = Double(k) / 44 * 2 * Double.pi
                points.append(Vec(cos(a) * 2.6, sin(a) * 2.1, 2.6))
            }
        case .pushIn, .pullBack:
            // A gate: two pillars and a lintel.
            for x in [-3.6, 3.6] {
                for k in 0..<34 { points.append(Vec(x, -2.6 + Double(k) * 0.19, 1.2)) }
            }
            for k in 0..<40 { points.append(Vec(-3.6 + Double(k) * 7.2 / 39, 3.85, 1.2)) }
        case .track, .flyby:
            // A colonnade along the far side.
            for column in 0..<7 {
                let x = -9 + Double(column) * 3
                for k in 0..<16 { points.append(Vec(x, -2.4 + Double(k) * 0.34, 3.4)) }
            }
        case .crane, .swell:
            // Two arches, one behind the other.
            for depth in [2.0, 4.2] {
                for k in 0..<46 {
                    let a = Double(k) / 45 * Double.pi
                    points.append(Vec(cos(a) * 4.2, sin(a) * 4.2 - 1.6, depth))
                }
            }
        case .spiral:
            // A helix running on down the course.
            for k in 0..<110 {
                let a = Double(k) * 0.2
                points.append(Vec(cos(a) * 3.2, sin(a) * 3.2, 0.6 + Double(k) * 0.08))
            }
        case .pendulum:
            // A lattice cube off to the side the camera swings to.
            let corners = (0..<8).map { c in
                Vec(c & 1 == 0 ? -1.5 : 1.5, c & 2 == 0 ? -1.5 : 1.5, c & 4 == 0 ? -1.5 : 1.5)
            }
            for a in 0..<8 {
                for b in (a + 1)..<8 where (a ^ b).nonzeroBitCount == 1 {
                    for k in 0..<8 {
                        let p = corners[a] + (corners[b] - corners[a]) * (Double(k) / 8)
                        points.append(p + Vec(side * 4.4, 0.4, 3.6))
                    }
                }
            }
        }
        // A little scatter, so the shapes read as built of light rather than ruled.
        return points.map {
            $0 + Vec(random.signed() * 0.05, random.signed() * 0.05, random.signed() * 0.05)
        }
    }

    // MARK: atmosphere

    /// Dust hanging in the air, a field that travels with the camera: each mote wraps round
    /// a box about it.
    private func drawMotes(_ context: inout GraphicsContext, _ frame: StageFrame, _ camera: Camera) {
        var dots = StageDots()
        for (index, mote) in motes.enumerated() {
            let drifted = mote + Vec(0, frame.clock * 0.12, 0) - camera.eye
            let offset = Vec(Self.wrap(drifted.x, 16), Self.wrap(drifted.y, 10), Self.wrap(drifted.z, 16))
            guard let p = camera.project(camera.eye + offset) else { continue }
            let twinkle = 0.6 + 0.4 * sin(frame.clock * 1.7 + Double(index))
            dots.add(
                p.point, radius: CGFloat(min(2.2, max(0.5, camera.focal * 0.012 / p.depth))),
                alpha: 0.5 * twinkle * Self.fog(p.depth))
        }
        dots.fill(&context, frame.palette.ink)
    }

    private static func wrap(_ value: Double, _ half: Double) -> Double {
        let span = half * 2
        return value - span * ((value + half) / span).rounded(.down)
    }

    /// Clear to 12, gone by 30.
    private static func fog(_ depth: Double) -> Double {
        let t = StageMotion.clamp((depth - 12) / 18)
        return 1 - t * t * (3 - 2 * t)
    }

    /// Shapes are born out of the haze and melt away rather than smear across the lens.
    private static func shapeLife(_ depth: Double) -> Double {
        StageMotion.clamp((27 - depth) / 7) * StageMotion.clamp((depth - 1.2) / 1.8)
    }

    /// How bright a line is by where it stands from the one being sung: the trail behind
    /// stays dim enough that it never reads as a second subtitle.
    private static func lineOpacity(_ offset: Double) -> Double {
        let table: [(Double, Double)] = [
            (-3, 0), (-2, 0.1), (-1, 0.26), (0, 0.92), (1, 0.22), (2, 0.1), (3, 0.04), (4, 0),
        ]
        guard offset > table[0].0, offset < table[table.count - 1].0 else { return 0 }
        for k in 1..<table.count where offset <= table[k].0 {
            let (x0, y0) = table[k - 1]
            let (x1, y1) = table[k]
            return y0 + (y1 - y0) * (offset - x0) / (x1 - x0)
        }
        return 0
    }
}

/// Vector arithmetic for the stage's few 3D scenes.
enum Space {
    static func dot(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { (a * b).sum() }

    static func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
        SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    static func normalized(_ a: SIMD3<Double>) -> SIMD3<Double> {
        let length = dot(a, a).squareRoot()
        return length > 1e-9 ? a / length : a
    }

    static func mix(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ t: Double) -> SIMD3<Double> {
        a + (b - a) * t
    }
}
