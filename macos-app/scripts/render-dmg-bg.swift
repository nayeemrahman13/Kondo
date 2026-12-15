#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: render-dmg-bg.swift <out-1x.png> <out-2x.png>\n", stderr)
    exit(1)
}

let out1x = URL(fileURLWithPath: CommandLine.arguments[1])
let out2x = URL(fileURLWithPath: CommandLine.arguments[2])

let widthPt: CGFloat = 640
let heightPt: CGFloat = 380

func renderBackground(scale: CGFloat, to url: URL) throws {
    let pixelWidth = Int(widthPt * scale)
    let pixelHeight = Int(heightPt * scale)

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelWidth,
        pixelsHigh: pixelHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "render-dmg-bg", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap"])
    }
    rep.size = NSSize(width: widthPt, height: heightPt)

    NSGraphicsContext.saveGraphicsState()
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "render-dmg-bg", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to create NSGraphicsContext"])
    }
    NSGraphicsContext.current = nsCtx
    let ctx = nsCtx.cgContext
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Use top-down coordinates (y = 0 at top, matching macOS Finder icon layout)
    ctx.translateBy(x: 0, y: heightPt)
    ctx.scaleBy(x: 1, y: -1)

    // 1. Clean light macOS base canvas
    NSColor(calibratedRed: 0.984, green: 0.984, blue: 0.988, alpha: 1.0).setFill()
    ctx.fill(CGRect(x: 0, y: 0, width: widthPt, height: heightPt))

    // 2. Subtle Golden Hour Clarity wash across the top header
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let washColors: [CGColor] = [
        NSColor(calibratedRed: 0.294, green: 0.557, blue: 0.867, alpha: 0.11).cgColor, // #4B8EDD
        NSColor(calibratedRed: 0.965, green: 0.875, blue: 0.788, alpha: 0.14).cgColor, // #F6DFC9
        NSColor(calibratedRed: 0.984, green: 0.984, blue: 0.988, alpha: 0.0).cgColor,
    ]
    let washLocations: [CGFloat] = [0.0, 0.52, 1.0]
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: washColors as CFArray, locations: washLocations) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: widthPt * 0.25, y: 0),
            end: CGPoint(x: widthPt * 0.75, y: 175),
            options: [.drawsBeforeStartLocation]
        )
    }

    // 3. Soft icon backdrop wells centered on Finder icon coordinates: (185, 195) and (455, 195)
    let wellSize: CGFloat = 152
    let wellRadius: CGFloat = 28
    for centerX in [CGFloat(185), CGFloat(455)] {
        let wellRect = CGRect(
            x: centerX - wellSize / 2,
            y: 195 - wellSize / 2,
            width: wellSize,
            height: wellSize
        )
        let path = CGPath(roundedRect: wellRect, cornerWidth: wellRadius, cornerHeight: wellRadius, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: NSColor.black.withAlphaComponent(0.05).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.78).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.122, alpha: 0.07).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
    }

    // 4. Clean horizontal arrow pointing from Kondo.app -> Applications
    let arrowY: CGFloat = 195
    let arrowStartX: CGFloat = 292
    let arrowEndX: CGFloat = 348
    let headSize: CGFloat = 9.5

    ctx.saveGState()
    ctx.setStrokeColor(NSColor(calibratedRed: 0.48, green: 0.50, blue: 0.54, alpha: 0.78).cgColor)
    ctx.setLineWidth(2.4)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.beginPath()
    ctx.move(to: CGPoint(x: arrowStartX, y: arrowY))
    ctx.addLine(to: CGPoint(x: arrowEndX, y: arrowY))
    ctx.move(to: CGPoint(x: arrowEndX - headSize, y: arrowY - headSize))
    ctx.addLine(to: CGPoint(x: arrowEndX, y: arrowY))
    ctx.addLine(to: CGPoint(x: arrowEndX - headSize, y: arrowY + headSize))
    ctx.strokePath()
    ctx.restoreGState()

    // Helper to draw centered text in flipped (top-down) coordinates
    func drawCenteredText(_ text: String, topY: CGFloat, font: NSFont, color: NSColor, kern: CGFloat = 0) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style,
        ]
        if kern != 0 { attrs[.kern] = kern }
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let size = attrStr.size()
        let rect = CGRect(x: 0, y: topY, width: widthPt, height: ceil(size.height) + 4)
        // NSAttributedString.draw expects unflipped or flipped depending on graphics context;
        // temporarily flip back into NSGraphicsContext's native coordinates for crisp text rendering.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: rect.origin.y + rect.size.height)
        ctx.scaleBy(x: 1, y: -1)
        attrStr.draw(in: CGRect(x: 0, y: 0, width: widthPt, height: rect.size.height))
        ctx.restoreGState()
    }

    // 5. Header title + subtitle
    drawCenteredText(
        "Kondo",
        topY: 28,
        font: NSFont.systemFont(ofSize: 25, weight: .semibold),
        color: NSColor(calibratedRed: 0.114, green: 0.114, blue: 0.122, alpha: 1.0),
        kern: -0.6
    )
    drawCenteredText(
        "Drag Kondo to Applications to install",
        topY: 62,
        font: NSFont.systemFont(ofSize: 13, weight: .regular),
        color: NSColor(calibratedRed: 0.431, green: 0.431, blue: 0.451, alpha: 1.0)
    )

    // 6. Subtle bottom pill badge
    drawCenteredText(
        "100% On-Device  ·  Powered by Liquid AI d1-2B",
        topY: 334,
        font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
        color: NSColor(calibratedRed: 0.525, green: 0.525, blue: 0.545, alpha: 1.0),
        kern: 0.1
    )

    NSGraphicsContext.restoreGraphicsState()

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "render-dmg-bg", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try pngData.write(to: url, options: .atomic)
}

try renderBackground(scale: 1.0, to: out1x)
try renderBackground(scale: 2.0, to: out2x)
print("Rendered DMG backgrounds: \(out1x.path) (1x) and \(out2x.path) (2x)")
