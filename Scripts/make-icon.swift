#!/usr/bin/env swift
// Generates Resources/AppIcon.icns: a macOS-style squircle with an
// deep teal gradient and a cream speech bubble. Run from the repo root:  swift Scripts/make-icon.swift
import AppKit

// Design space is 1024x1024; everything scales from there.
let canvas: CGFloat = 1024

func draw(scale s: CGFloat) {
    // Big Sur icon grid: 824pt squircle centered on the canvas.
    let rect = NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let squircle = NSBezierPath(roundedRect: rect, xRadius: 185 * s, yRadius: 185 * s)

    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.18, green: 0.52, blue: 0.41, alpha: 1),
        NSColor(calibratedRed: 0.06, green: 0.22, blue: 0.18, alpha: 1),
    ])!
    gradient.draw(in: squircle, angle: -70)

    // Soft inner highlight along the top edge.
    NSGraphicsContext.current?.saveGraphicsState()
    squircle.addClip()
    let highlight = NSGradient(colors: [
        NSColor(calibratedWhite: 1, alpha: 0.22),
        NSColor(calibratedWhite: 1, alpha: 0),
    ])!
    highlight.draw(
        in: NSRect(x: 100 * s, y: 700 * s, width: 824 * s, height: 224 * s),
        angle: -90
    )
    NSGraphicsContext.current?.restoreGraphicsState()

    // A speech bubble with three quiet voice marks, readable at small sizes.
    NSColor(calibratedRed: 0.96, green: 0.98, blue: 0.91, alpha: 1).setFill()
    let bubble = NSBezierPath(roundedRect: NSRect(x: 244 * s, y: 302 * s, width: 536 * s, height: 440 * s), xRadius: 145 * s, yRadius: 145 * s)
    bubble.fill()
    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: 330 * s, y: 360 * s))
    tail.line(to: NSPoint(x: 310 * s, y: 230 * s))
    tail.curve(to: NSPoint(x: 478 * s, y: 320 * s), controlPoint1: NSPoint(x: 385 * s, y: 248 * s), controlPoint2: NSPoint(x: 447 * s, y: 285 * s))
    tail.close()
    tail.fill()
    NSColor(calibratedRed: 0.12, green: 0.37, blue: 0.29, alpha: 1).setFill()
    for (x, height): (CGFloat, CGFloat) in [(374, 80), (482, 170), (590, 110)] {
        NSBezierPath(roundedRect: NSRect(x: x * s, y: (522 - height / 2) * s, width: 60 * s, height: height * s), xRadius: 30 * s, yRadius: 30 * s).fill()
    }

}

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    draw(scale: CGFloat(pixels) / canvas)
    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconsetURL = URL(fileURLWithPath: "Resources/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let entries: [(Int, String)] = [
    (16, "icon_16x16"), (32, "icon_16x16@2x"),
    (32, "icon_32x32"), (64, "icon_32x32@2x"),
    (128, "icon_128x128"), (256, "icon_128x128@2x"),
    (256, "icon_256x256"), (512, "icon_256x256@2x"),
    (512, "icon_512x512"), (1024, "icon_512x512@2x"),
]
for (pixels, name) in entries {
    try render(pixels: pixels).write(to: iconsetURL.appendingPathComponent("\(name).png"))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetURL.path, "-o", "Resources/AppIcon.icns"]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    fatalError("iconutil failed")
}
try FileManager.default.removeItem(at: iconsetURL)
print("wrote Resources/AppIcon.icns")
