import Foundation
import Security

/// Remembered passwords, one per KVM.
enum Keychain {
    private static func query(_ host: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "dev.tengis.perihelion", kSecAttrAccount: host]
    }

    static func password(for host: String) -> String? {
        var item: CFTypeRef?
        let q = query(host).merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func set(_ password: String?, for host: String) {
        SecItemDelete(query(host) as CFDictionary)
        guard let password else { return }
        let q = query(host).merging([kSecValueData: Data(password.utf8)]) { $1 }
        SecItemAdd(q as CFDictionary, nil)
    }
}
