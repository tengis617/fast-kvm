import Foundation
import Testing
@testable import KVMCore

@Suite struct AnnexBTests {
    func nals(_ bytes: [UInt8]) -> [[UInt8]] {
        var ranges: [Range<Int>] = []
        bytes.withUnsafeBytes { AnnexB.scan($0, into: &ranges) }
        return ranges.map { Array(bytes[$0]) }
    }

    @Test func splitsMixedStartCodes() {
        #expect(nals([0, 0, 0, 1, 0x67, 9, 0, 0, 1, 0x68, 8, 0, 0, 0, 1, 0x65, 1, 0, 2]) ==
            [[0x67, 9], [0x68, 8], [0x65, 1, 0, 2]])
    }

    @Test func toleratesJunk() {
        #expect(nals([]) == [])
        #expect(nals([0, 0, 1]) == [])
        #expect(nals([0, 0, 0, 0, 0, 1, 0x41]) == [[0x41]])
        #expect(nals([5, 6, 7, 8]) == [])
        #expect(nals([1, 1, 0, 0, 1, 0x41, 1, 1, 0, 1]) == [[0x41, 1, 1, 0, 1]])
    }

    @Test func detectsCodec() {
        #expect(AnnexB.detectCodec(0x67, 0x42) == .h264)
        #expect(AnnexB.detectCodec(0x40, 0x01) == .hevc)
        #expect(AnnexB.detectCodec(0x65, 0x88) == nil)
    }
}

@Suite struct InputTests {
    // Expected bytes follow the struct.unpack calls in kvmd's hid.py.
    @Test func encodings() {
        #expect(InputMessage.key("KeyA", down: true).encoded == Data([1, 1]) + Data("KeyA".utf8))
        #expect(InputMessage.button(.left, down: false).encoded == Data([2, 0]) + Data("left".utf8))
        #expect(InputMessage.move(x: -32768, y: 32767).encoded == Data([3, 0x80, 0, 0x7F, 0xFF]))
        #expect(InputMessage.wheel(x: 0, y: -5).encoded == Data([5, 0, 0, 0xFB]))
    }

    @Test func absoluteCoversTheWholeRange() {
        #expect(InputMessage.absolute(0, 1) == .move(x: -32768, y: 32767))
        #expect(InputMessage.absolute(-3, 9) == .move(x: -32768, y: 32767))
    }

    @Test func relativeSplitsLargeMoves() {
        #expect(InputMessage.relative(dx: 300, dy: -1) == .relative([(127, -1), (127, 0), (46, 0)]))
        #expect(InputMessage.relative(dx: 0, dy: 0) == nil)
    }

    @Test func pacerSendsFirstThenMerges() {
        var p = MousePacer(interval: 8)
        let (a, b, c) = (InputMessage.move(x: 1, y: 1), InputMessage.move(x: 2, y: 2), InputMessage.move(x: 3, y: 3))
        #expect(p.move(a, now: 100) == .send(a))
        #expect(p.move(b, now: 102) == .wait(6))
        #expect(p.move(c, now: 104) == .merged)
        #expect(p.timerFired(now: 108) == c)
        #expect(p.move(a, now: 116) == .send(a))
    }

    @Test func pacerAddsUpRelativeMotion() {
        var p = MousePacer(interval: 8)
        _ = p.relative(dx: 1, dy: 1, now: 100)
        #expect(p.relative(dx: 2, dy: 0, now: 101) == .wait(7))
        #expect(p.relative(dx: 3, dy: -4, now: 102) == .merged)
        #expect(p.timerFired(now: 108) == .relative([(5, -4)]))
    }

    @Test func clickFlushesPendingMove() {
        var p = MousePacer(interval: 8)
        let (a, b) = (InputMessage.move(x: 1, y: 1), InputMessage.move(x: 2, y: 2))
        _ = p.move(a, now: 100)
        _ = p.move(b, now: 101)
        #expect(p.flush(now: 102) == b)
        #expect(p.timerFired(now: 108) == nil)
    }

    @Test func keysDropRepeatsAndRelease() {
        var k = KeyTracker()
        #expect(k.set("ShiftLeft", down: true) != nil)
        #expect(k.set("KeyA", down: true) != nil)
        #expect(k.set("KeyA", down: true) == nil)
        #expect(k.set("KeyB", down: false) == nil)
        #expect(k.releaseAll() == [.key("KeyA", down: false), .key("ShiftLeft", down: false)])
        #expect(k.releaseAll() == [])
    }
}

@Suite struct MiscTests {
    @Test func addresses() {
        #expect(KVMAddress(" glkvm.local ")?.description == "glkvm.local")
        #expect(KVMAddress("https://10.0.0.2:8443/#/x")?.description == "10.0.0.2:8443")
        #expect(KVMAddress("http://kvm") == nil)
        #expect(KVMAddress("") == nil)
    }

    @Test func formEscapesPasswords() {
        #expect(DeviceAPI.encode(["passwd": "a+b&c=ü %"]) == "passwd=a%2Bb%26c%3D%C3%BC%20%25")
    }

    @Test func partialStateKeepsOldValues() {
        var s = DeviceState()
        s.merge(event: "hid", ["mouse": ["absolute": false]])
        s.merge(event: "hid", ["keyboard": ["leds": ["caps": true]]])
        #expect(!s.absoluteMouse && s.capsLock)
    }

    @Test func mailboxKeepsOnlyTheNewest() {
        let m = Mailbox<Int>()
        #expect(m.put(1))
        #expect(!m.put(2))
        #expect(m.take() == 2)
        #expect(m.take() == nil)
    }
}

struct LoginRetryTests {
    @Test func waitsOutTheLocalNetworkCheck() async throws {
        var tries = 0
        let result = try await DeviceAPI.retryingWhileBlocked {
            tries += 1
            if tries < 3 { throw KVMError.networkBlocked }
            return tries
        }
        #expect(result == 3)
    }

    @Test func givesUpWhenBlockedForGoodAndNeverRepeatsOtherErrors() async {
        await #expect(throws: KVMError.networkBlocked) {
            try await DeviceAPI.retryingWhileBlocked(for: .milliseconds(300)) { throw KVMError.networkBlocked }
        }
        var tries = 0
        await #expect(throws: KVMError.badCredentials) {
            try await DeviceAPI.retryingWhileBlocked { tries += 1; throw KVMError.badCredentials }
        }
        #expect(tries == 1)
    }
}
