import Foundation
import Testing
@testable import ShareKeeper

struct ConfigurationImportTests {
    @Test func previewFlagsDuplicatesInvalidSharesAndWarnings() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportPreviewWarnings")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let payload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": [
                [
                    "id": UUID().uuidString,
                    "displayName": "DupA",
                    "protocolType": "smb",
                    "host": "nas.local",
                    "sharePaths": ["Media"],
                    "isGuestOrAnonymous": true
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "DupB",
                    "protocolType": "smb",
                    "host": "NAS.LOCAL",
                    "sharePaths": ["/Media/"],
                    "isGuestOrAnonymous": true
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "BadProto",
                    "protocolType": "sftp",
                    "host": "sftp.local",
                    "sharePaths": ["files"]
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "BadPort",
                    "protocolType": "smb",
                    "host": "nas2.local",
                    "portOverride": 99999,
                    "sharePaths": ["files"]
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "MissingHost",
                    "protocolType": "smb",
                    "host": "   ",
                    "sharePaths": ["Share"]
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "MissingNFSPath",
                    "protocolType": "nfs",
                    "host": "nfs.local",
                    "sharePaths": []
                ],
                [
                    "id": UUID().uuidString,
                    "displayName": "",
                    "protocolType": "smb",
                    "host": "clamped.local",
                    "sharePaths": ["Vol", "/vol/"],
                    "isGuestOrAnonymous": true,
                    "wifiSSIDFilter": "OfficeWiFi",
                    "retryPolicy": [
                        "initialDelaySeconds": 99999,
                        "maxDelaySeconds": 0,
                        "maxAttempts": 500
                    ]
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: payload)
        let preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()

        #expect(preview.items.count == 7)
        #expect(preview.items[0].disposition == .invalid)
        #expect(preview.items[1].disposition == .invalid)
        #expect(preview.items[2].disposition == .invalid)
        #expect(preview.items[3].disposition == .invalid)
        #expect(preview.items[4].disposition == .invalid)
        #expect(preview.items[5].disposition == .invalid)

        let clampedItem = preview.items[6]
        #expect(clampedItem.isValidEntry)
        #expect(clampedItem.disposition == .new)
        #expect(clampedItem.warnings.contains { $0.contains("clamped") })
        #expect(clampedItem.warnings.contains { $0.contains("deduplicated") })
        #expect(clampedItem.warnings.contains { $0.contains("Display name is empty") })
        #expect(clampedItem.warnings.contains { $0.contains("Wi-Fi filter") })

        #expect(preview.canImport == false)
        #expect(preview.items[0].hasIntraFileDuplicateDestination)
        #expect(preview.items[1].hasIntraFileDuplicateDestination)
        #expect(preview.items[2].hasIntraFileDuplicateDestination == false)
        let dupChecklist = preview.checklist.first { $0.id == .duplicatesResolved }
        #expect(dupChecklist?.status == .failed)
    }

