import CoreVideo
import Foundation
import Synchronization

/// Times input to picture on a real KVM: moves the remote pointer and waits for the frame that shows it.
/// Nothing is typed or clicked.
public final class DelayProbe: Sendable {
    public struct Report: Sendable, Equatable {
        /// Milliseconds from sending the move to receiving the last byte of the frame that shows it.
        public var samples: [Double] = []
        /// The pointer never appeared within a second.
        public var missed = 0
        /// The picture there was already moving, or the change was not the pointer.
        public var discarded = 0

        public func percentile(_ p: Double) -> Double? {
            var window = SampleWindow(capacity: max(1, samples.count))
            samples.forEach { window.add($0) }
            return window.percentile(p)
        }
    }

    private struct Watch {
        let id: Int
        let spot: Spot
        let baseline: Patch
        let after: UInt64
        let wantChange: Bool
        let done: CheckedContinuation<UInt64?, Never>
    }

    private struct State {
        var latest: DecodedFrame?
        var watch: Watch?
        var nextID = 0
        var active = false
    }

    private let state = Mutex(State())
    private let control: ControlChannel

    public init(control: ControlChannel) { self.control = control }

    /// Feed every decoded frame. Does almost nothing unless a test is running.
    public func offer(_ frame: DecodedFrame) {
        let hit: Watch? = state.withLock { s in
            guard s.active else { return nil }
            s.latest = frame
            guard let w = s.watch, frame.receivedAt > w.after, let now = Patch(frame.pixelBuffer, w.spot),
                  now.differs(from: w.baseline) == w.wantChange else { return nil }
            s.watch = nil
            return w
        }
        hit?.done.resume(returning: frame.receivedAt)
    }

    /// Takes roughly 0.6 s per trial. Keep hands off the mouse meanwhile.
    public func run(trials: Int = 30, progress: @Sendable (Int) -> Void = { _ in }) async -> Report {
        state.withLock { $0.active = true }
        defer { state.withLock { $0 = State(nextID: $0.nextID) } }
        var report = Report()
        let rest = Spot.rest
        control.move(x: rest.x, y: rest.y)
        try? await Task.sleep(for: .milliseconds(600))

        for trial in 0..<trials {
            if Task.isCancelled { break }
            progress(trial)
            let target = Spot.targets[trial % Spot.targets.count]
            guard let baseline = patch(target) else {
                report.missed += 1
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            // Every frame must hold still first, or motion there could pass for the pointer. The random length
            // keeps trials from locking step with the video's frame timing.
            let quiet = Int.random(in: 150...210)
            guard await wait(target, baseline, after: Clock.now(), change: true, limit: quiet) == nil else {
                report.discarded += 1
                continue
            }

            let sent = Clock.now()
            control.move(x: target.x, y: target.y)
            let seen = await wait(target, baseline, after: sent, change: true)

            // Move away again: if the spot doesn't go back to how it was, something else changed it.
            let left = Clock.now()
            control.move(x: rest.x, y: rest.y)
            if let seen {
                if await wait(target, baseline, after: left, change: false) != nil {
                    report.samples.append(Double(seen - sent) / 1e6)
                } else {
                    report.discarded += 1
                }
            } else {
                report.missed += 1
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return report
    }

    private func patch(_ spot: Spot) -> Patch? {
        state.withLock { $0.latest }.flatMap { Patch($0.pixelBuffer, spot) }
    }

    private func wait(_ spot: Spot, _ baseline: Patch, after: UInt64, change: Bool, limit: Int = 1000) async -> UInt64? {
        await withCheckedContinuation { done in
            let id = state.withLock { s in
                s.nextID += 1
                s.watch = Watch(
                    id: s.nextID, spot: spot, baseline: baseline, after: after, wantChange: change, done: done)
                return s.nextID
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(limit)) { [self] in
                let expired: Watch? = state.withLock { s in
                    guard s.watch?.id == id else { return nil }
                    defer { s.watch = nil }
                    return s.watch
                }
                expired?.done.resume(returning: nil)
            }
        }
    }

    /// Pointer positions, 0...1, away from menu bars, docks and corners.
    struct Spot: Sendable {
        let x: Double, y: Double
        static let rest = Spot(x: 0.5, y: 0.5)
        static let targets = [
            Spot(x: 0.35, y: 0.40), Spot(x: 0.65, y: 0.60), Spot(x: 0.50, y: 0.25),
            Spot(x: 0.30, y: 0.65), Spot(x: 0.70, y: 0.35),
        ]
    }

    /// Brightness of the few pixels a pointer covers.
    struct Patch: Sendable {
        let luma: [UInt8]

        init(luma: [UInt8]) { self.luma = luma }

        init?(_ buffer: CVPixelBuffer, _ spot: Spot) {
            guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
            let (w, h) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let unit = max(1, Double(h) / 1080)
            let (x, y) = (spot.x * Double(w), spot.y * Double(h))
            let xs = max(0, Int(x - 4 * unit))..<min(w, Int(x + 24 * unit))
            let ys = max(0, Int(y - 4 * unit))..<min(h, Int(y + 28 * unit))
            guard !xs.isEmpty, !ys.isEmpty else { return nil }
            var out: [UInt8] = []
            out.reserveCapacity(xs.count * ys.count)
            for line in ys {
                out.append(contentsOf: UnsafeRawBufferPointer(start: base + line * row + xs.lowerBound, count: xs.count))
            }
            luma = out
        }

        /// Ignores compression shimmer: needs a clear change in at least 2% of the pixels.
        func differs(from other: Patch) -> Bool {
            guard luma.count == other.luma.count else { return true }
            var changed = 0
            for i in luma.indices where abs(Int(luma[i]) - Int(other.luma[i])) > 28 { changed += 1 }
            return changed * 50 >= luma.count
        }
    }
}
