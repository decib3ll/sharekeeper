import AppKit
import ServiceManagement

/// General preferences covering Launch at Login, background watchdog interval, network status, and app metadata.
@MainActor
final class GeneralSettingsViewController: NSViewController {
    private let viewModel: AppViewModel
    private var observerID: UUID?

    private let developerURL = URL(string: "https://codeberg.org/bell")

    private let launchAtLoginSwitch = NSSwitch()
    private var startupSection: SettingsSectionView?
    private var approvalRow: NSView?
    private var errorRow: NSView?
    private let launchAtLoginErrorLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .statusError
    )

    private let intervalSegmented = NSSegmentedControl()
    private let networkSummaryLabel = AppKitUI.makeLabel("", singleLine: true)
    private let mountAllButton = NSButton(title: String(localized: "Mount All"), target: nil, action: nil)

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let observerID {
            let vm = viewModel
            Task { @MainActor in
                vm.removeObserver(observerID)
            }
        }
    }

    override func loadView() {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let documentView = FlippedClipDocumentView()
        documentView.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView()
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 18
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        documentView.addSubview(contentStack)
        scrollView.documentView = documentView

        NSLayoutConstraint.activate([
            documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 20),
            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 24),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -24),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -20)
        ])

        let startupSection = makeStartupSection()
        let watchdogSection = makeWatchdogSection()
        let aboutSection = makeAboutSection()

        contentStack.addArrangedSubview(startupSection)
        contentStack.addArrangedSubview(watchdogSection)
        contentStack.addArrangedSubview(aboutSection)

        for section in [startupSection, watchdogSection, aboutSection] {
            section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
        }

        self.view = scrollView
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render()
        observerID = viewModel.addObserver { [weak self] in
            self?.render()
        }
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        refreshLaunchAtLoginStatus()
    }

    private func makeStartupSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Startup"))

        launchAtLoginSwitch.controlSize = .small
        launchAtLoginSwitch.target = self
        launchAtLoginSwitch.action = #selector(launchAtLoginToggled)
        section.addLabeledRow(title: String(localized: "Launch at Login"), control: launchAtLoginSwitch)

        let approvalContainer = NSView()
        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "exclamationmark.triangle.fill", pointSize: 12)
        icon.contentTintColor = .statusWarning
        icon.translatesAutoresizingMaskIntoConstraints = false

        let approvalLabel = AppKitUI.makeLabel(
            String(localized: "Requires approval in System Settings > Login Items."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .statusWarning
        )
        let openLoginButton = NSButton(
            title: String(localized: "Open Login Items"),
            target: self,
            action: #selector(openLoginItemsClicked)
        )
        openLoginButton.controlSize = .small
        openLoginButton.bezelStyle = .rounded
        openLoginButton.translatesAutoresizingMaskIntoConstraints = false

        approvalContainer.addSubview(icon)
        approvalContainer.addSubview(approvalLabel)
        approvalContainer.addSubview(openLoginButton)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: approvalContainer.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: approvalContainer.centerYAnchor),
            approvalLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            approvalLabel.centerYAnchor.constraint(equalTo: approvalContainer.centerYAnchor),
            approvalLabel.trailingAnchor.constraint(lessThanOrEqualTo: openLoginButton.leadingAnchor, constant: -10),
            openLoginButton.trailingAnchor.constraint(equalTo: approvalContainer.trailingAnchor),
            openLoginButton.topAnchor.constraint(equalTo: approvalContainer.topAnchor),
            openLoginButton.bottomAnchor.constraint(equalTo: approvalContainer.bottomAnchor)
        ])
        let addedApproval = section.addRow(approvalContainer)
        approvalRow = addedApproval
        section.setRow(addedApproval, hidden: true)

        let addedError = section.addRow(launchAtLoginErrorLabel)
        errorRow = addedError
        section.setRow(addedError, hidden: true)
        startupSection = section

        return section
    }

    private func makeWatchdogSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "Resilience Watchdog"))

        let intervals = WatchdogInterval.allCases
        intervalSegmented.segmentCount = intervals.count
        intervalSegmented.trackingMode = .selectOne
        for (index, interval) in intervals.enumerated() {
            intervalSegmented.setLabel(interval.label, forSegment: index)
        }
        intervalSegmented.target = self
        intervalSegmented.action = #selector(intervalChanged)
        section.addLabeledRow(title: String(localized: "Check Interval"), control: intervalSegmented)

        let caption = AppKitUI.makeLabel(
            String(localized: "Periodically verifies mounted shares and reconnects dropped or stale volumes, waiting progressively longer between failed attempts."),
            font: .systemFont(ofSize: NSFont.smallSystemFontSize),
            color: .secondaryLabelColor
        )
        section.addRow(caption)

        let statusContainer = NSView()
        let prefixLabel = AppKitUI.makeLabel(
            String(localized: "Network Status:"),
            color: .secondaryLabelColor,
            singleLine: true
        )
        prefixLabel.setContentHuggingPriority(.required, for: .horizontal)

        mountAllButton.bezelStyle = .rounded
        mountAllButton.target = self
        mountAllButton.action = #selector(mountAllClicked)
        mountAllButton.translatesAutoresizingMaskIntoConstraints = false
        mountAllButton.setContentHuggingPriority(.required, for: .horizontal)

        statusContainer.addSubview(prefixLabel)
        statusContainer.addSubview(networkSummaryLabel)
        statusContainer.addSubview(mountAllButton)

        NSLayoutConstraint.activate([
            prefixLabel.leadingAnchor.constraint(equalTo: statusContainer.leadingAnchor),
            prefixLabel.centerYAnchor.constraint(equalTo: mountAllButton.centerYAnchor),

            networkSummaryLabel.leadingAnchor.constraint(equalTo: prefixLabel.trailingAnchor, constant: 6),
            networkSummaryLabel.centerYAnchor.constraint(equalTo: mountAllButton.centerYAnchor),
            networkSummaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: mountAllButton.leadingAnchor, constant: -10),

            mountAllButton.trailingAnchor.constraint(equalTo: statusContainer.trailingAnchor),
            mountAllButton.topAnchor.constraint(equalTo: statusContainer.topAnchor),
            mountAllButton.bottomAnchor.constraint(equalTo: statusContainer.bottomAnchor)
        ])
        section.addRow(statusContainer)

        return section
    }

    private func makeAboutSection() -> SettingsSectionView {
        let section = SettingsSectionView(title: String(localized: "About"))

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        let appVersionText = "\(version) (\(build))"

        section.addLabeledRow(
            title: String(localized: "Application"),
            control: AppKitUI.makeLabel("ShareKeeper \(appVersionText)", color: .secondaryLabelColor, singleLine: true)
        )
        section.addLabeledRow(
            title: String(localized: "Developer"),
            control: AppKitUI.makeLabel("belle", color: .secondaryLabelColor, singleLine: true)
        )

        if developerURL != nil {
            let linkButton = NSButton(
                title: "codeberg.org/bell",
                target: self,
                action: #selector(openDeveloperURL)
            )
            linkButton.isBordered = false
            linkButton.attributedTitle = NSAttributedString(
                string: "codeberg.org/bell",
                attributes: [
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
                ]
            )
            section.addLabeledRow(title: String(localized: "Website"), control: linkButton)
        }

        return section
    }

    private func render() {
        let current = viewModel.preferences.watchdogInterval
        if let index = WatchdogInterval.allCases.firstIndex(of: current) {
            intervalSegmented.selectedSegment = index
        }
        networkSummaryLabel.stringValue = viewModel.networkSummary
        mountAllButton.isEnabled = !viewModel.isCheckingAll && !viewModel.shares.isEmpty
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SMAppService.mainApp.status
        let enabled = (status == .enabled || status == .requiresApproval)
        launchAtLoginSwitch.state = enabled ? .on : .off
        startupSection?.setRow(approvalRow, hidden: status != .requiresApproval)
    }

    @objc private func launchAtLoginToggled() {
        let enabled = launchAtLoginSwitch.state == .on
        launchAtLoginErrorLabel.stringValue = ""
        startupSection?.setRow(errorRow, hidden: true)
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginErrorLabel.stringValue = String(localized: "Unable to update Login Item: \(error.localizedDescription)")
            startupSection?.setRow(errorRow, hidden: false)
        }
        refreshLaunchAtLoginStatus()
    }

    @objc private func openLoginItemsClicked() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func intervalChanged() {
        let selected = intervalSegmented.selectedSegment
        guard WatchdogInterval.allCases.indices.contains(selected) else { return }
        let newInterval = WatchdogInterval.allCases[selected]
        Task {
            await viewModel.updateWatchdogInterval(newInterval)
        }
    }

    @objc private func mountAllClicked() {
        Task {
            await viewModel.mountAll()
        }
    }

    @objc private func openDeveloperURL() {
        if let developerURL {
            NSWorkspace.shared.open(developerURL)
        }
    }
}
