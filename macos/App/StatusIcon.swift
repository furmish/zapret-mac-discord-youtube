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
            Monogram.draw()
            return true
        }
        image.isTemplate = accent == nil
        return image
    }
}