    @Test func hugeNumericFieldsAreRejectedWithoutCrashing() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportHugeNumbers")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let oversizedVersionPayload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": Int64.max,
            "shares": []
        ]
        let versionResult = await harness.engine.previewConfigurationImport(
            data: try JSONSerialization.data(withJSONObject: oversizedVersionPayload),
            passphrase: nil
        )
        switch versionResult {
        case let .failure(error):
            if case .unsupportedVersion = error {
            } else {
                Issue.record("Expected unsupportedVersion, got \(error)")
            }
        case .success:
            Issue.record("Expected oversized version to be rejected")
        }

        let oversizedPortPayload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": [
                [
                    "id": UUID().uuidString,
                    "displayName": "Oversized Port",
                    "protocolType": "smb",
                    "host": "huge.local",
                    "portOverride": Int64.max,
                    "sharePaths": ["Huge"],
                    "isGuestOrAnonymous": true
                ]
            ]
        ]
        let portPreview = try await harness.engine.previewConfigurationImport(
            data: try JSONSerialization.data(withJSONObject: oversizedPortPayload),
            passphrase: nil
        ).get()
        #expect(portPreview.items.count == 1)
        #expect(portPreview.items[0].isValidEntry == false)
        #expect(portPreview.canImport == false)
    }

    @Test func duplicateShareIdentifiersBlockImportEntirely() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportDuplicateIDs")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let duplicateID = UUID().uuidString
        let payload: [String: Any] = [
            "format": ConfigurationDocument.formatIdentifier,
            "version": 1,
            "shares": [
                [
                    "id": duplicateID,
                    "displayName": "First",
                    "protocolType": "smb",
                    "host": "first.local",
                    "sharePaths": ["First"],
                    "isGuestOrAnonymous": true
                ],
                [
                    "id": duplicateID,
                    "displayName": "Second",
                    "protocolType": "smb",
                    "host": "second.local",
                    "sharePaths": ["Second"],
                    "isGuestOrAnonymous": true
                ]
            ]
        ]

        let preview = try await harness.engine.previewConfigurationImport(
            data: try JSONSerialization.data(withJSONObject: payload),
            passphrase: nil
        ).get()

        #expect(preview.items.count == 2)
        #expect(preview.items.allSatisfy { !$0.isValidEntry })
        #expect(preview.items.allSatisfy { $0.hasIntraFileDuplicateIdentifier })
        #expect(preview.hasIntraFileDuplicates)
        #expect(preview.canImport == false)
        #expect(preview.checklist.first { $0.id == .duplicatesResolved }?.status == .failed)
    }

    @Test func mergeSkipsConflictsByDefaultAndPreservesExistingUUIDAndKeychainOnReplace() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportMergeReplace")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let existingID = UUID()
        let existingShare = makeTestShare(
            id: existingID,
            displayName: "Original",
            host: "nas.local",
            sharePaths: ["Projects"],
            username: "owen",
            isAutoReconnectPaused: false
        )
        _ = await harness.engine.addOrUpdateShare(existingShare, password: "local-keychain-password")

        // Export from another Mac with a different UUID for the same destination, excluding credentials.
        let importedID = UUID()
        let importedConflicting = makeTestShare(
            id: importedID,
            displayName: "Updated From Backup",
            host: "nas.local",
            sharePaths: ["Projects"],
            username: "owen",
            isAutoReconnectPaused: true
        )
        let document = makeTestDocument(shares: [importedConflicting], preferences: nil, credentialEnvelope: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(document)

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        #expect(preview.items.count == 1)
        #expect(preview.items[0].matchedExistingShareID == existingID)
        #expect(preview.items[0].disposition == .skip)
        #expect(preview.items[0].credentialStatus == .existingKeychainItem)

        // Default merge leaves existing share untouched.
        preview.setIncluded(false, forItemID: preview.items[0].id)
        #expect(preview.canImport == false)

        // Select Replace existing.
        preview.setIncluded(true, forItemID: preview.items[0].id)
        #expect(preview.items[0].disposition == .replaceExisting)
        #expect(preview.canImport == true)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.replacedCount == 1)
        #expect(result.addedCount == 0)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares.count == 1)
        #expect(snapshot.shares[0].id == existingID)
        #expect(snapshot.shares[0].displayName == "Updated From Backup")
        #expect(snapshot.shares[0].isAutoReconnectPaused == true)
        #expect(harness.keychain.storedPassword(for: existingID) == "local-keychain-password")
        #expect(harness.keychain.storedPassword(for: importedID) == nil)
    }

    @Test func newShareUUIDCollisionIsRemappedAndCredentialsFollowNewID() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportUUIDRemapTarget")
        defer { tempDir.cleanup() }

        // Source engine exports a share with ID `collidingID`.
        let sourceDir = try makeTestTempDirectory(name: "ImportUUIDRemapSource")
        defer { sourceDir.cleanup() }
        let sourceHarness = makeEngineHarness(tempDir: sourceDir)

        let collidingID = UUID()
        let exportedShare = makeTestShare(
            id: collidingID,
            displayName: "Imported Studio",
            host: "studio.local",
            sharePaths: ["Studio"],
            username: "editor"
        )
        _ = await sourceHarness.engine.addOrUpdateShare(exportedShare, password: "imported-studio-password")
        let exportOutput = try await sourceHarness.engine.makeConfigurationExport(
            includePreferences: false,
            includeCredentials: true,
            passphrase: "my-strong-passphrase-123"
        ).get()

        // Target engine already has a DIFFERENT share using the exact same UUID `collidingID`.
        let targetHarness = makeEngineHarness(tempDir: tempDir)
        let existingSameIDShare = makeTestShare(
            id: collidingID,
            displayName: "Existing Home",
            host: "home.local",
            sharePaths: ["Home"],
            username: "owen"
        )
        _ = await targetHarness.engine.addOrUpdateShare(existingSameIDShare, password: "existing-home-password")

        let preview = try await targetHarness.engine.previewConfigurationImport(
            data: exportOutput.data,
            passphrase: "my-strong-passphrase-123"
        ).get()

        #expect(preview.items.count == 1)
        #expect(preview.items[0].hasUUIDCollisionWithDifferentShare == true)
        #expect(preview.items[0].credentialStatus == .exportedCredential)
        #expect(preview.items[0].disposition == .new)
        #expect(preview.canImport)

        let result = await targetHarness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.addedCount == 1)

        let snapshot = await targetHarness.currentSnapshot()
        #expect(snapshot.shares.count == 2)
        let importedResultShare = try #require(snapshot.shares.first { $0.host == "studio.local" })
        #expect(importedResultShare.id != collidingID)
        #expect(targetHarness.keychain.storedPassword(for: collidingID) == "existing-home-password")
        #expect(targetHarness.keychain.storedPassword(for: importedResultShare.id) == "imported-studio-password")
    }

    @Test func missingCredentialsBlockImportUnlessEnteredOrExplicitlySkippedAndGuestRequiresNone() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportMissingCreds")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let protectedShare = makeTestShare(displayName: "Private", host: "priv.local", sharePaths: ["Docs"])
        let guestShare = makeTestShare(
            displayName: "Guest",
            host: "pub.local",
            sharePaths: ["Pub"],
            username: "",
            isGuestOrAnonymous: true
        )

        let doc = makeTestDocument(shares: [protectedShare, guestShare], preferences: nil, credentialEnvelope: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        #expect(preview.items[0].disposition == .needsCredentials)
        #expect(preview.items[0].credentialStatus == .missing)
        #expect(preview.items[1].disposition == .new)
        #expect(preview.items[1].credentialStatus == .notRequiredGuest)
        #expect(preview.canImport == false)

        // Direct apply without resolving credentials must be rejected by engine.
        let blockedApply = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(blockedApply.succeeded == false)
        #expect(await harness.currentSnapshot().shares.isEmpty)

        // Allow without credentials for row 0 -> passes with warning.
        preview.setAllowWithoutCredentials(true, forItemID: preview.items[0].id)
        #expect(preview.canImport == true)
        let allowedApply = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(allowedApply.succeeded)
        #expect(allowedApply.addedCount == 2)
        #expect(!allowedApply.warnings.isEmpty)
        #expect(harness.keychain.storedPassword(for: protectedShare.id) == nil)
        #expect(harness.keychain.storedPassword(for: guestShare.id) == nil)

        // Also test manual password entry on a fresh share.
        let manualShare = makeTestShare(displayName: "Manual", host: "manual.local", sharePaths: ["Vault"])
        let doc2 = makeTestDocument(shares: [manualShare], preferences: nil, credentialEnvelope: nil)
        var preview2 = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc2),
            passphrase: nil
        ).get()
        preview2.setHasManualPassword(true, forItemID: preview2.items[0].id)
        #expect(preview2.items[0].credentialStatus == .enteredManually)
        #expect(preview2.canImport)

        let manualResult = await harness.engine.applyConfigurationImport(
            preview2.makePlan(manualCredentials: [preview2.items[0].id: "entered-in-sheet"])
        )
        #expect(manualResult.succeeded)
        #expect(harness.keychain.storedPassword(for: manualShare.id) == "entered-in-sheet")
    }

    @Test func passphraseSkippedAllowsImportWithoutEncryptedCredentials() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportSkipPassphrase")
        defer { tempDir.cleanup() }

        let shareID = UUID()
        let share = makeTestShare(id: shareID, displayName: "Encrypted", host: "enc.local", sharePaths: ["Vault"])
        let envelope = try ConfigurationCrypto.encryptCredentials(
            [shareID: "hidden-pass"],
            passphrase: "valid-passphrase-123",
            shares: [share]
        )
        let doc = makeTestDocument(shares: [share], preferences: nil, credentialEnvelope: envelope)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        let harness = makeEngineHarness(tempDir: tempDir)
        let requiredResult = await harness.engine.previewConfigurationImport(data: data, passphrase: nil)
        #expect(requiredResult == .failure(.passphraseRequired))

        var skippedPreview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil,
            allowMissingDecryptedCredentials: true
        ).get()
        #expect(skippedPreview.skippedEncryptedCredentials == true)
        #expect(skippedPreview.items[0].disposition == .needsCredentials)
        skippedPreview.setAllowWithoutCredentials(true, forItemID: skippedPreview.items[0].id)
        #expect(skippedPreview.canImport == true)
    }

    @Test(.enabled(if: supportsPOSIXPermissionTests)) func keychainAndSharesRollBackWhenPersistenceFails() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportRollback")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let existingID = UUID()
        let existingShare = makeTestShare(id: existingID, displayName: "Existing", host: "old.local", sharePaths: ["Old"])
        _ = await harness.engine.addOrUpdateShare(existingShare, password: "old-password")

        let appDir = tempDir.appendingPathComponent("ShareKeeper", isDirectory: true)
        // Make Application Support/ShareKeeper read-only so atomic write of shares.json fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: appDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appDir.path) }

        let newID = UUID()
        let newShare = makeTestShare(id: newID, displayName: "New", host: "new.local", sharePaths: ["New"])
        let doc = makeTestDocument(shares: [newShare], preferences: nil, credentialEnvelope: nil)
        var preview = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc),
            passphrase: nil
        ).get()
        preview.setMode(.replaceAll)
        preview.setHasManualPassword(true, forItemID: preview.items[0].id)

        let result = await harness.engine.applyConfigurationImport(
            preview.makePlan(manualCredentials: [preview.items[0].id: "new-password"])
        )

        #expect(result.succeeded == false)
        if case .persistenceFailed = result.error {
        } else {
            Issue.record("Expected persistenceFailed error")
        }

        // Keychain & in-memory state must be rolled back completely.
        #expect(harness.keychain.storedPassword(for: existingID) == "old-password")
        #expect(harness.keychain.storedPassword(for: newID) == nil)
        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares == [existingShare])
    }

    @Test func replaceAllDeletesCredentialsOnlyForRemovedSharesAndUnmountsBestEffort() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportReplaceAllUnmount")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let keptID = UUID()
        let removedID = UUID()
        let keptShare = makeTestShare(id: keptID, displayName: "Kept", host: "kept.local", sharePaths: ["Kept"])
        let removedShare = makeTestShare(id: removedID, displayName: "Removed", host: "removed.local", sharePaths: ["Removed"])

        _ = await harness.engine.addOrUpdateShare(keptShare, password: "kept-password")
        _ = await harness.engine.addOrUpdateShare(removedShare, password: "removed-password")

        // Mark removedShare as mounted so replace-all attempts to unmount it.
        let removedMountURL = URL(fileURLWithPath: "/Volumes/Removed")
        harness.mounter.setVolumes([
            makeMountedVolume(
                mountPoint: removedMountURL,
                remountURL: URL(string: "smb://removed.local/Removed"),
                mountFromLocation: "//removed.local/Removed"
            )
        ])
        await harness.engine.reconcileAndMount(forceRetry: false)

        // Simulate unmount failure — import should still succeed with a warning.
        harness.mounter.setUnmountSucceeds(false)

        let incomingReplacement = makeTestShare(
            id: UUID(),
            displayName: "Kept Updated",
            host: "kept.local",
            sharePaths: ["Kept"],
            username: "alice"
        )
        let incomingAdded = makeTestShare(
            id: UUID(),
            displayName: "Brand New",
            host: "fresh.local",
            sharePaths: ["Fresh"],
            username: "bob",
            isGuestOrAnonymous: true
        )
        let doc = makeTestDocument(shares: [incomingReplacement, incomingAdded], preferences: nil, credentialEnvelope: nil)
        var preview = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc),
            passphrase: nil
        ).get()
        preview.setMode(.replaceAll)
        #expect(preview.canImport == true)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.replacedCount == 1)
        #expect(result.addedCount == 1)
        #expect(result.removedCount == 1)
        #expect(result.warnings.contains { $0.contains("Could not unmount") })

        #expect(harness.keychain.storedPassword(for: keptID) == "kept-password")
        #expect(harness.keychain.storedPassword(for: removedID) == nil)
        #expect(harness.mounter.recordedUnmountCalls().contains(removedMountURL.standardizedFileURL))

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares.count == 2)
        #expect(snapshot.shares.contains { $0.id == keptID && $0.displayName == "Kept Updated" })
        #expect(snapshot.shares.contains { $0.host == "fresh.local" })
        #expect(!snapshot.shares.contains { $0.id == removedID })
    }

    @Test func preferencesImportDefaultsOffDoesNotPromptAuthorizationAndWarnsWhenDenied() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportPreferences")
        defer { tempDir.cleanup() }

        let notifications = TestNotificationManager(authorizationStatus: .denied)
        let harness = makeEngineHarness(tempDir: tempDir, notifications: notifications)

        var importedPrefs = AppPreferences()
        importedPrefs.watchdogInterval = .sixtySeconds
        importedPrefs.notifications.isEnabled = true

        let guest = makeTestShare(
            displayName: "Public",
            host: "pub.local",
            sharePaths: ["Pub"],
            username: "",
            isGuestOrAnonymous: true
        )
        let doc = makeTestDocument(shares: [guest], preferences: importedPrefs, credentialEnvelope: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        // Apply preferences defaults to off.
        #expect(preview.applyPreferences == false)
        preview.applyPreferences = true

        let warningChecklist = preview.checklist.first { $0.id == .preferencesReviewed }
        #expect(warningChecklist?.status == .warning)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded)
        #expect(result.appliedPreferences == true)
        #expect(notifications.requestAuthCallCount() == 0)
        #expect(notifications.recordedPreferenceUpdates().last == importedPrefs.notifications)
        #expect(result.warnings.contains { $0.contains("System Settings") })
        #expect(await harness.currentSnapshot().preferences == importedPrefs)
    }

    @MainActor
    @Test func appViewModelWrappersExposeExportPreviewApplyWithoutLeakingSecrets() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportViewModelSource")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel()

        let share = makeTestShare(displayName: "Studio", host: "studio.local", sharePaths: ["Media"])
        let secret = "VmWrapperSecret-789!"
        let passphrase = "vm-wrapper-passphrase-123"
        _ = await viewModel.addOrUpdateShare(share, password: secret)

        let exportURL = tempDir.appendingPathComponent("vm-export.json")
        let exportOutput = try await viewModel.exportConfiguration(
            to: exportURL,
            includePreferences: true,
            includeCredentials: true,
            passphrase: passphrase
        ).get()
        #expect(exportOutput.includedCredentialCount == 1)

        // Import into a fresh ViewModel backed by a new engine.
        let targetDir = try makeTestTempDirectory(name: "ImportViewModelTarget")
        defer { targetDir.cleanup() }
        let targetHarness = makeEngineHarness(tempDir: targetDir)
        let targetViewModel = targetHarness.makeViewModel()

        let loadedData = try await targetViewModel.readConfigurationFile(at: exportURL).get()
        let preview = try await targetViewModel.previewConfigurationImport(
            data: loadedData,
            passphrase: passphrase
        ).get()

        #expect(!String(describing: preview).contains(secret))
        #expect(!String(describing: preview).contains(passphrase))

        let plan = preview.makePlan()
        #expect(!String(describing: plan).contains(secret))

        let importResult = await targetViewModel.applyConfigurationImport(plan)
        #expect(importResult.succeeded)
        #expect(targetHarness.keychain.storedPassword(for: share.id) == secret)

        let snapshot = await targetHarness.currentSnapshot()
        for entry in snapshot.logs {
            #expect(!entry.message.contains(secret))
            #expect(!entry.message.contains(passphrase))
        }
    }

    @Test func cancelledPreviewCannotBeApplied() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportCancelledPreview")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let guest = makeTestShare(
            displayName: "Preview Guest",
            host: "preview.local",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        let doc = makeTestDocument(shares: [guest], preferences: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        let preview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil
        ).get()
        let plan = preview.makePlan()
        await harness.engine.cancelConfigurationImportPreview(id: preview.previewID)

        let result = await harness.engine.applyConfigurationImport(plan)
        #expect(result.succeeded == false)
        #expect(result.error == .previewExpired)
        #expect(await harness.currentSnapshot().shares.isEmpty)
    }

    @Test func replaceAllRequiresAnIncludedShareEvenWhenApplyingPreferences() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportReplaceAllEmptySelection")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let existing = makeTestShare(displayName: "Existing", host: "existing.local", sharePaths: ["Existing"])
        _ = await harness.engine.addOrUpdateShare(existing, password: "existing-password")

        let guest = makeTestShare(
            displayName: "Incoming",
            host: "incoming.local",
            sharePaths: ["Incoming"],
            username: "",
            isGuestOrAnonymous: true
        )
        var prefs = AppPreferences()
        prefs.watchdogInterval = .sixtySeconds
        let doc = makeTestDocument(shares: [guest], preferences: prefs)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil
        ).get()
        preview.setMode(.replaceAll)
        preview.setIncluded(false, forItemID: preview.items[0].id)
        preview.applyPreferences = true

        #expect(preview.hasActionableSelection == false)
        #expect(preview.canImport == false)
        #expect(preview.removedExistingSharesInReplaceAll.count == 1)
    }

    @Test func keychainReadFailureSurfacesDuringPreview() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportKeychainReadFailure")
        defer { tempDir.cleanup() }

        let keychain = TestKeychainStore()
        keychain.setFailOnLoad(true)
        let harness = makeEngineHarness(tempDir: tempDir, keychain: keychain)
        let guest = makeTestShare(
            displayName: "Keychain Failure",
            host: "keychain.local",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        let data = try ConfigurationDocument.makeEncoder().encode(
            makeTestDocument(shares: [guest], preferences: nil)
        )

        let result = await harness.engine.previewConfigurationImport(data: data, passphrase: nil)
        switch result {
        case let .failure(error):
            if case .credentialReadFailed = error {
            } else {
                Issue.record("Expected credentialReadFailed, got \(error)")
            }
        case .success:
            Issue.record("Expected Keychain read failure to surface")
        }
    }

    @Test func keychainSaveFailureAbortsImportBeforePersistence() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportKeychainSaveFailure")
        defer { tempDir.cleanup() }

        let keychain = TestKeychainStore()
        keychain.setFailOnSave(true)
        let harness = makeEngineHarness(tempDir: tempDir, keychain: keychain)
        let share = makeTestShare(displayName: "Save Failure", host: "save.local", sharePaths: ["Vault"])
        let data = try ConfigurationDocument.makeEncoder().encode(
            makeTestDocument(shares: [share], preferences: nil)
        )

        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        preview.setHasManualPassword(true, forItemID: preview.items[0].id)
        let result = await harness.engine.applyConfigurationImport(
            preview.makePlan(manualCredentials: [preview.items[0].id: "cannot-save"])
        )

        #expect(result.succeeded == false)
        if case .credentialWriteFailed = result.error {
        } else {
            Issue.record("Expected credentialWriteFailed, got \(String(describing: result.error))")
        }
        #expect(await harness.currentSnapshot().shares.isEmpty)
        #expect(try await harness.configStore.loadShares().isEmpty)
        #expect(keychain.storedPassword(for: share.id) == nil)
    }

    @Test func keychainDeleteFailureRollsBackReplaceAll() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportKeychainDeleteFailure")
        defer { tempDir.cleanup() }

        let keychain = TestKeychainStore()
        let harness = makeEngineHarness(tempDir: tempDir, keychain: keychain)
        let existing = makeTestShare(displayName: "Keep On Failure", host: "keep.local", sharePaths: ["Keep"])
        _ = await harness.engine.addOrUpdateShare(existing, password: "keep-password")
        keychain.setFailOnDelete(true)

        let guest = makeTestShare(
            displayName: "Replacement",
            host: "replacement.local",
            sharePaths: ["New"],
            username: "",
            isGuestOrAnonymous: true
        )
        let data = try ConfigurationDocument.makeEncoder().encode(
            makeTestDocument(shares: [guest], preferences: nil)
        )
        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        preview.setMode(.replaceAll)

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded == false)
        if case .credentialWriteFailed = result.error {
        } else {
            Issue.record("Expected credentialWriteFailed, got \(String(describing: result.error))")
        }
        #expect(await harness.currentSnapshot().shares == [existing])
        #expect(try await harness.configStore.loadShares() == [existing])
        #expect(keychain.storedPassword(for: existing.id) == "keep-password")
    }

    @Test func preferencesSaveFailureRestoresSharesAndKeychain() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportPrefsSaveFailure")
        defer { tempDir.cleanup() }

        let appDir = tempDir.appendingPathComponent("ShareKeeper", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let preferencesPath = appDir.appendingPathComponent("preferences.json", isDirectory: false)
        try FileManager.default.createDirectory(at: preferencesPath, withIntermediateDirectories: true)

        let harness = makeEngineHarness(tempDir: tempDir)
        let guest = makeTestShare(
            displayName: "Prefs Failure",
            host: "prefs.local",
            sharePaths: ["Public"],
            username: "",
            isGuestOrAnonymous: true
        )
        var prefs = AppPreferences()
        prefs.watchdogInterval = .sixtySeconds
        let data = try ConfigurationDocument.makeEncoder().encode(
            makeTestDocument(shares: [guest], preferences: prefs)
        )
        var preview = try await harness.engine.previewConfigurationImport(data: data, passphrase: nil).get()
        preview.applyPreferences = true

        let result = await harness.engine.applyConfigurationImport(preview.makePlan())
        #expect(result.succeeded == false)
        if case .persistenceFailed = result.error {
        } else {
            Issue.record("Expected persistenceFailed, got \(String(describing: result.error))")
        }
        #expect(await harness.currentSnapshot().shares.isEmpty)
        #expect(try await harness.configStore.loadShares().isEmpty)
    }

    @Test func replaceAllRemapsNewShareReusingRemovedShareUUIDWithoutLosingCredentials() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportReplaceAllRemapUUID")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let removedID = UUID()
        let removedShare = makeTestShare(
            id: removedID,
            displayName: "Removed",
            host: "removed.local",
            sharePaths: ["Removed"]
        )
        _ = await harness.engine.addOrUpdateShare(removedShare, password: "removed-password")

        // Incoming share reuses the UUID of an existing share that replace-all
        // will remove, but targets a different destination.
        let incoming = makeTestShare(
            id: removedID,
            displayName: "Incoming",
            host: "incoming.local",
            sharePaths: ["Incoming"],
            username: "bob"
        )
        let doc = makeTestDocument(shares: [incoming], preferences: nil)
        let data = try ConfigurationDocument.makeEncoder().encode(doc)

        var preview = try await harness.engine.previewConfigurationImport(
            data: data,
            passphrase: nil
        ).get()
        #expect(preview.items[0].hasUUIDCollisionWithDifferentShare)
        preview.setMode(.replaceAll)
        preview.setHasManualPassword(true, forItemID: preview.items[0].id)
        #expect(preview.canImport)

        let result = await harness.engine.applyConfigurationImport(
            preview.makePlan(manualCredentials: [preview.items[0].id: "incoming-password"])
        )
        #expect(result.succeeded)
        #expect(result.addedCount == 1)
        #expect(result.removedCount == 1)

        let snapshot = await harness.currentSnapshot()
        #expect(snapshot.shares.count == 1)
        let importedShare = try #require(snapshot.shares.first)
        #expect(importedShare.displayName == "Incoming")
        #expect(importedShare.id != removedID)
        #expect(harness.keychain.storedPassword(for: importedShare.id) == "incoming-password")
        #expect(harness.keychain.storedPassword(for: removedID) == nil)
    }

    @Test func applyRejectsImportWhenSharesMutatedAfterPreview() async throws {
        let tempDir = try makeTestTempDirectory(name: "ImportPostPreviewMutation")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        let targetShare = makeTestShare(
            displayName: "Target",
            host: "nas.local",
            sharePaths: ["Projects"],
            username: "owen"
        )
        #expect(await harness.engine.addOrUpdateShare(targetShare, password: "orig-password") == .success)

        let incomingUpdate = makeTestShare(
            displayName: "Updated Target",
            host: "nas.local",
            sharePaths: ["Projects"],
            username: "owen",
            isGuestOrAnonymous: true
        )
        let doc = makeTestDocument(shares: [incomingUpdate], preferences: nil)
        var replacePreview = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(doc),
            passphrase: nil
        ).get()
        replacePreview.setIncluded(true, forItemID: replacePreview.items[0].id)

        // Delete the share between preview and apply.
        #expect(await harness.engine.deleteShare(id: targetShare.id) == .success)
        let missingTargetResult = await harness.engine.applyConfigurationImport(replacePreview.makePlan())
        #expect(missingTargetResult.succeeded == false)
        if case .validationFailed = missingTargetResult.error {
        } else {
            Issue.record("Expected validationFailed when target share disappeared, got \(String(describing: missingTargetResult.error))")
        }

        // Now preview a brand-new share, then add a conflicting destination before applying.
        let newGuest = makeTestShare(
            displayName: "Incoming Vault",
            host: "vault.local",
            sharePaths: ["Vault"],
            username: "",
            isGuestOrAnonymous: true
        )
        let newDoc = makeTestDocument(shares: [newGuest], preferences: nil)
        let addPreview = try await harness.engine.previewConfigurationImport(
            data: try ConfigurationDocument.makeEncoder().encode(newDoc),
            passphrase: nil
        ).get()

        let concurrentShare = makeTestShare(
            displayName: "Concurrent Vault",
            host: "vault.local",
            sharePaths: ["Vault"],
            username: "alice"
        )
        #expect(await harness.engine.addOrUpdateShare(concurrentShare, password: "pw") == .success)

        let duplicateResult = await harness.engine.applyConfigurationImport(addPreview.makePlan())
        #expect(duplicateResult.succeeded == false)
        if case .validationFailed = duplicateResult.error {
        } else {
            Issue.record("Expected validationFailed when duplicate destination was added post-preview")
        }
        #expect(await harness.currentSnapshot().shares == [concurrentShare])
    }

    @Test func configurationMutationLockSerializesConcurrentMutations() async throws {
        let tempDir = try makeTestTempDirectory(name: "MutationSerialization")
        defer { tempDir.cleanup() }

        let harness = makeEngineHarness(tempDir: tempDir)
        await harness.engine.acquireConfigurationMutationLock()

        let share = makeTestShare(
            displayName: "Serialized",
            host: "nas.local",
            sharePaths: ["Media"],
            isAutoReconnectPaused: true
        )
        let addTask = Task {
            await harness.engine.addOrUpdateShare(share, password: "pw")
        }

        try await waitUntil(description: "mutation lock waiter") {
            let state = await harness.engine.configurationMutationLockState()
            return state.isHeld && state.waiterCount > 0
        }
        #expect(await harness.currentSnapshot().shares.isEmpty)

        await harness.engine.releaseConfigurationMutationLock()
        let result = await addTask.value
        #expect(result == .success)
        #expect(await harness.currentSnapshot().shares == [share])
        let releasedState = await harness.engine.configurationMutationLockState()
        #expect(releasedState.waiterCount == 0)
    }
}
