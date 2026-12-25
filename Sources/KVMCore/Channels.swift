import Foundation
import Network

/// A WebSocket that reopens itself and measures round trips with kvmd's binary ping.
/// All state is confined to `queue`.
public class Channel: @unchecked Sendable {
    let queue: DispatchQueue
    private let api: DeviceAPI
    private let path: String
    private let serviceClass: NWServiceClass
    private var link: WebSocketLink?
    private var timer: DispatchSourceTimer?
    private var pingSentAt: UInt64?
    private var missedPings = 0
    private var failures = 0
    private var running = false

    private let onConnection: @Sendable (Bool) -> Void
    private let onRoundTrip: @Sendable (Double) -> Void

    init(
        api: DeviceAPI, path: String, serviceClass: NWServiceClass, label: String,
        onConnection: @escaping @Sendable (Bool) -> Void, onRoundTrip: @escaping @Sendable (Double) -> Void
    ) {
        self.api = api
        self.path = path
        self.serviceClass = serviceClass
        self.onConnection = onConnection
        self.onRoundTrip = onRoundTrip
        queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    public func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            connect()
        }
    }

    public func stop() {
        queue.async { [self] in
            running = false
            willStop()
            tearDown()
        }
    }

    func send(_ data: Data, text: Bool = false) { link?.send(data, text: text) }

    // Overridden by the concrete channels.
    func opened() {}
    func closed() {}
    func willStop() {}
    func received(_ data: Data, at time: UInt64) {}
    func received(event: String, _ body: [String: Any]) {}

    private func connect() {
        let link = WebSocketLink(
            address: api.address, path: path, token: api.authToken, pin: api.pin,
            serviceClass: serviceClass.value, queue: queue
        ) { [weak self] event in self?.handle(event) }
        self.link = link
        link.start()
    }

    private func tearDown() {
        timer?.cancel()
        timer = nil
        pingSentAt = nil
        missedPings = 0
        link?.cancel()
        link = nil
    }

    private func handle(_ event: WebSocketLink.Event) {
        let now = Clock.now()
        switch event {
        case .open:
            startPings()
            opened()
            onConnection(true)
        case .binary(let data):
            failures = 0
            if data.first == 255 {
                missedPings = 0
                if let sent = pingSentAt { onRoundTrip(Double(now - sent) / 1e6) }
                pingSentAt = nil
            } else {
                received(data, at: now)
            }
        case .text(let data):
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = json["event_type"] as? String else { return }
            received(event: type, json["event"] as? [String: Any] ?? [:])
        case .closed:
            reconnect()
        }
    }

    private func reconnect() {
        tearDown()
        closed()
        onConnection(false)
        guard running else { return }
        let delay = min(2.0, 0.1 * pow(2, Double(failures)))
        failures += 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running, self.link == nil else { return }
            self.connect()
        }
    }

    private func startPings() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.pingSentAt != nil {
                self.missedPings += 1
                if self.missedPings >= 5 { self.reconnect() }
                return
            }
            self.pingSentAt = Clock.now()
            self.send(InputMessage.ping.encoded)
        }
        timer.resume()
        self.timer = timer
    }
}

/// Wi-Fi/QoS class, kept separate so callers need not import Network.
enum NWServiceClass {
    case video, input

    var value: NWParameters.ServiceClass {
        switch self {
        case .video: .interactiveVideo
        case .input: .signaling
        }
    }
}

/// Receives encoded video. kvmd frames are `[1, isKey, Annex B…]`.
public final class MediaChannel: Channel, @unchecked Sendable {
    /// Bytes are only valid during the call.
    public typealias FrameHandler = @Sendable (_ frame: UnsafeRawBufferPointer, _ isKey: Bool, _ receivedAt: UInt64) -> Void
    private let onFrame: FrameHandler

    public init(
        api: DeviceAPI, onFrame: @escaping FrameHandler,
        onConnection: @escaping @Sendable (Bool) -> Void = { _ in },
        onRoundTrip: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.onFrame = onFrame
        super.init(
            api: api, path: "/api/media/ws", serviceClass: .video, label: "kvm.media",
            onConnection: onConnection, onRoundTrip: onRoundTrip)
    }

    public func requestKeyframe() {
        queue.async { self.send(Data([1])) }
    }

