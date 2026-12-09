import Foundation
import Testing
@testable import ShareKeeper

/// Covers the menu bar icon/accessibility state matrix: every snapshot combination maps to
/// exactly one state, symbol, and spoken label, with attention outranking paused-only.
struct MenuBarPresentationTests {
    /// Adds shares whose mount outcomes are fixed per path, then waits until each status
    /// settled, so the matrix is asserted against a stable mirror of the engine.
    @MainActor
    private func makeViewModel(
        name: String,
        shares: [(paused: Bool, connects: Bool)]
    ) async throws -> (AppViewModel, TempTestDirectory) {
        let tempDir = try makeTestTempDirectory(name: name)
        let harness = makeEngineHarness(tempDir: tempDir)
        let viewModel = harness.makeViewModel()
        viewModel.start()

        for (index, entry) in shares.enumerated() {
            let path = "S\(index)"
            let mountPoint = URL(fileURLWithPath: "/Volumes/\(path)")
            harness.mounter.configureMountResult(
                status: entry.connects ? 0 : -1,
                mountPoints: entry.connects ? [mountPoint] : [],
                forSharePath: path
            )
            let share = makeTestShare(
                displayName: path,
                host: "nas\(index).local",
                sharePaths: [path],
                isAutoReconnectPaused: entry.paused
            )
            #expect(await viewModel.addOrUpdateShare(share, password: "pw") == .success)
            try await waitUntil(description: "status for \(path) settled") {
                if entry.paused {
                    return viewModel.statuses[share.id] == .notMounted
                }
                return entry.connects
                    ? viewModel.statuses[share.id]?.isConnected == true
                    : viewModel.statuses[share.id]?.isConnected == false
                        && viewModel.statuses[share.id] != nil
            }
        }
        return (viewModel, tempDir)
    }

    @Test @MainActor func emptyStateUsesPlainDriveIcon() async throws {
        let (viewModel, tempDir) = try await makeViewModel(name: "MenuBarEmpty", shares: [])
        defer { tempDir.cleanup() }

        #expect(viewModel.menuBarIconState == .empty)
        #expect(viewModel.menuBarSymbolName == "externaldrive")
        #expect(viewModel.menuBarAccessibilityLabel == "ShareKeeper")
        await viewModel.stop()
    }

    @Test @MainActor func allConnectedReportsMountedCount() async throws {
        let (viewModel, tempDir) = try await makeViewModel(
            name: "MenuBarConnected",
            shares: [(false, true), (false, true)]
        )
        defer { tempDir.cleanup() }

        #expect(viewModel.menuBarIconState == .connected(total: 2))
        #expect(viewModel.menuBarSymbolName == "externaldrive.connected.to.line.below")
        #expect(viewModel.menuBarAccessibilityLabel.contains("2 of 2 mounted"))
        await viewModel.stop()
    }

    @Test @MainActor func disconnectedUnpausedShareNeedsAttention() async throws {
        let (viewModel, tempDir) = try await makeViewModel(
            name: "MenuBarAttention",
            shares: [(false, true), (false, false)]
        )
        defer { tempDir.cleanup() }

        #expect(viewModel.menuBarIconState == .attention(needsAttention: 1, mounted: 1, total: 2))
        #expect(viewModel.menuBarSymbolName == "externaldrive.badge.exclamationmark")
        #expect(viewModel.menuBarAccessibilityLabel.contains("1 needs attention"))
        await viewModel.stop()
    }

    @Test @MainActor func pausedShareAloneDoesNotTriggerAttention() async throws {
        let (viewModel, tempDir) = try await makeViewModel(
            name: "MenuBarPaused",
            shares: [(false, true), (true, false)]
        )
        defer { tempDir.cleanup() }

        #expect(viewModel.menuBarIconState == .pausedOnly(paused: 1, mounted: 1, total: 2))
        #expect(viewModel.menuBarSymbolName == "pause.circle")
        #expect(viewModel.menuBarAccessibilityLabel.contains("1 paused"))
        await viewModel.stop()
    }

    @Test @MainActor func attentionOutranksPausedOnly() async throws {
        let (viewModel, tempDir) = try await makeViewModel(
            name: "MenuBarMixed",
            shares: [(true, false), (false, false), (false, true)]
        )
        defer { tempDir.cleanup() }

        #expect(viewModel.menuBarIconState == .attention(needsAttention: 1, mounted: 1, total: 3))
        #expect(viewModel.menuBarSymbolName == "externaldrive.badge.exclamationmark")
        await viewModel.stop()
    }
}
