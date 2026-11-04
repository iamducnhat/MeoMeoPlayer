#!/usr/bin/env xcrun swift

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Orbit's icon is generated from vector primitives so the build has no
// third-party image asset or network dependency. The iconset names follow
// Apple's iconutil contract exactly.

enum IconError: Error, CustomStringConvertible {
    case missingOutput
    case invalidOutput(String)
    case imageWriteFailed(URL)

    var description: String {
        switch self {
        case .missingOutput:
            return "usage: make-icon.swift --output <path/to/Orbit.iconset>"
        case .invalidOutput(let value):
            return "output must end in .iconset: \(value)"
        case .imageWriteFailed(let url):
            return "could not write PNG: \(url.path)"
        }
    }
}

func option(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else {
        return nil
    }
    return arguments[index + 1]
}

func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: red, green: green, blue: blue, alpha: alpha)
}

func roundedPath(in rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func drawOrbit(in context: CGContext, scale: CGFloat) {
    context.saveGState()
    defer { context.restoreGState() }
    context.scaleBy(x: scale, y: scale)

    let canvas = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let background = roundedPath(in: canvas.insetBy(dx: 28, dy: 28), radius: 214)
    context.addPath(background)
    context.setFillColor(rgb(0.035, 0.055, 0.11))
    context.fillPath()

    // Subtle inner glow, kept as a vector stroke rather than a raster asset.
    context.addPath(roundedPath(in: canvas.insetBy(dx: 42, dy: 42), radius: 198))
    context.setStrokeColor(rgb(0.10, 0.22, 0.34, 0.8))
    context.setLineWidth(7)
    context.strokePath()

    // Small stars give the mark depth without turning it into a decorative
    // screenshot. They are deliberately sparse at icon sizes.
    context.setFillColor(rgb(0.42, 0.82, 1.0, 0.85))
    for point in [
        CGPoint(x: 194, y: 758), CGPoint(x: 830, y: 735),
        CGPoint(x: 155, y: 318), CGPoint(x: 884, y: 286),
        CGPoint(x: 734, y: 876), CGPoint(x: 300, y: 154),
    ] {
        context.fillEllipse(in: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10))
    }

    // Orbit ring behind the device. Two adjacent strokes create a crisp
    // cyan/purple accent that survives downsampling better than a blur.
    context.saveGState()
    context.translateBy(x: 512, y: 512)
    context.rotate(by: -CGFloat.pi * 0.16)
    context.translateBy(x: -512, y: -512)
    let orbit = CGPath(ellipseIn: CGRect(x: 122, y: 242, width: 780, height: 520), transform: nil)
    context.addPath(orbit)
    context.setStrokeColor(rgb(0.13, 0.84, 0.95, 0.92))
    context.setLineWidth(34)
    context.strokePath()
    context.addPath(orbit)
    context.setStrokeColor(rgb(0.48, 0.33, 0.98, 0.78))
    context.setLineWidth(13)
    context.strokePath()
    context.restoreGState()

    // Android-like device body.
    let device = roundedPath(in: CGRect(x: 332, y: 164, width: 360, height: 696), radius: 66)
    context.addPath(device)
    context.setFillColor(rgb(0.08, 0.13, 0.22))
    context.fillPath()
    context.addPath(device)
    context.setStrokeColor(rgb(0.35, 0.91, 0.98))
    context.setLineWidth(12)
    context.strokePath()

    let screen = roundedPath(in: CGRect(x: 362, y: 240, width: 300, height: 536), radius: 38)
    context.saveGState()
    context.addPath(screen)
    context.clip()
    let colors = [rgb(0.08, 0.29, 0.55), rgb(0.10, 0.62, 0.72)] as CFArray
    let locations: [CGFloat] = [0, 1]
    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: locations) {
        context.drawLinearGradient(gradient, start: CGPoint(x: 362, y: 240), end: CGPoint(x: 662, y: 776), options: [])
    }
    context.restoreGState()
    context.addPath(screen)
    context.setStrokeColor(rgb(0.55, 0.96, 1.0, 0.65))
    context.setLineWidth(5)
    context.strokePath()

    // Minimal Android face / device signal in the screen.
    context.setStrokeColor(rgb(0.88, 0.99, 1.0))
    context.setFillColor(rgb(0.88, 0.99, 1.0))
    context.setLineWidth(10)
    context.move(to: CGPoint(x: 450, y: 535)); context.addLine(to: CGPoint(x: 430, y: 566)); context.strokePath()
    context.move(to: CGPoint(x: 574, y: 535)); context.addLine(to: CGPoint(x: 594, y: 566)); context.strokePath()
    context.fillEllipse(in: CGRect(x: 430, y: 430, width: 164, height: 128))
    context.setFillColor(rgb(0.08, 0.29, 0.55))
    context.fillEllipse(in: CGRect(x: 466, y: 478, width: 16, height: 16))
    context.fillEllipse(in: CGRect(x: 542, y: 478, width: 16, height: 16))
    context.setStrokeColor(rgb(0.08, 0.29, 0.55))
    context.setLineWidth(8)
    context.move(to: CGPoint(x: 466, y: 430)); context.addLine(to: CGPoint(x: 448, y: 405)); context.strokePath()
    context.move(to: CGPoint(x: 558, y: 430)); context.addLine(to: CGPoint(x: 576, y: 405)); context.strokePath()

    // Speaker and home indicator make the device silhouette legible.
    context.setStrokeColor(rgb(0.45, 0.93, 0.98, 0.85))
    context.setLineWidth(12)
    context.setLineCap(.round)
    context.move(to: CGPoint(x: 476, y: 208)); context.addLine(to: CGPoint(x: 548, y: 208)); context.strokePath()
    context.setLineWidth(9)
    context.move(to: CGPoint(x: 456, y: 204)); context.addLine(to: CGPoint(x: 456, y: 204)); context.strokePath()
    context.move(to: CGPoint(x: 462, y: 812)); context.addLine(to: CGPoint(x: 562, y: 812)); context.strokePath()
}

func makeImage(pixelSize: Int) -> CGImage? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: pixelSize * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }
    context.interpolationQuality = .high
    context.setBlendMode(.normal)
    drawOrbit(in: context, scale: CGFloat(pixelSize) / 1024.0)
    return context.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL,
        UTType.png.identifier as CFString,
        1,
        nil
    ) else {
        throw IconError.imageWriteFailed(url)
    }
    CGImageDestinationAddImage(destination, image, nil)
    if !CGImageDestinationFinalize(destination) {
        throw IconError.imageWriteFailed(url)
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let outputValue = option("--output", in: arguments) else {
    fputs("\(IconError.missingOutput.description)\n", stderr)
    exit(2)
}
guard outputValue.hasSuffix(".iconset") else {
    fputs("\(IconError.invalidOutput(outputValue).description)\n", stderr)
    exit(2)
}

let outputURL = URL(fileURLWithPath: outputValue, isDirectory: true)
try? FileManager.default.removeItem(at: outputURL)
try FileManager.default.createDirectory(at: outputURL, withIntermediateDirectories: true)

let variants: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (name, size) in variants {
    guard let image = makeImage(pixelSize: size) else {
        throw IconError.imageWriteFailed(outputURL.appendingPathComponent(name))
    }
    try writePNG(image, to: outputURL.appendingPathComponent(name))
}

print("generated vector Orbit iconset at \(outputURL.path)")
