import Foundation
import os
import Security
import Testing
@testable import ShareKeeper

private final class MockKeychainBackend: KeychainBackend {
    struct StoredRecord: Sendable {
        let attributes: [String: String]
        let boolAttributes: [String: Bool]
        let accessibility: String?
        let data: Data
    }

    struct State: Sendable {
        var entitled: Bool
        var forceMissingEntitlementError = false
        var simulateDuplicateAddOnce = false
        var dataProtectionItems: [String: StoredRecord] = [:]
        var legacyItems: [String: StoredRecord] = [:]
        var operations: [String] = []
    }

    private let state: OSAllocatedUnfairLock<State>

    init(entitled: Bool) {
        self.state = OSAllocatedUnfairLock(initialState: State(entitled: entitled))
    }

    func setForceMissingEntitlementError(_ enabled: Bool) {
        state.withLock { $0.forceMissingEntitlementError = enabled }
    }

    func setSimulateDuplicateAddOnce(_ enabled: Bool) {
        state.withLock { $0.simulateDuplicateAddOnce = enabled }
    }

    func seedLegacyItem(service: String, account: String, password: String) {
        let key = "\(service)|\(account)"
        state.withLock {
            $0.legacyItems[key] = StoredRecord(
                attributes: ["service": service, "account": account],
                boolAttributes: [:],
                accessibility: nil,
                data: Data(password.utf8)
            )
        }
    }

    func seedDataProtectionItem(service: String, account: String, password: String) {
        let key = "\(service)|\(account)"
        state.withLock {
            $0.dataProtectionItems[key] = StoredRecord(
                attributes: ["service": service, "account": account],
                boolAttributes: [:],
                accessibility: nil,
                data: Data(password.utf8)
            )
        }
    }

    func recordedOperations() -> [String] {
        state.withLock { $0.operations }
    }

    func dataProtectionRecord(service: String, account: String) -> StoredRecord? {
        state.withLock { $0.dataProtectionItems["\(service)|\(account)"] }
    }

    func legacyRecord(service: String, account: String) -> StoredRecord? {
        state.withLock { $0.legacyItems["\(service)|\(account)"] }
    }

    func hasDataProtectionEntitlement() -> Bool {
        state.withLock { $0.entitled }
    }