    override func received(event: String, _ body: [String: Any]) {
        guard event == "media" else { return }
        send(Data(#"{"event_type":"start","event":{"type":"video","format":"h264"}}"#.utf8), text: true)
    }

    override func received(_ data: Data, at time: UInt64) {
        guard data.count > 2, data.first == 1 else { return }
        data.withUnsafeBytes { raw in
            onFrame(UnsafeRawBufferPointer(rebasing: raw[2...]), raw[1] != 0, time)
        }
    }
}

public struct DeviceState: Sendable, Equatable {
    public var absoluteMouse = true
    public var capsLock = false
    public var hasSignal: Bool?
    public var bitrate: Int?
    public var bitrateLimits: ClosedRange<Int>?
    public var lowLatencyEncoder: Bool?

    public init() {}

    /// Folds in one kvmd state event. Events may be partial, so absent keys keep their value.
    public mutating func merge(event: String, _ body: [String: Any]) {
        switch event {
        case "hid":
            if let v = (body["mouse"] as? [String: Any])?["absolute"] as? Bool { absoluteMouse = v }
            if let leds = (body["keyboard"] as? [String: Any])?["leds"] as? [String: Any],
               let v = leds["caps"] as? Bool { capsLock = v }
        case "streamer":
            if let params = body["params"] as? [String: Any] {
                if let v = params["h264_bitrate"] as? Int { bitrate = v }
                if let v = params["zero_delay"] as? Bool { lowLatencyEncoder = v }
            }
            if let limit = (body["limits"] as? [String: Any])?["h264_bitrate"] as? [String: Any],
               let low = limit["min"] as? Int, let high = limit["max"] as? Int, low <= high {
                bitrateLimits = low...high
            }
            if let streamer = body["streamer"] as? [String: Any],
               let v = (streamer["source"] as? [String: Any])?["online"] as? Bool { hasSignal = v }
        default: break
        }
    }
}

/// Sends keyboard and mouse input and receives device state.
/// It has its own socket, so input never waits behind video.
public final class ControlChannel: Channel, @unchecked Sendable {
    private let onState: @Sendable (DeviceState) -> Void
    private var state = DeviceState()
    private var pacer = MousePacer()
    private var keys = KeyTracker()
    private var buttons: [MouseButton] = []

    public init(
        api: DeviceAPI, onState: @escaping @Sendable (DeviceState) -> Void = { _ in },
        onConnection: @escaping @Sendable (Bool) -> Void = { _ in },
        onRoundTrip: @escaping @Sendable (Double) -> Void = { _ in }
    ) {
        self.onState = onState
        // This socket also keeps the encoder running: kvmd stops it when no such client is connected.
        super.init(
            api: api, path: "/api/ws", serviceClass: .input, label: "kvm.control",
            onConnection: onConnection, onRoundTrip: onRoundTrip)
    }

    private var lastPointer: CGPoint?

    public func key(_ code: String, down: Bool) {
        queue.async { [self] in
            if let m = keys.set(code, down: down) { send(m.encoded) }
        }
    }

    /// Presses the keys in order, then releases them in reverse.
    public func chord(_ codes: [String]) {
        queue.async { [self] in
            for c in codes { send(InputMessage.key(c, down: true).encoded) }
            for c in codes.reversed() { send(InputMessage.key(c, down: false).encoded) }
        }
    }

    public func move(x: Double, y: Double) {
        queue.async { [self] in
            lastPointer = CGPoint(x: x, y: y)
            apply(pacer.move(.absolute(x, y), now: Clock.now()))
        }
    }

    /// Where the pointer was last sent, from 0 to 1. Nil before that and in relative mode.
    public var pointer: CGPoint? { queue.sync { lastPointer } }

    public func moveBy(dx: Int, dy: Int) {
        queue.async { [self] in
            lastPointer = nil
            apply(pacer.relative(dx: dx, dy: dy, now: Clock.now()))
        }
    }

    public func button(_ button: MouseButton, down: Bool) {
        queue.async { [self] in
            guard buttons.contains(button) != down else { return }
            if down { buttons.append(button) } else { buttons.removeAll { $0 == button } }
            flushMouse()
            send(InputMessage.button(button, down: down).encoded)
        }
    }

    public func wheel(dx: Int, dy: Int) {
        queue.async { [self] in
            flushMouse()
            let clamp = { (v: Int) in Int8(min(max(v, -127), 127)) }
            send(InputMessage.wheel(x: clamp(dx), y: clamp(dy)).encoded)
        }
    }

    public func releaseAll() {
        queue.async { self.releaseHeld() }
    }

    private func releaseHeld() {
        for m in keys.releaseAll() { send(m.encoded) }
        for b in buttons { send(InputMessage.button(b, down: false).encoded) }
        buttons = []
    }

    private func flushMouse() {
        if let m = pacer.flush(now: Clock.now()) { send(m.encoded) }
    }

    private func apply(_ decision: MousePacer.Decision) {
        switch decision {
        case .send(let m): send(m.encoded)
        case .merged: break
        case .wait(let ns):
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(ns))) { [weak self] in
                guard let self else { return }
                if let m = self.pacer.timerFired(now: Clock.now()) { self.send(m.encoded) }
            }
        }
    }

    override func willStop() { releaseHeld() }

    /// kvmd releases everything itself when the socket drops.
    override func closed() {
        _ = keys.releaseAll()
        buttons = []
    }

    override func received(event: String, _ body: [String: Any]) {
        let before = state
        state.merge(event: event, body)
        if state != before { onState(state) }
    }
}
