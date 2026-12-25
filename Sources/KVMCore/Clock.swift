import Dispatch
import Synchronization

public enum Clock {
    /// Monotonic nanoseconds, on the same base as `CACurrentMediaTime()`.
    @inline(__always)
    public static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
}

/// One-slot handoff between decoder and renderer. A newer value replaces an unshown one, so a slow
/// display drops frames and never builds up delay.
public final class Mailbox<Value: Sendable>: Sendable {
    private let slot = Mutex<Value?>(nil)

    public init() {}

    /// Returns true when the slot was empty, which means the consumer needs waking.
    public func put(_ value: Value) -> Bool {
        slot.withLock { current in
            let wasEmpty = current == nil
            current = value
            return wasEmpty
        }
    }

    public func take() -> Value? {
        slot.withLock { current in
            defer { current = nil }
            return current
        }
    }
}

/// Rolling samples with percentiles, in milliseconds.
public struct SampleWindow: Sendable {
    private var values: [Double] = []
    private var next = 0
    private let capacity: Int

    public init(capacity: Int = 240) { self.capacity = capacity }

    public mutating func add(_ ms: Double) {
        if values.count < capacity {
            values.append(ms)
        } else {
            values[next] = ms
            next = (next + 1) % capacity
        }
    }

    public var count: Int { values.count }

    public func percentile(_ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
    }
}
