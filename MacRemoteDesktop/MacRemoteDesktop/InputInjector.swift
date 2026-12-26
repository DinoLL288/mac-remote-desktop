import CoreGraphics

/// Turns browser input messages into real macOS input via CGEventPost.
///
/// The browser sends *normalised* coordinates (0.0–1.0 across the
/// screen), so the client never needs to know the Mac's resolution.
/// Requires the Accessibility permission — without it every call
/// below silently does nothing, which is why the README makes the
/// permission step prominent.
///
/// Mouse coordinates are macOS coordinates (origin bottom-left);
/// the client sends origin top-left, so Y is flipped here.
enum InputInjector {
    private static var lastMouse = CGPoint.zero

    static func mouseMove(x: CGFloat, y: CGFloat, screen: CGRect) {
        let point = CGPoint(x: screen.minX + x * screen.width,
                            y: screen.minY + (1 - y) * screen.height)
        lastMouse = point
        post(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                     mouseCursorPosition: point, mouseButton: .left))
    }

    static func mouseDown(button: CGMouseButton, x: CGFloat, y: CGFloat, screen: CGRect) {
        mouseMove(x: x, y: y, screen: screen)
        let type: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        post(CGEvent(mouseEventSource: nil, mouseType: type,
                     mouseCursorPosition: lastMouse, mouseButton: button))
    }

    static func mouseUp(button: CGMouseButton, x: CGFloat, y: CGFloat, screen: CGRect) {
        mouseMove(x: x, y: y, screen: screen)
        let type: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        post(CGEvent(mouseEventSource: nil, mouseType: type,
                     mouseCursorPosition: lastMouse, mouseButton: button))
    }

    static func scroll(deltaY: CGFloat) {
        // Negative deltaY from the browser = scroll up; CGEvent counts
        // positive lines as scrolling down, so invert once, here.
        post(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                     wheelCount: 1, wheel1: Int32(-deltaY * 3)))
    }

    /// Printable key: type the character(s) directly. This avoids a
    /// fragile keycode table for letters — the browser already did
    /// layout handling and sends the resulting string.
    static func typeText(_ text: String) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { return }
        event.keyboardSetUnicodeString(text)
        post(event)
        guard let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return }
        up.keyboardSetUnicodeString(text)
        post(up)
    }

    /// Special (non-printable) key by macOS virtual keycode.
    /// The client maps KeyboardEvent.code → these keycodes.
    static func specialKey(keyCode: CGKeyCode, keyDown: Bool) {
        post(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown))
    }

    private static func post(_ event: CGEvent?) {
        guard let event else { return }
        // .cghidEventTap posts at the lowest level, so the event reaches
        // the foreground app exactly as if it came from a real device.
        event.post(tap: .cghidEventTap)
    }
}
