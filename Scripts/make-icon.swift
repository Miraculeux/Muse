import AppKit

let target = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = base * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let transform = NSAffineTransform()
        transform.scale(by: CGFloat(n) / 1024); transform.concat()
        let tile = NSBezierPath(roundedRect: NSRect(x: 70, y: 70, width: 884, height: 884), xRadius: 190, yRadius: 190)
        NSGradient(starting: NSColor(srgbRed: 0.06, green: 0.12, blue: 0.19, alpha: 1),
                   ending: NSColor(srgbRed: 0.11, green: 0.32, blue: 0.34, alpha: 1))!.draw(in: tile, angle: 45)
        let wave = NSBezierPath()
        wave.move(to: NSPoint(x: 226, y: 430))
        for point in [(303,430), (382,681), (482,346), (576,644), (652,422), (698,526), (798,526)] {
            wave.line(to: NSPoint(x: point.0, y: point.1))
        }
        wave.lineWidth = 40; wave.lineJoinStyle = .round; wave.lineCapStyle = .round
        NSColor(srgbRed: 0.67, green: 0.95, blue: 0.78, alpha: 1).setStroke(); wave.stroke()
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(file))
    }
}
