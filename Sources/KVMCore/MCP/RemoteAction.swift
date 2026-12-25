import Foundation

/// One step of a batch. Everything is checked while reading it, so a batch with a mistake never starts.
enum RemoteAction: Equatable {
    case click(CGPoint, MouseButton, count: Int, holding: [String])
    case move(CGPoint)
    case down(CGPoint, MouseButton)
    case up(MouseButton)
    case drag(from: CGPoint, to: CGPoint, MouseButton, ms: Int)
    case scroll(CGPoint, dx: Int, dy: Int, steps: Int)
    case type(String)
    case press([String], times: Int)
    case hold([String], ms: Int)
    case pause(ms: Int)

    struct Mistake: Error { let text: String }

    static let limit = 20

    /// Positions this action needs to still look the way they did.
    var points: [CGPoint] {
        switch self {
        case .click(let p, _, _, _), .move(let p), .down(let p, _), .scroll(let p, _, _, _): [p]
        case .drag(let from, let to, _, _): [from, to]
        case .up, .type, .press, .hold, .pause: []
        }
    }

    var isKeyboard: Bool {
        switch self {
        case .type, .press, .hold: true
        default: false
        }
    }

    static func batch(_ json: JSON?) throws -> [RemoteAction] {
        guard let items = json?.array, (1...limit).contains(items.count) else {
            throw Mistake(text: "actions is a list of 1 to \(limit) actions.")
        }
        var held: Set<MouseButton> = []
        let actions = try items.enumerated().map { i, item in
            do {
                let action = try read(item)
                if case .down(_, let button) = action, !held.insert(button).inserted {
                    throw Mistake(text: "\(button.rawValue) is already down.")
                }
                if case .up(let button) = action, held.remove(button) == nil {
                    throw Mistake(text: "\(button.rawValue) isn't down.")
                }
                return action
            } catch let mistake as Mistake {
                throw Mistake(text: "Action \(i + 1): \(mistake.text)")
            } catch let key as KeyNames.Unknown {
                throw Mistake(text: "Action \(i + 1): unknown key \"\(key.name)\". Use names like ctrl, alt, shift, super, enter, esc, f5, a or left.")
            }
        }
        guard held.isEmpty else { throw Mistake(text: "Every mouse_down needs a mouse_up in the same batch.") }
        return actions
    }

    private static let fields: [String: Set<String>] = [
        "click": ["x", "y", "button", "count", "holding"], "move_pointer": ["x", "y"],
        "mouse_down": ["x", "y", "button"], "mouse_up": ["button"],
        "drag": ["x", "y", "to_x", "to_y", "button", "duration_ms"],
        "scroll": ["x", "y", "direction", "amount"], "type_text": ["text"],
        "key_press": ["key", "presses"], "hotkey": ["keys"], "hold_key": ["key", "duration_ms"],
        "pause": ["duration_ms"],
    ]

    static let names = [
        "click", "move_pointer", "mouse_down", "mouse_up", "drag", "scroll", "type_text", "key_press", "hotkey",
        "hold_key", "pause",
    ]

    private static func read(_ a: JSON) throws -> RemoteAction {
        guard let name = a["action"]?.string, let known = fields[name], case .object(let given) = a else {
            throw Mistake(text: "action is one of \(names.joined(separator: ", ")).")
        }
        // A misspelt field would otherwise be dropped and do something else than was asked.
        if let odd = given.keys.sorted().first(where: { $0 != "action" && !known.contains($0) }) {
            throw Mistake(text: "\(name) has no \"\(odd)\".")
        }
        switch name {
        case "click":
            return .click(try point(a), try button(a), count: try whole(a, "count", 1...3, 1),
                          holding: try given["holding"].map(keys) ?? [])
        case "move_pointer": return .move(try point(a))
        case "mouse_down": return .down(try point(a), try button(a))
        case "mouse_up": return .up(try button(a))
        case "drag":
            return .drag(from: try point(a), to: try point(a, "to_x", "to_y"), try button(a),
                         ms: try whole(a, "duration_ms", 50...10_000, 400))
        case "scroll":
            let ways = ["up": (0, 1), "down": (0, -1), "left": (-1, 0), "right": (1, 0)]
            guard let way = ways[a["direction"]?.string ?? ""] else {
                throw Mistake(text: "direction is up, down, left or right.")
            }
            return .scroll(try point(a), dx: way.0, dy: way.1, steps: try whole(a, "amount", 1...50, 3))
        case "type_text":
            guard let text = a["text"]?.string, !text.isEmpty else { throw Mistake(text: "text is missing.") }
            guard text.count <= 5000 else { throw Mistake(text: "type at most 5000 characters at a time.") }
            if let odd = text.unicodeScalars.first(where: { !$0.isASCII || $0.value == 127 || ($0.value < 32 && $0 != "\n" && $0 != "\t") }) {
                throw Mistake(text: "the KVM can only type plain ASCII, not \(odd.debugDescription).")
            }
            return .type(text)
        case "key_press": return .press(try keys(a["key"]), times: try whole(a, "presses", 1...100, 1))
        case "hotkey": return .press(try keys(a["keys"]), times: 1)
        case "hold_key": return .hold(try keys(a["key"]), ms: try whole(a, "duration_ms", 1...10_000, nil))
        default: return .pause(ms: try whole(a, "duration_ms", 1...5_000, nil))
        }
    }

    private static func point(_ a: JSON, _ x: String = "x", _ y: String = "y") throws -> CGPoint {
        guard let px = a[x]?.number, let py = a[y]?.number else { throw Mistake(text: "\(x) and \(y) are missing.") }
        return CGPoint(x: px, y: py)
    }

    private static func button(_ a: JSON) throws -> MouseButton {
        guard let given = a["button"] else { return .left }
        guard let button = given.string.flatMap(MouseButton.init(rawValue:)), [.left, .right, .middle].contains(button)
        else { throw Mistake(text: "button is left, right or middle.") }
        return button
    }

    private static func whole(_ a: JSON, _ name: String, _ range: ClosedRange<Int>, _ usual: Int?) throws -> Int {
        guard let given = a[name] else {
            if let usual { return usual }
            throw Mistake(text: "\(name) is missing.")
        }
        guard let n = given.number, n == n.rounded(), (Double(range.lowerBound)...Double(range.upperBound)).contains(n)
        else { throw Mistake(text: "\(name) is a whole number from \(range.lowerBound) to \(range.upperBound).") }
        return Int(n)
    }

    /// One name, names joined with +, or a list of names.
    private static func keys(_ json: JSON?) throws -> [String] {
        let names = json?.array?.compactMap(\.string) ?? json?.string.map { [$0] } ?? []
        guard !names.isEmpty, names.count <= 8 else { throw Mistake(text: "the key is missing.") }
        var codes: [String] = []
        for code in try names.flatMap(KeyNames.codes) where !codes.contains(code) { codes.append(code) }
        return codes
    }
}
