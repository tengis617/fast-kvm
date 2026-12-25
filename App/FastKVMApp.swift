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
enum Launch {
    static func main() {
        // `fast-kvm --mcp` is the MCP server: no window, just a bridge to the open app.
        if CommandLine.arguments.contains("--mcp") {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            MCPBridge.run(version: version ?? "0", socket: LocalSocket.defaultPath)
        }
        FastKVMApp.main()
    }
}

/// Everything that lives as long as the app.
@MainActor
private struct Parts {
    let session: Session
    let settings: AppSettings
    let mcp: MCPHost

    init?() {
        guard let renderer = Renderer() else { return nil }
        session = Session(renderer: renderer)
        settings = AppSettings()
        mcp = MCPHost(session: session, settings: settings)
    }
}

struct FastKVMApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var parts = Parts()

    var body: some Scene {
        Window("fast-kvm", id: "main") {
            if let parts {
                RootView(session: parts.session, settings: parts.settings, mcp: parts.mcp)
            } else {
                Text("fast-kvm needs a Mac with Metal.").padding(40)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 720 + ControlStrip.height)
        .commands {
            if let parts { ConsoleCommands(session: parts.session, settings: parts.settings, mcp: parts.mcp) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct RootView: View {
    let session: Session
    let settings: AppSettings
    let mcp: MCPHost
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if session.phase == .live {
                LiveView(session: session, settings: settings, mcp: mcp)
                    .transition(reduceMotion ? .identity : .move(edge: .trailing))
            } else {
                ConnectView(session: session)
                    .transition(reduceMotion ? .identity : .move(edge: .leading))
            }
        }
        .animation(.settle, value: session.phase == .live)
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

struct ConsoleCommands: Commands {
    let session: Session
    @Bindable var settings: AppSettings
    @Bindable var mcp: MCPHost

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
            Toggle("Allow MCP Control", isOn: $mcp.isAllowed)
            Button("Copy MCP Setup Command", action: mcp.copySetupCommand)
            Divider()
            Button("Disconnect") { session.disconnect() }.disabled(session.phase != .live)
        }
    }
}
