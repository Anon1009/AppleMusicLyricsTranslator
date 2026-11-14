import AppKit
import CoreGraphics

let args = CommandLine.arguments.dropFirst()
let outputPath = args.first ?? "AppIcon.png"
let sourcePath = args.dropFirst().first ?? "Resources/AppIconSource.jpg"
let canvasSize = 1024

guard let sourceImage = NSImage(contentsOfFile: sourcePath) else {
    fputs("Failed to load source icon image at \(sourcePath)\n", stderr)
    exit(1)
}

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: canvasSize,
    pixelsHigh: canvasSize,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("Failed to allocate bitmap\n", stderr)
    exit(1)
}
rep.size = NSSize(width: canvasSize, height: canvasSize)

guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
    fputs("Failed to create graphics context\n", stderr)
    exit(1)
}
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = nsCtx

let cg = nsCtx.cgContext
cg.setShouldAntialias(true)
cg.setAllowsAntialiasing(true)
cg.interpolationQuality = .high
cg.clear(CGRect(x: 0, y: 0, width: canvasSize, height: canvasSize))

// macOS icon grid: 824x824 centered squircle inside 1024x1024 transparent canvas
let iconRect = CGRect(x: 100, y: 100, width: 824, height: 824)
let iconPath = NSBezierPath(roundedRect: iconRect, xRadius: 185, yRadius: 185)

// Soft macOS dock/Finder drop shadow
cg.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.32)
shadow.shadowOffset = NSSize(width: 0, height: -18)
shadow.shadowBlurRadius = 32
shadow.set()
NSColor.black.setFill()
iconPath.fill()
cg.restoreGState()

// Clip to squircle and draw fullbleed artwork
cg.saveGState()
iconPath.addClip()
sourceImage.draw(
    in: iconRect,
    from: NSRect(origin: .zero, size: sourceImage.size),
    operation: .sourceOver,
    fraction: 1.0
)
cg.restoreGState()

// Subtle inner highlight border for crisp macOS edge definition
cg.saveGState()
let borderPath = NSBezierPath(roundedRect: iconRect.insetBy(dx: 2.5, dy: 2.5), xRadius: 182.5, yRadius: 182.5)
borderPath.lineWidth = 5
NSColor.white.withAlphaComponent(0.20).setStroke()
borderPath.stroke()
cg.restoreGState()

NSGraphicsContext.restoreGraphicsState()

guard let pngData = rep.representation(using: .png, properties: [:]) else {
    fputs("Failed to encode PNG\n", stderr)
    exit(1)
}
try pngData.write(to: URL(fileURLWithPath: outputPath))
print("Generated icon PNG at \(outputPath)")
