import AppKit

enum PanelPlacement {
    static func rect(size: NSSize, anchor: NSPoint, within frame: NSRect, inset: CGFloat = 6) -> NSRect {
        let minX = frame.minX + inset, minY = frame.minY + inset
        let maxX = max(minX, frame.maxX - size.width - inset)
        let maxY = max(minY, frame.maxY - size.height - inset)
        return NSRect(x: min(max(anchor.x, minX), maxX),
                      y: min(max(anchor.y - size.height, minY), maxY),
                      width: size.width, height: size.height)
    }

    static func screenFrame(anchor: NSPoint) -> NSRect {
        let probe = NSPoint(x: anchor.x + 1,y: anchor.y - 1)
        let screen = NSScreen.screens.first { $0.frame.contains(probe) } ?? NSScreen.main
        return screen?.visibleFrame ?? NSRect(x:0,y:0,width:1024,height:800)
    }
}

final class FloatingIcon: NSButton {
    var onMoved: (() -> Void)?
    private var tracking: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways,.mouseEnteredAndExited,.inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking=area
    }

    override func mouseEntered(with event: NSEvent) { image?.isTemplate = false; alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { alphaValue = 0.88 }

    override func mouseDown(with event: NSEvent) {
        guard let window, isEnabled else { return }
        let start = window.convertPoint(toScreen: event.locationInWindow)
        let source = window.frame
        let until = Date().addingTimeInterval(30)
        var moving = false
        defer { if moving { NSCursor.pop(); onMoved?() } }
        while let next = window.nextEvent(matching: [.leftMouseDragged,.leftMouseUp], until: until, inMode: .eventTracking, dequeue: true) {
            if next.type == .leftMouseUp {
                if !moving && bounds.contains(convert(next.locationInWindow, from: nil)) { _ = sendAction(action, to: target) }
                return
            }
            let mouse = NSEvent.mouseLocation
            let dx = mouse.x-start.x, dy = mouse.y-start.y
            if !moving && hypot(dx,dy) < 4 { continue }
            if !moving { moving=true; NSCursor.closedHand.push() }
            let anchor = NSPoint(x:source.minX+dx,y:source.maxY+dy)
            let frame = PanelPlacement.rect(size: source.size, anchor: anchor, within: PanelPlacement.screenFrame(anchor: anchor))
            window.setFrameOrigin(frame.origin)
        }
    }
}
