import Foundation
import Synchronization
import Testing
@testable import KVMCore

struct DelayPatchTests {
    @Test func seesAPointerButNotShimmer() {
        let plain = DelayProbe.Patch(luma: Array(repeating: 90, count: 896))
        let shimmer = DelayProbe.Patch(luma: (0..<896).map { $0.isMultiple(of: 2) ? 84 : 96 })
        let pointer = DelayProbe.Patch(luma: (0..<896).map { $0 < 60 ? 235 : 90 })
        #expect(!shimmer.differs(from: plain))
        #expect(pointer.differs(from: plain))
        #expect(!plain.differs(from: plain))
    }
}

/// Tests that move the stand-in's one pointer, so they take turns.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KVM_LAG_MOCK"] != nil))
struct SharedPointerTests {}

extension SharedPointerTests {
/// Against `mock_kvm.py --lag 50 --busy`: the pointer shows up 50 ms late, and one of the five spots never sits still.
struct DelayMockTests {
    @Test func measuresAKnownDelay() async throws {
        let address = try #require(KVMAddress(ProcessInfo.processInfo.environment["KVM_LAG_MOCK"] ?? ""))
        var pin: String?
        do {
            try await DeviceAPI(address: address, pin: nil).login(user: "admin", password: "mock")
        } catch KVMError.untrusted(let fp) { pin = fp }
        let api = DeviceAPI(address: address, pin: pin)
        try await api.login(user: "admin", password: "mock")

        let control = ControlChannel(api: api)
        let probe = DelayProbe(control: control)
        let seen = FrameCount()
        let decoder = VideoDecoder(onFrame: { frame in
            seen.add()
            probe.offer(frame)
        }, onNeedKeyframe: {})
        let media = MediaChannel(api: api, onFrame: { decoder.decode($0, isKey: $1, receivedAt: $2) })
        control.start()
        media.start()
        defer { media.stop(); control.stop() }
        for _ in 0..<100 where seen.value < 30 { try await Task.sleep(for: .milliseconds(50)) }

        let report = await probe.run(trials: 15)
        #expect(report.discarded == 3)
        #expect(report.samples.count >= 10)
        // 50 ms, plus up to a frame of waiting and a little for encoding.
        #expect(try #require(report.samples.min()) >= 50)
        #expect((50...85).contains(try #require(report.percentile(0.5))))
    }
}
}

private final class FrameCount: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func add() { count.withLock { $0 += 1 } }
}
