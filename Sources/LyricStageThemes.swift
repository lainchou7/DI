import SwiftUI

// The stage's themes (D-086). Each one is Folia's animation of the same name, drawn again
// from how it looks and moves; none of Folia's code is here (it is AGPL-3.0).
//
// A theme lays a line out once — positions are seeded from the line, so they are the same
// on every frame — and then on each frame only asks the song's position which pieces are
// waiting, being sung, or already sung. Seeking backwards therefore just works.

/// Layouts per line, dropped whenever the sheet or the canvas changes.
final class StageLayoutCache<Value> {
    private var key = ""
    private var store: [Int: Value] = [:]

    func value(_ line: Int, _ frame: StageFrame, make: () -> Value) -> Value {
        let key = "\(frame.sheetID)|\(Int(frame.width))x\(Int(frame.height))"
        if key != self.key {
            self.key = key
            store = [:]
        }
        if let value = store[line] { return value }
        let value = make()
        store[line] = value
        return value
    }
}

// MARK: - Folia's word motion (流光, 云阶)

/// How 流光 and 云阶 carry each word through its life, as Folia moves them. A word is unseen
/// until just before it is sung; then it springs in from half size, pushed off to one side,
/// turned a further 20° and blurred, up to 1.4× its own size, its colour running from ink to
/// accent across its own singing. Once sung it eases back to its own size at 0.82 opacity
/// over half a second, its colour returns over 0.8 s, and it keeps turning for five seconds.
enum StageGlow {
    struct Pose {
        var opacity: Double
        var scale: CGFloat
        var offset: CGSize
        var rotation: Double
        var blur: CGFloat
        /// 0 ink … 1 accent.
        var lit: Double
        var active: Bool
    }

    /// How early a word starts to come in.
    static let lookahead = 0.15

    /// A spring of stiffness 200 and damping 20 on a unit mass, from 0 to 1: it settles in
    /// about 0.4 s and overshoots by a few percent.
    static func spring(_ t: Double) -> Double {
        guard t > 0 else { return 0 }
        return 1 - exp(-10 * t) * (cos(10 * t) + sin(10 * t))
    }

    static func pose(
        _ time: Double, _ word: StageWord, scale: CGFloat, rotation: Double,
        passedRotation: Double, entry: CGSize
    ) -> Pose? {
        let begin = word.start - lookahead
        guard time >= begin else { return nil }
        let activeEnd = max(word.end, word.start + 0.18)
        let singing = max(0.2, activeEnd - begin)
        func rising(_ t: Double) -> Pose {
            let age = t - begin
            let p = spring(age)
            let q = CGFloat(p)
            return Pose(
                opacity: StageMotion.clamp(age / 0.1),
                scale: 0.5 + (scale * 1.4 - 0.5) * q,
                offset: CGSize(width: entry.width * (1 - q), height: entry.height * (1 - q)),
                rotation: rotation + 20 * (1 - p),
                blur: 10 * CGFloat(1 - StageMotion.clamp(age / 0.2)),
                lit: StageMotion.clamp(age / singing),
                active: true)
        }
        if time <= activeEnd { return rising(time) }
        let from = rising(activeEnd)
        let after = time - activeEnd
        let settle = StageMotion.easeOut(after / 0.5)
        let s = CGFloat(settle)
        return Pose(
            opacity: from.opacity + (0.82 - from.opacity) * settle,
            scale: from.scale + (scale - from.scale) * s,
            offset: CGSize(width: from.offset.width * (1 - s), height: from.offset.height * (1 - s)),
            rotation: from.rotation
                + (rotation + passedRotation - from.rotation) * StageMotion.clamp(after / 5),
            blur: 0,
            lit: from.lit * (1 - StageMotion.easeInOut(after / 0.8)),
            active: false)
    }

    /// One character's halo: up as it is sung, fading over half a second after.
    static func halo(_ time: Double, _ piece: StagePiece) -> Double {
        let up = StageMotion.clamp((time - piece.word.start + 0.05) / 0.12)
        guard time > piece.word.end else { return up }
        return up * (1 - StageMotion.easeOut((time - piece.word.end) / 0.5))
    }

    /// Draws a word at its pose around `centre`: the word in its colour between ink and
    /// accent, each character under its own double halo. `offsets` are the characters' left
    /// edges from the word's, `width` the word's, both at scale 1. `scale`, `opacity` and
    /// `blur` are the whole line's.
    static func draw(
        _ context: inout GraphicsContext, _ word: StageWord, offsets: [CGFloat], width: CGFloat,
        font: Font, centre: CGPoint, pose: Pose, time: Double, palette: StagePalette,
        unit: CGFloat, scale: CGFloat = 1, opacity: Double = 1, blur: CGFloat = 0
    ) {
        let alpha = pose.opacity * opacity
        guard alpha > 0.004 else { return }
        let color = StageRGB.mix(palette.ink, palette.accent, pose.lit).color()
        let haze = pose.blur + blur
        let size = pose.scale * scale
        for (index, piece) in word.pieces.enumerated() {
            let halo = Self.halo(time, piece)
            var layer = context
            layer.opacity = alpha
            if halo > 0.02 {
                layer.addFilter(.shadow(color: palette.accent.color(0.8 * halo), radius: 10 * unit))
                layer.addFilter(.shadow(color: palette.accent.color(0.6 * halo), radius: 20 * unit))
            }
            if haze > 0.3 { layer.addFilter(.blur(radius: haze)) }
            layer.translateBy(x: centre.x + pose.offset.width, y: centre.y + pose.offset.height)
            if pose.rotation != 0 { layer.rotate(by: .degrees(pose.rotation)) }
            layer.scaleBy(x: size, y: size)
            let text = layer.resolve(Text(piece.text).font(font).foregroundColor(color))
            layer.draw(text, at: CGPoint(x: offsets[index] - width / 2, y: 0), anchor: .leading)
        }
    }

