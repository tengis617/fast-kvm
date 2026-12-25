import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import KVMCore

/// End to end against `Tools/mock_kvm.py`. Run through `make test`, which sets KVM_MOCK.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["KVM_MOCK"] != nil))
struct MockTests {
    let address = KVMAddress(ProcessInfo.processInfo.environment["KVM_MOCK"] ?? "localhost:8443")!

    func fingerprint() async throws -> String {
        do {
            try await DeviceAPI(address: address, pin: nil).login(user: "admin", password: "mock")
        } catch KVMError.untrusted(let fp) { return fp }
        Issue.record("an unknown certificate was accepted")
        return ""
    }

    func signedIn() async throws -> DeviceAPI {
        let api = DeviceAPI(address: address, pin: try await fingerprint())
        try await api.login(user: "admin", password: "mock")
        return api
    }

    func mock(_ method: String, _ path: String, pin: String) async throws -> Data {
        let api = DeviceAPI(address: address, pin: pin)
        let session = URLSession(configuration: .ephemeral, delegate: api, delegateQueue: nil)
        var request = URLRequest(url: address.url("https", path))
        request.httpMethod = method
        return try await session.data(for: request).0
    }

    func eventually(_ what: Comment, _ check: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record(what)
    }

    @Test func rejectsWrongPinAndPassword() async throws {
        await #expect(throws: KVMError.self) {
            try await DeviceAPI(address: address, pin: "00").login(user: "admin", password: "mock")
        }
        let api = DeviceAPI(address: address, pin: try await fingerprint())
        await #expect(throws: KVMError.badCredentials) { try await api.login(user: "admin", password: "no") }
    }

    @Test func socketRefusesWrongPin() async throws {
        let api = DeviceAPI(address: address, pin: "00")
        let opened = Mutex(false)
        let control = ControlChannel(api: api, onConnection: { up in if up { opened.withLock { $0 = true } } })
        control.start()
        try await Task.sleep(for: .milliseconds(700))
        control.stop()
        #expect(!opened.withLock { $0 })
    }

    @Test func streamsAndRecoversAfterDrop() async throws {
        let api = try await signedIn()
        let decoded = Mutex(0)
        let width = Mutex(0)
        let decoder = VideoDecoder(onFrame: { frame in
            width.withLock { $0 = CVPixelBufferGetWidth(frame.pixelBuffer) }
            decoded.withLock { $0 += 1 }
        }, onNeedKeyframe: {})
        let media = MediaChannel(api: api, onFrame: { decoder.decode($0, isKey: $1, receivedAt: $2) })
        media.start()
        try await eventually("no video") { decoded.withLock { $0 } > 30 }
        #expect(width.withLock { $0 } == 1920)

        _ = try await mock("POST", "/mock/drop", pin: api.pin!)
        try await Task.sleep(for: .milliseconds(100))
        decoded.withLock { $0 = 0 }
        try await eventually("no video after reconnect") { decoded.withLock { $0 } > 30 }
        media.stop()
    }

    @Test func inputArrivesInOrder() async throws {
        let api = try await signedIn()
        let up = Mutex(false)
        let control = ControlChannel(api: api, onConnection: { v in up.withLock { $0 = v } })
        control.start()
        try await eventually("not connected") { up.withLock { $0 } }
        control.move(x: 0, y: 0)
        control.move(x: 0.5, y: 0.5)
        control.move(x: 1, y: 1)
        control.button(.left, down: true)
        control.button(.left, down: false)
        control.key("KeyA", down: true)
        control.stop()  // must release KeyA
        let expected: [InputMessage] = [
            .absolute(0, 0), .absolute(1, 1), .button(.left, down: true), .button(.left, down: false),
            .key("KeyA", down: true), .key("KeyA", down: false),
        ]
        let hex = expected.map { $0.encoded.map { String(format: "%02x", $0) }.joined() }
        try await eventually("input missing or out of order") {
            let got = try JSONDecoder().decode([String].self, from: await mock("GET", "/mock/inputs", pin: api.pin!))
            return Array(got.suffix(hex.count)) == hex
        }
    }
}
