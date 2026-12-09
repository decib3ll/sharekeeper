import Foundation
import os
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

/// Low-level `Security.framework` operations abstracted for unit testing without mutating the user's Keychain.
protocol KeychainBackend: Sendable {
    nonisolated func hasDataProtectionEntitlement() -> Bool
    nonisolated func copyMatching(_ query: CFDictionary) -> (status: OSStatus, result: CFTypeRef?)
    nonisolated func add(_ attributes: CFDictionary) -> OSStatus
    nonisolated func update(_ query: CFDictionary, with attributesToUpdate: CFDictionary) -> OSStatus
    nonisolated func delete(_ query: CFDictionary) -> OSStatus
}

nonisolated struct SystemKeychainBackend: KeychainBackend {
    func hasDataProtectionEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else {
            return false
        }
        if let macAppID = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.application-identifier" as CFString,
            nil
        ) as? String, !macAppID.isEmpty {
            return true
        }
        if let appID = SecTaskCopyValueForEntitlement(
            task,
            "application-identifier" as CFString,
            nil
        ) as? String, !appID.isEmpty {
            return true
        }
        if let groups = SecTaskCopyValueForEntitlement(
            task,
            "keychain-access-groups" as CFString,
            nil
        ) as? [String], !groups.isEmpty {
            return true
        }
        return false
    }

    func copyMatching(_ query: CFDictionary) -> (status: OSStatus, result: CFTypeRef?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query, &result)
        return (status, result)
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        SecItemAdd(attributes, nil)
    }

    func update(_ query: CFDictionary, with attributesToUpdate: CFDictionary) -> OSStatus {
        SecItemUpdate(query, attributesToUpdate)
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        SecItemDelete(query)
    }
}

/// macOS `SecItem` Keychain wrapper.
///
/// Prefers the Data Protection Keychain (`kSecUseDataProtectionKeychain`) with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` when signed with the required
/// application-identifier / keychain-access-groups entitlements, and transparently
/// falls back to the legacy Login Keychain (without `kSecAttrAccessible`, which
/// macOS restricts to Data Protection / synchronizable items) for ad-hoc or
/// self-signed builds.
nonisolated struct KeychainService: KeychainStoring {
    private let serviceName: String
    private let prefersDataProtectionKeychain: Bool
    private let backend: any KeychainBackend

    init(
        serviceName: String = (Bundle.main.bundleIdentifier ?? "org.codeberg.bell.sharekeeper") + ".credentials",
        prefersDataProtectionKeychain: Bool? = nil,
        backend: any KeychainBackend = SystemKeychainBackend()
    ) {
        self.serviceName = serviceName
        self.prefersDataProtectionKeychain = prefersDataProtectionKeychain ?? backend.hasDataProtectionEntitlement()
        self.backend = backend
    }

    func savePassword(_ password: String, for shareID: UUID) throws {
        guard let passwordData = password.data(using: .utf8) else {
            AppLog.keychain.error("Could not encode a credential for share \(shareID.uuidString, privacy: .private).")
            throw KeychainError.encodingFailed
        }

        let account = shareID.uuidString
        if prefersDataProtectionKeychain {
            do {
                try saveToStore(account: account, passwordData: passwordData, dataProtection: true)
                // Clean up any pre-existing legacy Login Keychain entry after storing in DP Keychain.
                try? deleteFromStore(account: account, dataProtection: false)
                return
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Fall back to the legacy Login Keychain when Data Protection entitlements are absent.
                AppLog.keychain.debug("Data Protection Keychain unavailable; falling back to the login Keychain.")
            }
        }

        try saveToStore(account: account, passwordData: passwordData, dataProtection: false)
    }

    func loadPassword(for shareID: UUID) throws -> String? {
        let account = shareID.uuidString
        if prefersDataProtectionKeychain {
            do {
                if let password = try loadFromStore(account: account, dataProtection: true) {
                    return password
                }
                if let legacyPassword = try loadFromStore(account: account, dataProtection: false) {
                    // Best-effort migration of legacy Login Keychain credentials into DP Keychain.
                    if let legacyData = legacyPassword.data(using: .utf8) {
                        do {
                            try saveToStore(account: account, passwordData: legacyData, dataProtection: true)
                            try? deleteFromStore(account: account, dataProtection: false)
                        } catch {
                            // Keep returning the loaded credential even if migration cannot complete.
                            AppLog.keychain.error(
                                "Could not migrate a saved credential into the Data Protection Keychain: \(error.localizedDescription, privacy: .private)"
                            )
                        }
                    }
                    return legacyPassword
                }
                AppLog.keychain.debug("No saved credential found for share \(shareID.uuidString, privacy: .private).")
                return nil
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Fall back to the legacy Login Keychain when Data Protection entitlements are absent.
                AppLog.keychain.debug("Data Protection Keychain unavailable; reading from the login Keychain.")
            }
        }

        return try loadFromStore(account: account, dataProtection: false)
    }

    func deletePassword(for shareID: UUID) throws {
        AppLog.keychain.debug("Deleting saved credential for share \(shareID.uuidString, privacy: .private).")
        let account = shareID.uuidString
        if prefersDataProtectionKeychain {
            do {
                try deleteFromStore(account: account, dataProtection: true)
            } catch KeychainError.unexpectedStatus(errSecMissingEntitlement) {
                // Ignore missing entitlement and still clear any legacy entry.
            } catch {
                // Always clear any legacy entry before surfacing the DP failure.
                try? deleteFromStore(account: account, dataProtection: false)
                throw error
            }
        }
        try deleteFromStore(account: account, dataProtection: false)
    }

    // MARK: - Helpers

    private func baseQuery(account: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        }
        return query
    }

    private func saveToStore(account: String, passwordData: Data, dataProtection: Bool) throws {
        let query = baseQuery(account: account, dataProtection: dataProtection)
        let label = "ShareKeeper (\(account))"
        var attributesToUpdate: [String: Any] = [
            kSecValueData as String: passwordData,
            kSecAttrLabel as String: label
        ]
        if dataProtection {
            // Refresh accessibility too, so items created by older builds converge on
            // the same device-only protection.
            attributesToUpdate[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let updateStatus = backend.update(query as CFDictionary, with: attributesToUpdate as CFDictionary)
        switch updateStatus {
        case errSecSuccess:
            return

        case errSecItemNotFound:
            var newItem = query
            newItem[kSecValueData as String] = passwordData
            newItem[kSecAttrLabel as String] = label
            if dataProtection {
                // `kSecAttrAccessible` only applies on macOS when `kSecUseDataProtectionKeychain`
                // or `kSecAttrSynchronizable` is true.
                newItem[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }

            let addStatus = backend.add(newItem as CFDictionary)
            if addStatus == errSecSuccess {
                return
            }
            if addStatus == errSecDuplicateItem {
                let retryStatus = backend.update(query as CFDictionary, with: attributesToUpdate as CFDictionary)
                guard retryStatus == errSecSuccess else {
                    throw KeychainError.unexpectedStatus(retryStatus)
                }
                return
            }
            throw KeychainError.unexpectedStatus(addStatus)

        default:
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    private func loadFromStore(account: String, dataProtection: Bool) throws -> String? {
        var query = baseQuery(account: account, dataProtection: dataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        let (status, item) = backend.copyMatching(query as CFDictionary)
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

    private func deleteFromStore(account: String, dataProtection: Bool) throws {
        let query = baseQuery(account: account, dataProtection: dataProtection)
        let status = backend.delete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
