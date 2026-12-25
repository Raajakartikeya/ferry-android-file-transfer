// Draws the app icon. Usage: swift make-icon.swift <output.iconset>
import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.52, blue: 0.40, alpha: 1), ending: NSColor(srgbRed: 0.03, green: 0.32, blue: 0.27, alpha: 1))!.draw(in: tile, angle: -90)
    // One arrow each way.
    for (y, direction, color) in [(612.0, 1.0, NSColor.white), (412.0, -1.0, NSColor(srgbRed: 0.66, green: 0.92, blue: 0.80, alpha: 1))] {
        let arrow = NSBezierPath()
        arrow.move(to: NSPoint(x: 512 - 220 * direction, y: y))
        arrow.line(to: NSPoint(x: 512 + 220 * direction, y: y))
        arrow.move(to: NSPoint(x: 512 + 110 * direction, y: y + 105))
        arrow.line(to: NSPoint(x: 512 + 220 * direction, y: y))
        arrow.line(to: NSPoint(x: 512 + 110 * direction, y: y - 105))
        arrow.lineWidth = 66
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        color.setStroke()
        arrow.stroke()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
