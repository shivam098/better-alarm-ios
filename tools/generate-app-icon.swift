// Draws the Wake Up Kid app icon: a friendly alarm clock on a sunrise gradient.
//
//   swift tools/generate-app-icon.swift Alarmy/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png
//
// The output is a 1024 x 1024 opaque PNG, as App Store Connect requires (no alpha
// channel; iOS applies the corner mask). Everything is drawn from primitives —
// SF Symbols may not be used in app icons.

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "AppIcon-1024.png")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

let ink = color(0x2B2D42)
let paper = color(0xFFFFFF)
let sunrise = color(0xFF6B2C)

guard let context = CGContext(
    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpace(name: CGColorSpace.sRGB)!,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else { fatalError("Could not create drawing context") }

// Work in a top-left coordinate space.
context.translateBy(x: 0, y: CGFloat(size))
context.scaleBy(x: 1, y: -1)

// Sky: warm yellow at the top to sunrise orange at the bottom.
let sky = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
    colors: [color(0xFFC548), color(0xFF8A3D), color(0xFF5F2E)] as CFArray,
    locations: [0, 0.55, 1]
)!
context.drawLinearGradient(sky, start: CGPoint(x: 512, y: 0), end: CGPoint(x: 512, y: 1024), options: [])

// Soft glow behind the clock.
let glow = CGGradient(
    colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
    colors: [color(0xFFF4D6, 0.55), color(0xFFF4D6, 0)] as CFArray,
    locations: [0, 1]
)!
let center = CGPoint(x: 512, y: 556)
context.drawRadialGradient(glow, startCenter: center, startRadius: 0, endCenter: center, endRadius: 470, options: [])

func line(from: CGPoint, to: CGPoint, width: CGFloat, color: CGColor) {
    context.setStrokeColor(color)
    context.setLineWidth(width)
    context.setLineCap(.round)
    context.move(to: from)
    context.addLine(to: to)
    context.strokePath()
}

func disc(_ point: CGPoint, _ radius: CGFloat, _ fill: CGColor) {
    context.setFillColor(fill)
    context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
}

func point(angle degrees: CGFloat, radius: CGFloat, from origin: CGPoint = center) -> CGPoint {
    // 0 degrees is 12 o'clock, increasing clockwise.
    let radians = (degrees - 90) * .pi / 180
    return CGPoint(x: origin.x + cos(radians) * radius, y: origin.y + sin(radians) * radius)
}

let body: CGFloat = 292

func dome(angle degrees: CGFloat, gap: CGFloat, radius: CGFloat, _ fill: CGColor) {
    // A half-disc whose flat edge faces the clock, `gap` beyond the rim: a bell,
    // not a round ear.
    let base = point(angle: degrees, radius: body + gap)
    let out = CGVector(dx: base.x - center.x, dy: base.y - center.y)
    let length = (out.dx * out.dx + out.dy * out.dy).squareRoot()
    let u = CGVector(dx: out.dx / length, dy: out.dy / length)
    let v = CGVector(dx: -u.dy, dy: u.dx)
    context.setFillColor(fill)
    context.move(to: CGPoint(x: base.x + v.dx * radius, y: base.y + v.dy * radius))
    for step in 1...64 {
        let t = CGFloat(step) / 64 * .pi
        context.addLine(to: CGPoint(
            x: base.x + radius * (cos(t) * v.dx + sin(t) * u.dx),
            y: base.y + radius * (cos(t) * v.dy + sin(t) * u.dy)
        ))
    }
    context.closePath()
    context.fillPath()
    line(from: point(angle: degrees, radius: body - 20), to: base, width: 34, color: fill)
}

// Legs and bells sit behind the body.
line(from: point(angle: 215, radius: body - 40), to: point(angle: 218, radius: body + 78), width: 58, color: ink)
line(from: point(angle: 145, radius: body - 40), to: point(angle: 142, radius: body + 78), width: 58, color: ink)

for angle: CGFloat in [-40, 40] {
    dome(angle: angle, gap: 30, radius: 118, ink)
}
// Hammer between the bells.
line(from: point(angle: 0, radius: body + 10), to: point(angle: 0, radius: body + 74), width: 40, color: ink)
disc(point(angle: 0, radius: body + 92), 30, ink)

// Clock face with a bold rim.
disc(center, body, ink)
disc(center, body - 40, paper)

// Hour marks.
for hour in 0..<12 {
    let angle = CGFloat(hour) * 30
    let major = hour % 3 == 0
    line(
        from: point(angle: angle, radius: body - (major ? 112 : 92)),
        to: point(angle: angle, radius: body - 76),
        width: major ? 26 : 16,
        color: major ? ink : color(0x2B2D42, 0.35)
    )
}

// Hands at ten past ten: the classic smile.
line(from: center, to: point(angle: 304, radius: 132), width: 40, color: ink)
line(from: center, to: point(angle: 60, radius: 172), width: 28, color: ink)
disc(center, 34, sunrise)
disc(center, 13, paper)

guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)
else { fatalError("Could not encode PNG") }
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("Could not write \(output.path)") }
print("Wrote \(output.path)")
