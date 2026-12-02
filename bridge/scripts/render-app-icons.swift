import AppKit

// Mechanical platform exports of the shared artwork. iOS supplies its own mask;
// desktop files include an inset rounded tile on a transparent canvas.
let args = CommandLine.arguments
guard args.count == 5, let source = NSImage(contentsOfFile: args[1]) else {
    fatalError("Usage: render-app-icons.swift master.png ios.png desktop.png output-directory")
}

func render(_ size: Int, tileFraction: CGFloat, to path: String) throws {
    let alpha: CGImageAlphaInfo = tileFraction == 1 ? .noneSkipLast : .premultipliedLast
    guard let cg = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
        bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: alpha.rawValue) else { fatalError("Image allocation failed") }
    let context = NSGraphicsContext(cgContext: cg, flipped: false)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let side = CGFloat(size)
    let inset = side * (1 - tileFraction) / 2
    let rect = NSRect(x: inset, y: inset, width: side - 2 * inset, height: side - 2 * inset)
    if tileFraction < 1 {
        NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.height * 0.225).addClip()
    }
    source.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    guard let rendered = cg.makeImage(),
        let png = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]) else { fatalError("PNG encoding failed") }
    try png.write(to: URL(fileURLWithPath: path))
}

try render(1024, tileFraction: 1, to: args[2])
try render(1024, tileFraction: 0.82, to: args[3])
for size in [16, 24, 32, 48, 64, 128, 256, 512, 1024] {
    try render(size, tileFraction: 0.82, to: "\(args[4])/mac-\(size).png")
    if size <= 256 { try render(size, tileFraction: 0.94, to: "\(args[4])/win-\(size).png") }
}
