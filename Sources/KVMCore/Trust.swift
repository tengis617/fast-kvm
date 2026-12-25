import CryptoKit
import Foundation
import Security

/// The KVM ships with a self-signed certificate, so identity comes from pinning its fingerprint.
/// A certificate macOS already trusts is accepted without a pin.
public enum CertificateCheck: Equatable, Sendable {
    case trusted
    case unknown(fingerprint: String)
    case changed(fingerprint: String)

    static func evaluate(_ trust: SecTrust, pin: String?) -> CertificateCheck {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
            return .unknown(fingerprint: "")
        }
        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
        let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
        if fingerprint == pin || SecTrustEvaluateWithError(trust, nil) { return .trusted }
        return pin == nil ? .unknown(fingerprint: fingerprint) : .changed(fingerprint: fingerprint)
    }
}

/// Host and port of a KVM. Accepts what people paste: `glkvm.local`, `10.0.0.2:8443`, `https://kvm/`.
public struct KVMAddress: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: Int

    public init?(_ text: String) {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let parts = URLComponents(string: text), parts.scheme == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        self.host = host
        port = parts.port ?? 443
    }

    public var description: String { port == 443 ? host : "\(host):\(port)" }

    func url(_ scheme: String, _ path: String, _ query: [URLQueryItem] = []) -> URL {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        parts.port = port == 443 ? nil : port
        parts.path = path
        parts.queryItems = query.isEmpty ? nil : query
        return parts.url!
    }
}
