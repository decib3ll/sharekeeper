import AppKit
import Foundation
import Testing
@testable import ShareKeeper

/// Covers the adoption editor's live mount tracking: it must notice the mount disappearing
/// while the editor is visible, and stay quiet once the editor is gone.
struct ShareEditorAdoptionTests {
    @MainActor
    private final class Fixture {
        let harness: EngineTestHarness
        let mounter: TestShareMounting
        let volumes: TestVolumeObserver
        let viewModel: AppViewModel
        let editor: ShareEditorViewController
        let mountPoint: URL
        private let tempDir: TempTestDirectory

        init(name: String, shareName: String) throws {
            let tempDir = try makeTestTempDirectory(name: name)
            self.tempDir = tempDir

            let mountPoint = URL(fileURLWithPath: "/Volumes/\(shareName)").standardizedFileURL
            self.mountPoint = mountPoint

            let mounter = TestShareMounting()
            mounter.setVolumes([
                makeMountedVolume(
                    mountPoint: mountPoint,
                    remountURL: URL(string: "smb://127.0.0.1/\(shareName)"),
                    mountFromLocation: "//127.0.0.1/\(shareName)"
                )
            ])
            self.mounter = mounter

            let volumes = TestVolumeObserver()
            self.volumes = volumes

            harness = makeEngineHarness(tempDir: tempDir, mounter: mounter)
            viewModel = harness.makeViewModel(volumeMonitor: volumes)
            viewModel.start()

            let share = makeTestShare(displayName: shareName, host: "127.0.0.1", sharePaths: [shareName])
            editor = ShareEditorViewController(
                viewModel: viewModel,
                share: share,
                isNewShare: true,
                adoptionMountPoint: mountPoint,
                onSaved: { _ in },
                onCancelNew: nil
            )
        }

        func teardown() async {
            editor.hideForTesting()
            await viewModel.stop()
            tempDir.cleanup()
        }
    }

    @Test @MainActor func editorNoticesAdoptedMountUnmountingWhileVisible() async throws {
        let fixture = try Fixture(name: "AdoptionMountMonitor", shareName: "AdoptMe")
        defer { Task { await fixture.teardown() } }

        fixture.editor.showForTesting()
        try await waitUntil(description: "initial mount probe lands") {
            fixture.mounter.discoveryCallCount() > 0
        }
        #expect(fixture.editor.isAdoptedMountCurrentlyDisconnected == false)

        fixture.mounter.setVolumes([])
        fixture.volumes.emit(.unmounted(url: fixture.mountPoint))

        try await waitUntil(description: "visible editor flags the vanished mount") {
            fixture.editor.isAdoptedMountCurrentlyDisconnected == true
        }
    }

    @Test @MainActor func hiddenEditorStopsProbingMounts() async throws {
        let fixture = try Fixture(name: "AdoptionMountHidden", shareName: "Quiet")
        defer { Task { await fixture.teardown() } }

        fixture.editor.showForTesting()
        try await waitUntil(description: "initial mount probe lands") {
            fixture.mounter.discoveryCallCount() > 0
        }
        #expect(fixture.editor.isAdoptedMountCurrentlyDisconnected == false)

        fixture.editor.hideForTesting()
        let probesWhileHidden = fixture.mounter.discoveryCallCount()

        fixture.mounter.setVolumes([])
        fixture.volumes.emit(.unmounted(url: fixture.mountPoint))
        try? await Task.sleep(for: .milliseconds(150))

        #expect(fixture.mounter.discoveryCallCount() == probesWhileHidden)
        #expect(fixture.editor.isAdoptedMountCurrentlyDisconnected == false)
    }
}

@MainActor
private extension ShareEditorViewController {
    /// Drives the AppKit appearance callbacks without a window so the lifecycle that starts
    /// and stops model tracking is exercised deterministically.
    func showForTesting() {
        _ = view
        viewWillAppear()
        viewDidAppear()
    }

    func hideForTesting() {
        viewWillDisappear()
        viewDidDisappear()
    }
}
