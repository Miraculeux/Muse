import AppKit

guard CommandLine.arguments.count == 2, !CommandLine.arguments[1].isEmpty else {
    FileHandle.standardError.write(Data("Usage: swift Scripts/make-icon.swift <output-directory>\n".utf8))
    exit(64)
}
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
        let center = NSPoint(x: 512, y: 512)
        if n >= 32 {
            for radius: CGFloat in (n >= 128 ? [306, 340, 374] : [350]) {
                let groove = NSBezierPath()
                groove.appendArc(withCenter: center, radius: radius, startAngle: 67, endAngle: 336)
                groove.lineWidth = n >= 128 ? 5 : 15
                NSColor(white: 1, alpha: 0.18).setStroke()
                groove.stroke()
            }
        }
        let wave = NSBezierPath()
        wave.move(to: NSPoint(x: 240, y: 380))
        for point in [(322,380), (398,665), (512,410), (626,665), (702,380), (784,380)] {
            wave.line(to: NSPoint(x: point.0, y: point.1))
        }
        wave.lineWidth = n <= 32 ? 80 : 62; wave.lineJoinStyle = .round; wave.lineCapStyle = .round
        NSColor(srgbRed: 0.67, green: 0.95, blue: 0.78, alpha: 1).setStroke(); wave.stroke()
        if n >= 32 {
            NSColor(srgbRed: 1, green: 0.67, blue: 0.42, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: 741, y: 713, width: 62, height: 62)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(base)x\(base)" + (scale == 2 ? "@2x" : "") + ".png"
        try rep.representation(using: .png, properties: [:])!.write(to: target.appendingPathComponent(file))
    }
}