    /// Left edges of each character from the word's, and the word's width.
    static func measure(_ context: GraphicsContext, _ word: StageWord, _ font: Font) -> ([CGFloat], CGFloat) {
        var x: CGFloat = 0
        var offsets: [CGFloat] = []
        for piece in word.pieces {
            offsets.append(x)
            x += StageText.width(context, piece.text, font)
        }
        return (offsets, x)
    }
}

/// The line as a whole in 流光 and 云阶: it comes in from 0.9× and blurred, floats on a slow
/// seven-second breath (up 14 pt and back, down a little under half that and back), and when
/// the next line comes it grows to 1.1× and blurs away in 0.3 s.
struct StageLineMotion {
    let opacity: Double
    let scale: CGFloat
    let blur: CGFloat
    private let lift: CGFloat
    private let centre: CGPoint

    init(_ frame: StageFrame, line: LyricLine, exit: Double) {
        let enter = StageMotion.easeOut((frame.time - line.start + StageGlow.lookahead + 0.1) / 0.4)
        let leave = StageMotion.easeOut(exit)
        let wave = sin((frame.clock / 7).truncatingRemainder(dividingBy: 1) * 2 * .pi)
        let breath: CGFloat = wave >= 0 ? 1 + 0.01 * CGFloat(wave) : 1 + 0.005 * CGFloat(wave)
        opacity = enter * (1 - leave)
        scale = (0.9 + 0.1 * CGFloat(enter)) * (1 + 0.1 * CGFloat(leave)) * breath
        blur = 10 * CGFloat(1 - enter) + 20 * CGFloat(leave)
        lift = CGFloat(wave >= 0 ? -14 * wave : -6.3 * wave) * frame.unit
        centre = frame.centre
    }

    /// Where a point given from the middle of the screen lands.
    func place(_ point: CGPoint) -> CGPoint {
        CGPoint(x: centre.x + point.x * scale, y: centre.y + point.y * scale + lift)
    }
}

// MARK: - 流光 (classic)

/// Folia's default. The line is set in wrapped rows across the middle — flush left, centred,
/// flush right or spread, as each line falls — every word a little off its place and a little
/// turned, with room between words for both to swell. A word appears only as it is reached,
/// springing in to 1.4× in the accent colour, then settles and keeps turning slowly.
final class ClassicStage: StageRenderer {
    var drawsScenery: Bool { true }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private struct Slot {
        let word: StageWord
        let offsets: [CGFloat]
        let width: CGFloat
        /// From the middle of the screen.
        let centre: CGPoint
        let scale: CGFloat
        let rotation: Double
        let passedRotation: Double
        let entry: CGSize
    }

    private struct Layout {
        let slots: [Slot]
        let size: CGFloat
    }

    private let cache = StageLayoutCache<Layout>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        if frame.inInterlude {
            StageText.drawInterlude(&context, frame)
            return
        }
        guard let index = frame.shownIndex else { return }
        let line = frame.lyrics.lines[index]
        // The line before leaves as this one comes in, unless an interlude has already taken it.
        if index > 0, line.start - frame.lyrics.lines[index - 1].end <= 3,
            !frame.lyrics.lines[index - 1].isInterlude
        {
            let leaving = (frame.time - line.start + StageGlow.lookahead) / 0.3
            if leaving < 1 { drawLine(&context, frame, index - 1, exit: max(0, leaving)) }
        }
        drawLine(&context, frame, index, exit: 0)
    }

    private func drawLine(_ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int, exit: Double) {
        let line = frame.lyrics.lines[index]
        let layout = cache.value(line.id, frame) { makeLayout(context, line, frame) }
        let font = StageText.serif(layout.size)
        let motion = StageLineMotion(frame, line: line, exit: exit)
        // Sung words first, the words being sung over them.
        var singing: [(Slot, StageGlow.Pose)] = []
        for slot in layout.slots {
            guard let pose = StageGlow.pose(
                frame.time, slot.word, scale: slot.scale, rotation: slot.rotation,
                passedRotation: slot.passedRotation, entry: slot.entry)
            else { continue }
            if pose.active {
                singing.append((slot, pose))
            } else {
                draw(&context, slot, pose, font, frame, motion)
            }
        }
        for (slot, pose) in singing { draw(&context, slot, pose, font, frame, motion) }
    }

    private func draw(
        _ context: inout GraphicsContext, _ slot: Slot, _ pose: StageGlow.Pose, _ font: Font,
        _ frame: StageFrame, _ motion: StageLineMotion
    ) {
        StageGlow.draw(
            &context, slot.word, offsets: slot.offsets, width: slot.width, font: font,
            centre: motion.place(slot.centre), pose: pose, time: frame.time, palette: frame.palette,
            unit: frame.unit, scale: motion.scale, opacity: motion.opacity, blur: motion.blur)
    }

    private func makeLayout(_ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame) -> Layout {
        let unit = max(1, frame.unit)
        let size = min(72 * unit, max(36, frame.width * 0.06))
        let font = StageText.serif(size)
        let words = StageText.words(of: line)
        guard !words.isEmpty else { return Layout(slots: [], size: size) }
        var random = StageRandom(line: line)
        let justify = Int(random.next() * 5)

        var scales: [CGFloat] = []
        var shifts: [CGPoint] = []
        var rotations: [Double] = []
        var drifts: [Double] = []
        var entries: [CGSize] = []
        var offsets: [[CGFloat]] = []
        var widths: [CGFloat] = []
        for word in words {
            scales.append(CGFloat(1.1 + random.next() * 0.2))
            shifts.append(CGPoint(x: CGFloat(random.signed()) * 20 * unit, y: CGFloat(random.signed()) * 20 * unit))
            rotations.append(random.signed() * 5)
            drifts.append(random.signed() * 22.5)
            entries.append(CGSize(width: CGFloat(random.signed()) * 100 * unit, height: CGFloat(random.signed()) * 50 * unit))
            let (marks, width) = StageGlow.measure(context, word, font)
            offsets.append(marks)
            widths.append(width)
        }

        // The room after each word: enough for it and the next to swell to 1.4× of their own
        // size without touching, less 30% — at the peak they may graze, as in Folia.
        var margins: [CGFloat] = []
        for index in words.indices {
            let own = widths[index] * (scales[index] * 1.4 - 1) / 2
            var next: CGFloat = 0
            var drift = shifts[index].x
            if index + 1 < words.count {
                next = widths[index + 1] * (scales[index + 1] * 1.4 - 1) / 2
                drift -= shifts[index + 1].x
            }
            margins.append(max(0.084 * size, (own + next + drift + 0.05 * size) * 0.7))
        }

        let available = min(frame.width - 64 * unit, 1152 * unit)
        let rows = StageText.wrap(
            words.indices.map { widths[$0] + margins[$0] },
            gaps: Array(repeating: 0, count: words.count), limit: available)
        let rowHeight = size * 1.22
        var slots: [Slot] = []
        for (rowIndex, row) in rows.enumerated() {
            let used = row.reduce(CGFloat(0)) { $0 + widths[$1] + margins[$1] }
            let free = max(0, available - used)
            var x = -available / 2
            var between: CGFloat = 0
            switch justify {
            case 1: x += free / 2
            case 2: x += free
            case 3:
                between = free / CGFloat(row.count)
                x += between / 2
            case 4 where row.count > 1:
                between = free / CGFloat(row.count - 1)
            default: break
            }
            let y = (CGFloat(rowIndex) - CGFloat(rows.count - 1) / 2) * rowHeight
            for index in row {
                slots.append(Slot(
                    word: words[index], offsets: offsets[index], width: widths[index],
                    centre: CGPoint(x: x + widths[index] / 2 + shifts[index].x, y: y + shifts[index].y),
                    scale: scales[index], rotation: rotations[index],
                    passedRotation: drifts[index], entry: entries[index]))
                x += widths[index] + margins[index] + between
            }
        }
        return Layout(slots: slots, size: size)
    }
}

