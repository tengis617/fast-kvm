import AppKit
import KVMCore
import Observation
import Synchronization

/// One connection to a KVM, from sign-in to live video.
@MainActor @Observable
final class Session {
    enum Phase: Equatable {
        case signedOut
        case connecting
        case awaitingApproval
        case live
    }

    struct TrustRequest: Identifiable, Equatable {
        let host: String
        let fingerprint: String
        let changed: Bool
        var id: String { fingerprint }
    }

    enum DelayTest: Equatable {
        case running(Double)
        /// Input to picture received, then the median time this Mac adds to put it on screen.
        case done(DelayProbe.Report, toScreen: Double?)
        case needsAbsoluteMouse
    }

    struct Stats: Equatable {
        var fps = 0
        var megabits = 0.0
        var decode: Double?
        var glass: Double?
        var roundTrip: Double?
        var dropped = 0
    }

    private(set) var phase = Phase.signedOut
    private(set) var error: String?
    private(set) var device = DeviceState()
    private(set) var stats = Stats()
    private(set) var host = ""
    private(set) var videoOnline = false
    private(set) var stalled = false
    private(set) var delayTest: DelayTest?
    var trustRequest: TrustRequest?

    let renderer: Renderer
    @ObservationIgnored private(set) var control: ControlChannel?
    @ObservationIgnored private var api: DeviceAPI?
    @ObservationIgnored private var media: MediaChannel?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var attempt: Task<Void, Never>?
    @ObservationIgnored private var typing: Task<Void, Never>?
    @ObservationIgnored private var probe: DelayProbe?
    @ObservationIgnored private var probing: Task<Void, Never>?
    @ObservationIgnored private var quietSeconds = 0
    @ObservationIgnored private let counters = Counters()

    init(renderer: Renderer) {
        self.renderer = renderer
        renderer.onPresented = { [counters] ms in counters.presented(ms) }
    }

    func connect(host text: String, user: String, password: String, code: String, remember: Bool) {
        guard phase == .signedOut else { return }
        guard let address = KVMAddress(text) else {
            error = "That address doesn't look right."
            return
        }
        error = nil
        phase = .connecting
        attempt = Task {
            let api = DeviceAPI(address: address, pin: Self.pin(for: address))
            do {
                try await api.login(user: user, password: password, code: code) { [weak self] in
                    Task { @MainActor in if self?.phase == .connecting { self?.phase = .awaitingApproval } }
                }
                try Task.checkCancellation()
                Keychain.set(remember ? password : nil, for: address.description)
                start(api)
            } catch {
                api.close()
                guard !Task.isCancelled else { return }
                phase = .signedOut
                switch error {
                case KVMError.untrusted(let fp):
                    trustRequest = .init(host: address.description, fingerprint: fp, changed: false)
                case KVMError.certificateChanged(let fp):
                    trustRequest = .init(host: address.description, fingerprint: fp, changed: true)
                default:
                    self.error = error.localizedDescription
                }
            }
        }
    }

    func cancelConnect() {
        attempt?.cancel()
        phase = .signedOut
    }

    func disconnect(error: String? = nil) {
        dismissDelayTest()
        probe = nil
        ticker?.cancel()
        typing?.cancel()
        media?.stop()
        control?.stop()
        if let api {
            Task {
                // Let the final key releases leave before the token goes away.
                try? await Task.sleep(for: .milliseconds(200))
                await api.logout()
                api.close()
            }
        }
        (media, control, api) = (nil, nil, nil)
        renderer.clear()
        videoOnline = false
        stalled = false
        self.error = error
        phase = .signedOut
    }

    func typeClipboard() {
        // A second one would mix with the first, letter by letter.
        guard typing == nil, let api, let text = NSPasteboard.general.string(forType: .string), !text.isEmpty
        else { return }
        typing = Task {
            try? await api.type(text)
            typing = nil
        }
    }

    /// Moves the remote pointer around for about 15 seconds and times the picture. Clicks and types nothing.
    func measureDelay() {
        guard let probe, probing == nil else { return }
        guard device.absoluteMouse else { return delayTest = .needsAbsoluteMouse }
        delayTest = .running(0)
        let trials = 30
        probing = Task { [weak self] in
            let report = await probe.run(trials: trials) { done in
                Task { @MainActor in
                    if case .running = self?.delayTest { self?.delayTest = .running(Double(done) / Double(trials)) }
                }
            }
            guard let self, !Task.isCancelled else { return }
            delayTest = .done(report, toScreen: stats.glass)
            probing = nil
        }
    }

    func dismissDelayTest() {
        probing?.cancel()
        probing = nil
        delayTest = nil
    }

    var isMeasuring: Bool { if case .running = delayTest { true } else { false } }

