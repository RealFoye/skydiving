#!/usr/bin/env swift
// Generate Skydiving's macOS AppIcon.icns: a white parachute on a blue sky.
// Usage: swift app/scripts/make_icon.swift [output.icns]   (default app/Resources/AppIcon.icns)
//
// The parachute mirrors ParachuteGeometry in Sources/FreefallClient/UI/Parachute.swift
// (fractions of a square, y down). Keep the two in step.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let hemX: [CGFloat] = [0.08, 0.29, 0.5, 0.71, 0.92]
let hemY: CGFloat = 0.46
let scallop: CGFloat = 0.10
let hub = CGPoint(x: 0.5, y: 0.74)
let jumper = CGPoint(x: 0.5, y: 0.85)
let jumperRadius: CGFloat = 0.08

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

/// Draws the 1024-point design; the context is already scaled and flipped (y down).
func drawIcon(_ c: CGContext) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    // Background: macOS-style rounded square with a soft shadow and a sky gradient.
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 12), blur: 28, color: rgb(0x0B1E5B, 0.35))
    c.addPath(tilePath)
    c.setFillColor(rgb(0x2457F5))
    c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(tilePath)
    c.clip()
    let sky = CGGradient(colorsSpace: space, colors: [rgb(0x1E4FE6), rgb(0x3F7BFF), rgb(0x7DB4FF)] as CFArray,
                         locations: [0, 0.55, 1])!
    c.drawLinearGradient(sky, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
    c.restoreGState()

    // Parachute in a 560-point square.
    let box = CGRect(x: 232, y: 214, width: 560, height: 560)
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: box.minX + x * box.width, y: box.minY + y * box.height) }

    let lines = CGMutablePath()
    for x in [hemX[0], hemX[1], hemX[3], hemX[4]] {
        lines.move(to: pt(x, hemY))
        lines.addLine(to: pt(hub.x, hub.y))
    }
    c.addPath(lines)
    c.setStrokeColor(rgb(0xFFFFFF, 0.85))
    c.setLineWidth(11)
    c.setLineCap(.round)
    c.strokePath()

    let canopy = CGMutablePath()
    canopy.move(to: pt(hemX[0], hemY))
    canopy.addCurve(to: pt(0.5, 0.08), control1: pt(0.08, 0.22), control2: pt(0.27, 0.08))
    canopy.addCurve(to: pt(0.92, hemY), control1: pt(0.73, 0.08), control2: pt(0.92, 0.22))
    for i in stride(from: hemX.count - 1, to: 0, by: -1) {
        let a = hemX[i], b = hemX[i - 1]
        canopy.addQuadCurve(to: pt(b, hemY), control: pt((a + b) / 2, hemY - scallop))
    }
    canopy.closeSubpath()
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: 10), blur: 24, color: rgb(0x0B1E5B, 0.25))
    c.addPath(canopy)
    c.setFillColor(rgb(0xFFFFFF))
    c.fillPath()
    c.restoreGState()
    // Panel seams: from the crown to the inner hem points.
    c.saveGState()
    c.addPath(canopy)
    c.clip()
    let seams = CGMutablePath()
    for x in [hemX[1], hemX[2], hemX[3]] {
        seams.move(to: pt(0.5, 0.06))
        seams.addQuadCurve(to: pt(x, hemY - scallop * 0.2), control: pt((0.5 + x) / 2 + (x - 0.5) * 0.35, 0.2))
    }
    c.addPath(seams)
    c.setStrokeColor(rgb(0xB9CEFF))
    c.setLineWidth(9)
    c.strokePath()
    c.restoreGState()

    let r = jumperRadius * box.width
    let j = pt(jumper.x, jumper.y)
    c.setFillColor(rgb(0xFFFFFF))
    c.fillEllipse(in: CGRect(x: j.x - r, y: j.y - r, width: 2 * r, height: 2 * r))
}

func png(size: Int, to url: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw NSError(domain: "make_icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "no context"])
    }
    let k = CGFloat(size) / 1024
    c.translateBy(x: 0, y: CGFloat(size))
    c.scaleBy(x: k, y: -k)
    drawIcon(c)
    guard let image = c.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "make_icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "no image"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "make_icon", code: 3, userInfo: [NSLocalizedDescriptionKey: "could not write \(url.path)"])
    }
}

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app/Resources/AppIcon.icns"
let work = FileManager.default.temporaryDirectory.appendingPathComponent("skydiving-icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: work) }
for base in [16, 32, 128, 256, 512] {
    try png(size: base, to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try png(size: base * 2, to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", outPath]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write("iconutil failed\n".data(using: .utf8)!)
    exit(1)
}
print("wrote \(outPath)")
