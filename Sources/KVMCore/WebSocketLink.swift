import Foundation
import Network

/// A TLS WebSocket on Network.framework with Nagle off and a Wi-Fi traffic class.
/// Every callback runs on `queue`.
final class WebSocketLink: @unchecked Sendable {
    enum Event {
        case open
        case binary(Data)
        case text(Data)
        case closed
    }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let handler: (Event) -> Void
    private var finished = false

    init(
        address: KVMAddress, path: String, token: String?, pin: String?,
        serviceClass: NWParameters.ServiceClass, queue: DispatchQueue, handler: @escaping (Event) -> Void
    ) {
        self.queue = queue
        self.handler = handler

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let trust = sec_trust_copy_ref(trust).takeRetainedValue()
            complete(CertificateCheck.evaluate(trust, pin: pin) == .trusted)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5

        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 32 << 20
        if let token { ws.setAdditionalHeaders([("Token", token)]) }

        let params = NWParameters(tls: tls, tcp: tcp)
        params.serviceClass = serviceClass
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        connection = NWConnection(to: .url(address.url("wss", path)), using: params)
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.handler(.open)
                self.receive()
            case .failed, .waiting: self.finish()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ data: Data, text: Bool = false) {
        let meta = NWProtocolWebSocket.Metadata(opcode: text ? .text : .binary)
        connection.send(
            content: data, contentContext: .init(identifier: "m", metadata: [meta]),
            isComplete: true, completion: .contentProcessed { [weak self] error in
                if error != nil { self?.finish() }
            })
    }

    /// Closes without reporting `.closed`. Queued messages still go out first: a plain
    /// `NWConnection.cancel()` would discard them, key releases included.
    func cancel() {
        guard !finished else { return }
        finished = true
        guard connection.state == .ready else { return connection.cancel() }
        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
        connection.send(
            content: nil, contentContext: .init(identifier: "close", metadata: [meta]),
            isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        queue.asyncAfter(deadline: .now() + 1) { [connection] in connection.cancel() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        connection.cancel()
        handler(.closed)
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self, !self.finished else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || meta == nil || meta?.opcode == .close { return self.finish() }
            if let data {
                switch meta?.opcode {
                case .binary: self.handler(.binary(data))
                case .text: self.handler(.text(data))
                default: break
                }
            }
            self.receive()
        }
    }
}