// MARK: - 倾诉 (tilt)

/// A line broken into one to four rows that arrive one after another as they are reached.
/// Usually one of them is set thin, leaning and in the accent colour, its characters
/// stepping alternately up and down; every character pulses as it is sung.
final class TiltStage: StageRenderer {
    var drawsScenery: Bool { true }
    var showsSubtitle: Bool { true }

    private struct Row {
        let range: Range<Int>
        let tilt: Bool
        let start: Double
        let width: CGFloat
    }

    private struct Layout {
        let pieces: [StagePiece]
        let widths: [CGFloat]
        let gaps: [CGFloat]
        let rows: [Row]
        let size: CGFloat
        let fit: CGFloat
    }

    private let cache = StageLayoutCache<Layout>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        if frame.inInterlude {
            StageText.drawInterlude(&context, frame)
            return
        }
        guard let index = frame.shownIndex else { return }
        let line = frame.lyrics.lines[index]
        if index > 0 {
            let leaving = (frame.time - line.start) / 0.35
            if leaving < 1 { drawLine(&context, frame, index - 1, exit: max(0, leaving)) }
        }
        drawLine(&context, frame, index, exit: 0)
    }

    private func drawLine(_ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int, exit: Double) {
        let line = frame.lyrics.lines[index]
        let layout = cache.value(line.id, frame) { makeLayout(context, line, frame) }
        let unit = frame.unit
        let palette = frame.palette
        let size = layout.size * layout.fit
        let rowHeight = size * 1.3
        let leave = StageMotion.easeIn(exit)
        let leaveLift = 20 * unit * CGFloat(leave)
        let normalFont = StageText.sans(size, .regular)
        let tiltFont = StageText.sans(size * 1.04, .light)

        for (rowIndex, row) in layout.rows.enumerated() {
            let appear = StageMotion.easeOut((frame.time - row.start + 0.12) / 0.4)
            guard appear > 0 else { continue }
            let slot = CGFloat(rowIndex) - CGFloat(layout.rows.count - 1) / 2
            let rise = 18 * unit * CGFloat(1 - appear)
            let y = frame.centre.y + slot * rowHeight + rise - leaveLift
            var x = frame.centre.x - row.width * layout.fit / 2
            for (step, pieceIndex) in row.range.enumerated() {
                let piece = layout.pieces[pieceIndex]
                let width = layout.widths[pieceIndex] * layout.fit
                let pulse = CGFloat(StageMotion.pulse(frame.time, piece.word))
                let sung = frame.time >= piece.word.start
                let centre = CGPoint(x: x + width / 2, y: y)
                if row.tilt {
                    let up: CGFloat = step % 2 == 0 ? -1 : 1
                    StageText.draw(
                        &context, piece.text, font: tiltFont,
                        color: palette.accent.color(sung ? 1 : 0.62),
                        at: CGPoint(x: centre.x, y: centre.y + up * size * 0.07),
                        scale: 1 + 0.06 * pulse, rotation: Double(up) * 3,
                        shear: -0.22, opacity: appear * (1 - leave),
                        glow: palette.accent.color(0.8), glowRadius: 12 * unit * pulse)
                } else {
                    StageText.draw(
                        &context, piece.text, font: normalFont,
                        color: palette.ink.color(sung ? 1 : 0.6),
                        at: centre, scale: 1 + 0.05 * pulse,
                        opacity: appear * (1 - leave),
                        glow: palette.ink.color(0.6), glowRadius: 8 * unit * pulse)
                }
                x += width + layout.gaps[pieceIndex] * layout.fit
            }
        }
    }

    private func makeLayout(_ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame) -> Layout {
        let pieces = StageText.pieces(of: line, splitCJK: true)
        var random = StageRandom(line: line)
        let size = min(118 * frame.unit, max(64 * frame.unit, frame.width * 0.066))
        guard !pieces.isEmpty else {
            return Layout(pieces: [], widths: [], gaps: [], rows: [], size: size, fit: 1)
        }

        // Longer lines break into more rows; the jitter keeps equal lengths from always
        // breaking alike.
        let count = pieces.reduce(0) { $0 + max(1, $1.text.count / ($1.cjk ? 1 : 3)) }
        let score = log(Double(count) + 4) / log(24) * (0.7 + 0.6 * random.next())
        var rowCount = score < 0.45 ? 1 : score < 1.05 ? 2 : score < 1.7 ? 3 : 4
        rowCount = max(1, min(rowCount, pieces.count))
        let tiltRow = random.next() < 0.55 ? Int(random.next() * Double(rowCount)) : -1

        // Even breaks, nudged onto a word space when one is within two pieces.
        var bounds: [Int] = [0]
        for k in 1..<max(1, rowCount) {
            let target = Int((Double(pieces.count) * Double(k) / Double(rowCount)).rounded())
            var best = target
            for offset in [0, -1, 1, -2, 2] {
                let candidate = target + offset
                if candidate > bounds.last!, candidate < pieces.count, pieces[candidate - 1].spaced {
                    best = candidate
                    break
                }
            }
            if best > bounds.last!, best < pieces.count { bounds.append(best) }
        }
        bounds.append(pieces.count)

        var widths: [CGFloat] = []
        var gaps: [CGFloat] = []
        var rows: [Row] = []
        for rowIndex in 0..<(bounds.count - 1) {
            let range = bounds[rowIndex]..<bounds[rowIndex + 1]
            let tilt = rowIndex == tiltRow
            let font = tilt ? StageText.sans(size * 1.04, .light) : StageText.sans(size, .regular)
            var rowWidth: CGFloat = 0
            for index in range {
                let width = StageText.width(context, pieces[index].text, font)
                let gap = index == range.upperBound - 1 ? 0 : StageText.gap(after: pieces[index], size: size)
                widths.append(width)
                gaps.append(gap)
                rowWidth += width + gap
            }
            rows.append(Row(
                range: range, tilt: tilt,
                start: pieces[range.lowerBound].word.start, width: rowWidth))
        }
        let widest = rows.map(\.width).max() ?? 1
        let fit = widest > frame.width * 0.85 ? max(0.5, frame.width * 0.85 / widest) : 1
        return Layout(pieces: pieces, widths: widths, gaps: gaps, rows: rows, size: size, fit: fit)
    }
}

