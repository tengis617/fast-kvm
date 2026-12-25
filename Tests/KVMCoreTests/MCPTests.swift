import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import KVMCore

struct MCPServerTests {
    let server = MCPServer(version: "1") { name, arguments in
        ["content": [["type": "text", "text": .string(name)]], "isError": false, "echo": arguments]
    }

    func ask(_ json: String) async -> JSON? { await server.answer(JSON(line: Data(json.utf8))!) }

    @Test func opensWithOlderClients() async {
        let known = await ask(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        #expect(known?["result"]?["protocolVersion"] == "2025-06-18")
        #expect(known?["result"]?["resultType"] == nil)
        let unknown = await ask(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        #expect(unknown?["result"]?["protocolVersion"] == "2025-11-25")
        #expect(await ask(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#) == nil)
    }

    @Test func answersNewClientsWithoutAHandshake() async {
        let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}"#
        let found = await ask(#"{"jsonrpc":"2.0","id":"a","method":"server/discover","params":{\#(meta)}}"#)
        #expect(found?["id"] == "a")
        #expect(found?["result"]?["supportedVersions"] == ["2026-07-28"])
        #expect(found?["result"]?["resultType"] == "complete")
        let called = await ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"act","arguments":{"keys":"a"},\#(meta)}}"#)
        #expect(called?["result"]?["resultType"] == "complete")
        #expect(called?["result"]?["echo"]?["keys"] == "a")
    }

    @Test func refusesWhatItDoesNotKnow() async {
        let version = await ask(#"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2030-01-01"}}}"#)
        #expect(version?["error"]?["code"] == -32022)
        #expect(version?["error"]?["data"]?["supported"] == ["2026-07-28"])
        #expect(await ask(#"{"id":1,"method":"nope"}"#)?["error"]?["code"] == -32601)
        #expect(await ask(#"{"id":1,"method":"tools/call","params":{"name":"nope"}}"#)?["error"]?["code"] == -32602)
    }

    @Test func messagesStayOnOneLine() {
        #expect(JSON.string("a\nb").line == Data(#""a\nb""#.utf8))
        #expect(JSON.object(["id": 7]).line == Data(#"{"id":7}"#.utf8))
    }

    @Test func readsKeyNames() throws {
        #expect(try KeyNames.codes("ctrl+alt+Delete") == ["ControlLeft", "AltLeft", "Delete"])
        #expect(try KeyNames.codes("super+5") == ["MetaLeft", "Digit5"])
        #expect(try KeyNames.codes("F11") == ["F11"])
        #expect(throws: KeyNames.Unknown.self) { try KeyNames.codes("ctrl+") }
        #expect(throws: KeyNames.Unknown.self) { try KeyNames.codes("f13") }
    }

    @Test func socketAnswersAndNoticesHangingUp() async throws {
        let path = "/tmp/fast-kvm-test-\(UUID().uuidString.prefix(8))/s"
        #expect(await LocalSocket.ask(["n": 1], at: path) == nil)
        let cancelled = Mutex(false)
        let socket = try LocalSocket(path: path) { request in
            if request["slow"] == true {
                do { try await Task.sleep(for: .seconds(10)) } catch { cancelled.withLock { $0 = true } }
            }
            return ["got": request, "big": .string(String(repeating: "x", count: 3_000_000))]
        }
        defer {
            socket.stop()
            rmdir((path as NSString).deletingLastPathComponent)
        }
        var answer: JSON?
        for _ in 0..<50 where answer == nil {
            answer = await LocalSocket.ask(["n": 1], at: path)
            if answer == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(answer?["got"]?["n"] == 1)
        #expect(answer?["big"]?.string?.count == 3_000_000)
        var info = stat()
        #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)

        let slow = Task { await LocalSocket.ask(["slow": true], at: path) }
        try await Task.sleep(for: .milliseconds(200))
        slow.cancel()
        #expect(await slow.value == nil)
        for _ in 0..<50 where !cancelled.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(cancelled.withLock { $0 })
    }
}

extension SharedPointerTests {
/// Every tool against the stand-in KVM, checked by what reaches it and what the picture shows.
@Suite(.serialized)
struct RemoteToolsTests {
    final class Rig: Sendable {
        let api: DeviceAPI
        let control: ControlChannel
        let media: MediaChannel
        let latest: Latest
        let tools = RemoteTools()

        final class Latest: Sendable {
            let frame = Mutex<DecodedFrame?>(nil)
        }

        init() async throws {
            let address = try #require(KVMAddress(ProcessInfo.processInfo.environment["KVM_LAG_MOCK"] ?? ""))
            var pin: String?
            do {
                try await DeviceAPI(address: address, pin: nil).login(user: "admin", password: "mock")
            } catch KVMError.untrusted(let fp) { pin = fp }
            api = DeviceAPI(address: address, pin: pin)
            try await api.login(user: "admin", password: "mock")
            control = ControlChannel(api: api)
            let latest = Latest()
            let decoder = VideoDecoder(onFrame: { f in latest.frame.withLock { $0 = f } }, onNeedKeyframe: {})
            media = MediaChannel(api: api, onFrame: { decoder.decode($0, isKey: $1, receivedAt: $2) })
            self.latest = latest
            control.start()
            media.start()
            for _ in 0..<100 where latest.frame.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(50)) }
        }

        func remote(_ state: DeviceState = DeviceState(), showing: CVPixelBuffer? = nil) -> RemoteTools.Remote {
            // The stand-in's own picture always moves a little, so some tests show a made-up one instead.
            let made = showing.map { DecodedFrame(pixelBuffer: $0, receivedAt: 0, decodedAt: 0) }
            return .init(
                host: "mock", state: state, control: control,
                frame: { [latest] in made ?? latest.frame.withLock { $0 } }, type: { [api] in try await api.type($0) })
        }

        func look(_ remote: RemoteTools.Remote? = nil) async -> String {
            stateID(await tools.run("screenshot", [:], on: remote ?? self.remote()))
        }

        func act(_ actions: JSON, state: String? = nil, _ more: [String: JSON] = [:], on remote: RemoteTools.Remote? = nil) async -> JSON {
            let remote = remote ?? self.remote()
            let id = if let state { state } else { await look(remote) }
            return await tools.run("act", .object(more.merging(["state_id": .string(id), "actions": actions]) { $1 }), on: remote)
        }

        func stateID(_ answer: JSON) -> String {
            let notes = answer["content"]?.array?.compactMap { $0["text"]?.string } ?? []
            let note = notes.last { $0.hasPrefix("state_id ") } ?? ""
            return String(note.dropFirst("state_id ".count).prefix { $0 != "," })
        }

        func inputs() async throws -> [String] {
            let session = URLSession(configuration: .ephemeral, delegate: api, delegateQueue: nil)
            let (data, _) = try await session.data(from: api.address.url("https", "/mock/inputs"))
            return try JSONDecoder().decode([String].self, from: data)
        }

        /// What the KVM received during `work`, decoded into words. Pointer moves are left out.
        func received(_ work: () async -> Void) async throws -> [String] {
            let before = try await inputs().count
            await work()
            try await Task.sleep(for: .milliseconds(150))
            return try await inputs().dropFirst(before).compactMap { entry in
                if entry.hasPrefix("print ") || entry.hasPrefix("params") { return entry }
                let bytes = stride(from: 0, to: entry.count, by: 2).map { i in
                    UInt8(entry.dropFirst(i).prefix(2), radix: 16)!
                }
                let rest = String(decoding: bytes.dropFirst(2), as: UTF8.self)
                switch bytes[0] {
                case 1, 2: return (bytes[1] == 1 ? "+" : "-") + rest
                case 5: return "wheel \(Int8(bitPattern: bytes[2])) \(Int8(bitPattern: bytes[3]))"
                default: return nil
                }
            }
        }

        deinit { media.stop(); control.stop() }
    }

    func picture(_ answer: JSON) throws -> CGImage {
        let content = try #require(answer["content"]?.array?.first { $0["type"] == "image" })
        let data = try #require(Data(base64Encoded: content["data"]?.string ?? ""))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// Brightest pixel near a point: about 235 on the stand-in's white pointer, under 160 on its desktop.
    func brightest(_ image: CGImage, near x: Int, _ y: Int) -> UInt8 {
        var pixels = [UInt8](repeating: 0, count: 24 * 24)
        let cut = image.cropping(to: CGRect(x: x - 4, y: y - 4, width: 24, height: 24))!
        let context = CGContext(
            data: &pixels, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 24,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        context.draw(cut, in: CGRect(x: 0, y: 0, width: 24, height: 24))
        return pixels.max()!
    }

    /// A plain gray 1280x720 picture with optional white boxes.
    func drawing(_ boxes: CGRect...) -> CVPixelBuffer { drawing(boxes) }

    func drawing(_ boxes: [CGRect]) -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &made)
        let buffer = made!
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        memset(y, 90, row * 720)
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * 360)
        for box in boxes {
            for line in Int(box.minY)..<Int(box.maxY) { memset(y + line * row + Int(box.minX), 235, Int(box.width)) }
        }
        return buffer
    }

    func note(_ answer: JSON) -> String {
        answer["content"]?.array?.compactMap { $0["text"]?.string }.joined(separator: " ") ?? ""
    }

    @Test func pointsWhereTheModelLooks() async throws {
        let rig = try await Rig()
        for (x, y) in [(200, 150), (1000, 600)] {
            let answer = await rig.act([["action": "move_pointer", "x": .number(Double(x)), "y": .number(Double(y))]])
            #expect(answer["isError"] == false)
            let image = try picture(answer)
            #expect(image.width == 1280 && image.height == 720)
            #expect(brightest(image, near: x, y) > 200)
            #expect(brightest(image, near: 640, 100) < 170)
        }
        let close = try picture(await rig.tools.run("screenshot", ["region": [980, 580, 100, 50]], on: rig.remote()))
        #expect(close.width == 300 && close.height == 150)
    }

    @Test func runsABatchInOrder() async throws {
        let rig = try await Rig()
        let sent = try await rig.received {
            let answer = await rig.act([
                ["action": "click", "x": 10, "y": 10, "button": "right", "holding": ["ctrl"]],
                ["action": "click", "x": 9, "y": 9, "count": 2],
                ["action": "type_text", "text": "ls -la"],
                ["action": "key_press", "key": "enter", "presses": 2],
                ["action": "hotkey", "keys": ["ctrl", "c"]],
                ["action": "pause", "duration_ms": 20],
                ["action": "scroll", "x": 5, "y": 5, "direction": "down", "amount": 2],
                ["action": "drag", "x": 10, "y": 10, "to_x": 300, "to_y": 200],
                ["action": "mouse_down", "x": 5, "y": 5], ["action": "move_pointer", "x": 50, "y": 50], ["action": "mouse_up"],
                ["action": "hold_key", "key": "w", "duration_ms": 100],
            ])
            #expect(answer["isError"] == false)
            #expect(note(answer).hasPrefix("Sent 12 actions."))
        }
        #expect(sent == [
            "+ControlLeft", "+right", "-right", "-ControlLeft", "+left", "-left", "+left", "-left", "print ls -la",
            "+Enter", "-Enter", "+Enter", "-Enter", "+ControlLeft", "+KeyC", "-KeyC", "-ControlLeft",
            "wheel 0 -1", "wheel 0 -1", "+left", "-left", "+left", "-left", "+KeyW", "-KeyW",
        ])
    }

