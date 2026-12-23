import AppKit

// Work in the 1024 px macOS icon grid, including its transparent margins.
func color(_ hex: Int, alpha: CGFloat = 1) -> CGColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha).cgColor
}

func tile(_ inset: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let half = 412 - inset
    let r = 270 - inset
    path.move(to: CGPoint(x: -half + r, y: half))
    for i in 0..<4 {
        var transform = CGAffineTransform(rotationAngle: -.pi * CGFloat(i) / 2)
        transform = transform.translatedBy(x: half - r, y: half - r).scaledBy(x: r, y: r)
        path.addLine(to: CGPoint(x: 0, y: 1), transform: transform)
        path.addCurve(to: CGPoint(x: 0.79, y: 0.79), control1: CGPoint(x: 0.41, y: 1),
                      control2: CGPoint(x: 0.64, y: 0.94), transform: transform)
        path.addCurve(to: CGPoint(x: 1, y: 0), control1: CGPoint(x: 0.94, y: 0.64),
                      control2: CGPoint(x: 1, y: 0.41), transform: transform)
    }
    path.closeSubpath()
    return path
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!
func drawIcon(_ ctx: CGContext, small: Bool) {
    ctx.translateBy(x: 512, y: 512)
    func gradient(_ colors: [CGColor]) -> CGGradient {
        CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    }
    func wash(_ colors: [Int], top: CGFloat, bottom: CGFloat) {
        ctx.drawLinearGradient(gradient(colors.map { color($0) }), start: CGPoint(x: -55, y: top),
                               end: CGPoint(x: 55, y: bottom),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func light(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ tint: Int, _ strength: CGFloat) {
        let center = CGPoint(x: x, y: y)
        ctx.drawRadialGradient(gradient([color(tint, alpha: strength), color(tint, alpha: 0)]),
                               startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -19), blur: 32, color: color(0x040a18, alpha: 0.32))
    ctx.addPath(tile(0))
    ctx.setFillColor(color(0x071325))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.addPath(tile(0))
    ctx.clip()
    wash([0x607a8d, 0x182439, 0x050b17, 0x203951], top: 412, bottom: -412)
    light(-245, 380, 420, 0xc3fff4, 0.7)
    light(290, -365, 375, 0x59ddf6, 0.64)
    ctx.addPath(tile(9))
    ctx.clip()
    wash([0x264252, 0x101f31, 0x071022, 0x10243b], top: 405, bottom: -410)
    light(-280, 350, 540, 0x218879, 0.63)
    light(268, -360, 480, 0x245490, 0.61)
    light(15, -45, 445, 0x00d38b, 0.13)
    if !small {
        // The narrow rim and the soft inner reflection disappear at Finder list size.
        ctx.addPath(tile(13))
        ctx.setStrokeColor(color(0xacf9f5, alpha: 0.12))
        ctx.setLineWidth(4)
        ctx.strokePath()
        light(-130, 580, 350, 0xb5fffa, 0.21)
    }

    // Tint the three strokes as one continuous surface, without internal shadows.
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 15, color: color(0x00120f, alpha: 0.72))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.saveGState()
    let scale: CGFloat = small ? 40 : 37
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -8.67, y: -9)
    NSColor.white.setStroke()
    Monogram.draw()
    ctx.restoreGState()
    ctx.setBlendMode(.sourceIn)
    wash([0xc3ffe8, 0x6ffdc0, 0x40f6ae, 0x12d7a2], top: 255, bottom: -255)
    ctx.endTransparencyLayer()
}

func render(pixels: Int, points: Int, installer: Bool = false) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = graphics
    let ctx = graphics.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
    let scale = CGFloat(pixels) / 1024
    ctx.scaleBy(x: scale, y: scale)
    if installer {
        ctx.translateBy(x: 160, y: 160)
        ctx.scaleBy(x: 0.6875, y: 0.6875)
    }
    drawIcon(ctx, small: pixels <= 32)
    graphics.flushGraphics()
    bitmap.size = NSSize(width: points, height: points)
    return bitmap.representation(using: .png, properties: [:])!
}

let args = CommandLine.arguments
if args.count == 3 && args[1] == "render" {
    let root = URL(fileURLWithPath: args[2], isDirectory: true)
    for points in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let suffix = scale == 2 ? "@2x" : ""
            let file = root.appendingPathComponent("ZapretMac.iconset/icon_\(points)x\(points)\(suffix).png")
            try render(pixels: points * scale, points: points).write(to: file)
        }
    }
    try render(pixels: 288, points: 144, installer: true)
        .write(to: root.appendingPathComponent("installer-resources/ZapretMac.png"))
} else if args.count == 4 && args[1] == "finder" {
    guard let image = NSImage(contentsOfFile: args[2]),
          NSWorkspace.shared.setIcon(image, forFile: args[3], options: []) else {
        fputs("Unable to set the Finder icon for the installer.\n", stderr)
        exit(1)
    }
} else {
    exit(2)
}
