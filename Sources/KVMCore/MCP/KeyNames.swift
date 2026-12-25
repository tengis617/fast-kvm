/// Turns names like `ctrl+alt+delete` into the codes kvmd accepts.
enum KeyNames {
    struct Unknown: Error { let name: String }

    static func codes(_ combo: String) throws -> [String] {
        let parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        var codes: [String] = []
        for part in parts {
            guard let found = code(part) else { throw Unknown(name: part.isEmpty ? combo : part) }
            for c in found where !codes.contains(c) { codes.append(c) }
        }
        return codes
    }

    private static func code(_ name: String) -> [String]? {
        if name.count == 1, let c = name.first {
            if c.isASCII, c.isLetter { return ["Key" + name.uppercased()] }
            if c.isASCII, c.isNumber { return ["Digit" + name] }
        }
        if name.first == "f", let n = Int(name.dropFirst()), (1...12).contains(n) { return ["F\(n)"] }
        return named[name].map { [$0] } ?? (name == "plus" ? ["ShiftLeft", "Equal"] : nil)
    }

    private static let named: [String: String] = [
        "ctrl": "ControlLeft", "control": "ControlLeft", "alt": "AltLeft", "option": "AltLeft", "altgr": "AltRight",
        "shift": "ShiftLeft", "super": "MetaLeft", "meta": "MetaLeft", "win": "MetaLeft", "cmd": "MetaLeft",
        "command": "MetaLeft", "enter": "Enter", "return": "Enter", "esc": "Escape", "escape": "Escape",
        "tab": "Tab", "space": "Space", "backspace": "Backspace", "delete": "Delete", "del": "Delete",
        "insert": "Insert", "home": "Home", "end": "End", "pageup": "PageUp", "pagedown": "PageDown",
        "up": "ArrowUp", "down": "ArrowDown", "left": "ArrowLeft", "right": "ArrowRight",
        "capslock": "CapsLock", "printscreen": "PrintScreen", "pause": "Pause", "menu": "ContextMenu",
        "-": "Minus", "minus": "Minus", "=": "Equal", "[": "BracketLeft", "]": "BracketRight", ";": "Semicolon",
        "'": "Quote", "`": "Backquote", "\\": "Backslash", ",": "Comma", ".": "Period", "/": "Slash",
    ]
}
