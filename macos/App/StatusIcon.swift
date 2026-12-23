import AppKit

enum StatusIcon {
    private static let idle = makeImage(accent: nil)
    private static let green = makeImage(accent: NSColor(srgbRed: 0, green: 0.5, blue: 0.255, alpha: 1), glow: 0.18)
    private static let mint = makeImage(accent: NSColor(srgbRed: 0.365, green: 0.99, blue: 0.685, alpha: 1), glow: 0.36)

    static func image(for status: NetworkStatus?, appearance: NSAppearance) -> NSImage {
        guard status == .active else { return idle }
        return appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? mint : green
    }

    private static func makeImage(accent: NSColor?, glow: CGFloat = 0) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            (accent ?? .black).setStroke()
            if let accent {
                let shadow = NSShadow()
                shadow.shadowBlurRadius = 1.35
                shadow.shadowOffset = .zero
                shadow.shadowColor = accent.withAlphaComponent(glow)
                shadow.set()
            }
            drawMonogram()
            return true
        }
        image.isTemplate = accent == nil
        return image
    }

    private static func drawMonogram() {
        // The bowl of D continues into the diagonal of Z.
        let outline = NSBezierPath()
        outline.move(to: NSPoint(x: 2.2, y: 15))
        outline.line(to: NSPoint(x: 9.85, y: 15))
        outline.curve(to: NSPoint(x: 9.85, y: 3),
                      controlPoint1: NSPoint(x: 17.75, y: 15),
                      controlPoint2: NSPoint(x: 17.75, y: 3))
        outline.line(to: NSPoint(x: 1.9, y: 3))
        outline.line(to: NSPoint(x: 7.45, y: 9.18))
        outline.lineJoinStyle = .round
        outline.lineWidth = 2.03
        outline.stroke()

        let fork = NSBezierPath()
        fork.move(to: NSPoint(x: 2.2, y: 11.52))
        fork.line(to: NSPoint(x: 7.15, y: 11.52))
        fork.curve(to: NSPoint(x: 8.74, y: 10.87),
                   controlPoint1: NSPoint(x: 7.84, y: 11.52),
                   controlPoint2: NSPoint(x: 8.26, y: 11.36))
        let joint = NSPoint(x: 11.07, y: 8.4)
        fork.line(to: joint)
        fork.line(to: NSPoint(x: 14.6, y: 12.17))
        fork.lineJoinStyle = .round
        fork.lineWidth = 1.94
        fork.stroke()

        let stem = NSBezierPath()
        stem.move(to: joint)
        stem.line(to: NSPoint(x: 11.07, y: 3.54))
        stem.lineCapStyle = .round
        stem.lineWidth = fork.lineWidth
        stem.stroke()
    }
}
