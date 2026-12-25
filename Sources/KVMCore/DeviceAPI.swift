import Foundation
import Synchronization

public enum KVMError: Error, Equatable, LocalizedError {
    case untrusted(fingerprint: String)
    case certificateChanged(fingerprint: String)
    case badCredentials
    case rateLimited(seconds: Int)
    case approvalExpired
    case http(Int)
    case unreachable(String)
    case networkBlocked

    public var errorDescription: String? {
        switch self {
        case .untrusted: "This KVM isn't trusted yet."
        case .certificateChanged: "The KVM's certificate changed."
        case .badCredentials: "Wrong password or code."
        case .rateLimited(let s): s > 0 ? "Too many attempts. Try again in \(s) s." : "Too many attempts. Try again later."
        case .approvalExpired: "Sign-in wasn't approved in time."
        case .http(let code): "The KVM answered with error \(code)."
        case .unreachable(let why): why
        case .networkBlocked: "macOS blocked the connection. Allow fast-kvm in Privacy & Security > Local Network."
        }
    }
}

/// The HTTP side of kvmd: sign-in and occasional commands. Nothing latency-sensitive goes here.
public final class DeviceAPI: NSObject, URLSessionDelegate, @unchecked Sendable {
    public let address: KVMAddress
    public let pin: String?
    private let token = Mutex<String?>(nil)
    private let lastCheck = Mutex<CertificateCheck>(.trusted)
    private var session: URLSession!

    public init(address: KVMAddress, pin: String?) {
        self.address = address
        self.pin = pin
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    public func close() { session.invalidateAndCancel() }

    public var authToken: String? { token.withLock { $0 } }

    /// Signs in. `onApprovalNeeded` fires when the KVM wants the login confirmed on its own screen.
    public func login(
        user: String, password: String, code: String = "",
        onApprovalNeeded: @Sendable () -> Void = {}
    ) async throws {
        // kvmd expects a one-time code appended to the password.
        let form = ["user": user, "passwd": password + code, "expire": "0"]
        var result = try await Self.retryingWhileBlocked { try await call("POST", "/api/auth/login", form: form) }
        if result["two_step_required"] as? Bool == true, let step = result["two_step_token"] as? String {
            onApprovalNeeded()
            let deadline = Date.now + Double(result["expires_in"] as? Int ?? 60)
            repeat {
                guard Date.now < deadline else { throw KVMError.approvalExpired }
                try await Task.sleep(for: .seconds(1))
                do {
                    result = try await call("POST", "/api/auth/two_step_complete", form: ["two_step_token": step])
                } catch KVMError.badCredentials {
                    throw KVMError.approvalExpired
                }
            } while result["token"] == nil
        }
        // With authentication switched off, kvmd answers without a token.
        token.withLock { $0 = result["token"] as? String }
    }

    /// Right after launch macOS refuses local connections for a moment while it checks the Local Network
    /// permission. Nothing reaches the KVM then, so trying again is safe.
    static func retryingWhileBlocked<T>(
        for limit: Duration = .seconds(5), _ work: () async throws -> T
    ) async throws -> T {
        let end = ContinuousClock.now + limit
        while true {
            do {
                return try await work()
            } catch KVMError.networkBlocked where ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    public func logout() async {
        _ = try? await call("POST", "/api/auth/logout")
        token.withLock { $0 = nil }
    }

    /// False only when the KVM says the token is no longer valid.
    public func isSignedIn() async -> Bool {
        do {
            _ = try await call("GET", "/api/auth/check")
            return true
        } catch KVMError.badCredentials {
            return false
        } catch {
            return true
        }
    }

    /// Types text on the remote machine. The KVM types about 80 characters a second and answers only when done,
    /// so long text goes in pieces that each finish well before the request times out.
    public func type(_ text: String) async throws {
        for piece in Self.pieces(text) {
            _ = try await call("POST", "/api/hid/print", query: ["limit": "0"], body: Data(piece.utf8))
        }
    }

    static func pieces(_ text: String) -> [Substring] {
        var (pieces, rest) = ([Substring](), text[...])
        while !rest.isEmpty {
            pieces.append(rest.prefix(200))
            rest = rest.dropFirst(200)
        }
        return pieces
    }

    public func setStreamParameters(_ params: [String: String]) async throws {
        _ = try await call("POST", "/api/streamer/set_params", query: params)
    }

    // MARK: -

    @discardableResult
    private func call(
        _ method: String, _ path: String, query: [String: String] = [:],
        form: [String: String]? = nil, body: Data? = nil
    ) async throws -> [String: Any] {
        var request = URLRequest(url: address.url(
            "https", path, query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }))
        request.httpMethod = method
        if let authToken { request.setValue(authToken, forHTTPHeaderField: "Token") }
        if let form {
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(Self.encode(form).utf8)
        } else {
            request.httpBody = body
        }

        lastCheck.withLock { $0 = .trusted }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            switch lastCheck.withLock({ $0 }) {
            case .unknown(let fp): throw KVMError.untrusted(fingerprint: fp)
            case .changed(let fp): throw KVMError.certificateChanged(fingerprint: fp)
            case .trusted:
                if (error as? URLError)?.code == .notConnectedToInternet { throw KVMError.networkBlocked }
                throw KVMError.unreachable(error.localizedDescription)
            }
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let result = json?["result"] as? [String: Any] ?? [:]
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return result
        case 401, 403: throw KVMError.badCredentials
        case 429: throw KVMError.rateLimited(seconds: (result["remaining_time"] as? NSNumber)?.intValue ?? 0)
        case let code: throw KVMError.http(code)
        }
    }

    static func encode(_ form: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return form.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&")
    }

    public func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        let check = CertificateCheck.evaluate(trust, pin: pin)
        lastCheck.withLock { $0 = check }
        return check == .trusted ? (.useCredential, URLCredential(trust: trust)) : (.cancelAuthenticationChallenge, nil)
    }
}
