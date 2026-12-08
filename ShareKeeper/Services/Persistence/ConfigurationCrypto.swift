import CommonCrypto
import CryptoKit
import Foundation

/// Authenticated credential encryption and decryption using PBKDF2-HMAC-SHA256 + AES-256-GCM.
nonisolated enum ConfigurationCrypto {
    private nonisolated struct CredentialPayload: Codable {
        var credentials: [String: String]
    }

    static func makeAuthenticatedData(
        format: String,
        version: Int,
        shares: [ShareConfig]
    ) -> Data {
        Data("\(format)|v\(version)|\(shareBindingDigest(shares))".utf8)
    }

    /// Canonical digest of each share's credential-relevant identity. Binding this
    /// into authenticated data prevents an exported credential from being moved to
    /// a different destination, username, or guest mode by editing the plaintext file.
    static func shareBindingDigest(_ shares: [ShareConfig]) -> String {
        let bindings = shares.map { share -> String in
            let host = share.normalizedHost
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .lowercased()
            let paths = share.targetPaths
                .map(ShareProtocol.normalizeSharePathInput)
                .sorted()
                .joined(separator: "/")
            return [
                share.id.uuidString.uppercased(),
                share.protocolType.rawValue,
                host,
                String(share.effectivePort),
                paths,
                share.trimmedUsername,
                share.isGuestOrAnonymous ? "guest" : "authenticated"
            ].joined(separator: "|")
        }
        .sorted()
        .joined(separator: "\n")
        let digest = SHA256.hash(data: Data(bindings.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func encryptCredentials(
        _ credentials: [UUID: String],
        passphrase: String,
        format: String = ConfigurationDocument.formatIdentifier,
        version: Int = ConfigurationDocument.currentVersion,
        shares: [ShareConfig]
    ) throws -> ConfigurationCredentialEnvelope {
        guard passphrase.count >= ConfigurationCredentialEnvelope.minimumPassphraseLength else {
            throw ConfigurationTransferError.passphraseTooShort(
                minimumLength: ConfigurationCredentialEnvelope.minimumPassphraseLength
            )
        }

        let saltData = try randomBytes(count: ConfigurationCredentialEnvelope.saltLength)
        let iterations = ConfigurationCredentialEnvelope.defaultIterations
        let key = try deriveKey(passphrase: passphrase, salt: saltData, iterations: iterations)

        let stringKeyed = Dictionary(
            uniqueKeysWithValues: credentials.map { ($0.key.uuidString.uppercased(), $0.value) }
        )
        let payload = CredentialPayload(credentials: stringKeyed)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintextData = try encoder.encode(payload)
        var plaintextBytes = [UInt8](plaintextData)
        defer { zeroBytes(&plaintextBytes) }

        let nonce = AES.GCM.Nonce()
        let aad = makeAuthenticatedData(format: format, version: version, shares: shares)

        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.seal(plaintextBytes, using: key, nonce: nonce, authenticating: aad)
        } catch {
            throw ConfigurationTransferError.encryptionFailed(error.localizedDescription)
        }

        return ConfigurationCredentialEnvelope(
            version: ConfigurationCredentialEnvelope.currentVersion,
            algorithm: ConfigurationCredentialEnvelope.supportedAlgorithm,
            kdf: ConfigurationCredentialEnvelope.KDFParameters(
                algorithm: ConfigurationCredentialEnvelope.supportedKDFAlgorithm,
                salt: saltData.base64EncodedString(),
                iterations: iterations
            ),
            nonce: Data(nonce).base64EncodedString(),
            ciphertext: sealedBox.ciphertext.base64EncodedString(),
            tag: sealedBox.tag.base64EncodedString()
        )
    }

    static func decryptCredentials(
        from envelope: ConfigurationCredentialEnvelope,
        passphrase: String,
        format: String = ConfigurationDocument.formatIdentifier,
        version: Int = ConfigurationDocument.currentVersion,
        shares: [ShareConfig]
    ) throws -> [UUID: String] {
        let components = try envelope.validatedComponents()
        guard !passphrase.isEmpty else {
            throw ConfigurationTransferError.decryptionFailed
        }

        let key = try deriveKey(
            passphrase: passphrase,
            salt: components.salt,
            iterations: components.iterations
        )

        let aad = makeAuthenticatedData(format: format, version: version, shares: shares)

        var plaintextData: Data
        do {
            let nonce = try AES.GCM.Nonce(data: components.nonce)
            let sealedBox = try AES.GCM.SealedBox(
                nonce: nonce,
                ciphertext: components.ciphertext,
                tag: components.tag
            )
            plaintextData = try AES.GCM.open(sealedBox, using: key, authenticating: aad)
        } catch {
            throw ConfigurationTransferError.decryptionFailed
        }

        defer {
            zeroData(&plaintextData)
        }

        let payload: CredentialPayload
        do {
            payload = try JSONDecoder().decode(CredentialPayload.self, from: plaintextData)
        } catch {
            throw ConfigurationTransferError.decryptionFailed
        }

        var result: [UUID: String] = [:]
        result.reserveCapacity(payload.credentials.count)
        for (rawID, password) in payload.credentials {
            guard let uuid = UUID(uuidString: rawID) else {
                throw ConfigurationTransferError.decryptionFailed
            }
            result[uuid] = password
        }
        return result
    }

    // MARK: - Helpers

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            zeroBytes(&bytes)
            throw ConfigurationTransferError.encryptionFailed(
                String(localized: "Unable to generate cryptographic random bytes (\(status)).")
            )
        }
        let data = Data(bytes)
        zeroBytes(&bytes)
        return data
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        var passphraseBytes = Array(passphrase.utf8)
        defer { zeroBytes(&passphraseBytes) }

        var derivedKey = [UInt8](repeating: 0, count: ConfigurationCredentialEnvelope.keyLength)
        defer { zeroBytes(&derivedKey) }

        let status: CCCryptorStatus = passphraseBytes.withUnsafeBufferPointer { passPtr in
            salt.withUnsafeBytes { saltRawPtr in
                let saltPtr = saltRawPtr.bindMemory(to: UInt8.self).baseAddress
                let passBase = passPtr.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) }
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passBase,
                    passPtr.count,
                    saltPtr,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derivedKey,
                    derivedKey.count
                )
            }
        }

        guard status == kCCSuccess else {
            throw ConfigurationTransferError.encryptionFailed(
                String(localized: "Key derivation failed (\(status)).")
            )
        }

        return SymmetricKey(data: derivedKey)
    }

    private static func zeroBytes(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        let count = bytes.count
        bytes.withUnsafeMutableBytes { rawBuffer in
            if let baseAddress = rawBuffer.baseAddress {
                _ = memset_s(baseAddress, count, 0, count)
            }
        }
    }

    private static func zeroData(_ data: inout Data) {
        guard !data.isEmpty else { return }
        let count = data.count
        data.withUnsafeMutableBytes { rawBuffer in
            if let baseAddress = rawBuffer.baseAddress {
                _ = memset_s(baseAddress, count, 0, count)
            }
        }
    }
}
