/// macOS virtual key codes to the `KeyboardEvent.code` names kvmd accepts.
public enum KeyMap {
    public static func code(for keyCode: UInt16) -> String? { table[keyCode] }

    /// Device-dependent modifier bits, which tell left from right.
    public static func modifierMask(for keyCode: UInt16) -> UInt? {
        switch keyCode {
        case 59: 0x0001  // left control
        case 56: 0x0002  // left shift
        case 60: 0x0004  // right shift
        case 55: 0x0008  // left command
        case 54: 0x0010  // right command
        case 58: 0x0020  // left option
        case 61: 0x0040  // right option
        case 62: 0x2000  // right control
        default: nil
        }
    }

    public static func swappingCommandAndControl(_ code: String) -> String {
        switch code {
        case "MetaLeft": "ControlLeft"
        case "MetaRight": "ControlRight"
        case "ControlLeft": "MetaLeft"
        case "ControlRight": "MetaRight"
        default: code
        }
    }

    private static let table: [UInt16: String] = [
        0: "KeyA", 1: "KeyS", 2: "KeyD", 3: "KeyF", 4: "KeyH", 5: "KeyG", 6: "KeyZ", 7: "KeyX",
        8: "KeyC", 9: "KeyV", 10: "IntlBackslash", 11: "KeyB", 12: "KeyQ", 13: "KeyW", 14: "KeyE",
        15: "KeyR", 16: "KeyY", 17: "KeyT", 18: "Digit1", 19: "Digit2", 20: "Digit3", 21: "Digit4",
        22: "Digit6", 23: "Digit5", 24: "Equal", 25: "Digit9", 26: "Digit7", 27: "Minus",
        28: "Digit8", 29: "Digit0", 30: "BracketRight", 31: "KeyO", 32: "KeyU", 33: "BracketLeft",
        34: "KeyI", 35: "KeyP", 36: "Enter", 37: "KeyL", 38: "KeyJ", 39: "Quote", 40: "KeyK",
        41: "Semicolon", 42: "Backslash", 43: "Comma", 44: "Slash", 45: "KeyN", 46: "KeyM",
        47: "Period", 48: "Tab", 49: "Space", 50: "Backquote", 51: "Backspace", 53: "Escape",
        54: "MetaRight", 55: "MetaLeft", 56: "ShiftLeft", 57: "CapsLock", 58: "AltLeft",
        59: "ControlLeft", 60: "ShiftRight", 61: "AltRight", 62: "ControlRight",
        65: "NumpadDecimal", 67: "NumpadMultiply", 69: "NumpadAdd", 71: "NumLock",
        72: "AudioVolumeUp", 73: "AudioVolumeDown", 74: "AudioVolumeMute", 75: "NumpadDivide",
        76: "NumpadEnter", 78: "NumpadSubtract", 82: "Numpad0", 83: "Numpad1", 84: "Numpad2",
        85: "Numpad3", 86: "Numpad4", 87: "Numpad5", 88: "Numpad6", 89: "Numpad7", 91: "Numpad8",
        92: "Numpad9", 93: "IntlYen", 94: "IntlRo", 96: "F5", 97: "F6", 98: "F7", 99: "F3",
        100: "F8", 101: "F9", 102: "NonConvert", 103: "F11", 104: "KanaMode", 105: "PrintScreen",
        107: "ScrollLock", 109: "F10", 110: "ContextMenu", 111: "F12", 113: "Pause",
        114: "Insert", 115: "Home", 116: "PageUp", 117: "Delete", 118: "F4", 119: "End",
        120: "F2", 121: "PageDown", 122: "F1", 123: "ArrowLeft", 124: "ArrowRight",
        125: "ArrowDown", 126: "ArrowUp",
    ]
}

/// Tracks held keys so repeats are dropped and nothing stays stuck down on the remote machine.
public struct KeyTracker: Sendable {
    private var held: [String] = []

    public init() {}

    public mutating func set(_ code: String, down: Bool) -> InputMessage? {
        if down {
            guard !held.contains(code) else { return nil }
            held.append(code)
        } else {
            guard let i = held.firstIndex(of: code) else { return nil }
            held.remove(at: i)
        }
        return .key(code, down: down)
    }

    public mutating func releaseAll() -> [InputMessage] {
        defer { held = [] }
        return held.reversed().map { .key($0, down: false) }
    }
}