    func copyMatching(_ query: CFDictionary) -> (status: OSStatus, result: CFTypeRef?) {
        let dict = query as NSDictionary
        let service = dict[kSecAttrService as String] as? String ?? ""
        let account = dict[kSecAttrAccount as String] as? String ?? ""
        let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
        let key = "\(service)|\(account)"

        return state.withLock { current in
            current.operations.append("copyMatching:\(isDP ? "dp" : "legacy")")
            if isDP && current.forceMissingEntitlementError {
                return (errSecMissingEntitlement, nil)
            }
            let record = isDP ? current.dataProtectionItems[key] : current.legacyItems[key]
            guard let record else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, record.data as CFData)
        }
    }

    func add(_ attributes: CFDictionary) -> OSStatus {
        let dict = attributes as NSDictionary
        let service = dict[kSecAttrService as String] as? String ?? ""
        let account = dict[kSecAttrAccount as String] as? String ?? ""
        let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
        let accessibility = dict[kSecAttrAccessible as String] as? String
        let synchronizable = dict[kSecAttrSynchronizable as String] as? Bool
        let data = dict[kSecValueData as String] as? Data ?? Data()
        let label = dict[kSecAttrLabel as String] as? String ?? ""
        let key = "\(service)|\(account)"

        return state.withLock { current in
            current.operations.append("add:\(isDP ? "dp" : "legacy")")
            if isDP && current.forceMissingEntitlementError {
                return errSecMissingEntitlement
            }
            if current.simulateDuplicateAddOnce {
                current.simulateDuplicateAddOnce = false
                current.legacyItems[key] = StoredRecord(
                    attributes: ["service": service, "account": account],
                    boolAttributes: [:],
                    accessibility: nil,
                    data: Data("stale".utf8)
                )
                return errSecDuplicateItem
            }

            var boolAttrs: [String: Bool] = [:]
            if let synchronizable {
                boolAttrs[kSecAttrSynchronizable as String] = synchronizable
            }
            let record = StoredRecord(
                attributes: [
                    "service": service,
                    "account": account,
                    "label": label
                ],
                boolAttributes: boolAttrs,
                accessibility: accessibility,
                data: data
            )

            if isDP {
                if current.dataProtectionItems[key] != nil {
                    return errSecDuplicateItem
                }
                current.dataProtectionItems[key] = record
            } else {
                if current.legacyItems[key] != nil {
                    return errSecDuplicateItem
                }
                current.legacyItems[key] = record
            }
            return errSecSuccess
        }
    }

    func update(_ query: CFDictionary, with attributesToUpdate: CFDictionary) -> OSStatus {
        let dict = query as NSDictionary
        let updates = attributesToUpdate as NSDictionary
        let service = dict[kSecAttrService as String] as? String ?? ""
        let account = dict[kSecAttrAccount as String] as? String ?? ""
        let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
        let updatedData = updates[kSecValueData as String] as? Data
        let updatedLabel = updates[kSecAttrLabel as String] as? String
        let updatedAccessibility = updates[kSecAttrAccessible as String] as? String
        let key = "\(service)|\(account)"

        return state.withLock { current in
            current.operations.append("update:\(isDP ? "dp" : "legacy")")
            if isDP && current.forceMissingEntitlementError {
                return errSecMissingEntitlement
            }
            let existing = isDP ? current.dataProtectionItems[key] : current.legacyItems[key]
            guard let existing else {
                return errSecItemNotFound
            }
            let newData = updatedData ?? existing.data
            var newAttrs = existing.attributes
            if let updatedLabel {
                newAttrs["label"] = updatedLabel
            }
            let updated = StoredRecord(
                attributes: newAttrs,
                boolAttributes: existing.boolAttributes,
                accessibility: updatedAccessibility ?? existing.accessibility,
                data: newData
            )
            if isDP {
                current.dataProtectionItems[key] = updated
            } else {
                current.legacyItems[key] = updated
            }
            return errSecSuccess
        }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        let dict = query as NSDictionary
        let service = dict[kSecAttrService as String] as? String ?? ""
        let account = dict[kSecAttrAccount as String] as? String ?? ""
        let isDP = (dict[kSecUseDataProtectionKeychain as String] as? Bool) == true
        let key = "\(service)|\(account)"

        return state.withLock { current in
            current.operations.append("delete:\(isDP ? "dp" : "legacy")")
            if isDP && current.forceMissingEntitlementError {
                return errSecMissingEntitlement
            }
            if isDP {
                return current.dataProtectionItems.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
            } else {
                return current.legacyItems.removeValue(forKey: key) != nil ? errSecSuccess : errSecItemNotFound
            }
        }
    }
}

struct KeychainServiceTests {
    @Test func usesDataProtectionKeychainWithThisDeviceOnlyWhenEntitled() throws {
        let backend = MockKeychainBackend(entitled: true)
        let serviceName = "org.codeberg.bell.sharekeeper.test"
        let keychain = KeychainService(serviceName: serviceName, backend: backend)
        let shareID = UUID()

        try keychain.savePassword("first-secret", for: shareID)

        // Update-first pattern: tries update before add, never calls copyMatching on write.
        #expect(backend.recordedOperations() == ["update:dp", "add:dp", "delete:legacy"])
        let record = try #require(backend.dataProtectionRecord(service: serviceName, account: shareID.uuidString))
        #expect(record.accessibility == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(record.boolAttributes[kSecAttrSynchronizable as String] == false)
        #expect(try keychain.loadPassword(for: shareID) == "first-secret")

        // Updating an existing item updates in place without add.
        try keychain.savePassword("updated-secret", for: shareID)
        #expect(try keychain.loadPassword(for: shareID) == "updated-secret")

        try keychain.deletePassword(for: shareID)
        #expect(try keychain.loadPassword(for: shareID) == nil)
    }