// MARK: - 云阶 (partita)

/// The line steps down the middle as a column of rows, each its own size (0.8–1.7×) and
/// pushed alternately left and right, with a hairline and a tick on the side it leans to.
/// A row slides in from that side as it is reached; its words come in one by one as in 流光,
/// and a large row's words swell over each other while they are sung.
final class PartitaStage: StageRenderer {
    var drawsScenery: Bool { true }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private struct Item {
        let word: StageWord
        let offsets: [CGFloat]
        let width: CGFloat
        /// Centre from the row's.
        let centre: CGPoint
        let rotation: Double
        let passedRotation: Double
        let entry: CGSize
    }

    private struct Row {
        let items: [Item]
        /// The row's box: its centre from the middle of the screen, and its size.
        let centre: CGPoint
        let box: CGSize
        let scale: CGFloat
        let leansLeft: Bool
        let start: Double
        let end: Double
    }

    private struct Layout {
        let rows: [Row]
        let size: CGFloat
    }

    private let cache = StageLayoutCache<Layout>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        if frame.inInterlude {
            StageText.drawInterlude(&context, frame)
            return
        }
        guard let index = frame.shownIndex else { return }
        let line = frame.lyrics.lines[index]
        // The line before leaves as this one comes in, unless an interlude has already taken it.
        if index > 0, line.start - frame.lyrics.lines[index - 1].end <= 3,
            !frame.lyrics.lines[index - 1].isInterlude
        {
            let leaving = (frame.time - line.start + StageGlow.lookahead) / 0.3
            if leaving < 1 { drawLine(&context, frame, index - 1, exit: max(0, leaving)) }
        }
        drawLine(&context, frame, index, exit: 0)
    }

    private func drawLine(_ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int, exit: Double) {
        let line = frame.lyrics.lines[index]
        let layout = cache.value(line.id, frame) { makeLayout(context, line, frame) }
        let font = StageText.serif(layout.size)
        let motion = StageLineMotion(frame, line: line, exit: exit)
        let unit = max(1, frame.unit)
        let t = frame.time
        var singing: [(Item, StageGlow.Pose, CGPoint, CGFloat)] = []

        for row in layout.rows {
            let begin = row.start - StageGlow.lookahead
            guard t >= begin else { continue }
            let age = t - begin
            let p = CGFloat(StageGlow.spring(age))
            let rowScale = 0.85 + 0.15 * p
            let slide = (row.leansLeft ? -40 : 40) * unit * (1 - p)
            let rowOpacity = StageMotion.clamp(age / 0.1) * motion.opacity
            func place(_ point: CGPoint) -> CGPoint {
                motion.place(CGPoint(
                    x: row.centre.x + slide + point.x * rowScale, y: row.centre.y + point.y * rowScale))
            }

            // The guide: a hairline under the row and a tick at the end it leans to, growing
            // out from their middles.
            let grow = CGFloat(StageMotion.easeOut(age / 0.4))
            let half = CGSize(width: row.box.width / 2, height: row.box.height / 2)
            let lit = t <= row.end
            let tickX = row.leansLeft ? -half.width - 8 * unit : half.width + 8 * unit
            let ruleMid = row.leansLeft ? 2 * unit : -2 * unit
            let ruleHalf = (row.box.width + 36 * unit) / 2 * grow
            var guide = Path()
            guide.move(to: place(CGPoint(x: tickX, y: half.height - 16 * unit * grow)))
            guide.addLine(to: place(CGPoint(x: tickX, y: half.height + 16 * unit * grow)))
            guide.move(to: place(CGPoint(x: ruleMid - ruleHalf, y: half.height + 8 * unit)))
            guide.addLine(to: place(CGPoint(x: ruleMid + ruleHalf, y: half.height + 8 * unit)))
            var ink = context
            ink.opacity = rowOpacity
            if lit {
                ink.addFilter(.shadow(color: frame.palette.accent.color(0.3), radius: 5 * unit))
            }
            ink.stroke(
                guide,
                with: .color(lit ? frame.palette.accent.color(0.7) : frame.palette.ink.color(0.32)),
                lineWidth: 1)

            for item in row.items {
                guard let pose = StageGlow.pose(
                    t, item.word, scale: row.scale, rotation: item.rotation,
                    passedRotation: item.passedRotation, entry: item.entry)
                else { continue }
                let centre = place(item.centre)
                if pose.active {
                    singing.append((item, pose, centre, rowScale))
                } else {
                    StageGlow.draw(
                        &context, item.word, offsets: item.offsets, width: item.width, font: font,
                        centre: centre, pose: pose, time: t, palette: frame.palette, unit: frame.unit,
                        scale: rowScale * motion.scale, opacity: rowOpacity, blur: motion.blur)
                }
            }
        }
        for (item, pose, centre, rowScale) in singing {
            StageGlow.draw(
                &context, item.word, offsets: item.offsets, width: item.width, font: font,
                centre: centre, pose: pose, time: t, palette: frame.palette, unit: frame.unit,
                scale: rowScale * motion.scale, opacity: motion.opacity, blur: motion.blur)
        }
    }

    private func makeLayout(_ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame) -> Layout {
        let unit = max(1, frame.unit)
        let size = min(72 * unit, max(40, frame.width * 0.055))
        let font = StageText.serif(size)
        let words = StageText.words(of: line)
        guard !words.isEmpty else { return Layout(rows: [], size: size) }
        var random = StageRandom(line: line)

        // As many rows as fit in two thirds of the height at about 100 pt each, the words
        // dealt out in runs of random length around the even share.
        let fits = max(1, Int(frame.height * 0.65 / (100 * unit)))
        let rowCount = min(words.count, fits)
        var runs: [Range<Int>] = []
        var next = 0
        for row in 0..<rowCount {
            let left = words.count - next
            let rowsLeft = rowCount - row
            var length = left
            if rowsLeft > 1 {
                let share = Double(left) / Double(rowsLeft)
                let wanted = Int((share + (random.next() - 0.5) * share).rounded())
                length = max(1, min(Int(ceil(share * 1.5)), wanted))
            }
            length = max(1, min(length, left - (rowsLeft - 1)))
            runs.append(next..<(next + length))
            next += length
        }

        let padding = CGSize(width: 8 * unit, height: 3.2 * unit)
        let boxHeight = size * 1.22 + padding.height * 2
        let pitch = boxHeight + 9.6 * unit
        let total = CGFloat(rowCount) * pitch - 9.6 * unit
        var rows: [Row] = []
        for (rowIndex, run) in runs.enumerated() {
            let leansLeft = rowIndex % 2 == 0
            let stagger = CGFloat(20 + random.next() * 80) * unit
            let scale = CGFloat(0.8 + random.next() * 0.9)
            var measured: [([CGFloat], CGFloat)] = []
            var x = padding.width
            var lefts: [CGFloat] = []
            for index in run {
                let word = words[index]
                let metrics = StageGlow.measure(context, word, font)
                measured.append(metrics)
                lefts.append(x)
                // Folia keeps a fixed 0.8 rem after every word of a row, the last one included.
                x += metrics.1 + 12.8 * unit
            }
            let boxWidth = x + padding.width
            var items: [Item] = []
            for (k, index) in run.enumerated() {
                let (offsets, width) = measured[k]
                items.append(Item(
                    word: words[index], offsets: offsets, width: width,
                    centre: CGPoint(
                        x: lefts[k] + width / 2 - boxWidth / 2 + CGFloat(random.signed()) * 6 * unit,
                        y: CGFloat(random.signed()) * 6 * unit),
                    rotation: random.signed() * 3, passedRotation: random.signed() * 10,
                    entry: CGSize(
                        width: CGFloat(random.signed()) * 100 * unit,
                        height: CGFloat(random.signed()) * 50 * unit)))
            }
            let bias = CGFloat(rowIndex) - CGFloat(rowCount - 1) / 2
            rows.append(Row(
                items: items,
                centre: CGPoint(
                    x: leansLeft ? -stagger : stagger,
                    y: -total / 2 + CGFloat(rowIndex) * pitch + boxHeight / 2 + bias * 2.5 * unit),
                box: CGSize(width: boxWidth, height: boxHeight), scale: scale, leansLeft: leansLeft,
                start: words[run.lowerBound].start,
                end: run.map { words[$0].end }.max() ?? words[run.lowerBound].end))
        }
        return Layout(rows: rows, size: size)
    }
}