    @Test func aMistakeAnywhereSendsNothing() async throws {
        let rig = try await Rig()
        var relative = DeviceState()
        relative.absoluteMouse = false
        let state = relative
        let sent = try await rig.received {
            let good: JSON = ["action": "key_press", "key": "a"]
            for bad: JSON in [
                ["action": "click", "x": 5000, "y": 5], ["action": "click", "x": -1, "y": 5], ["action": "click"],
                ["action": "click", "x": 5, "y": 5, "button": "up"], ["action": "click", "x": 5, "y": 5, "count": 1e300],
                ["action": "click", "x": 5, "y": 5, "buton": "right"], ["action": "type_text", "text": "naïve"],
                ["action": "type_text", "text": "\u{1b}[A"], ["action": "hotkey", "keys": ["hyper", "b"]],
                ["action": "scroll", "x": 5, "y": 5], ["action": "mouse_up"],
                ["action": "explode"], "click",
            ] {
                let answer = await rig.act([good, bad])
                #expect(answer["isError"] == true && note(answer).contains("Action 2"), "\(bad)")
            }
            #expect(await rig.act([good, ["action": "mouse_down", "x": 5, "y": 5]])["isError"] == true)
            #expect(await rig.act([])["isError"] == true)
            #expect(await rig.act(.array(Array(repeating: good, count: 21)))["isError"] == true)
            #expect(await rig.act([good], state: "s0-1")["isError"] == true)
            #expect(await rig.act([["action": "click", "x": 5, "y": 5]], on: rig.remote(state))["isError"] == true)
        }
        #expect(sent.isEmpty)
    }

