import AppKit
import Foundation
import Observation

/// The design system's single view of the macOS Display accessibility options.
///
/// Increase Contrast does not always change a view's effective appearance, so drawing code
/// needs the `NSWorkspace.accessibilityDisplayOptionsDidChangeNotification` signal to redraw.
/// This type owns exactly one such subscription for the whole app: previously every
/// `ThemedSurfaceView` and `ProtocolBadgeView` instance created its own, which meant a
/// long-lived background task per visible card and badge.
///
/// Drawing code reads `revision` (directly or through `AppKitUI.isHighContrast(for:)`) so
/// AppKit's automatic Observation tracking re-runs `updateLayer()` when the user toggles
/// the setting.
@Observable
@MainActor
final class AccessibilityDisplay {
    /// Process-wide design state. One subscription, app lifetime.
    static let shared = AccessibilityDisplay()

    /// Bumped whenever any macOS display accessibility option changes.
    private(set) var revision = 0

    @ObservationIgnored private var observerTask: Task<Void, Never>?
    @ObservationIgnored private let workspace: NSWorkspace

    /// Increase Contrast: strengthen fills and separators.
    var increasesContrast: Bool {
        _ = revision
        return workspace.accessibilityDisplayShouldIncreaseContrast
    }

    /// Reduce Transparency: prefer opaque surfaces over translucent ones.
    var reducesTransparency: Bool {
        _ = revision
        return workspace.accessibilityDisplayShouldReduceTransparency
    }

    /// Reduce Motion: suppress animated UI.
    var reducesMotion: Bool {
        _ = revision
        return workspace.accessibilityDisplayShouldReduceMotion
    }

    /// Differentiate Without Color: never rely on color alone to convey meaning.
    var differentiatesWithoutColor: Bool {
        _ = revision
        return workspace.accessibilityDisplayShouldDifferentiateWithoutColor
    }

    init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    /// Starts the single subscription. Idempotent; safe to call from any entry point.
    func start() {
        guard observerTask == nil else { return }
        observerTask = Task { @MainActor [weak self, workspace] in
            for await _ in workspace.notificationCenter.notifications(
                named: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
            ) {
                guard !Task.isCancelled, let self else { break }
                self.revision += 1
            }
        }
    }

    func stop() {
        observerTask?.cancel()
        observerTask = nil
    }
}