// MARK: - 心象 (cadenza)

/// The line's characters are scattered across the middle of the screen in reading order,
/// each its own size and slightly turned, one of them — the longest held — much larger.
/// A character being sung lights up inside a fine ring; sung ones drift slowly outward.
final class CadenzaStage: StageRenderer {
    var drawsScenery: Bool { true }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private struct Slot {
        let piece: StagePiece
        let position: CGPoint
        let size: CGFloat
        let width: CGFloat
        let rotation: Double
        let outward: CGVector
    }

    private let cache = StageLayoutCache<[Slot]>()

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        if frame.inInterlude {
            StageText.drawInterlude(&context, frame)
            return
        }
        guard let index = frame.shownIndex else { return }
        let line = frame.lyrics.lines[index]
        if index > 0 {
            let leaving = (frame.time - line.start) / 0.5
            if leaving < 1 { drawLine(&context, frame, index - 1, entry: 1, exit: max(0, leaving)) }
        }
        let entry = StageMotion.easeOut((frame.time - line.start + 0.3) / 0.5)
        drawLine(&context, frame, index, entry: entry, exit: 0)
    }

    private func drawLine(
        _ context: inout GraphicsContext, _ frame: StageFrame, _ index: Int,
        entry: Double, exit: Double
    ) {
        let line = frame.lyrics.lines[index]
        let slots = cache.value(line.id, frame) { makeLayout(context, line, frame) }
        let unit = frame.unit
        let palette = frame.palette
        let leave = StageMotion.easeOut(exit)
        let t = frame.time

        let rank: (Slot) -> Int = { slot in
            switch StageMotion.state(of: slot.piece.word, at: t, minimum: 0.25) {
            case .waiting: return 0
            case .passed: return 1
            case .active: return 2
            }
        }
        for slot in slots.sorted(by: { rank($0) < rank($1) }) {
            let word = slot.piece.word
            let font = StageText.serif(slot.size)
            var point = slot.position
            var color = palette.ink
            var opacity = 1.0
            var scale: CGFloat = 1
            var glow = 0.0
            var ring = 0.0
            var ringGrowth: CGFloat = 0

            switch StageMotion.state(of: word, at: t, minimum: 0.25) {
            case .waiting:
                let warm = StageMotion.progress(t, from: word.start - 0.8, to: word.start)
                let pull = 14 * unit * CGFloat(1 - warm)
                opacity = 0.18 + 0.22 * warm
                scale = CGFloat(0.9 + 0.06 * warm)
                point.x -= slot.outward.dx * pull
                point.y -= slot.outward.dy * pull
            case .active:
                let pop = StageMotion.easeOutBack((t - word.start) / 0.25)
                let through = StageMotion.progress(t, from: word.start, to: StageMotion.activeEnd(word, minimum: 0.25))
                scale = CGFloat(1 + 0.22 * pop)
                color = palette.accent
                glow = 1
                ring = 0.5 * (1 - 0.3 * through)
                ringGrowth = CGFloat(0.08 * through)
            case .passed:
                let since = t - StageMotion.activeEnd(word, minimum: 0.25)
                let settle = StageMotion.easeOut(since / 0.6)
                color = StageRGB.mix(palette.accent, palette.ink, settle)
                scale = CGFloat(1.22 - 0.22 * settle)
                glow = 0.15 + 0.85 * (1 - settle)
                ring = 0.35 * (1 - settle)
                ringGrowth = CGFloat(0.08 + 0.1 * settle)
                let drift = 18 * unit * CGFloat(StageMotion.easeOut(since / 2.5))
                point.x += slot.outward.dx * drift
                point.y += slot.outward.dy * drift
                opacity = 0.92
            }

            let fling = 70 * unit * CGFloat(leave)
            point.x += slot.outward.dx * fling
            point.y += slot.outward.dy * fling
            opacity *= entry * (1 - leave)
            let screen = CGPoint(x: frame.centre.x + point.x, y: frame.centre.y + point.y)

            if ring > 0.01 {
                // A circle round a character, an ellipse round a longer word, turned with it.
                let ry = slot.size * 0.78 * (1 + ringGrowth)
                let rx = max(ry, slot.width * scale * 0.62 * (1 + ringGrowth))
                var ringLayer = context
                ringLayer.translateBy(x: screen.x, y: screen.y)
                ringLayer.rotate(by: .degrees(slot.rotation))
                ringLayer.stroke(
                    Path(ellipseIn: CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)),
                    with: .color(palette.accent.color(ring * opacity)), lineWidth: 1.2)
            }
            StageText.draw(
                &context, slot.piece.text, font: font, color: color.color(), at: screen,
                scale: scale, rotation: slot.rotation, opacity: opacity,
                glow: glow > 0.01 ? palette.accent.color(0.85 * glow) : nil,
                glowRadius: 24 * unit * CGFloat(glow), blur: 6 * CGFloat(leave))
        }
    }

    private func makeLayout(_ context: GraphicsContext, _ line: LyricLine, _ frame: StageFrame) -> [Slot] {
        let pieces = StageText.pieces(of: line, splitCJK: true)
        guard !pieces.isEmpty else { return [] }
        var random = StageRandom(line: line)
        let base = min(92 * frame.unit, max(46 * frame.unit, frame.width * 0.05))
        let regionWidth = frame.width * 0.64
        let regionHeight = frame.height * 0.44
        let hero = pieces.count > 2
            ? pieces.indices.max(by: {
                (pieces[$0].word.end - pieces[$0].word.start) < (pieces[$1].word.end - pieces[$1].word.start)
            }) : nil

        var placed: [(CGPoint, CGFloat)] = []
        var slots: [Slot] = []
        let column = regionWidth / CGFloat(pieces.count)
        for (index, piece) in pieces.enumerated() {
            let size: CGFloat = index == hero ? base * 1.6 : base * CGFloat(0.82 + 0.4 * random.next())
            let width = StageText.width(context, piece.text, StageText.serif(size))
            let radius = max(width, size) * 0.55
            let anchorX = -regionWidth / 2 + (CGFloat(index) + 0.5) * column

            // Best of a few candidates: the one furthest from everything already placed.
            var best = CGPoint.zero
            var bestScore = -CGFloat.greatestFiniteMagnitude
            for _ in 0..<24 {
                let spreadX = CGFloat(random.signed()) * max(column * 0.8, size * 0.6)
                let spreadY = CGFloat(random.signed()) * regionHeight / 2
                let candidate = CGPoint(x: anchorX + spreadX, y: spreadY - frame.height * 0.03)
                let score = placed.map { other in
                    hypot(candidate.x - other.0.x, candidate.y - other.0.y) / (radius + other.1)
                }.min() ?? 10
                if score > bestScore {
                    bestScore = score
                    best = candidate
                }
                if score > 1.4 { break }
            }
            placed.append((best, radius))
            let length = max(1, hypot(best.x, best.y))
            slots.append(Slot(
                piece: piece, position: best, size: size, width: width,
                rotation: random.signed() * 10,
                outward: CGVector(dx: best.x / length, dy: best.y / length)))
        }
        return slots
    }
}