    @Test func refusesWhenTheTargetChanged() async throws {
        let rig = try await Rig()
        let click: JSON = [["action": "click", "x": 640, "y": 360]]
        let key: JSON = [["action": "key_press", "key": "enter"]]
        let old = await rig.look(rig.remote(showing: drawing()))
        let dialog = rig.remote(showing: drawing(CGRect(x: 560, y: 300, width: 200, height: 120)))
        let refused = try await rig.received {
            let answer = await rig.act(click, state: old, on: dialog)
            #expect(answer["isError"] == true)
            #expect(note(answer).contains("changed where action 1 points"))
            // It comes with the new picture, so the next try needs no extra call.
            _ = try? picture(answer)
            #expect(rig.stateID(answer) != old)
            let covered = rig.remote(showing: drawing(CGRect(x: 0, y: 0, width: 1280, height: 400)))
            #expect(await rig.act(key, state: old, on: covered)["isError"] == true)
        }
        #expect(refused.isEmpty)
        let allowed = try await rig.received {
            // A change elsewhere, a pointer-sized change at the target, and an explicit go-ahead are all fine.
            let elsewhere = rig.remote(showing: drawing(CGRect(x: 0, y: 0, width: 200, height: 200)))
            #expect(await rig.act(click, state: old, on: elsewhere)["isError"] == false)
            let pointer = rig.remote(showing: drawing(CGRect(x: 640, y: 360, width: 16, height: 24)))
            #expect(await rig.act(click, state: old, on: pointer)["isError"] == false)
            #expect(await rig.act(key, state: old, on: dialog)["isError"] == false)
            #expect(await rig.act(click, state: old, ["allow_changed": true], on: dialog)["isError"] == false)
        }
        #expect(allowed == ["+left", "-left", "+left", "-left", "+Enter", "-Enter", "+left", "-left"])
    }

