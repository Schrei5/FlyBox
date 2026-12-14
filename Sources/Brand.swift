import AppKit

enum FlyBoxBrand {
    static let name = "FlyBox"
    static let blue = NSColor(srgbRed: 0.47, green: 0.68, blue: 1, alpha: 1)
    static let white = NSColor(srgbRed: 0.96, green: 0.98, blue: 1, alpha: 1)

    static func menuIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { bounds in
            drawMark(in: bounds.insetBy(dx: -0.3, dy: -0.3), tint: .black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = name
        return image
    }

    static func panelIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 23, height: 23), flipped: false) { bounds in
            drawMark(in: bounds, tint: blue)
            return true
        }
        image.accessibilityDescription = name
        return image
    }

    static func drawMark(in bounds: NSRect, tint: NSColor) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let scale = min(bounds.width, bounds.height) / 112
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX - 56 * scale, yBy: bounds.midY - 56 * scale)
        transform.scale(by: scale)
        transform.concat()

        // Keep the tips and three feather cuts legible in the 18-point menu bar mark.
        func drawWing(mirrored: Bool) {
            func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: mirrored ? 112-x : x, y: y) }
            let wing = NSBezierPath()
            wing.move(to: p(28, 68))
            wing.curve(to: p(6, 91), controlPoint1: p(21, 70), controlPoint2: p(13, 80))
            wing.curve(to: p(15, 70), controlPoint1: p(5, 83), controlPoint2: p(9, 75))
            wing.line(to: p(8, 72))
            wing.curve(to: p(20, 59), controlPoint1: p(9, 65), controlPoint2: p(14, 61))
            wing.line(to: p(14, 60))
            wing.curve(to: p(27, 48), controlPoint1: p(16, 54), controlPoint2: p(22, 50))
            wing.line(to: p(28, 68))
            wing.close()
            tint.setFill()
            wing.fill()
        }
        drawWing(mirrored:false)
        drawWing(mirrored:true)

        // The flat diamond lid and the center seam keep the silhouette a box, not a bird.
        let box = NSBezierPath()
        box.move(to: NSPoint(x: 34, y: 61))
        box.line(to: NSPoint(x: 56, y: 74))
        box.line(to: NSPoint(x: 78, y: 61))
        box.line(to: NSPoint(x: 78, y: 36))
        box.line(to: NSPoint(x: 56, y: 23))
        box.line(to: NSPoint(x: 34, y: 36))
        box.close()
        box.move(to: NSPoint(x: 34, y: 61))
        box.line(to: NSPoint(x: 56, y: 48))
        box.line(to: NSPoint(x: 78, y: 61))
        box.move(to: NSPoint(x: 56, y: 48))
        box.line(to: NSPoint(x: 56, y: 23))
        box.lineWidth = 5.6
        box.lineJoinStyle = .round
        box.lineCapStyle = .round
        tint.setStroke()
        box.stroke()
    }

    static func drawTile(in bounds: NSRect) {
        let margin = bounds.width * 0.077
        let tile = bounds.insetBy(dx: margin, dy: margin)
        let radius = bounds.width * 0.188
        let mask = NSBezierPath(roundedRect: tile, xRadius: radius, yRadius: radius)
        let c1 = NSColor(srgbRed: 0.12, green: 0.27, blue: 0.68, alpha: 1)
        let c2 = NSColor(srgbRed: 0.29, green: 0.49, blue: 0.96, alpha: 1)
        NSGradient(starting: c1, ending: c2)?.draw(in: mask, angle: 60)
        white.withAlphaComponent(0.20).setStroke()
        mask.lineWidth = max(0.6, bounds.width * 0.006)
        mask.stroke()
        drawMark(in: bounds.insetBy(dx: bounds.width * 0.135, dy: bounds.height * 0.135), tint: white)
    }
}
