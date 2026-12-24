import AppKit
import Carbon.HIToolbox
import Foundation

/// Turns the phone's input messages into Mac events. Needs Accessibility
/// permission; without it macOS silently ignores everything posted here.
/// Used from one queue only.
final class InputInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var position = CGPoint.zero
    private var buttons: UInt8 = 0
    private var flags: CGEventFlags = []
    private var heldModifiers: Set<CGKeyCode> = []

    private var clickCount: Int64 = 1
    private var lastClick: (button: UInt8, time: Date, position: CGPoint)?

    private var lastPosted = Date.distantPast

    /// The display that `pointer` positions refer to: the one being streamed.
    var display = CGMainDisplayID()

    /// Where the pointer is now.
    var cursorDisplay: CGDirectDisplayID? {
        syncWithCursor()
        return Displays.containing(position)
    }

    /// Size of `display`, cursor position on it, and the number of displays.
    func screenDescription() -> Data {
        let bounds = CGDisplayBounds(display)
        syncWithCursor()
        var data = Data()
        for value in [bounds.width, bounds.height, position.x - bounds.minX, position.y - bounds.minY] {
            data.appendBigEndian(UInt16(clamping: Int(value)))
        }
        data.append(UInt8(clamping: Displays.all().count))
        return data
    }

    /// Picks up movement by the Mac's own mouse or trackpad. Not straight after
    /// our own events, which the system may not have applied yet.
    private func syncWithCursor() {
        guard buttons == 0, Date().timeIntervalSince(lastPosted) > 0.5,
              let cursor = CGEvent(source: nil)?.location else { return }
        position = cursor
    }

    // MARK: Mouse

    private static let mouseButtons: [(mask: UInt8, button: CGMouseButton,
                                       down: CGEventType, up: CGEventType)] = [
        (1, .left, .leftMouseDown, .leftMouseUp),
        (2, .center, .otherMouseDown, .otherMouseUp),
        (4, .right, .rightMouseDown, .rightMouseUp),
    ]

    /// Moves to a position on `display`.
    func pointer(x: Int, y: Int, buttons new: UInt8) {
        let bounds = CGDisplayBounds(display)
        position = CGPoint(x: bounds.minX + min(CGFloat(x), bounds.width - 1),
                           y: bounds.minY + min(CGFloat(y), bounds.height - 1))
        apply(buttons: new)
    }

    /// Moves relative to where the pointer is, across all displays.
    func move(dx: Int16, dy: Int16, buttons new: UInt8) {
        syncWithCursor()
        position = Displays.move(position, by: CGVector(dx: Int(dx), dy: Int(dy)),
                                 within: Displays.all().map { CGDisplayBounds($0) })
        apply(buttons: new)
    }

    /// Puts the pointer in the middle of the display after the one it is on.
    func moveToNextDisplay() {
        let all = Displays.all()
        guard all.count > 1 else { return }
        let index = cursorDisplay.flatMap { all.firstIndex(of: $0) } ?? 0
        let next = CGDisplayBounds(all[(index + 1) % all.count])
        position = CGPoint(x: next.midX, y: next.midY)
        apply(buttons: buttons)
    }

    /// Posts the events for a pointer now at `position` with `new` held.
    private func apply(buttons new: UInt8) {
        lastPosted = Date()
        let changed = buttons ^ new

        // A move with a button held must be a "dragged" event, or windows and
        // text selections don't follow.
        if changed == 0 {
            if buttons & 1 != 0 {
                postMouse(.leftMouseDragged, .left)
            } else if buttons & 4 != 0 {
                postMouse(.rightMouseDragged, .right)
            } else {
                postMouse(.mouseMoved, .left)
            }
            return
        }

        for entry in Self.mouseButtons where changed & entry.mask != 0 {
            let down = new & entry.mask != 0
            if down { countClick(entry.mask) }
            postMouse(down ? entry.down : entry.up, entry.button, clicks: clickCount)
        }
        buttons = new
    }

    /// macOS only sees a double-click if the events say so.
    private func countClick(_ button: UInt8) {
        let now = Date()
        if let last = lastClick, last.button == button,
           now.timeIntervalSince(last.time) < NSEvent.doubleClickInterval,
           hypot(position.x - last.position.x, position.y - last.position.y) < 10 {
            clickCount += 1
        } else {
            clickCount = 1
        }
        lastClick = (button, now, position)
    }

    private func postMouse(_ type: CGEventType, _ button: CGMouseButton, clicks: Int64? = nil) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: position, mouseButton: button) else { return }
        if let clicks { event.setIntegerValueField(.mouseEventClickState, value: clicks) }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    func scroll(dx: Int16, dy: Int16) {
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0) else { return }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    // MARK: Gestures

    private var isMagnifying = false

    /// A pinch, as a trackpad would report it to the window under the pointer.
    /// macOS has no public call for this: these are the event fields behind
    /// `NSEvent.EventType.magnify`, so a macOS update could break it.
    func magnify(by amount: Double, phase: VideoProtocol.MagnifyPhase) {
        guard let event = CGEvent(source: source), let type = CGEventType(rawValue: 29),  // gesture
              let subtype = CGEventField(rawValue: 110), let phaseField = CGEventField(rawValue: 132),
              let amountField = CGEventField(rawValue: 113) else { return }
        event.type = type
        event.setIntegerValueField(subtype, value: 8)  // zoom
        event.setIntegerValueField(phaseField, value: Int64(phase.rawValue))
        event.setDoubleValueField(amountField, value: amount)
        event.flags = flags
        event.post(tap: .cghidEventTap)
        isMagnifying = phase != .ended
    }

    /// Presses the system's default shortcut for `action` (⌃ and an arrow), so
    /// it needs those left on in Keyboard → Keyboard Shortcuts → Mission Control.
    func perform(_ action: VideoProtocol.Action) {
        let arrow: Int
        switch action {
        case .spaceLeft: arrow = kVK_LeftArrow
        case .spaceRight: arrow = kVK_RightArrow
        case .missionControl: arrow = kVK_UpArrow
        case .appExpose: arrow = kVK_DownArrow
        }
        let held: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
        postKey(CGKeyCode(kVK_Control), down: true, flags: .maskControl)
        postKey(CGKeyCode(arrow), down: true, flags: held)
        postKey(CGKeyCode(arrow), down: false, flags: held)
        postKey(CGKeyCode(kVK_Control), down: false, flags: [])
    }

    // MARK: Keyboard

    /// Use the frontmost app's ordinary Copy or Paste command.
    func clipboardShortcut(copy: Bool) {
        let code = CGKeyCode(copy ? kVK_ANSI_C : kVK_ANSI_V)
        postKey(CGKeyCode(kVK_Command), down: true, flags: .maskCommand)
        postKey(code, down: true, flags: .maskCommand)
        postKey(code, down: false, flags: .maskCommand)
        postKey(CGKeyCode(kVK_Command), down: false, flags: [])
    }

    /// X11 keysyms the phone sends for non-character keys.
    private static let modifiers: [UInt32: (code: Int, flag: CGEventFlags)] = [
        0xFFE1: (kVK_Shift, .maskShift),
        0xFFE3: (kVK_Control, .maskControl),
        0xFFE9: (kVK_Option, .maskAlternate),
        0xFFEB: (kVK_Command, .maskCommand),
    ]

    private static let specialKeys: [UInt32: Int] = [
        0xFF08: kVK_Delete, 0xFF09: kVK_Tab, 0xFF0D: kVK_Return, 0xFF1B: kVK_Escape,
        0xFFFF: kVK_ForwardDelete, 0xFF51: kVK_LeftArrow, 0xFF52: kVK_UpArrow,
        0xFF53: kVK_RightArrow, 0xFF54: kVK_DownArrow, 0x20: kVK_Space,
    ]

    /// Key positions on a US layout. Shortcuts depend on them; typed text also
    /// carries the character itself, so it comes out right on any layout.
    private static let characterKeys: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8,
        "9": kVK_ANSI_9, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket,
        "]": kVK_ANSI_RightBracket, "\\": kVK_ANSI_Backslash, ";": kVK_ANSI_Semicolon,
        "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        "`": kVK_ANSI_Grave, " ": kVK_Space,
    ]

    /// Characters that need Shift on a US layout, by the key that types them.
    private static let shiftedKeys: [Character: Character] = [
        "~": "`", "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
        "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
        "\"": "'", "<": ",", ">": ".", "?": "/",
    ]

    /// The key press that types `text` on a US keyboard. Web video players and
    /// games read the key rather than the character. Anything not on the
    /// keyboard gets key 0, and only its text means anything.
    static func keyStroke(for text: String) -> (code: CGKeyCode, shift: Bool) {
        guard text.count == 1, let character = text.first else { return (0, false) }
        if let code = characterKeys[character] { return (CGKeyCode(code), false) }
        let base = shiftedKeys[character] ?? text.lowercased().first
        if let base, base != character, let code = characterKeys[base] { return (CGKeyCode(code), true) }
        return (0, false)
    }

    func key(_ keysym: UInt32, down: Bool) {
        if let modifier = Self.modifiers[keysym] {
            let code = CGKeyCode(modifier.code)
            if down {
                flags.insert(modifier.flag)
                heldModifiers.insert(code)
            } else {
                flags.remove(modifier.flag)
                heldModifiers.remove(code)
            }
            postKey(code, down: down, flags: flags)
            return
        }

        let isShortcut = !flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate])

        if let code = Self.specialKeys[keysym], keysym != 0x20 || isShortcut {
            var eventFlags = flags
            if (0xFF51...0xFF54).contains(keysym) { eventFlags.formUnion([.maskNumericPad, .maskSecondaryFn]) }
            postKey(CGKeyCode(code), down: down, flags: eventFlags)
            return
        }

        // Everything else is a character code.
        guard let scalar = Unicode.Scalar(keysym) else { return }
        var text = String(Character(scalar))
        if isShortcut, let code = Self.characterKeys[Character(text.lowercased())] {
            postKey(CGKeyCode(code), down: down, flags: flags)
            return
        }
        if flags.contains(.maskShift) { text = text.uppercased() }
        let stroke = Self.keyStroke(for: text)
        postKey(stroke.code, down: down, flags: stroke.shift ? flags.union(.maskShift) : flags, text: text)
    }

    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, text: String? = nil) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        if let text {
            let units = Array(text.utf16)
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        event.post(tap: .cghidEventTap)
    }

    /// A dropped connection must not leave a button or ⌘ stuck down.
    func releaseAll() {
        if isMagnifying { magnify(by: 0, phase: .ended) }
        for entry in Self.mouseButtons where buttons & entry.mask != 0 {
            postMouse(entry.up, entry.button, clicks: clickCount)
        }
        buttons = 0
        flags = []
        for code in heldModifiers { postKey(code, down: false, flags: []) }
        heldModifiers = []
    }
}
