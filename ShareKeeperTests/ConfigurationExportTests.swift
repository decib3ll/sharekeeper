import Foundation
import Testing
@testable import ShareKeeper

struct ConfigurationExportTests {
    @Test func defaultExportExcludesCredentialsAndNeverReadsKeychain() async throws {
        let tempDir = try makeTestTempDirectory(name: "ExportDefault")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let share = makeTestShare(displayName: "Work", sharePaths: ["Work"])
        let guestShare = makeTestShare(
            displayName: "Public",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        let secret = "UltraSecretPassword123!"

        _ = await harness.engine.addOrUpdateShare(share, password: secret)
        _ = await harness.engine.addOrUpdateShare(guestShare, password: nil)

        let loadsBeforeExport = harness.keychain.loadCallCount()
        let exportURL = tempDir.appendingPathComponent("export-default.json")
        let exportResult = await harness.engine.exportConfiguration(
            to: exportURL,
            includePreferences: true,
            includeCredentials: false,
            passphrase: nil
        )

        let output = try exportResult.get()
        #expect(output.shareCount == 2)
        #expect(output.includedCredentialCount == 0)
        #expect(harness.keychain.loadCallCount() == loadsBeforeExport)

        let rawText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawText.contains(secret))

        let decoded = try ConfigurationDocument.makeDecoder().decode(ConfigurationDocument.self, from: output.data)
        #expect(decoded.credentialEnvelope == nil)
        #expect(decoded.shares.count == 2)

        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPermissions == 0o600)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.logs.contains { $0.message == "Exported configuration (credentials excluded)" })
    }

    @Test func encryptedExportSkipsMissingPasswordsAndExcludesPlaintextSecrets() async throws {
        let tempDir = try makeTestTempDirectory(name: "ExportEncrypted")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let withPassword = makeTestShare(displayName: "WithCred", sharePaths: ["One"])
        let withoutPassword = makeTestShare(displayName: "NoCred", host: "other.local", sharePaths: ["Two"])
        let guestShare = makeTestShare(
            displayName: "Guest",
            host: "guest.local",
            sharePaths: ["Pub"],
            username: "",
            isGuestOrAnonymous: true
        )

        let secret = "S3cr3t-Export-Value!"
        let passphrase = "long-passphrase-for-export"

        _ = await harness.engine.addOrUpdateShare(withPassword, password: secret)
        _ = await harness.engine.addOrUpdateShare(withoutPassword, password: nil)
        _ = await harness.engine.addOrUpdateShare(guestShare, password: nil)

        // Short passphrase must be rejected.
        let shortResult = await harness.engine.makeConfigurationExport(
            includePreferences: false,
            includeCredentials: true,
            passphrase: "short"
        )
        #expect(shortResult == .failure(.passphraseTooShort(minimumLength: 12)))

        let exportURL = tempDir.appendingPathComponent("export-encrypted.json")
        let exportResult = await harness.engine.exportConfiguration(
            to: exportURL,
            includePreferences: false,
            includeCredentials: true,
            passphrase: passphrase
        )
        let output = try exportResult.get()
        #expect(output.shareCount == 3)
        #expect(output.includedPreferences == false)
        #expect(output.includedCredentialCount == 1)
        #expect(output.skippedCredentialCount == 1)

        let rawText = try String(contentsOf: exportURL, encoding: .utf8)
        #expect(!rawText.contains(secret))
        #expect(!rawText.contains(passphrase))

        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        let posixPermissions = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(posixPermissions == 0o600)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.logs.contains { $0.message == "Exported configuration with encrypted credentials" })
        #expect(snapshot.logs.allSatisfy { !$0.message.contains(secret) && !$0.message.contains(passphrase) })
    }

    @Test func exportAndImportStripEmbeddedURLCredentialsFromHost() async throws {
        let tempDir = try makeTestTempDirectory(name: "ExportHostSanitization")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let leakedSecret = "Super-Secret-Host-Password"
        let exportedShare = makeTestShare(
            displayName: "Sanitized Export",
            host: "smb://alice:\(leakedSecret)@nas.local:1445/Media",
            username: "alice",
            isAutoReconnectPaused: true
        )
        try await harness.configStore.saveShares([exportedShare])
        await harness.engine.loadInitialStateIfNeeded()

        let exportOutput = try await harness.engine.makeConfigurationExport(
            includePreferences: false,
            includeCredentials: false,
            passphrase: nil
        ).get()
        let exportText = String(decoding: exportOutput.data, as: UTF8.self)
        #expect(!exportText.contains(leakedSecret))
        #expect(!exportText.contains("alice:"))
        let exportedDocument = try ConfigurationDocument.makeDecoder().decode(
            ConfigurationDocument.self,
            from: exportOutput.data
        )
        #expect(exportedDocument.shares[0].host == "nas.local")
        #expect(exportedDocument.shares[0].portOverride == 1445)

        let importedShare = makeTestShare(
            displayName: "Sanitized Import",
            host: "smb://bob:\(leakedSecret)@import.local:8443/Vault",
            sharePaths: ["Vault"],
            username: "bob",
            isGuestOrAnonymous: true,
            isAutoReconnectPaused: true
        )
        let importDocument = makeTestDocument(shares: [importedShare], preferences: nil)
        let importData = try ConfigurationDocument.makeEncoder().encode(importDocument)

        let preview = try await harness.engine.previewConfigurationImport(
            data: importData,
            passphrase: nil
        ).get()
        #expect(preview.items[0].parsedShare?.host == "import.local")
        #expect(preview.items[0].parsedShare?.portOverride == 8443)
        #expect(!preview.items[0].rawDestinationSummary.contains(leakedSecret))
        #expect(preview.canImport)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        let snapshot = await harness.currentSnapshot()
        let importedResult = try #require(snapshot.shares.first { $0.displayName == "Sanitized Import" })
        #expect(importedResult.host == "import.local")
        #expect(importedResult.portOverride == 8443)
        #expect(snapshot.logs.allSatisfy { !$0.message.contains(leakedSecret) })
    }
}
