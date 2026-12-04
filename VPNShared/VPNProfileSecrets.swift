import Foundation
import Security

struct VPNProfileSecrets {
    let accessGroup: String
    private let service = "com.pzb.ruwac.ios.openvpn-profile"

    func store(_ reviewedProfile: Data) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: UUID().uuidString,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecReturnPersistentRef as String: true,
            kSecValueData as String: reviewedProfile
        ]
        var result: CFTypeRef?
        let status = SecItemAdd(query as CFDictionary, &result)
        guard status == errSecSuccess, let reference = result as? Data else { throw Failure.unavailable(status) }
        return reference
    }

    func load(_ reference: Data) throws -> Data {
        var search = query(for: reference)
        search[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(search as CFDictionary, &result)
        guard status == errSecSuccess, let profile = result as? Data else { throw Failure.unavailable(status) }
        return profile
    }

    func remove(_ reference: Data) throws {
        let status = SecItemDelete(query(for: reference) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.unavailable(status) }
    }

    private func query(for reference: Data) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: accessGroup,
            kSecValuePersistentRef as String: reference
        ]
    }

    enum Failure: Error { case unavailable(OSStatus) }
}
