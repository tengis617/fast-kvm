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
        let called = await ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"key","arguments":{"keys":"a"},\#(meta)}}"#)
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

        func run(_ name: String, _ arguments: JSON = [:], state: DeviceState = DeviceState()) async -> JSON {
            await tools.run(name, arguments, on: .init(
                host: "mock", state: state, control: control,
                frame: { [latest] in latest.frame.withLock { $0 } }, type: { [api] in try await api.type($0) }))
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

    @Test func pointsWhereTheModelLooks() async throws {
        let rig = try await Rig()
        for (x, y) in [(200, 150), (1000, 600)] {
            let answer = await rig.run("move", ["x": .number(Double(x)), "y": .number(Double(y)), "look": true])
            let image = try picture(answer)
            #expect(image.width == 1280 && image.height == 720)
            #expect(brightest(image, near: x, y) > 200)
            #expect(brightest(image, near: 640, 100) < 170)
        }
        let close = try picture(await rig.run("screenshot", ["region": [980, 580, 100, 50]]))
        #expect(close.width == 300 && close.height == 150)
    }

    @Test func sendsTheRightInput() async throws {
        let rig = try await Rig()
        let click = try await rig.received {
            _ = await rig.run("click", ["x": 10, "y": 10, "button": "right", "holding": "ctrl"])
        }
        #expect(click == ["+ControlLeft", "+right", "-right", "-ControlLeft"])
        #expect(try await rig.received { _ = await rig.run("click", ["x": 9, "y": 9, "count": 2]) }
            == ["+left", "-left", "+left", "-left"])
        #expect(try await rig.received { _ = await rig.run("drag", ["x": 10, "y": 10, "to": [300, 200]]) } == ["+left", "-left"])
        #expect(try await rig.received { _ = await rig.run("key", ["keys": "ctrl+c down"]) }
            == ["+ControlLeft", "+KeyC", "-KeyC", "-ControlLeft", "+ArrowDown", "-ArrowDown"])
        #expect(try await rig.received { _ = await rig.run("type", ["text": "ls -la\n"]) } == ["print ls -la\n"])
        #expect(try await rig.received { _ = await rig.run("scroll", ["x": 5, "y": 5, "down": 2]) } == ["wheel 0 -1", "wheel 0 -1"])
    }

    @Test func refusesBadInputWithoutSendingAny() async throws {
        let rig = try await Rig()
        var relative = DeviceState()
        relative.absoluteMouse = false
        let state = relative
        let sent = try await rig.received {
            for (name, arguments) in [
                ("click", ["x": 5000, "y": 5]), ("click", ["x": -1, "y": 5]), ("click", [:]), ("click", ["x": 5, "y": 5, "button": "up"]),
                ("type", ["text": "naïve"]), ("type", ["text": "\u{1b}[A"]), ("key", ["keys": "a hyper+b"]),
                ("scroll", ["x": 5, "y": 5]), ("screenshot", ["region": [9000, 0, 10, 10]]),
            ] as [(String, JSON)] {
                #expect(await rig.run(name, arguments)["isError"] == true, "\(name) \(arguments)")
            }
            #expect(await rig.run("click", ["x": 5, "y": 5], state: state)["isError"] == true)
        }
        #expect(sent.isEmpty)
    }

    @Test func releasesKeysWhenCancelled() async throws {
        let rig = try await Rig()
        let sent = try await rig.received {
            let work = Task { await rig.run("drag", ["x": 10, "y": 10, "to": [600, 400]]) }
            try? await Task.sleep(for: .milliseconds(200))
            work.cancel()
            #expect(await work.value["isError"] == true)
        }
        #expect(sent == ["+left", "-left"])
    }
}
}
