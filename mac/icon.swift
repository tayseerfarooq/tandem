import AppKit
let dir = CommandLine.arguments[1]
func c(_ h: Int) -> NSColor { NSColor(srgbRed: CGFloat(h >> 16) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }
for s in [16, 32, 128, 256, 512] { for k in [1, 2] {
    let px = s * k, rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let u = CGFloat(px) / 100
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ col: Int) { c(col).setFill(); NSBezierPath(roundedRect: NSRect(x: x * u, y: (100 - y - h) * u, width: w * u, height: h * u), xRadius: r * u, yRadius: r * u).fill() }
    box(9.8, 9.8, 80.4, 80.4, 18, 0x123C39); box(20, 30, 48, 33, 4.5, 0xF4EFE4); box(50, 37, 31, 41, 7, 0x123C39); box(53, 40, 25, 35, 5, 0xFF9B62)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(s)x\(s)\(k == 2 ? "@2x" : "").png"))
} }
