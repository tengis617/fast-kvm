import AppKit
import KVMCore
import Observation

/// Lets AI tools on this Mac use the open connection, while the user allows it.
@MainActor @Observable
final class MCPHost {
    /// True during a call and for a moment after, so the strip can say so.
    private(set) var inUse = false

    var isAllowed = UserDefaults.standard.bool(forKey: "allowMCP") {
        didSet {
            UserDefaults.standard.set(isAllowed, forKey: "allowMCP")
            update()
        }
    }

    @ObservationIgnored private let session: Session
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let tools = RemoteTools()
    @ObservationIgnored private var socket: LocalSocket?
    @ObservationIgnored private var calls = 0
    @ObservationIgnored private var fade: Task<Void, Never>?

    init(session: Session, settings: AppSettings) {
        self.session = session
        self.settings = settings
        update()
    }

    /// Adds fast-kvm to Claude Code. The app's own binary doubles as the MCP server.
    func copySetupCommand() {
        let path = Bundle.main.executablePath ?? ""
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("claude mcp add --scope user fast-kvm -- \(quoted) --mcp", forType: .string)
    }

    private func update() {
        socket?.stop()
        socket = nil
        guard isAllowed else { return }
        socket = try? LocalSocket(path: LocalSocket.defaultPath) { [weak self] request in
            await self?.answer(request) ?? RemoteTools.failure("fast-kvm is closing.")
        }
    }

    private func answer(_ request: JSON) async -> JSON {
        guard let name = request["name"]?.string else { return RemoteTools.failure("No tool named.") }
        guard isAllowed else { return RemoteTools.failure("The user turned MCP control off.") }
        guard let remote = session.remote() else {
            return RemoteTools.failure("fast-kvm is open but not connected. Ask the user to connect to the KVM.")
        }
        calls += 1
        inUse = true
        fade?.cancel()
        let result = await tools.run(name, request["arguments"] ?? [:], on: remote.refusingInput { [weak self] in await self?.refusal() })
        calls -= 1
        if calls == 0 {
            fade = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { inUse = false }
            }
        }
        return result
    }

    /// The user comes first. Asked before every action, so taking control also stops a batch midway.
    private func refusal() -> String? {
        if !isAllowed { return "The user turned MCP control off." }
        if settings.isCaptured {
            return "The user is controlling the remote computer right now. Ask them to press ⌃⌥esc or switch to another window."
        }
        if session.isMeasuring { return "A delay test is running. Try again in 20 seconds." }
        return nil
    }
}
