import CoreGraphics

/// Turns browser input messages into real macOS input via CGEventPost.
///
/// The browser sends *normalised* coordinates (0.0–1.0 across the
/// screen), so the client never needs to know the Mac's resolution.
/// Requires the Accessibility permission — without it every call
/// below silently does nothing, which is why the README makes the
/// permission step prominent.
///
/// Coordinates are Quartz coordinates (origin top-left, Y down) —
/// the same system `CGDisplayBounds` and `CGEvent` use. The old code
/// flipped Y, which was wrong: it treated the screen as Cocoa
/// coordinates (origin bottom-left). A click at the top of the
/// browser window used to land at the bottom of the Mac's screen.
/// (Claude review fix, verified against Apple's Quartz docs:
/// "the upper left corner of a display is called the origin".)
enum InputInjector {
    private static var lastMouse = CGPoint.zero

    /// Modifier bits the client sends with shortcut keys:
    /// 1 = Shift, 2 = Control, 4 = Option/Alt, 8 = Command.
    static func flags(from bits: Int) -> CGEventFlags {
        var flags: CGEventFlags = []
        if bits & 1 != 0 { flags.insert(.maskShift) }
        if bits & 2 != 0 { flags.insert(.maskControl) }
        if bits & 4 != 0 { flags.insert(.maskAlternate) }
        if bits & 8 != 0 { flags.insert(.maskCommand) }
        return flags
    }

    /// Mouse move. `dragging` is true while a button is held down, in
    /// which case the event is a drag, not a plain move — otherwise
    /// dragging on the Mac never worked.
    static func mouseMove(x: CGFloat, y: CGFloat, screen: CGRect, dragging: Bool = false, button: CGMouseButton = .left) {
        let point = CGPoint(x: screen.minX + x * screen.width,
                            y: screen.minY + y * screen.height)
        lastMouse = point
        let type: CGEventType
        if dragging {
            type = button == .right ? .rightMouseDragged : .leftMouseDragged
        } else {
            type = .mouseMoved
        }
        post(CGEvent(mouseEventSource: nil, mouseType: type,
                     mouseCursorPosition: point, mouseButton: button))
    }

    static func mouseDown(button: CGMouseButton, x: CGFloat, y: CGFloat, screen: CGRect, clickCount: Int = 1) {
        mouseMove(x: x, y: y, screen: screen)
        let type: CGEventType = button == .right ? .rightMouseDown : .leftMouseDown
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: lastMouse, mouseButton: button) else { return }
        // clickCount 2 = double-click; without this the Mac sees two
        // separate single clicks.
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        post(event)
    }

    static func mouseUp(button: CGMouseButton, x: CGFloat, y: CGFloat, screen: CGRect, clickCount: Int = 1) {
        mouseMove(x: x, y: y, screen: screen)
        let type: CGEventType = button == .right ? .rightMouseUp : .leftMouseUp
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: lastMouse, mouseButton: button) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(max(1, clickCount)))
        post(event)
    }

    static func scroll(deltaY: CGFloat) {
        // Negative deltaY from the browser = scroll up; CGEvent counts
        // positive lines as scrolling down, so invert once, here.
        post(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                     wheelCount: 1, wheel1: Int32(-deltaY * 3), wheel2: 0, wheel3: 0))
    }

    /// Printable key: type the character(s) directly. This avoids a
    /// fragile keycode table for letters — the browser already did
    /// layout handling and sends the resulting string.
    static func typeText(_ text: String) {
        let utf16 = Array(text.utf16)
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { return }
        event.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        post(event)
        guard let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return }
        up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        post(up)
    }

    /// Special (non-printable) key by macOS virtual keycode.
    /// The client maps KeyboardEvent.code → these keycodes.
    static func specialKey(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags = []) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: keyDown) else { return }
        event.flags = flags
        post(event)
    }

    /// A key sent by keycode with modifier flags — the Cmd/Ctrl
    /// shortcut path (Cmd+C, Ctrl+A, …). Plain typing never comes
    /// through here, so shortcuts no longer arrive as bare letters.
    static func keyEvent(keyCode: CGKeyCode, keyDown: Bool, flags: CGEventFlags) {
        specialKey(keyCode: keyCode, keyDown: keyDown, flags: flags)
    }

    private static func post(_ event: CGEvent?) {
        guard let event else { return }
        // .cghidEventTap posts at the lowest level, so the event reaches
        // the foreground app exactly as if it came from a real device.
        event.post(tap: .cghidEventTap)
    }
}