    func setBitrate(_ kbps: Int) { setParameters(["h264_bitrate": String(kbps)]) }
    func setLowLatencyEncoder(_ on: Bool) { setParameters(["zero_delay": on ? "1" : "0"]) }

    /// Direct video is off while the KVM runs its "WebRTC (Native)" mode; this switches it back.
    func switchToDirect() { setParameters(["gl_webrtc": "0"]) }

    static func trust(_ request: TrustRequest) {
        var pins = UserDefaults.standard.dictionary(forKey: "pins") as? [String: String] ?? [:]
        pins[request.host] = request.fingerprint
        UserDefaults.standard.set(pins, forKey: "pins")
    }

    /// What AI tools act on, or nil when not connected.
    func remote() -> RemoteTools.Remote? {
        guard phase == .live, let control, let api else { return nil }
        return .init(
            host: host, state: device, control: control,
            frame: { [renderer] in await renderer.newest() }, type: { try await api.type($0) })
    }

    // MARK: -

    private static func pin(for address: KVMAddress) -> String? {
        (UserDefaults.standard.dictionary(forKey: "pins") as? [String: String])?[address.description]
    }

    private func setParameters(_ params: [String: String]) {
        guard let api else { return }
        Task { try? await api.setStreamParameters(params) }
    }

    private func start(_ api: DeviceAPI) {
        let counters = counters, renderer = renderer
        let keyRequest = KeyRequest()
        let control = ControlChannel(api: api, onState: { [weak self] state in
            Task { @MainActor in self?.device = state }
        }, onConnection: { [weak self] up in
            if !up { Task { @MainActor in await self?.checkSignIn() } }
        }, onRoundTrip: { ms in counters.roundTrip(ms) })
        let probe = DelayProbe(control: control)
        let decoder = VideoDecoder(onFrame: { frame in
            probe.offer(frame)
            counters.decoded(Double(frame.decodedAt - frame.receivedAt) / 1e6)
            renderer.submit(frame)
        }, onNeedKeyframe: { keyRequest.fire() })
        let media = MediaChannel(api: api, onFrame: { bytes, isKey, at in
            counters.received(bytes.count)
            decoder.decode(bytes, isKey: isKey, receivedAt: at)
        })
        keyRequest.set { [weak media] in media?.requestKeyframe() }

        self.api = api
        self.media = media
        self.control = control
        self.probe = probe
        host = api.address.description
        device = DeviceState()
        stats = Stats()
        quietSeconds = 0
        _ = counters.drain()
        phase = .live
        control.start()
        media.start()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    private func checkSignIn() async {
        guard let api, await !api.isSignedIn(), self.api === api else { return }
        disconnect(error: "Signed out by the KVM.")
    }

    private func tick() {
        stats = counters.drain()
        quietSeconds = stats.fps > 0 ? 0 : quietSeconds + 1
        if stats.fps > 0 { videoOnline = true }
        stalled = quietSeconds >= 5
        #if DEBUG
        if ProcessInfo.processInfo.environment["KVM_AUTOCONNECT"] != nil { print(stats) }
        #endif
    }
}

private final class KeyRequest: Sendable {
    private let action = Mutex<(@Sendable () -> Void)?>(nil)
    func set(_ new: @escaping @Sendable () -> Void) { action.withLock { $0 = new } }
    func fire() { action.withLock { $0 }?() }
}

/// Collects measurements off the main thread; the UI reads them once a second.
private final class Counters: Sendable {
    private struct State {
        var frames = 0, bytes = 0, decoded = 0, shown = 0
        var decode = SampleWindow(), glass = SampleWindow()
        var roundTrip: Double?
        var since = Clock.now()
    }
    private let state = Mutex(State())

    func received(_ bytes: Int) { state.withLock { $0.frames += 1; $0.bytes += bytes } }
    func decoded(_ ms: Double) { state.withLock { $0.decoded += 1; $0.decode.add(ms) } }
    func presented(_ ms: Double) { state.withLock { $0.shown += 1; $0.glass.add(ms) } }
    func roundTrip(_ ms: Double) { state.withLock { $0.roundTrip = ms } }

    func drain() -> Session.Stats {
        state.withLock { s in
            defer { let rtt = s.roundTrip; s = State(); s.roundTrip = rtt }
            let seconds = max(0.001, Double(Clock.now() - s.since) / 1e9)
            return Session.Stats(
                fps: Int((Double(s.frames) / seconds).rounded()),
                megabits: Double(s.bytes) * 8 / 1e6 / seconds,
                decode: s.decode.percentile(0.5), glass: s.glass.percentile(0.5), roundTrip: s.roundTrip, dropped: max(0, s.decoded - s.shown))
        }
    }
}
