import AppKit
import Foundation
import Testing
@testable import ShareKeeper

/// Covers external-mutation detection in the share editor: a clean form adopts settings
/// changed elsewhere, a dirty form warns instead of silently clobbering, and a deleted
/// share is announced. All three flows must clear once resolved.
struct ShareEditorExternalChangeTests {
    @MainActor
    private final class Fixture {
        let harness: EngineTestHarness
        let viewModel: AppViewModel
        private(set) var editor: ShareEditorViewController!
        let share: ShareConfig
        private let tempDir: TempTestDirectory

        init(name: String) throws {
            let tempDir = try makeTestTempDirectory(name: name)
            self.tempDir = tempDir
            harness = makeEngineHarness(tempDir: tempDir)
            viewModel = harness.makeViewModel()

            share = makeTestShare(displayName: "Synced", host: "first.local", sharePaths: ["Media"])
        }

        /// Subscribes the view model, saves the share, then loads the editor and drives the
        /// AppKit visibility lifecycle so model tracking is active.
        func open() async throws {
            viewModel.start()
            #expect(await harness.engine.addOrUpdateShare(share, password: "pw") == .success)
            // Wait until the view model mirrors the share so the editor opens on saved state.
            try await waitUntil(description: "view model mirrors the share") {
                viewModel.shares.contains { $0.id == share.id }
            }
            let saved = try #require(viewModel.shares.first { $0.id == share.id })
            editor = ShareEditorViewController(
                viewModel: viewModel,
                share: saved,
                isNewShare: false,
                onSaved: { _ in },
                onCancelNew: nil
            )
            _ = editor.view
            editor.viewWillAppear()
            try await waitUntil(description: "initial password load settles") {
                !editor.isLoadingPasswordForTesting
            }
        }

        func close() async {
            editor.viewWillDisappear()
            await viewModel.stop()
            tempDir.cleanup()
        }
    }

    @Test @MainActor func cleanFormAdoptsExternalEdit() async throws {
        let fixture = try Fixture(name: "EditorExternalClean")
        defer { Task { await fixture.close() } }
        try await fixture.open()

        var moved = fixture.share
        moved.host = "second.local"
        #expect(await fixture.viewModel.addOrUpdateShare(moved, password: "pw") == .success)

        try await waitUntil(description: "clean form reloads the saved host") {
            fixture.editor.hostFieldValue == "second.local"
        }
        #expect(fixture.editor.externalChangeNoticeText == nil)
        #expect(fixture.editor.hasLocalEdits == false)
    }

    @Test @MainActor func dirtyFormWarnsInsteadOfOverwriting() async throws {
        let fixture = try Fixture(name: "EditorExternalDirty")
        defer { Task { await fixture.close() } }
        try await fixture.open()

        // The user types a local change the saved share does not have yet.
        fixture.editor.setHostTextForTesting("user-typing.local")
        #expect(fixture.editor.hasLocalEdits == true)

        var moved = fixture.share
        moved.host = "imported.local"
        #expect(await fixture.viewModel.addOrUpdateShare(moved, password: "pw") == .success)

        try await waitUntil(description: "dirty form flags the conflict") {
            fixture.editor.externalChangeNoticeText != nil
        }
        // The typed value survives, and the reload affordance is offered.
        #expect(fixture.editor.hostFieldValue == "user-typing.local")
        #expect(fixture.editor.isReloadBannerVisible)
    }

    @Test @MainActor func reloadActionAdoptsSavedSettingsAndClearsWarning() async throws {
        let fixture = try Fixture(name: "EditorExternalReload")
        defer { Task { await fixture.close() } }
        try await fixture.open()

        fixture.editor.setHostTextForTesting("user-typing.local")
        var moved = fixture.share
        moved.host = "imported.local"
        #expect(await fixture.viewModel.addOrUpdateShare(moved, password: "pw") == .success)
        try await waitUntil(description: "conflict flagged") {
            fixture.editor.externalChangeNoticeText != nil
        }

        fixture.editor.clickReloadBannerForTesting()
        #expect(fixture.editor.hostFieldValue == "imported.local")
        #expect(fixture.editor.externalChangeNoticeText == nil)
        #expect(fixture.editor.hasLocalEdits == false)
        #expect(fixture.editor.isReloadBannerVisible == false)
    }

    @Test @MainActor func deletedShareIsAnnouncedWhileEditorStaysUsable() async throws {
        let fixture = try Fixture(name: "EditorExternalDelete")
        defer { Task { await fixture.close() } }
        try await fixture.open()

        #expect(await fixture.viewModel.deleteShare(fixture.share) == .success)

        try await waitUntil(description: "deletion is announced") {
            fixture.editor.externalChangeNoticeText?.contains("removed") == true
        }
        // The form keeps its content so the user can re-create rather than lose the edit.
        #expect(fixture.editor.hostFieldValue == "first.local")
    }
}
