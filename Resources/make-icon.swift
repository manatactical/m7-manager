import AppKit

// 1024px macOS app icon, flat: dark squircle tile, upright green battery with a "7" cut out of it.
// Regenerate: swift make-icon.swift icon.png, then sips each size into AppIcon.iconset and `iconutil -c icns`.
let S: CGFloat = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext
let bg = NSColor(srgbRed: 0x16 / 255.0, green: 0x18 / 255.0, blue: 0x1D / 255.0, alpha: 1)
let fg = NSColor(srgbRed: 0x34 / 255.0, green: 0xD2 / 255.0, blue: 0x7B / 255.0, alpha: 1)

// Apple grid: 824px tile centred, ~185px corner radius.
bg.setFill()
NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185).fill()

// Battery body + top nub, centred as one shape. The nub tucks 30px under the body so only its rounded top shows.
let w: CGFloat = 380, h: CGFloat = 540, nubW: CGFloat = 150, nubH: CGFloat = 46
let body = NSRect(x: (S - w) / 2, y: (S - h - nubH) / 2, width: w, height: h)
fg.setFill()
NSBezierPath(roundedRect: body, xRadius: 92, yRadius: 92).fill()
NSBezierPath(roundedRect: NSRect(x: S / 2 - nubW / 2, y: body.maxY - 30, width: nubW, height: nubH + 30), xRadius: 26, yRadius: 26).fill()

// "7" in the tile colour, centred on its glyph outline (not the line box) so it sits optically in the body.
let base = NSFont.systemFont(ofSize: 400, weight: .heavy)
let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 400) } ?? base
var ch: UniChar = 0x37, glyph: CGGlyph = 0
CTFontGetGlyphsForCharacters(font, &ch, &glyph, 1)
let seven = CTFontCreatePathForGlyph(font, glyph, nil)!
let g = seven.boundingBoxOfPath
ctx.translateBy(x: body.midX - g.midX, y: body.midY - g.midY)
ctx.addPath(seven); ctx.setFillColor(bg.cgColor); ctx.fillPath()

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
