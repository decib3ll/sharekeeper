import Foundation
import Testing
@testable import ShareKeeper

struct ConfigurationCryptoTests {
    @Test func rejectsInvalidEnvelopeParametersBeforeRunningKDF() throws {
        let shareID = UUID()
        let share = makeTestShare(id: shareID, host: "envelope.local", sharePaths: ["Envelope"])
        let envelope = try ConfigurationCrypto.encryptCredentials(
            [shareID: "top-secret-password"],
            passphrase: "correct horse battery",
            shares: [share]
        )

        var badIterations = envelope
        badIterations.kdf.iterations = 50_000_000
        #expect(throws: ConfigurationTransferError.self) {
            try badIterations.validatedComponents()
        }

        var tooFewIterations = envelope
        tooFewIterations.kdf.iterations = 100
        #expect(throws: ConfigurationTransferError.self) {
            try tooFewIterations.validatedComponents()
        }

        var badAlgorithm = envelope
        badAlgorithm.algorithm = "AES-128-CBC"
        #expect(throws: ConfigurationTransferError.self) {
            try badAlgorithm.validatedComponents()
        }

        var badNonce = envelope
        badNonce.nonce = Data([1, 2, 3]).base64EncodedString()
        #expect(throws: ConfigurationTransferError.self) {
            try badNonce.validatedComponents()
        }

        var badBase64 = envelope
        badBase64.kdf.salt = "not-valid-base64!!!"
        #expect(throws: ConfigurationTransferError.self) {
            try badBase64.validatedComponents()
        }
    }

    @Test func encryptDecryptTamperAndAADMismatchBehavior() throws {
        let idA = UUID()
        let idB = UUID()
        let secretA = "SuperSecret-Alpha-99"
        let secretB = "SuperSecret-Beta-42"
        let passphrase = "correct-horse-battery-staple"
        let shareA = makeTestShare(id: idA, host: "alpha.local", sharePaths: ["Alpha"], username: "alice")
        let shareB = makeTestShare(id: idB, host: "beta.local", sharePaths: ["Beta"], username: "bob")

        let envelope = try ConfigurationCrypto.encryptCredentials(
            [idA: secretA, idB: secretB],
            passphrase: passphrase,
            format: ConfigurationDocument.formatIdentifier,
            version: 1,
            shares: [shareA, shareB]
        )

        // Plaintext passwords must not appear anywhere in encoded envelope.
        let envelopeJSON = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
        #expect(!envelopeJSON.contains(secretA))
        #expect(!envelopeJSON.contains(secretB))
        #expect(!envelopeJSON.contains(passphrase))

        // Correct passphrase & AAD (even with shares passed in opposite order) decrypts cleanly.
        let decrypted = try ConfigurationCrypto.decryptCredentials(
            from: envelope,
            passphrase: passphrase,
            format: ConfigurationDocument.formatIdentifier,
            version: 1,
            shares: [shareB, shareA]
        )
        #expect(decrypted[idA] == secretA)
        #expect(decrypted[idB] == secretB)

        // Wrong passphrase fails with generic decryptionFailed.
        do {
            _ = try ConfigurationCrypto.decryptCredentials(
                from: envelope,
                passphrase: "wrong-passphrase-entirely",
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, shareB]
            )
            Issue.record("Expected wrong passphrase to fail")
        } catch let error as ConfigurationTransferError {
            #expect(error == .decryptionFailed)
            #expect(error.localizedDescription == "The passphrase is incorrect or the encrypted credentials are damaged.")
        }

        // Tampered ciphertext produces the exact same generic error.
        var tamperedCiphertext = envelope
        var cipherBytes = try #require(Data(base64Encoded: envelope.ciphertext))
        cipherBytes[0] ^= 0xFF
        tamperedCiphertext.ciphertext = cipherBytes.base64EncodedString()
        do {
            _ = try ConfigurationCrypto.decryptCredentials(
                from: tamperedCiphertext,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, shareB]
            )
            Issue.record("Expected tampered ciphertext to fail")
        } catch let error as ConfigurationTransferError {
            #expect(error == .decryptionFailed)
            #expect(error.localizedDescription == "The passphrase is incorrect or the encrypted credentials are damaged.")
        }

        // Tampered authentication tag fails.
        var tamperedTag = envelope
        var tagBytes = try #require(Data(base64Encoded: envelope.tag))
        tagBytes[0] ^= 0x01
        tamperedTag.tag = tagBytes.base64EncodedString()
        #expect(throws: ConfigurationTransferError.decryptionFailed) {
            try ConfigurationCrypto.decryptCredentials(
                from: tamperedTag,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, shareB]
            )
        }

        // AAD mismatch (moved envelope to different share UUIDs) fails.
        let differentID = UUID()
        let differentShare = makeTestShare(
            id: differentID,
            host: "alpha.local",
            sharePaths: ["Alpha"],
            username: "alice"
        )
        #expect(throws: ConfigurationTransferError.decryptionFailed) {
            try ConfigurationCrypto.decryptCredentials(
                from: envelope,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [shareA, differentShare]
            )
        }

        // AAD mismatch (same UUID but changed destination) fails.
        var movedShare = shareA
        movedShare.host = "attacker.local"
        #expect(throws: ConfigurationTransferError.decryptionFailed) {
            try ConfigurationCrypto.decryptCredentials(
                from: envelope,
                passphrase: passphrase,
                format: ConfigurationDocument.formatIdentifier,
                version: 1,
                shares: [movedShare, shareB]
            )
        }
    }
}
