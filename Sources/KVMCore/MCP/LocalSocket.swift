import Foundation
import Network

/// One question, one answer, one line each, over a Unix socket only this user can open.
/// Hanging up cancels the work.
public final class LocalSocket: Sendable {
    public typealias Handler = @Sendable (JSON) async -> JSON

    public static var defaultPath: String {
        if let path = ProcessInfo.processInfo.environment["KVM_MCP_SOCKET"] { return path }
        return URL.applicationSupportDirectory.appending(path: "fast-kvm/mcp.sock").path(percentEncoded: false)
    }

    private static let queue = DispatchQueue(label: "kvm.mcp.socket")
    private let listener: NWListener
    private let path: String

    public init(path: String, handler: @escaping Handler) throws {
        self.path = path
        let folder = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A crash leaves the old socket behind, and binding to it would fail.
        unlink(path)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { state in
            if case .ready = state { chmod(path, 0o600) }
        }
        listener.newConnectionHandler = { Self.serve($0, handler) }
        listener.start(queue: Self.queue)
    }

    public func stop() {
        listener.cancel()
        unlink(path)
    }

    private static func serve(_ connection: NWConnection, _ handler: @escaping Handler) {
        connection.start(queue: queue)
        readLine(connection) { line in
            guard let line, let request = JSON(line: line) else { return connection.cancel() }
            let work = Task {
                let answer = await handler(request)
                connection.send(content: answer.line + Data("\n".utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
            // Nothing more is expected, so the next event is the other side hanging up.
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in work.cancel() }
        }
    }

    /// Nil when nothing is listening or it hung up without an answer.
    public static func ask(_ request: JSON, at path: String) async -> JSON? {
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<JSON?, Never>) in
                connection.stateUpdateHandler = { state in
                    switch state {
                    // With no one listening the connection waits for ever, so stop here.
                    case .waiting: connection.cancel()
                    default: break
                    }
                }
                connection.start(queue: queue)
                connection.send(content: request.line + Data("\n".utf8), completion: .idempotent)
                readLine(connection) { line in
                    connection.cancel()
                    done.resume(returning: line.flatMap(JSON.init(line:)))
                }
            }
        } onCancel: { connection.cancel() }
    }

    /// Calls `done` once, on `queue`, with the first line or nil.
    private static func readLine(
        _ connection: NWConnection, _ buffer: Data = Data(), _ done: @escaping @Sendable (Data?) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, finished, error in
            let all = buffer + (data ?? Data())
            if let end = all.firstIndex(of: 10) { return done(all[..<end]) }
            if finished || error != nil || all.count > 32 << 20 { return done(nil) }
            readLine(connection, all, done)
        }
    }
}
