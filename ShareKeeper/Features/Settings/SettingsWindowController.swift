import AppKit
import os

/// Lazily creates the Settings window on demand and destroys the entire tab hierarchy
/// when closed so zero window/view memory lingers in the background.
///
/// ShareKeeper normally runs as an `LSUIElement` menu-bar app. While Settings is open
/// the app temporarily adopts the regular activation policy so the window appears in
/// the Dock and Cmd-Tab switcher, can be brought back after a Keychain prompt steals
/// focus, and otherwise behaves like a normal document-less Mac app.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let viewModel: AppViewModel
    private var window: NSWindow?
    private weak var tabController: NSTabViewController?
    private weak var shareListViewController: ShareListViewController?
    private var activationPolicyBeforeSettings: NSApplication.ActivationPolicy?

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func show(selectingShareID shareID: UUID? = nil, openConfigurationAssistant: Bool = false) {
        if let existing = window {
            if let shareID {
                tabController?.selectedTabViewItemIndex = 0
                shareListViewController?.selectShare(id: shareID)
            } else if openConfigurationAssistant {
                tabController?.selectedTabViewItemIndex = 0
            }
            bringToFront(existing)
            if openConfigurationAssistant {
                shareListViewController?.presentConfigurationAssistant()
            }
            return
        }

        let tabController = NSTabViewController()
        tabController.tabStyle = .toolbar
        tabController.transitionOptions = []

        let shareListVC = ShareListViewController(viewModel: viewModel)
        if let shareID {
            shareListVC.selectShare(id: shareID)
        }
        let sharesItem = NSTabViewItem(viewController: shareListVC)
        sharesItem.label = String(localized: "Shares")
        shareListVC.title = String(localized: "Shares")
        sharesItem.image = NSImage(
            systemSymbolName: "externaldrive.connected.to.line.below",
            accessibilityDescription: String(localized: "Shares")
        )

        let generalVC = GeneralSettingsViewController(viewModel: viewModel)
        generalVC.title = String(localized: "General")
        let generalItem = NSTabViewItem(viewController: generalVC)
        generalItem.label = String(localized: "General")
        generalItem.image = NSImage(
            systemSymbolName: "gearshape",
            accessibilityDescription: String(localized: "General")
        )

        let notificationsVC = NotificationSettingsViewController(viewModel: viewModel)
        notificationsVC.title = String(localized: "Notifications")
        let notificationsItem = NSTabViewItem(viewController: notificationsVC)
        notificationsItem.label = String(localized: "Notifications")
        notificationsItem.image = NSImage(
            systemSymbolName: "bell.badge",
            accessibilityDescription: String(localized: "Notifications")
        )

        let logsVC = LogsViewController(viewModel: viewModel)
        logsVC.title = String(localized: "Logs")
        let logsItem = NSTabViewItem(viewController: logsVC)
        logsItem.label = String(localized: "Logs")
        logsItem.image = NSImage(
            systemSymbolName: "doc.text.magnifyingglass",
            accessibilityDescription: String(localized: "Logs")
        )

        tabController.addTabViewItem(sharesItem)
        tabController.addTabViewItem(generalItem)
        tabController.addTabViewItem(notificationsItem)
        tabController.addTabViewItem(logsItem)

        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = String(localized: "ShareKeeper Settings")
        newWindow.minSize = NSSize(width: 800, height: 580)
        newWindow.isReleasedWhenClosed = false
        newWindow.hidesOnDeactivate = false
        newWindow.level = .normal
        newWindow.tabbingMode = .disallowed
        newWindow.collectionBehavior = [.moveToActiveSpace]
        newWindow.contentViewController = tabController
        newWindow.delegate = self
        // Restore the user's last size/position; `setFrameAutosaveName` applies any saved
        // frame immediately, so an unchanged frame means first launch — center instead.
        let initialFrame = newWindow.frame
        if !newWindow.setFrameAutosaveName("ShareKeeperSettings") || newWindow.frame == initialFrame {
            newWindow.center()
        }
        AppLog.settings.debug("Created the Settings window with the Logs tab available.")

        self.tabController = tabController
        self.shareListViewController = shareListVC
        self.window = newWindow
        bringToFront(newWindow)
        if openConfigurationAssistant {
            shareListVC.presentConfigurationAssistant()
        }
    }

    func showConfigurationAssistant() {
        show(selectingShareID: nil, openConfigurationAssistant: true)
    }

    /// Brings an already-created Settings window back to the front.
    ///
    /// Called when the app is activated (for example after a Keychain or SecurityAgent
    /// sheet closes) or when the user clicks the Dock icon.
    func bringToFrontIfOpen() {
        guard let window else { return }
        bringToFront(window)
    }

    /// Keeps the Settings window visible when the app becomes active without stealing
    /// key-window focus from an open popover, sheet, or menu.
    func orderFrontIfOpen() {
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.orderFront(nil)
    }

    private func bringToFront(_ window: NSWindow) {
        promoteToRegularActivation()
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        if window.attachedSheet != nil {
            // An attached sheet (Keychain approval, delete confirmation) owns key focus.
            // Surfacing the window must not pull the key away from the sheet's controls.
            window.orderFront(nil)
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        window.orderFrontRegardless()
        NSApp.activate()
    }

    /// Settings behaves like a normal app window while it is open: the app gains a
    /// Dock icon, appears in Cmd-Tab, and can be reactivated after another process
    /// presents a system prompt.
    private func promoteToRegularActivation() {
        let current = NSApp.activationPolicy()
        guard current != .regular else { return }
        activationPolicyBeforeSettings = current
        if NSApp.setActivationPolicy(.regular) {
            AppLog.settings.debug("Promoted ShareKeeper to regular activation while Settings is open.")
        }
    }

    private func restoreMenuBarOnlyActivationIfNeeded() {
        guard let previous = activationPolicyBeforeSettings else { return }
        activationPolicyBeforeSettings = nil
        guard NSApp.activationPolicy() != previous else { return }
        if NSApp.setActivationPolicy(previous) {
            AppLog.settings.debug("Restored ShareKeeper menu-bar activation after Settings closed.")
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = window,
              (notification.object as? NSWindow) === closingWindow else {
            return
        }
        closingWindow.contentViewController = nil
        closingWindow.delegate = nil
        tabController = nil
        shareListViewController = nil
        window = nil
        restoreMenuBarOnlyActivationIfNeeded()
    }
}
