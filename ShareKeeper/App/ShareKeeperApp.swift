import AppKit
import os

/// Pure AppKit application entry point and delegate for ShareKeeper's menu bar item and on-demand Settings window.
@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var dependencies: AppDependencies?
    private var menuBarController: MenuBarController?
    private var settingsWindowController: SettingsWindowController?
    private var terminationWatchdogTask: Task<Void, Never>?
    private var hasRepliedToTermination = false

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppLog.lifecycle.notice("ShareKeeper application launched.")
        configureMainMenu()

        let deps = AppDependencies()
        self.dependencies = deps

        let settingsController = SettingsWindowController(viewModel: deps.appViewModel)
        self.settingsWindowController = settingsController

        self.menuBarController = MenuBarController(
            viewModel: deps.appViewModel,
            onOpenSettings: { [weak settingsController] shareID in
                settingsController?.show(selectingShareID: shareID)
            },
            onOpenConfigurationAssistant: { [weak settingsController] in
                settingsController?.showConfigurationAssistant()
            }
        )
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Keep Settings visible after a Keychain/SecurityAgent prompt or another app
        // temporarily stole focus while the window was open, without displacing an
        // active sheet or menu bar popover.
        settingsWindowController?.orderFrontIfOpen()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard let settingsWindowController else { return true }
        if flag {
            settingsWindowController.bringToFrontIfOpen()
        } else {
            settingsWindowController.show()
        }
        return true
    }

    @objc private func showSettingsAction(_ sender: Any?) {
        AppLog.settings.debug("Opening Settings from the application menu.")
        settingsWindowController?.show()
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppLog.lifecycle.notice("ShareKeeper application terminating.")
    }

    /// Stops the engine and flushes event history before AppKit tears the process down,
    /// so the last mount/unmount events of a session are never dropped.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let dependencies else { return .terminateNow }
        guard !hasRepliedToTermination else { return .terminateLater }

        let appViewModel = dependencies.appViewModel
        Task { @MainActor [weak self] in
            await appViewModel.stop()
            self?.replyToTerminationOnce()
        }

        // Quit must never hang behind a wedged mount or Keychain reply.
        terminationWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            AppLog.lifecycle.warning("Shutdown did not finish within 5s; terminating anyway.")
            self.replyToTerminationOnce()
        }
        return .terminateLater
    }

    private func replyToTerminationOnce() {
        terminationWatchdogTask?.cancel()
        terminationWatchdogTask = nil
        guard !hasRepliedToTermination else { return }
        hasRepliedToTermination = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: String(localized: "Settings…"),
            action: #selector(showSettingsAction(_:)),
            keyEquivalent: ","
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: String(localized: "Hide ShareKeeper"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthersItem = NSMenuItem(
            title: String(localized: "Hide Others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(
            withTitle: String(localized: "Show All"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: String(localized: "Quit ShareKeeper"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "Edit"))
        editMenu.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: String(localized: "Window"))
        windowMenu.addItem(
            withTitle: String(localized: "Minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: String(localized: "Zoom"),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: String(localized: "Close Window"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }
}
