import AppKit

/// The PeekDown menu bar glyph: a bar, a dot, and a down arrow, on a 22 pt grid.
/// Drawn in code so it stays sharp at any scale. It is a template image, so macOS tints it
/// for light and dark menu bars.
enum MenuBarIcon {
    static func image() -> NSImage {
        let size: CGFloat = 22
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
            // The design is written top-down; AppKit draws bottom-up, so flip the y axis.
            func y(_ top: CGFloat) -> CGFloat { size - top }

            NSColor.black.setFill()
            NSColor.black.setStroke()

            // Bar: x 5...13.5, y 4.5...6.5, rounded.
            NSBezierPath(roundedRect: NSRect(x: 5, y: y(6.5), width: 8.5, height: 2),
                         xRadius: 1, yRadius: 1).fill()

            // Dot: centre (16.5, 5.5), radius 2.2.
            NSBezierPath(ovalIn: NSRect(x: 16.5 - 2.2, y: y(5.5) - 2.2, width: 4.4, height: 4.4)).fill()

            // Arrow: shaft from (11, 9.5) down to the tip at (11, 16.5), with two head strokes.
            let arrow = NSBezierPath()
            arrow.lineWidth = 1.8
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            arrow.move(to: NSPoint(x: 11, y: y(9.5)))
            arrow.line(to: NSPoint(x: 11, y: y(16.5)))
            arrow.move(to: NSPoint(x: 11, y: y(16.5)))
            arrow.line(to: NSPoint(x: 7.5, y: y(13)))
            arrow.move(to: NSPoint(x: 11, y: y(16.5)))
            arrow.line(to: NSPoint(x: 14.5, y: y(13)))
            arrow.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "PeekDown"
        return image
    }
}
