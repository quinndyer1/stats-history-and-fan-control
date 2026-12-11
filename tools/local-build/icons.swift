// Render the project's vector layers with AppKit when Icon Composer is unavailable.
import AppKit

let assets = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
let iconset = output.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func layer(_ name: String, light: Bool = false) throws -> NSImage {
    var svg = try String(contentsOf: assets.appendingPathComponent(name), encoding: .utf8)
    if light { svg = svg.replacingOccurrences(of: "#404040", with: "#D8D8D8") }
    guard let image = NSImage(data: Data(svg.utf8)) else { fatalError("Cannot read \(name)") }
    return image
}

let darkGrid = try layer("grid.svg")
let lightGrid = try layer("grid.svg", light: true)
let waves = try [layer("wave-blue.svg"), layer("wave-red.svg")]

func draw(_ pixels: Int, menu: Bool = false) throws -> Data {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { fatalError("Cannot create bitmap") }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    defer { NSGraphicsContext.restoreGraphicsState() }
    let size = CGFloat(pixels)
    let inset = menu ? 0 : size * 0.095
    let rect = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: inset, dy: inset)
    let radius = rect.width * 0.22
    NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
    let top = NSColor(white: menu ? 0.98 : 0.196, alpha: 1)
    let bottom = NSColor(white: menu ? 0.91 : 0.125, alpha: 1)
    NSGradient(starting: top, ending: bottom)?.draw(in: rect, angle: -90)
    for layer in [menu ? lightGrid : darkGrid] + waves {
        layer.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
    }
    context.flushGraphics()
    guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("Cannot write PNG") }
    return png
}

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 1 ? "" : "@2x"
        let png = try draw(size * scale)
        try png.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
        if size == 256 { try png.write(to: output.appendingPathComponent("Stats\(suffix).png")) }
        if size == 16 { try draw(size * scale, menu: true).write(to: output.appendingPathComponent("MenuBarIcon\(suffix).png")) }
    }
}
