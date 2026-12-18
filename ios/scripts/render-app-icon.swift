// Render Diri's macOS icon artwork as an opaque, full-bleed iOS icon.
// iOS supplies the outer mask; do not bake macOS-style rounded corners into it.
// Sources: diri-odin/assets/diri.icon/Assets/glow.svg and ribbon.svg.
// Run from ios/: xcrun swift scripts/render-app-icon.swift
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let size: CGFloat = 1024
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let context = CGContext(
    data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8,
    bytesPerRow: 0, space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!

// SVG coordinates have y pointing down; CoreGraphics starts bottom-left.
context.translateBy(x: 0, y: size)
context.scaleBy(x: 1, y: -1)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat(hex >> 16 & 0xFF) / 255,
        green: CGFloat(hex >> 8 & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha)
}

// glow.svg: vertical sky with three soft radial glows.
let sky = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        color(0x1F1B2E), color(0x3C2F55), color(0x8A6F9A), color(0xC99AA6), color(0xE3A99C),
    ] as CFArray,
    locations: [0, 0.30, 0.58, 0.82, 1])!
context.drawLinearGradient(sky, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size), options: [])

func radial(cx: CGFloat, cy: CGFloat, radius: CGFloat, stops: [(CGFloat, CGColor)]) {
    let gradient = CGGradient(
        colorsSpace: colorSpace,
        colors: stops.map(\.1) as CFArray,
        locations: stops.map(\.0))!
    let center = CGPoint(x: cx, y: cy)
    context.drawRadialGradient(
        gradient, startCenter: center, startRadius: 0,
        endCenter: center, endRadius: radius, options: [])
}

radial(cx: 0.08 * size, cy: 0.78 * size, radius: 0.5 * size, stops: [
    (0, color(0xDC9387, 0.75)), (1, color(0xDC9387, 0)),
])
radial(cx: 0.96 * size, cy: 0.62 * size, radius: 0.5 * size, stops: [
    (0, color(0xA8C2E8, 0.60)), (1, color(0xA8C2E8, 0)),
])
radial(cx: 0.50 * size, cy: 1.02 * size, radius: 0.62 * size, stops: [
    (0, color(0xF6CDB2, 0.95)), (0.55, color(0xF6CDB2, 0.25)), (1, color(0xF6CDB2, 0)),
])

// ribbon.svg: the white d stroke, translated (-58, 4), 78 wide, round ends.
func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x - 58, y: y + 4) }
let ribbon = CGMutablePath()
ribbon.move(to: pt(640, 220))
ribbon.addCurve(to: pt(632, 690), control1: pt(642, 420), control2: pt(648, 600))
ribbon.addCurve(to: pt(458, 792), control1: pt(612, 790), control2: pt(520, 806))
ribbon.addCurve(to: pt(342, 598), control1: pt(356, 770), control2: pt(326, 676))
ribbon.addCurve(to: pt(532, 492), control1: pt(360, 512), control2: pt(452, 470))
ribbon.addCurve(to: pt(812, 720), control1: pt(630, 520), control2: pt(700, 640))
context.addPath(ribbon)
context.setStrokeColor(color(0xFFFFFF))
context.setLineWidth(78)
context.setLineCap(.round)
context.setLineJoin(.round)
context.strokePath()

let destination = URL(fileURLWithPath: "DiriPhone/Assets.xcassets/AppIcon.appiconset/AppIcon.png")
let imageDestination = CGImageDestinationCreateWithURL(
    destination as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(imageDestination, context.makeImage()!, nil)
guard CGImageDestinationFinalize(imageDestination) else { fatalError("Could not write icon") }
print("Rendered opaque 1024px Diri app icon from macOS artwork.")
