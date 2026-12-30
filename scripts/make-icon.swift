import AppKit
let destination = CommandLine.arguments[1]
let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let bg = NSBezierPath(roundedRect: NSRect(x: 60, y: 60, width: 904, height: 904), xRadius: 205, yRadius: 205)
func rgb(_ value: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
            green: CGFloat((value >> 8) & 255) / 255,
            blue: CGFloat(value & 255) / 255, alpha: 1)
}

func shape(_ points: [(CGFloat, CGFloat)], _ color: Int) {
    let path = NSBezierPath()
    for (index, point) in points.enumerated() {
        let position = NSPoint(x: point.0, y: point.1)
        if index == 0 { path.move(to: position) } else { path.line(to: position) }
    }
    path.close()
    rgb(color).setFill()
    path.fill()
}

bg.addClip()
rgb(0x181818).setFill()
bg.fill()
// Two cut chevrons share the silhouette used in the title bar.
for x: CGFloat in [227, 471] {
    shape([(x, 748), (x + 146, 748), (x + 338, 512),
           (x + 146, 276), (x, 276), (x + 192, 512)], 0xffffff)
}
for (x, y, width) in [(174, 617, 119), (225, 491, 125), (146, 365, 147)] {
    rgb(0xffffff).setFill()
    NSBezierPath(rect: NSRect(x: x, y: y, width: width, height: 42)).fill()
}
NSGraphicsContext.restoreGraphicsState()
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: destination))
