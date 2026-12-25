import AppKit
import KVMCore
import SwiftUI

@MainActor @Observable
final class AppSettings {
    var showStats = UserDefaults.standard.bool(forKey: "showStats") { didSet { save(showStats, "showStats") } }
    var hidePointer = UserDefaults.standard.bool(forKey: "hidePointer") { didSet { save(hidePointer, "hidePointer") } }
    var swapCommandControl = UserDefaults.standard.bool(forKey: "swapCommandControl") {
        didSet { save(swapCommandControl, "swapCommandControl") }
    }
    var captureSystemKeys = UserDefaults.standard.bool(forKey: "captureSystemKeys") {
        didSet {
            save(captureSystemKeys, "captureSystemKeys")
            if captureSystemKeys {
                AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
        }
    }
    var isCaptured = false

    private func save(_ value: Bool, _ key: String) { UserDefaults.standard.set(value, forKey: key) }
}

@main
struct FastKVMApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var settings = AppSettings()
    @State private var session = Renderer().map { Session(renderer: $0) }

    var body: some Scene {
        Window("fast-kvm", id: "main") {
            if let session {
                RootView(session: session, settings: settings)
            } else {
                Text("fast-kvm needs a Mac with Metal.").padding(40)
            }
        }
        .defaultSize(width: 1280, height: 748)
        .commands {
            if let session { ConsoleCommands(session: session, settings: settings) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct RootView: View {
    let session: Session
    let settings: AppSettings

    var body: some View {
        Group {
            if session.phase == .live {
                LiveView(session: session, settings: settings)
            } else {
                ConnectView(session: session)
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        #if DEBUG
        .task {
            // KVM_AUTOCONNECT=host KVM_PASSWORD=… KVM_PIN=… skips the sign-in screen (see `make smoke`).
            let env = ProcessInfo.processInfo.environment
            guard let host = env["KVM_AUTOCONNECT"], let password = env["KVM_PASSWORD"] else { return }
            if let pin = env["KVM_PIN"] { Session.trust(.init(host: host, fingerprint: pin, changed: false)) }
            session.connect(host: host, user: "admin", password: password, code: "", remember: false)
            if env["KVM_MEASURE"] != nil {
                try? await Task.sleep(for: .seconds(3))
                session.measureDelay()
                while session.isMeasuring { try? await Task.sleep(for: .milliseconds(200)) }
                print(session.delayTest as Any)
            }
        }
        #endif
    }
}

struct LiveView: View {
    let session: Session
    let settings: AppSettings

    var body: some View {
        ConsoleView(
            session: session, settings: settings,
            absoluteMouse: session.device.absoluteMouse, hidePointer: settings.hidePointer
        )
        .ignoresSafeArea(edges: [.horizontal, .bottom])
        .overlay { VideoStatus(session: session) }
        .overlay(alignment: .bottomTrailing) {
            if settings.showStats, session.delayTest == nil { StatsView(stats: session.stats) }
        }
        .overlay(alignment: .bottom) {
            if let test = session.delayTest {
                DelayView(test: test, again: session.measureDelay, close: session.dismissDelayTest)
            }
        }
        .navigationTitle(session.host)
        .navigationSubtitle(settings.isCaptured ? "⌃⌥esc releases the keyboard" : "Click to take control")
    }
}

/// Says why there is no picture, when there isn't one.
struct VideoStatus: View {
    let session: Session

    var body: some View {
        if session.device.hasSignal == false {
            label("No HDMI signal")
        } else if session.stalled {
            VStack(spacing: 14) {
                label("No video")
                Button("Switch the KVM to Direct mode", action: session.switchToDirect)
                    .help("Ends any WebRTC (Native) session on this KVM")
            }
        } else if !session.videoOnline {
            label("Starting video")
        }
    }

    private func label(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.title2.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
    }
}

struct StatsView: View {
    let stats: Session.Stats

    var body: some View {
        HStack(spacing: 14) {
            Text("\(stats.fps) fps")
            Text("\(stats.megabits, format: .number.precision(.fractionLength(1))) Mbit/s")
            metric("decode", stats.decode)
            metric("to screen", stats.glass)
            metric("round trip", stats.roundTrip)
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white.opacity(0.85))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.6), in: .rect(cornerRadius: 8))
        .padding(12)
        .allowsHitTesting(false)
    }

    @ViewBuilder private func metric(_ name: LocalizedStringKey, _ ms: Double?) -> some View {
        if let ms {
            HStack(spacing: 5) {
                Text(name).foregroundStyle(.white.opacity(0.55))
                Text("\(ms, format: .number.precision(.fractionLength(1))) ms")
            }
        }
    }
}

struct DelayView: View {
    let test: Session.DelayTest
    let again: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 20) {
            switch test {
            case .running(let progress):
                Text("Measuring delay")
                ProgressView(value: progress).frame(width: 120)
                Button("Cancel", action: close)
            case .done(let report, let toScreen):
                if report.samples.count >= 5, let median = report.percentile(0.5), let slow = report.percentile(0.95) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(median + (toScreen ?? 0), format: ms) ms from input to screen")
                            .font(.title3.weight(.semibold))
                        HStack(spacing: 14) {
                            Text("KVM and network \(median, format: ms) ms")
                            if let toScreen { Text("this Mac \(toScreen, format: ms) ms") }
                            Text("slowest 5% \(slow + (toScreen ?? 0), format: ms) ms")
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                    }
                } else {
                    Text("Couldn't see the pointer. Try a plain, still screen.")
                }
                Button("Again", action: again)
                Button("Done", action: close)
            case .needsAbsoluteMouse:
                Text("Set the KVM's mouse to absolute mode first.")
                Button("Done", action: close)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.black.opacity(0.75), in: .rect(cornerRadius: 14))
        .environment(\.colorScheme, .dark)
        .padding(24)
    }

    private var ms: FloatingPointFormatStyle<Double> { .number.precision(.fractionLength(1)) }
}

struct ConsoleCommands: Commands {
    let session: Session
    @Bindable var settings: AppSettings

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(before: .toolbar) {
            Toggle("Performance", isOn: $settings.showStats).keyboardShortcut("i", modifiers: [.command, .option])
            Divider()
        }
        CommandMenu("Remote") {
            Group {
                Button("Type Clipboard", action: session.typeClipboard)
                Button("Measure Delay", action: session.measureDelay).disabled(session.isMeasuring)
                Button("Send ⌃⌥⌦") { session.control?.chord(["ControlLeft", "AltLeft", "Delete"]) }
                Divider()
                if let limits = session.device.bitrateLimits {
                    Picker("Bitrate", selection: Binding(
                        get: { session.device.bitrate ?? 0 }, set: { session.setBitrate($0) }
                    )) {
                        ForEach([2000, 5000, 8000, 12000, 20000].filter(limits.contains), id: \.self) {
                            Text("\($0 / 1000) Mbit/s").tag($0)
                        }
                    }
                }
                if let on = session.device.lowLatencyEncoder {
                    Toggle("Low-Latency Encoding", isOn: Binding(
                        get: { on }, set: { session.setLowLatencyEncoder($0) }))
                }
                Divider()
            }
            .disabled(session.phase != .live)
            Toggle("Swap ⌘ and ⌃", isOn: $settings.swapCommandControl)
            Toggle("Hide Mac Pointer", isOn: $settings.hidePointer)
            Toggle("Capture System Shortcuts", isOn: $settings.captureSystemKeys)
            Divider()
            Button("Disconnect") { session.disconnect() }.disabled(session.phase != .live)
        }
    }
}
