import AppKit

/// Lazily creates the Settings window on demand and destroys the entire tab hierarchy
/// when closed so zero window/view memory lingers in the background.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let viewModel: AppViewModel
    private var window: NSWindow?
    private weak var tabController: NSTabViewController?
    private weak var shareListViewController: ShareListViewController?

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init()
    }

    func show(selectingShareID shareID: UUID? = nil) {
        if let existing = window {
            if let shareID {
                tabController?.selectedTabViewItemIndex = 0
                shareListViewController?.selectShare(id: shareID)
            }
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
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
        sharesItem.image = NSImage(
            systemSymbolName: "externaldrive.connected.to.line.below",
            accessibilityDescription: String(localized: "Shares")
        )

        let generalItem = NSTabViewItem(viewController: GeneralSettingsViewController(viewModel: viewModel))
        generalItem.label = String(localized: "General")
        generalItem.image = NSImage(
            systemSymbolName: "gearshape",
            accessibilityDescription: String(localized: "General")
        )

        let notificationsItem = NSTabViewItem(viewController: NotificationSettingsViewController(viewModel: viewModel))
        notificationsItem.label = String(localized: "Notifications")
        notificationsItem.image = NSImage(
            systemSymbolName: "bell.badge",
            accessibilityDescription: String(localized: "Notifications")
        )

        let logsItem = NSTabViewItem(viewController: LogsViewController(viewModel: viewModel))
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
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = String(localized: "ShareKeeper Settings")
        newWindow.minSize = NSSize(width: 720, height: 490)
        newWindow.isReleasedWhenClosed = false
        newWindow.contentViewController = tabController
        newWindow.delegate = self
        newWindow.center()

        self.tabController = tabController
        self.shareListViewController = shareListVC
        self.window = newWindow
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window?.delegate = nil
        tabController = nil
        shareListViewController = nil
        window = nil
    }
}
