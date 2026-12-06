// Draws an original tile mosaic: swift scripts/make-icon.swift scripts/AppIcon.png
import AppKit

let size = 1024
let output = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
    NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
}
func tile(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height), xRadius: radius, yRadius: radius)
}
let background = tile(100, 100, 824, 824, 185)
NSGradient(starting: color(1, 0.62, 0.24), ending: color(0.85, 0.22, 0.36))!.draw(in: background, angle: -90)
color(0.35, 0.12, 0.28).withAlphaComponent(0.18).setFill()
tile(235, 238, 554, 520, 67).fill()
color(1, 0.91, 0.79).setFill()
tile(235, 260, 554, 510, 67).fill()
color(0.52, 0.23, 0.39).setFill()
tile(280, 305, 290, 420, 30).fill()
color(1, 0.65, 0.36).setFill()
NSBezierPath(ovalIn: NSRect(x: 362, y: 548, width: 114, height: 114)).fill()
color(0.93, 0.40, 0.32).setFill()
let horizon = NSBezierPath()
horizon.move(to: NSPoint(x: 307, y: 360))
horizon.line(to: NSPoint(x: 385, y: 508))
horizon.line(to: NSPoint(x: 445, y: 432))
horizon.line(to: NSPoint(x: 497, y: 500))
horizon.line(to: NSPoint(x: 544, y: 360))
horizon.close()
horizon.fill()
color(0.95, 0.51, 0.34).setFill()
tile(602, 538, 142, 187, 29).fill()
color(0.79, 0.34, 0.44).setFill()
tile(602, 305, 142, 202, 29).fill()
NSGraphicsContext.current = nil
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