// MARK: - 浮名 (fume)

/// The whole song set as one article, paragraph by paragraph across a wide page; a camera
/// travels through it to the line being sung. Read lines stay behind as dim text, lines to
/// come wait as ghosts, and the character being sung is stamped with a block of accent.
final class FumeStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { true }
    var subtitleSerif: Bool { true }

    private struct Row {
        let origin: CGPoint
        let pieces: [StagePiece]
        let offsets: [CGFloat]
        let widths: [CGFloat]
        let width: CGFloat
    }

    private struct Article {
        let rows: [Row]
        let size: CGFloat
    }

    private struct Ornament {
        let star: Bool
        let position: CGPoint
        let radius: CGFloat
        let turn: Double
    }

    private let cache = StageLayoutCache<Article>()
    private var ornamentKey = ""
    private var ornaments: [Ornament] = []

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let lines = frame.lyrics.lines
        guard !lines.isEmpty else { return }
        let article = cache.value(0, frame) { makeArticle(context, frame) }
        let t = frame.time
        let index = frame.currentIndex ?? 0

        // The camera: on the line being sung, gliding to the next over the half second
        // before it starts, with a slight pull back mid-flight.
        var camera = focus(article, index, frame)
        var zoom: CGFloat = 1
        if index + 1 < lines.count {
            let next = lines[index + 1].start
            let p = (t - (next - 0.5)) / 0.5
            if p > 0 {
                let eased = CGFloat(StageMotion.easeInOut(p))
                let target = focus(article, index + 1, frame)
                camera = CGPoint(
                    x: camera.x + (target.x - camera.x) * eased,
                    y: camera.y + (target.y - camera.y) * eased)
                zoom = CGFloat(1 - 0.08 * sin(StageMotion.clamp(p) * .pi))
            }
        }
        if frame.currentIndex == nil, let first = lines.first, first.start - t > 0.5 {
            zoom = 0.94
        }

        drawOrnaments(&context, frame, camera: camera)

        let palette = frame.palette
        let unit = frame.unit
        let size = article.size
        let font = StageText.serif(size)
        let visibleTop = camera.y - frame.height / zoom
        let visibleBottom = camera.y + frame.height / zoom
        var layer = context
        layer.translateBy(x: frame.centre.x, y: frame.centre.y)
        layer.scaleBy(x: zoom, y: zoom)
        layer.translateBy(x: -camera.x, y: -camera.y)

        for (rowIndex, row) in article.rows.enumerated() {
            guard row.origin.y > visibleTop, row.origin.y < visibleBottom else { continue }
            let line = lines[rowIndex]
            if rowIndex < index || (rowIndex == index && frame.inInterlude) {
                // Read: fades to a trace over a second after it was sung.
                let sungEnd = line.words.last?.end ?? line.end
                let fade = StageMotion.easeOut((t - sungEnd) / 1.2)
                let alpha = 1 - 0.66 * fade
                for (pieceIndex, piece) in row.pieces.enumerated() {
                    StageText.draw(
                        &layer, piece.text, font: font,
                        color: StageRGB.mix(palette.accent, palette.ink, 0.35 + 0.65 * fade).color(alpha),
                        at: CGPoint(x: row.origin.x + row.offsets[pieceIndex], y: row.origin.y),
                        anchor: .bottomLeading)
                }
            } else if rowIndex > index || frame.currentIndex == nil {
                for (pieceIndex, piece) in row.pieces.enumerated() {
                    StageText.draw(
                        &layer, piece.text, font: font, color: palette.ink.color(0.13),
                        at: CGPoint(x: row.origin.x + row.offsets[pieceIndex], y: row.origin.y),
                        anchor: .bottomLeading)
                }
            } else {
                for (pieceIndex, piece) in row.pieces.enumerated() {
                    let point = CGPoint(x: row.origin.x + row.offsets[pieceIndex], y: row.origin.y)
                    switch StageMotion.state(of: piece.word, at: t, minimum: 0.2) {
                    case .waiting:
                        StageText.draw(
                            &layer, piece.text, font: font, color: palette.ink.color(0.16),
                            at: point, anchor: .bottomLeading)
                    case .active:
                        let wipe = StageMotion.easeOut((t - piece.word.start) / 0.18)
                        let blockWidth = (row.widths[pieceIndex] + size * 0.1) * CGFloat(wipe)
                        let block = CGRect(
                            x: point.x - size * 0.05, y: point.y - size * 0.98,
                            width: blockWidth, height: size * 1.06)
                        // The block glows; the character on it goes dark, to read against it.
                        var stamp = layer
                        stamp.addFilter(.shadow(color: palette.accent.color(0.6), radius: 22 * unit))
                        stamp.fill(Path(block), with: .color(palette.accent.color(0.86)))
                        StageText.draw(
                            &layer, piece.text, font: font,
                            color: StageRGB.mix(palette.accent, palette.deep, 0.9 * wipe).color(),
                            at: point, anchor: .bottomLeading)
                    case .passed:
                        let settle = StageMotion.easeOut((t - StageMotion.activeEnd(piece.word, minimum: 0.2)) / 0.5)
                        StageText.draw(
                            &layer, piece.text, font: font,
                            color: StageRGB.mix(palette.accent, palette.ink, 0.15).color(),
                            at: point, anchor: .bottomLeading,
                            glow: palette.accent.color(0.55),
                            glowRadius: 14 * unit * CGFloat(1 - 0.6 * settle))
                    }
                }
            }
        }
    }

    /// Where the camera looks while a line is sung: its start held a little left of centre;
    /// a line too long for the screen pans with the piece being sung.
    private func focus(_ article: Article, _ index: Int, _ frame: StageFrame) -> CGPoint {
        guard article.rows.indices.contains(index) else { return .zero }
        let row = article.rows[index]
        var x = row.origin.x + frame.width * 0.3
        if row.width > frame.width * 0.66, !row.pieces.isEmpty {
            var reached: CGFloat = 0
            for (pieceIndex, piece) in row.pieces.enumerated() {
                let p = StageMotion.progress(frame.time, from: piece.word.start, to: piece.word.end)
                guard p > 0 else { break }
                reached = row.offsets[pieceIndex] + row.widths[pieceIndex] * CGFloat(p)
            }
            x += max(0, min(row.width - frame.width * 0.62, reached - frame.width * 0.5))
        }
        return CGPoint(x: x, y: row.origin.y - article.size * 0.45)
    }

    private func makeArticle(_ context: GraphicsContext, _ frame: StageFrame) -> Article {
        let size = min(110 * frame.unit, max(54, frame.height * 0.082))
        let font = StageText.serif(size)
        let lineGap = size * 1.42
        let indents: [CGFloat] = [0, 0.5, 0.18, 0.62].map { $0 * frame.width }
        var rows: [Row] = []
        var y: CGFloat = 0
        var paragraph = 0
        var inParagraph = 0
        for (index, line) in frame.lyrics.lines.enumerated() {
            if index > 0 {
                let previous = frame.lyrics.lines[index - 1]
                let gap = line.start - (previous.words.last?.end ?? previous.end)
                if inParagraph >= 4 || gap > 4 {
                    paragraph += 1
                    inParagraph = 0
                    y += size * 0.7
                }
                y += lineGap
            }
            inParagraph += 1
            let pieces = StageText.pieces(of: line, splitCJK: true)
            var offsets: [CGFloat] = []
            var widths: [CGFloat] = []
            var x: CGFloat = 0
            for piece in pieces {
                let width = StageText.width(context, piece.text, font)
                offsets.append(x)
                widths.append(width)
                x += width + StageText.gap(after: piece, size: size)
            }
            rows.append(Row(
                origin: CGPoint(x: indents[paragraph % indents.count], y: y),
                pieces: pieces, offsets: offsets, widths: widths, width: x))
        }
        return Article(rows: rows, size: size)
    }

    /// Fume's own backdrop instead of the drifting shapes: a few four-pointed stars and
    /// long arcs drawn in hairline accent, sliding past slower than the text.
    private func drawOrnaments(_ context: inout GraphicsContext, _ frame: StageFrame, camera: CGPoint) {
        if ornamentKey != frame.sheetID {
            ornamentKey = frame.sheetID
            var random = StageRandom(seed: StageRandom.hash(frame.sheetID))
            ornaments = (0..<6).map { index in
                Ornament(
                    star: index < 4,
                    position: CGPoint(x: CGFloat(random.next()), y: CGFloat(random.next())),
                    radius: CGFloat(index < 4 ? 70 + random.next() * 110 : 380 + random.next() * 320),
                    turn: random.signed())
            }
        }
        let unit = frame.unit
        let color = frame.palette.accent.color(0.2)
        for ornament in ornaments {
            // Parallax: the ornaments move at an eighth of the text's speed and wrap.
            let span = CGSize(width: frame.width * 1.4, height: frame.height * 1.4)
            var x = (ornament.position.x * span.width - camera.x * 0.12)
                .truncatingRemainder(dividingBy: span.width)
            var y = (ornament.position.y * span.height - camera.y * 0.12)
                .truncatingRemainder(dividingBy: span.height)
            if x < 0 { x += span.width }
            if y < 0 { y += span.height }
            x -= frame.width * 0.2
            y -= frame.height * 0.2
            let radius = ornament.radius * unit
            var layer = context
            layer.translateBy(x: x, y: y)
            layer.rotate(by: .degrees(frame.clock * 2 * ornament.turn))
            if ornament.star {
                var path = Path()
                for point in 0..<8 {
                    let angle = Double(point) * .pi / 4 - .pi / 2
                    let r = point % 2 == 0 ? radius : radius * 0.32
                    let p = CGPoint(x: CGFloat(cos(angle)) * r, y: CGFloat(sin(angle)) * r)
                    if point == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                path.closeSubpath()
                layer.stroke(path, with: .color(color), lineWidth: 1.2)
            } else {
                var path = Path()
                path.addArc(
                    center: .zero, radius: radius, startAngle: .degrees(-70),
                    endAngle: .degrees(40), clockwise: false)
                layer.stroke(path, with: .color(color), lineWidth: 1)
            }
        }
    }
}

