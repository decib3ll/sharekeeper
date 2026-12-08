import Foundation
import Testing
@testable import ShareKeeper

struct ConfigurationDocumentTests {
    @Test func documentEncodeDecodeRoundTripAndToleratesUnknownKeys() throws {
        let share = makeTestShare(
            displayName: "NAS Media",
            protocolType: .smb,
            host: "nas.local",
            sharePaths: ["Media", "Backups"],
            username: "owen",
            isAutoReconnectPaused: true,
            retryPolicy: makeTestRetryPolicy(
                mode: .exponential,
                initialDelaySeconds: 15,
                maxDelaySeconds: 300,
                maxAttempts: 5
            )
        )
        var prefs = AppPreferences()
        prefs.watchdogInterval = .sixtySeconds
        prefs.notifications.isEnabled = true

        let document = makeTestDocument(
            exportedAt: Date(timeIntervalSince1970: 1_796_733_296),
            appVersion: "1.2.3",
            shares: [share],
            preferences: prefs,
            credentialEnvelope: nil
        )

        let data = try ConfigurationDocument.makeEncoder().encode(document)
        let rawObject = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(rawObject["format"] as? String == ConfigurationDocument.formatIdentifier)
        #expect(rawObject["version"] as? Int == 1)
        #expect(rawObject["credentialEnvelope"] is NSNull)

        let decoded = try ConfigurationDocument.makeDecoder().decode(ConfigurationDocument.self, from: data)
        #expect(decoded.format == ConfigurationDocument.formatIdentifier)
        #expect(decoded.version == 1)
        #expect(decoded.appVersion == "1.2.3")
        #expect(decoded.shares == [share])
        #expect(decoded.preferences == prefs)
        #expect(decoded.credentialEnvelope == nil)

        // Inject unknown keys at top-level and inside a share for forward compatibility.
        var mutableRoot = rawObject
        mutableRoot["futureTopLevelFlag"] = true
        if var sharesArray = mutableRoot["shares"] as? [[String: Any]], !sharesArray.isEmpty {
            sharesArray[0]["futureShareOption"] = "enabled"
            mutableRoot["shares"] = sharesArray
        }
        let extendedData = try JSONSerialization.data(withJSONObject: mutableRoot)
        let decodedExtended = try ConfigurationDocument.makeDecoder().decode(ConfigurationDocument.self, from: extendedData)
        #expect(decodedExtended.shares == [share])
    }

    @Test func rejectsUnsupportedVersionFormatMalformedAndOversizedDocuments() async throws {
        let tempDir = try makeTestTempDirectory(name: "ConfigDocValidation")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)

        // Malformed JSON
        let malformedResult = await harness.engine.previewConfigurationImport(
            data: Data("{not valid json".utf8),
            passphrase: nil
        )
        if case .failure(.malformedDocument) = malformedResult {
        } else {
            Issue.record("Expected malformedDocument error")
        }

        // Unsupported format
        let wrongFormatJSON = """
        {"format": "com.example.other", "version": 1, "shares": []}
        """
        let formatResult = await harness.engine.previewConfigurationImport(
            data: Data(wrongFormatJSON.utf8),
            passphrase: nil
        )
        #expect(formatResult == .failure(.unsupportedFormat("com.example.other")))

        // Unsupported version (> 1)
        let futureVersionJSON = """
        {"format": "\(ConfigurationDocument.formatIdentifier)", "version": 2, "shares": []}
        """
        let versionResult = await harness.engine.previewConfigurationImport(
            data: Data(futureVersionJSON.utf8),
            passphrase: nil
        )
        #expect(versionResult == .failure(.unsupportedVersion(2)))

        // > 5 MB file limit on read
        let oversizedFileURL = tempDir.appendingPathComponent("huge.json")
        let oversizedData = Data(repeating: 0x20, count: ConfigurationDocument.maxFileSizeBytes + 1)
        try oversizedData.write(to: oversizedFileURL)
        let readResult = await harness.engine.readConfigurationFile(at: oversizedFileURL)
        #expect(readResult == .failure(.fileTooLarge(maxMegabytes: 5)))

        // > 1,000 shares limit
        let manyShares = (0..<1_001).map { index in
            ["id": UUID().uuidString, "protocolType": "smb", "host": "nas-\(index).local", "sharePaths": ["Data"]]
        }
        let tooManyPayload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": manyShares
        ]
        let tooManyData = try JSONSerialization.data(withJSONObject: tooManyPayload)
        let tooManyResult = await harness.engine.previewConfigurationImport(data: tooManyData, passphrase: nil)
        #expect(tooManyResult == .failure(.tooManyShares(count: 1_001, limit: 1_000)))
    }
}
