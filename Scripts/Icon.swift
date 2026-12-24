import AppKit

func paint(_ pixels: Int, to url: URL) throws {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    func color(_ rgb: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
    let base = NSBezierPath(roundedRect: .init(x: 96, y: 96, width: 832, height: 832), xRadius: 192, yRadius: 192)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = .init(width: 0, height: -19)
    shadow.shadowBlurRadius = 34
    shadow.shadowColor = .black.withAlphaComponent(0.35)
    shadow.set()
    color(0x102436).setFill()
    base.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [color(0x19455A), color(0x0B222F), color(0x071721)])!.draw(in: base, angle: -65)
    base.lineWidth = 6
    NSColor.white.withAlphaComponent(0.2).setStroke()
    base.stroke()
    func tile(_ points: [(CGFloat,CGFloat)], _ start: Int, _ end: Int) {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: points[0].0, y: points[0].1))
        for (x,y) in points.dropFirst() { path.line(to: NSPoint(x: x, y: y)) }
        path.close()
        NSGradient(starting: color(start), ending: color(end))!.draw(in: path, angle: -70)
        path.lineJoinStyle = .round
        path.lineWidth = 9
        color(end).setStroke()
        path.stroke()
    }
    tile([(512,831),(778,681),(512,530),(246,681)], 0xD8FFF8, 0x71E5D2)
    tile([(230,642),(491,493),(491,192),(230,343)], 0x62DFC8, 0x16A5A9)
    tile([(794,642),(533,493),(533,192),(794,343)], 0x1DBCB9, 0x147D9B)
    tile([(512,746),(624,682),(512,618),(400,682)], 0x123C51, 0x145568)
    tile([(313,508),(406,455),(406,341),(313,394)], 0x174962, 0x123446)
    tile([(711,508),(618,455),(618,341),(711,394)], 0x103044, 0x0E263B)
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: url)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(size)x\(size)" + (scale == 1 ? "" : "@2x") + ".png"
        try paint(size * scale, to: destination.appendingPathComponent(name))
    }
}
