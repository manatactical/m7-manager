import AppKit

// 1024px macOS app icon: squircle tile, battery charged to a capped limit.
// Regenerate: swift make-icon.swift icon.png, then sips each size into AppIcon.iconset and `iconutil -c icns`.
let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Apple grid: 824px tile centred, ~185px corner radius, soft drop shadow.
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 185, yRadius: 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
NSColor.black.setFill(); tilePath.fill()
ctx.restoreGState()

ctx.saveGState()
tilePath.addClip()
NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.16, blue: 0.26, alpha: 1),
                    NSColor(calibratedRed: 0.03, green: 0.06, blue: 0.12, alpha: 1)])!
    .draw(in: tile, angle: -90)
// Top sheen
NSGradient(colors: [NSColor.white.withAlphaComponent(0.10), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: tile.minX, y: tile.midY, width: tile.width, height: tile.height / 2), angle: -90)
ctx.restoreGState()

// Battery body
let body = NSRect(x: 222, y: 382, width: 540, height: 260)
let bodyPath = NSBezierPath(roundedRect: body, xRadius: 70, yRadius: 70)
bodyPath.lineWidth = 34
NSColor.white.withAlphaComponent(0.92).setStroke(); bodyPath.stroke()
// Terminal nub
NSColor.white.withAlphaComponent(0.92).setFill()
NSBezierPath(roundedRect: NSRect(x: 784, y: 457, width: 42, height: 110), xRadius: 18, yRadius: 18).fill()

// Charge fill up to the limit (~80%)
let inner = body.insetBy(dx: 44, dy: 44)
let limitX = inner.minX + inner.width * 0.8
let fill = NSRect(x: inner.minX, y: inner.minY, width: limitX - inner.minX, height: inner.height)
ctx.saveGState()
NSBezierPath(roundedRect: inner, xRadius: 30, yRadius: 30).addClip()
NSGradient(colors: [NSColor(calibratedRed: 0.30, green: 0.92, blue: 0.55, alpha: 1),
                    NSColor(calibratedRed: 0.10, green: 0.72, blue: 0.42, alpha: 1)])!
    .draw(in: fill, angle: -90)
ctx.restoreGState()

// Limit marker: amber bar crossing the battery at the cap
let marker = NSBezierPath(roundedRect: NSRect(x: limitX - 2, y: body.minY - 70, width: 26, height: body.height + 140),
                          xRadius: 13, yRadius: 13)
NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.18, alpha: 1).setFill(); marker.fill()

// Lightning bolt on the charge
let bolt = NSBezierPath()
let cx = fill.midX, cy = fill.midY
bolt.move(to: NSPoint(x: cx + 30, y: cy + 100))
bolt.line(to: NSPoint(x: cx - 60, y: cy - 10))
bolt.line(to: NSPoint(x: cx - 2, y: cy - 10))
bolt.line(to: NSPoint(x: cx - 30, y: cy - 100))
bolt.line(to: NSPoint(x: cx + 60, y: cy + 10))
bolt.line(to: NSPoint(x: cx + 2, y: cy + 10))
bolt.close()
NSColor.white.setFill(); bolt.fill()

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