    @Test func noticesReplacedTextButNotATextCursor() async throws {
        let rig = try await Rig()
        // Thin strokes, like a terminal: most of the picture stays background.
        func text(shifted: Int) -> [CGRect] {
            (0..<38).flatMap { row in
                (0..<60).compactMap { column in
                    (row * 7 + column * 5 + shifted) % 3 == 0 ? nil
                        : CGRect(x: 24 + column * 9 + (row + shifted) % 4, y: 20 + row * 18, width: 2, height: 12)
                }
            }
        }
        let click: JSON = [["action": "click", "x": 200, "y": 360]]
        let old = await rig.look(rig.remote(showing: drawing(text(shifted: 0))))
        #expect(await rig.act(click, state: old, on: rig.remote(showing: drawing(text(shifted: 1))))["isError"] == true)
        let cursor = text(shifted: 0) + [CGRect(x: 190, y: 350, width: 9, height: 18)]
        #expect(await rig.act(click, state: old, on: rig.remote(showing: drawing(cursor)))["isError"] == false)
    }

    @Test func typesLongTextInPieces() async throws {
        let rig = try await Rig()
        let long = String((0..<1500).map { Character(UnicodeScalar(UInt8(97 + $0 % 26))) })
        let sent = try await rig.received {
            #expect(await rig.act([["action": "type_text", "text": .string(long)]])["isError"] == false)
        }
        #expect(sent.count == 8)
        #expect(sent.map { $0.dropFirst("print ".count) }.joined() == long)
    }

    @Test func stopsMidwayWhenTheUserTakesOver() async throws {
        let rig = try await Rig()
        let asked = Mutex(0)
        // Asked once for the batch and once before each action, so this is after the second.
        let remote = rig.remote().refusingInput {
            asked.withLock { $0 += 1; return $0 > 3 ? "The user took over." : nil }
        }
        let sent = try await rig.received {
            let answer = await rig.act([
                ["action": "mouse_down", "x": 5, "y": 5], ["action": "key_press", "key": "a"],
                ["action": "key_press", "key": "b"], ["action": "mouse_up"],
            ], on: remote)
            #expect(answer["isError"] == true)
            #expect(note(answer).contains("Sent 2 of 4 actions. Action 3 stopped: The user took over."))
        }
        #expect(sent == ["+left", "+KeyA", "-KeyA", "-left"])
    }

    @Test func letsGoWhenCancelled() async throws {
        let rig = try await Rig()
        let sent = try await rig.received {
            let id = await rig.look()
            let work = Task {
                await rig.act([
                    ["action": "drag", "x": 10, "y": 10, "to_x": 600, "to_y": 400, "duration_ms": 2000],
                    ["action": "key_press", "key": "a"],
                ], state: id)
            }
            try? await Task.sleep(for: .milliseconds(400))
            work.cancel()
            #expect(await work.value["isError"] == true)
        }
        #expect(sent == ["+left", "-left"])
    }
}
}
