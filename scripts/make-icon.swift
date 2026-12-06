// Draws app/AppIcon.icns: a running track loop with a route line. Run: swift scripts/make-icon.swift
import AppKit

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.09, r = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let bg = NSBezierPath(roundedRect: r, xRadius: s * 0.2, yRadius: s * 0.2)
    NSGradient(starting: NSColor(red: 0.07, green: 0.20, blue: 0.40, alpha: 1), ending: NSColor(red: 0.14, green: 0.45, blue: 0.85, alpha: 1))!.draw(in: bg, angle: 90)
    // track: a stadium shape
    let track = NSBezierPath(roundedRect: r.insetBy(dx: s * 0.13, dy: s * 0.22), xRadius: s * 0.17, yRadius: s * 0.17)
    track.lineWidth = s * 0.05
    NSColor(white: 1, alpha: 0.35).setStroke(); track.stroke()
    // route: a winding line in orange
    let route = NSBezierPath()
    route.move(to: NSPoint(x: r.minX + s * 0.12, y: r.minY + s * 0.18))
    route.curve(to: NSPoint(x: r.midX, y: r.midY + s * 0.02), controlPoint1: NSPoint(x: r.minX + s * 0.35, y: r.minY + s * 0.15), controlPoint2: NSPoint(x: r.midX - s * 0.18, y: r.midY - s * 0.12))
    route.curve(to: NSPoint(x: r.maxX - s * 0.12, y: r.maxY - s * 0.18), controlPoint1: NSPoint(x: r.midX + s * 0.18, y: r.midY + s * 0.16), controlPoint2: NSPoint(x: r.maxX - s * 0.3, y: r.maxY - s * 0.14))
    route.lineWidth = s * 0.06; route.lineCapStyle = .round
    NSColor(red: 0.96, green: 0.45, blue: 0.19, alpha: 1).setStroke(); route.stroke()
    let dot = NSBezierPath(ovalIn: NSRect(x: r.maxX - s * 0.12 - s * 0.06, y: r.maxY - s * 0.18 - s * 0.06, width: s * 0.12, height: s * 0.12))
    NSColor.white.setFill(); dot.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("RunLog.iconset")
try? FileManager.default.removeItem(at: dir)
try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! draw(px).write(to: dir.appendingPathComponent("icon_\(name).png"))
}
let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../app/AppIcon.icns").standardizedFileURL
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil"); p.arguments = ["-c", "icns", dir.path, "-o", out.path]
try! p.run(); p.waitUntilExit()
print("Wrote \(out.path)")
