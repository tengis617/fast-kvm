import Foundation

public enum MouseButton: String, Sendable {
    case left, right, middle, up, down
}

/// kvmd's binary input frames: one opcode byte, then a big-endian payload.
public enum InputMessage: Equatable, Sendable {
    case ping
    case key(String, down: Bool)
    case button(MouseButton, down: Bool)
    case move(x: Int16, y: Int16)
    case relative([(Int8, Int8)])
    case wheel(x: Int8, y: Int8)

    public static func == (a: Self, b: Self) -> Bool { a.encoded == b.encoded }

    public var encoded: Data {
        switch self {
        case .ping:
            return Data([0])
        case .key(let code, let down):
            return Data([1, down ? 1 : 0]) + Data(code.utf8)
        case .button(let button, let down):
            return Data([2, down ? 1 : 0]) + Data(button.rawValue.utf8)
        case .move(let x, let y):
            let (ux, uy) = (UInt16(bitPattern: x), UInt16(bitPattern: y))
            return Data([3, UInt8(ux >> 8), UInt8(ux & 0xFF), UInt8(uy >> 8), UInt8(uy & 0xFF)])
        case .relative(let deltas):
            var data = Data([4, 1])
            for (x, y) in deltas { data.append(contentsOf: [UInt8(bitPattern: x), UInt8(bitPattern: y)]) }
            return data
        case .wheel(let x, let y):
            return Data([5, 0, UInt8(bitPattern: x), UInt8(bitPattern: y)])
        }
    }

    /// Maps a 0...1 position in the picture to the HID absolute range.
    public static func absolute(_ x: Double, _ y: Double) -> InputMessage {
        func scale(_ v: Double) -> Int16 { Int16(-32768 + (min(max(v, 0), 1) * 65535).rounded(.down)) }
        return .move(x: scale(x), y: scale(y))
    }

    /// Splits a large movement into the signed-byte steps HID allows (kvmd accepts -127...127).
    public static func relative(dx: Int, dy: Int) -> InputMessage? {
        var (x, y) = (dx, dy)
        var deltas: [(Int8, Int8)] = []
        while x != 0 || y != 0 {
            let (sx, sy) = (min(max(x, -127), 127), min(max(y, -127), 127))
            deltas.append((Int8(sx), Int8(sy)))
            x -= sx
            y -= sy
        }
        return deltas.isEmpty ? nil : .relative(deltas)
    }
}

/// Sends the first movement at once and merges the rest to the USB polling rate. The KVM queues
/// every report it gets, so a 1000 Hz mouse would otherwise leave the remote cursor trailing.
public struct MousePacer: Sendable {
    public enum Decision: Equatable, Sendable {
        case send(InputMessage)
        case wait(UInt64)
        case merged
    }

    private enum Pending { case absolute(InputMessage), relative(Int, Int) }

    private let interval: UInt64
    private var lastSent: UInt64 = 0
    private var pending: Pending?
    private var timerArmed = false

    public init(interval: UInt64 = 8_000_000) { self.interval = interval }

    public mutating func move(_ message: InputMessage, now: UInt64) -> Decision {
        pending = .absolute(message)
        return decide(now)
    }

    public mutating func relative(dx: Int, dy: Int, now: UInt64) -> Decision {
        if case .relative(let x, let y) = pending {
            pending = .relative(x + dx, y + dy)
        } else {
            pending = .relative(dx, dy)
        }
        return decide(now)
    }

    public mutating func timerFired(now: UInt64) -> InputMessage? {
        timerArmed = false
        return flush(now: now)
    }

    /// Takes whatever is waiting. Call before a click so it lands where the pointer is.
    public mutating func flush(now: UInt64) -> InputMessage? {
        defer { pending = nil }
        let message: InputMessage? = switch pending {
        case .absolute(let m): m
        case .relative(let x, let y): .relative(dx: x, dy: y)
        case nil: nil
        }
        if message != nil { lastSent = now }
        return message
    }

    private mutating func decide(_ now: UInt64) -> Decision {
        if timerArmed { return .merged }
        if now >= lastSent + interval {
            return flush(now: now).map(Decision.send) ?? .merged
        }
        timerArmed = true
        return .wait(lastSent + interval - now)
    }
}