    @Test func omitsAccessibilityAttributeWhenTargetingLegacyLoginKeychain() throws {
        let backend = MockKeychainBackend(entitled: false)
        let serviceName = "org.codeberg.bell.sharekeeper.test"
        let keychain = KeychainService(serviceName: serviceName, backend: backend)
        let shareID = UUID()

        try keychain.savePassword("legacy-secret", for: shareID)

        #expect(backend.recordedOperations() == ["update:legacy", "add:legacy"])
        let record = try #require(backend.legacyRecord(service: serviceName, account: shareID.uuidString))
        #expect(record.accessibility == nil)
        #expect(try keychain.loadPassword(for: shareID) == "legacy-secret")

        try keychain.deletePassword(for: shareID)
        #expect(try keychain.loadPassword(for: shareID) == nil)
    }

    @Test func fallsBackToLegacyLoginKeychainOnMissingEntitlementStatus() throws {
        let backend = MockKeychainBackend(entitled: true)
        backend.setForceMissingEntitlementError(true)
        let serviceName = "org.codeberg.bell.sharekeeper.test"
        let keychain = KeychainService(serviceName: serviceName, backend: backend)
        let shareID = UUID()

        try keychain.savePassword("fallback-secret", for: shareID)

        let record = try #require(backend.legacyRecord(service: serviceName, account: shareID.uuidString))
        #expect(record.accessibility == nil)
        #expect(try keychain.loadPassword(for: shareID) == "fallback-secret")

        try keychain.deletePassword(for: shareID)
        #expect(try keychain.loadPassword(for: shareID) == nil)
    }

    @Test func migratesLegacyLoginKeychainCredentialToDataProtectionKeychainOnLoad() throws {
        let backend = MockKeychainBackend(entitled: true)
        let serviceName = "org.codeberg.bell.sharekeeper.test"
        let shareID = UUID()
        backend.seedLegacyItem(service: serviceName, account: shareID.uuidString, password: "migrated-secret")

        let keychain = KeychainService(serviceName: serviceName, backend: backend)
        let loaded = try keychain.loadPassword(for: shareID)

        #expect(loaded == "migrated-secret")
        #expect(backend.dataProtectionRecord(service: serviceName, account: shareID.uuidString)?.data == Data("migrated-secret".utf8))
        #expect(backend.legacyRecord(service: serviceName, account: shareID.uuidString) == nil)
    }

    @Test func handlesDuplicateItemRaceByRetryingUpdate() throws {
        let backend = MockKeychainBackend(entitled: false)
        backend.setSimulateDuplicateAddOnce(true)
        let serviceName = "org.codeberg.bell.sharekeeper.test"
        let keychain = KeychainService(serviceName: serviceName, backend: backend)
        let shareID = UUID()

        try keychain.savePassword("raced-secret", for: shareID)

        #expect(backend.recordedOperations() == ["update:legacy", "add:legacy", "update:legacy"])
        #expect(try keychain.loadPassword(for: shareID) == "raced-secret")
    }

    @Test func upgradesExistingDataProtectionItemToDeviceOnlyAccessibilityOnSave() throws {
        let backend = MockKeychainBackend(entitled: true)
        let serviceName = "org.codeberg.bell.sharekeeper.test"
        let shareID = UUID()
        backend.seedDataProtectionItem(service: serviceName, account: shareID.uuidString, password: "old-secret")

        let keychain = KeychainService(serviceName: serviceName, backend: backend)
        try keychain.savePassword("new-secret", for: shareID)

        let record = try #require(backend.dataProtectionRecord(service: serviceName, account: shareID.uuidString))
        #expect(record.accessibility == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(record.data == Data("new-secret".utf8))
        #expect(try keychain.loadPassword(for: shareID) == "new-secret")
    }
}