// MARK: - 静止 (still)

/// The quiet one: the line before, the line now and the line after, centred, with their
/// translations; on each new line the three slide up one place. No scenery, nothing
/// pulses — the cheapest theme to keep on screen.
final class StillStage: StageRenderer {
    var drawsScenery: Bool { false }
    var showsSubtitle: Bool { false }

    func draw(_ context: inout GraphicsContext, _ frame: StageFrame) {
        let lines = frame.lyrics.lines
        guard !lines.isEmpty else { return }
        let unit = frame.unit
        let palette = frame.palette
        let index = frame.currentIndex ?? -1
        let age = index >= 0 ? frame.time - lines[index].start : 10
        let move = StageMotion.easeOut(age / 0.5)
        let spacing = 128 * unit

        for k in -2...2 {
            let lineIndex = index + k
            guard lines.indices.contains(lineIndex) else { continue }
            let line = lines[lineIndex]
            guard !line.isInterlude else { continue }
            let position = Double(k) + (1 - move)
            let emphasis = max(0, 1 - abs(position))
            let opacity = (0.3 + 0.7 * emphasis) * StageMotion.clamp(2.2 - abs(position))
            guard opacity > 0.01 else { continue }
            let size = CGFloat(30 + 12 * emphasis) * unit
            let font = StageText.serif(size, emphasis > 0.5 ? .bold : .semibold)
            let width = StageText.width(context, line.text, font)
            let fit = width > frame.width * 0.86 ? max(0.6, frame.width * 0.86 / width) : 1
            let y = frame.centre.y + CGFloat(position) * spacing - (line.translation == nil ? 0 : 14 * unit)
            StageText.draw(
                &context, line.text, font: font, color: palette.ink.color(),
                at: CGPoint(x: frame.centre.x, y: y), scale: fit, opacity: opacity,
                glow: Color.black.opacity(0.5), glowRadius: 6)
            if let translation = line.translation {
                StageText.draw(
                    &context, translation,
                    font: StageText.sans(CGFloat(19 + 4 * emphasis) * unit, emphasis > 0.5 ? .medium : .regular),
                    color: palette.subtitle.color(), at: CGPoint(x: frame.centre.x, y: y + size * 0.95),
                    opacity: opacity * 0.85)
            }
        }
    }
}
