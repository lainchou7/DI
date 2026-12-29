import AppKit
import CoreGraphics

// Renders the DI app icon entirely in code.
//
// The capsule dots the letter i. The monochrome tiles follow the light and dark
// system appearances, with a light .icns fallback on macOS 15.
//
// Usage: swift makeicon.swift <iconDir> [<websitePublicDir>]
// (or via build-icon.sh, which also compiles both documents with actool into asset
// catalogs + fallback .icns files). Writes into <iconDir>:
//   AppIcon.icon/     (Icon Composer document, light + dark: art-light.png, art-dark.png)
//   DevAppIcon.icon/  (the same, with an amber DEV plate layer for DI Dev)
// With a website directory, also the site's 256px icons (app-icon.png is the black
// tile, app-icon-light.png the white one), and a preview sheet to
// /tmp/di-icon-preview.png.
//
// The app only follows the appearance if its Info.plist names the catalog icon with
// CFBundleIconName. Without it macOS takes the .icns and darkens it on its own, and the
// light rendition turned dark is black letters on a black tile.

let iconDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let websiteDir = CommandLine.arguments.count > 2
    ? URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true) : nil
let fm = FileManager.default

func srgb(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

struct Appearance {
    let tile: CGColor
    let letters: CGColor
    let island: CGColor
    /// Icon Composer's form of the tile color.
    let tileSpec: String
}

let light = Appearance(
    tile: srgb(0xFFFFFF), letters: srgb(0x0D0D0D), island: srgb(0x8E8E93),
    tileSpec: "srgb:1.00000,1.00000,1.00000,1.00000")
let dark = Appearance(
    tile: srgb(0x000000), letters: srgb(0xFFFFFF), island: srgb(0x8E8E93),
    tileSpec: "srgb:0.00000,0.00000,0.00000,1.00000")

// The mark is drawn in the coordinates it was designed in: a 1024 canvas whose 824pt
// tile starts at 100, y pointing down — the same numbers as Website/public/icon.svg.
// `designToCanvas` maps that onto a full-bleed square of `px` pixels, y up.
func designToCanvas(_ px: CGFloat) -> CGAffineTransform {
    let k = px / 824
    return CGAffineTransform(a: k, b: 0, c: 0, d: -k, tx: -100 * k, ty: px + 100 * k)
}

/// The D: a stem and a half-round bowl, its counter the same shape inset by one stroke.
/// Outer corners are eased a little so the letter sits with the round i beside it.
func letterD() -> CGPath {
    let path = CGMutablePath()
    let left: CGFloat = 254, top: CGFloat = 316, bottom: CGFloat = 708
    let bowlX: CGFloat = 412, radius: CGFloat = 196, corner: CGFloat = 18
    path.move(to: CGPoint(x: left + corner, y: top))
    path.addLine(to: CGPoint(x: bowlX, y: top))
    path.addArc(
        center: CGPoint(x: bowlX, y: (top + bottom) / 2), radius: radius,
        startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
    path.addLine(to: CGPoint(x: left + corner, y: bottom))
    path.addQuadCurve(
        to: CGPoint(x: left, y: bottom - corner), control: CGPoint(x: left, y: bottom))
    path.addLine(to: CGPoint(x: left, y: top + corner))
    path.addQuadCurve(to: CGPoint(x: left + corner, y: top), control: CGPoint(x: left, y: top))
    path.closeSubpath()

    let stroke: CGFloat = 80
    let innerLeft = left + stroke, innerTop = top + stroke + 2, innerBottom = bottom - stroke - 2
    let innerRadius = (innerBottom - innerTop) / 2
    path.move(to: CGPoint(x: innerLeft, y: innerTop))
    path.addLine(to: CGPoint(x: bowlX - 2, y: innerTop))
    path.addArc(
        center: CGPoint(x: bowlX - 2, y: (innerTop + innerBottom) / 2), radius: innerRadius,
        startAngle: -.pi / 2, endAngle: .pi / 2, clockwise: false)
    path.addLine(to: CGPoint(x: innerLeft, y: innerBottom))
    path.closeSubpath()
    return path
}

/// The i: a round-ended stem, and for its dot a small island at cap height.
let stemRect = CGRect(x: 661, y: 440, width: 80, height: 268)
let islandRect = CGRect(x: 629, y: 316, width: 144, height: 66)

func drawMark(_ ctx: CGContext, px: CGFloat, appearance: Appearance) {
    let transform = designToCanvas(px)
    ctx.saveGState()
    ctx.concatenate(transform)
    ctx.setFillColor(appearance.letters)
    ctx.addPath(letterD())
    ctx.fillPath(using: .evenOdd)
    ctx.addPath(CGPath(
        roundedRect: stemRect, cornerWidth: stemRect.width / 2,
        cornerHeight: stemRect.width / 2, transform: nil))
    ctx.fillPath()
    ctx.setFillColor(appearance.island)
    ctx.addPath(CGPath(
        roundedRect: islandRect, cornerWidth: islandRect.height / 2,
        cornerHeight: islandRect.height / 2, transform: nil))
    ctx.fillPath()
    ctx.restoreGState()
}

/// DI Dev's amber plate, below the mark so the letters stay whole. It is the same in
/// every appearance: its job is to be unmistakable next to the ordinary icon.
func drawDevPlate(_ ctx: CGContext, px: CGFloat) {
    let plate = CGRect(x: 262, y: 744, width: 500, height: 122).applying(designToCanvas(px))
    let radius = plate.height * 0.26
    ctx.saveGState()
    ctx.setFillColor(srgb(0xF2A833))
    ctx.addPath(CGPath(roundedRect: plate, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.fillPath()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    let text = NSAttributedString(string: "DEV", attributes: [
        .font: NSFont.systemFont(ofSize: plate.height * 0.62, weight: .heavy),
        .foregroundColor: NSColor(srgbRed: 0.06, green: 0.06, blue: 0.06, alpha: 1),
        .kern: plate.height * 0.02,
        .paragraphStyle: paragraph,
    ])
    let size = text.size()
    text.draw(in: CGRect(
        x: plate.minX, y: plate.midY - size.height / 2, width: plate.width, height: size.height))
    NSGraphicsContext.restoreGraphicsState()
    ctx.restoreGState()
}

func makeContext(_ px: Int) -> CGContext {
    CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

/// Transparent-background art layer for the .icon document; the tile is the root fill.
func artImage(px: Int, appearance: Appearance) -> CGImage {
    let ctx = makeContext(px)
    drawMark(ctx, px: CGFloat(px), appearance: appearance)
    return ctx.makeImage()!
}

/// Complete icon (tile + mark), squircle-masked, for the website and the preview.
func fullIcon(px: Int, appearance: Appearance) -> CGImage {
    let ctx = makeContext(px)
    let s = CGFloat(px)
    let path = CGPath(
        roundedRect: CGRect(x: 0, y: 0, width: s, height: s),
        cornerWidth: s * 0.225, cornerHeight: s * 0.225, transform: nil)
    ctx.addPath(path)
    ctx.clip()
    ctx.setFillColor(appearance.tile)
    ctx.fill(CGRect(x: 0, y: 0, width: s, height: s))
    drawMark(ctx, px: s, appearance: appearance)
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("png encode failed for \(url.lastPathComponent)")
    }
    try! data.write(to: url)
    print("wrote \(url.path)")
}

// 1. Icon Composer documents: the tile is the root fill with a dark specialization, and
//    one art layer per appearance. DI Dev's document adds its plate as a third layer.
//
// Each appearance shows its own art layer and hides the other. Icon Composer also
// knows `image-name-specializations`, but actool drops the specialized image when it
// compiles, which left the dark icon black-on-black; per-appearance visibility
// compiles. The white letters also serve the clear and tinted styles ("tinted" is
// Icon Composer's mono column): those recolor by luminance, and black letters vanish.
// Check all six with Icon Composer's ictool, e.g.
//   ictool AppIcon.icon --export-image --output-file dark.png --platform macOS \
//     --rendition Dark --width 256 --height 256 --scale 1
// (renditions: Default, Dark, ClearLight, ClearDark, TintedLight, TintedDark).
/// One layer of the document, in the formatting Icon Composer itself writes.
func layer(_ name: String, image: String, hidden: [(appearance: String?, value: Bool)] = []) -> String {
    var lines = ["        {", "          \"fill\" : \"none\","]
    if !hidden.isEmpty {
        lines.append("          \"hidden-specializations\" : [")
        lines.append(hidden.map { entry in
            let appearance = entry.appearance.map {
                "              \"appearance\" : \"\($0)\",\n"
            } ?? ""
            return "            {\n\(appearance)              \"value\" : \(entry.value)\n            }"
        }.joined(separator: ",\n"))
        lines.append("          ],")
    }
    lines.append("          \"image-name\" : \"\(image)\",")
    lines.append("          \"name\" : \"\(name)\"")
    lines.append("        }")
    return lines.joined(separator: "\n")
}

let markLayers = [
    layer("di-dark", image: "art-dark.png", hidden: [
        (nil, true), ("dark", false), ("tinted", false),
    ]),
    layer("di-light", image: "art-light.png", hidden: [
        ("dark", true), ("tinted", true),
    ]),
]

func iconJSON(layers: [String]) -> String {
    """
    {
      "fill" : {
        "solid" : "\(light.tileSpec)"
      },
      "fill-specializations" : [
        {
          "appearance" : "dark",
          "value" : {
            "solid" : "\(dark.tileSpec)"
          }
        }
      ],
      "groups" : [
        {
          "layers" : [
    \(layers.joined(separator: ",\n"))
          ],
          "name" : "di",
          "shadow" : {
            "kind" : "neutral",
            "opacity" : 0
          },
          "translucency" : {
            "enabled" : false,
            "value" : 0
          }
        }
      ],
      "supported-platforms" : {
        "squares" : "shared"
      }
    }
    """
}

func writeDocument(named name: String, devPlate: Bool) {
    let bundle = iconDir.appendingPathComponent("\(name).icon", isDirectory: true)
    let assets = bundle.appendingPathComponent("Assets", isDirectory: true)
    try? fm.removeItem(at: assets)
    try! fm.createDirectory(at: assets, withIntermediateDirectories: true)
    writePNG(artImage(px: 1024, appearance: light), to: assets.appendingPathComponent("art-light.png"))
    writePNG(artImage(px: 1024, appearance: dark), to: assets.appendingPathComponent("art-dark.png"))
    if devPlate {
        let ctx = makeContext(1024)
        drawDevPlate(ctx, px: 1024)
        writePNG(ctx.makeImage()!, to: assets.appendingPathComponent("dev-plate.png"))
    }
    let layers = devPlate ? [layer("dev-plate", image: "dev-plate.png")] + markLayers : markLayers
    try! iconJSON(layers: layers).write(
        to: bundle.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
    print("wrote \(bundle.path)/icon.json")
}

writeDocument(named: "AppIcon", devPlate: false)
writeDocument(named: "DevAppIcon", devPlate: true)

// 2. The website's copies. The page puts the black tile on its light paper and the
//    white one on its dark paper, where each has the contrast.
if let websiteDir {
    writePNG(fullIcon(px: 256, appearance: dark), to: websiteDir.appendingPathComponent("app-icon.png"))
    writePNG(
        fullIcon(px: 256, appearance: light),
        to: websiteDir.appendingPathComponent("app-icon-light.png"))
}

// 3. Preview sheet: both appearances on a light desk and a dark desk.
func previewSheet() -> CGImage {
    let cell = 340, pad = 40, icon = 240
    let w = pad + (cell + pad) * 2
    let ctx = makeContext(w)
    ctx.setFillColor(srgb(0xFFFFFF))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: w))
    for (row, appearance) in [(0, light), (1, dark)] {
        for (col, backdrop) in [(0, srgb(0xE5E5E7)), (1, srgb(0x1B1B1E))] {
            let panel = CGRect(
                x: CGFloat(pad + (cell + pad) * col),
                y: CGFloat(w - (pad + cell) * (row + 1)),
                width: CGFloat(cell), height: CGFloat(cell))
            ctx.setFillColor(backdrop)
            ctx.addPath(CGPath(roundedRect: panel, cornerWidth: 24, cornerHeight: 24, transform: nil))
            ctx.fillPath()
            let img = fullIcon(px: icon, appearance: appearance)
            ctx.draw(img, in: CGRect(
                x: panel.midX - CGFloat(icon) / 2, y: panel.midY - CGFloat(icon) / 2,
                width: CGFloat(icon), height: CGFloat(icon)))
        }
    }
    return ctx.makeImage()!
}
writePNG(previewSheet(), to: URL(fileURLWithPath: "/tmp/di-icon-preview.png"))
