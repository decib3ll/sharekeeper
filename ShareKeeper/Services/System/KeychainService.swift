import Foundation
import Security

nonisolated enum KeychainError: LocalizedError, Sendable {
    case encodingFailed
    case decodingFailed
    case unexpectedStatus(OSStatus)

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return String(localized: "Unable to encode password as UTF-8 data.")
        case .decodingFailed:
            return String(localized: "Unable to decode Keychain password data.")
        case let .unexpectedStatus(status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return String(localized: "Keychain error (\(status)): \(message)")
            }
            return String(localized: "Keychain error (\(status)).")
        }
    }
}

/// Standard macOS Login Keychain wrapper (no Data Protection Keychain or Access Groups)
/// so the app works with free Apple ID or self-signed local certificates.
nonisolated struct KeychainService: KeychainStoring {
    private let serviceName: String

    init(
        serviceName: String = (Bundle.main.bundleIdentifier ?? "org.codeberg.bell.sharekeeper") + ".credentials"
    ) {
        self.serviceName = serviceName
    }

    func savePassword(_ password: String, for shareID: UUID) throws {
        guard let passwordData = password.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }

        let account = shareID.uuidString
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        let existingStatus = SecItemCopyMatching(baseQuery as CFDictionary, nil)
        switch existingStatus {
        case errSecSuccess:
            let attributesToUpdate: [String: Any] = [
                kSecValueData as String: passwordData
            ]
            let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(updateStatus)
            }

        case errSecItemNotFound:
            var newItem = baseQuery
            newItem[kSecValueData as String] = passwordData
            newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            newItem[kSecAttrLabel as String] = "ShareKeeper (\(account))"

            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }

        default:
            throw KeychainError.unexpectedStatus(existingStatus)
        }
    }

    func loadPassword(for shareID: UUID) throws -> String? {
        try loadPassword(for: shareID, inService: serviceName)
    }

    func deletePassword(for shareID: UUID) throws {
        try deletePassword(for: shareID, inService: serviceName)
    }

    private func loadPassword(for shareID: UUID, inService service: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: shareID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let password = String(data: data, encoding: .utf8) else {
                throw KeychainError.decodingFailed
            }
            return password
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    private func deletePassword(for shareID: UUID, inService service: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: shareID.uuidString
        ]

        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
