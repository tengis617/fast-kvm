import Foundation

/// Answers MCP messages. Speaks 2026-07-28, where each request stands alone, and the older versions that
/// open with `initialize`. Tool calls go to `call`.
public struct MCPServer: Sendable {
    public typealias Call = @Sendable (_ name: String, _ arguments: JSON) async -> JSON

    static let modern = "2026-07-28"
    static let legacy = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private let version: String
    private let call: Call

    public init(version: String, call: @escaping Call) {
        self.version = version
        self.call = call
    }

    /// Returns nil for notifications, which get no answer.
    public func answer(_ message: JSON) async -> JSON? {
        guard let id = message["id"], id != .null else { return nil }
        guard let method = message["method"]?.string else { return failure(id, -32600, "Not a request") }
        let params = message["params"] ?? [:]
        let asked = params["_meta"]?["io.modelcontextprotocol/protocolVersion"]?.string
        if let asked, asked != Self.modern {
            return failure(id, -32022, "Unsupported protocol version", [
                "supported": [.string(Self.modern)], "requested": .string(asked),
            ])
        }

        var result: [String: JSON]
        switch method {
        case "initialize":
            let wanted = params["protocolVersion"]?.string ?? ""
            result = [
                "protocolVersion": .string(Self.legacy.contains(wanted) ? wanted : Self.legacy[0]),
                "capabilities": ["tools": [:]], "serverInfo": info, "instructions": .string(RemoteTools.instructions),
            ]
        case "server/discover":
            result = [
                "supportedVersions": [.string(Self.modern)], "capabilities": ["tools": [:]],
                "_meta": ["io.modelcontextprotocol/serverInfo": info],
                "instructions": .string(RemoteTools.instructions), "ttlMs": 3_600_000, "cacheScope": "public",
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": .array(RemoteTools.definitions)]
            if asked != nil { result.merge(["ttlMs": 3_600_000, "cacheScope": "public"]) { $1 } }
        case "tools/call":
            guard let name = params["name"]?.string, RemoteTools.names.contains(name) else {
                return failure(id, -32602, "Unknown tool")
            }
            guard case .object(let answer) = await call(name, params["arguments"] ?? [:]) else {
                return failure(id, -32603, "No result")
            }
            result = answer
        default:
            return failure(id, -32601, "Method not found")
        }
        if asked != nil || method == "server/discover" { result["resultType"] = "complete" }
        return ["jsonrpc": "2.0", "id": id, "result": .object(result)]
    }

    private var info: JSON { ["name": "fast-kvm", "version": .string(version)] }

    private func failure(_ id: JSON, _ code: Int, _ message: String, _ data: JSON? = nil) -> JSON {
        var error: [String: JSON] = ["code": .number(Double(code)), "message": .string(message)]
        error["data"] = data
        return ["jsonrpc": "2.0", "id": id, "error": .object(error)]
    }
}

/// Runs the server on standard input and output, passing tool calls to the open app.
public enum MCPBridge {
    public static func run(version: String, socket: String) -> Never {
        signal(SIGPIPE, SIG_IGN)
        let server = MCPServer(version: version) { name, arguments in
            let request: JSON = ["name": .string(name), "arguments": arguments]
            return await LocalSocket.ask(request, at: socket) ?? RemoteTools.failure(
                "fast-kvm isn't reachable. Ask the user to open fast-kvm, connect to the KVM, and turn on Remote > Allow MCP Control.")
        }
        let output = DispatchQueue(label: "kvm.mcp.out")
        Task.detached {
            var running: [String: Task<Void, Never>] = [:]
            do {
                for try await line in FileHandle.standardInput.bytes.lines where !line.isEmpty {
                    guard let message = JSON(line: Data(line.utf8)) else {
                        let error: JSON = [
                            "jsonrpc": "2.0", "id": .null, "error": ["code": -32700, "message": "Not JSON"],
                        ]
                        output.sync { write(error) }
                        continue
                    }
                    if message["method"]?.string == "notifications/cancelled",
                       let id = message["params"]?["requestId"] {
                        running.removeValue(forKey: key(id))?.cancel()
                        continue
                    }
                    let work = Task {
                        let answer = await server.answer(message)
                        // A cancelled request must get no answer.
                        if let answer, !Task.isCancelled { output.sync { write(answer) } }
                    }
                    if let id = message["id"] { running[key(id)] = work }
                }
            } catch {}
            // Input closed: finish what is nearly done, then leave.
            Task {
                try? await Task.sleep(for: .seconds(2))
                exit(0)
            }
            for work in running.values { await work.value }
            exit(0)
        }
        dispatchMain()
    }

    private static func key(_ id: JSON) -> String { String(decoding: id.line, as: UTF8.self) }
    private static func write(_ message: JSON) { FileHandle.standardOutput.write(message.line + Data("\n".utf8)) }
}
