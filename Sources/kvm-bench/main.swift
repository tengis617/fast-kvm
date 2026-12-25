import CoreVideo
import Foundation
import KVMCore
import Synchronization

// Measures the receive and decode path without a window.
// Usage: KVM_PASSWORD=… kvm-bench <host> [--pin <sha256>] [--seconds 10] [--user admin]
// With --delay it instead moves the remote pointer and times how long the picture takes to show it.

func option(_ name: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: name), i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

struct Totals {
    var frames = 0, bytes = 0, decoded = 0
    var decode = SampleWindow(capacity: 100_000)
    var transit = SampleWindow(capacity: 100_000)
    var rtt = SampleWindow(capacity: 1_000)
    var width = 0, height = 0
}

/// `Tools/mock_kvm.py` stamps each frame with its send time in an SEI message.
func sentTime(_ frame: UnsafeRawBufferPointer) -> UInt64? {
    let marker = Array("MOCKKVMTIMESTAMP".utf8)
    guard let r = frame.prefix(256).firstRange(of: marker), frame.count >= r.upperBound + 16 else { return nil }
    return UInt64(String(decoding: frame[r.upperBound..<r.upperBound + 16], as: UTF8.self), radix: 16)
}

guard CommandLine.arguments.count > 1, let address = KVMAddress(CommandLine.arguments[1]) else {
    fail("usage: KVM_PASSWORD=… kvm-bench <host> [--pin <sha256>] [--seconds 10 | --delay [--trials 30]] [--user admin]")
}
guard let password = ProcessInfo.processInfo.environment["KVM_PASSWORD"] else { fail("Set KVM_PASSWORD.") }

let api = DeviceAPI(address: address, pin: option("--pin"))
do {
    try await api.login(user: option("--user") ?? "admin", password: password)
} catch KVMError.untrusted(let fp), KVMError.certificateChanged(let fp) {
    fail("Unverified certificate. If this is your KVM, run again with:\n  --pin \(fp)")
} catch {
    fail(error.localizedDescription)
}

let totals = Mutex(Totals())
let keyRequest = Mutex<(@Sendable () -> Void)?>(nil)
let control = ControlChannel(api: api, onRoundTrip: { ms in totals.withLock { $0.rtt.add(ms) } })
let probe = DelayProbe(control: control)
let decoder = VideoDecoder(onFrame: { frame in
    probe.offer(frame)
    totals.withLock {
        $0.decoded += 1
        $0.decode.add(Double(frame.decodedAt - frame.receivedAt) / 1e6)
        $0.width = CVPixelBufferGetWidth(frame.pixelBuffer)
        $0.height = CVPixelBufferGetHeight(frame.pixelBuffer)
    }
}, onNeedKeyframe: { keyRequest.withLock { $0 }?() })

let media = MediaChannel(api: api, onFrame: { bytes, isKey, at in
    let wall = UInt64(Date.now.timeIntervalSince1970 * 1e9)
    totals.withLock {
        $0.frames += 1
        $0.bytes += bytes.count
        if let sent = sentTime(bytes), wall > sent { $0.transit.add(Double(wall - sent) / 1e6) }
    }
    decoder.decode(bytes, isKey: isKey, receivedAt: at)
})
keyRequest.withLock { $0 = { media.requestKeyframe() } }
control.start()
media.start()

if CommandLine.arguments.contains("--delay") {
    try await Task.sleep(for: .seconds(2))
    if totals.withLock({ $0.decoded }) == 0 { fail("No video. Is the KVM in Direct mode?") }
    let report = await probe.run(trials: Int(option("--trials") ?? "") ?? 30)
    media.stop()
    control.stop()
    try await Task.sleep(for: .milliseconds(100))
    await api.logout()
    print("measured \(report.samples.count), missed \(report.missed), discarded \(report.discarded)")
    guard let p50 = report.percentile(0.5), let p95 = report.percentile(0.95), let low = report.samples.min() else { exit(2) }
    print(String(format: "input -> picture received   min %.1f   p50 %.1f   p95 %.1f ms", low, p50, p95))
    if let rtt = totals.withLock({ $0.rtt.percentile(0.5) }) {
        print(String(format: "of which network round trip   p50 %.1f ms", rtt))
    }
    exit(0)
}

let seconds = Double(option("--seconds") ?? "") ?? 10
try await Task.sleep(for: .seconds(seconds))
media.stop()
control.stop()
try await Task.sleep(for: .milliseconds(100))
await api.logout()

let t = totals.withLock { $0 }
func row(_ name: String, _ w: SampleWindow) {
    guard let p50 = w.percentile(0.5), let p99 = w.percentile(0.99) else { return }
    print(name.padding(toLength: 22, withPad: " ", startingAt: 0)
        + String(format: "p50 %6.2f ms   p99 %6.2f ms   n=%d", p50, p99, w.count))
}
print("\(decoder.codec?.rawValue ?? "no video")  \(t.width)x\(t.height)  "
    + String(format: "%.1f fps  %.1f Mbit/s", Double(t.frames) / seconds, Double(t.bytes) * 8 / seconds / 1e6))
print("received \(t.frames), decoded \(t.decoded)")
row("send -> receive (mock)", t.transit)
row("receive -> decoded", t.decode)
row("input round trip", t.rtt)
if t.decoded == 0 { exit(2) }
