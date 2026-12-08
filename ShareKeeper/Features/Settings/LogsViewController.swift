import AppKit
import UniformTypeIdentifiers

/// Displays the bounded 50-entry recent event buffer alongside current status summary,
/// secret-safe diagnostic report copy, full event history export, and confirmed clear.
@MainActor
final class LogsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let exportFilenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let rowIdentifier = NSUserInterfaceItemIdentifier("LogEntryRow")

    private let viewModel: AppViewModel
    private var observerID: UUID?
    private var reportCopyResetTask: Task<Void, Never>?
    private var logsCopyResetTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?

    private var lastRenderedLogIDs: [UUID]?
    private var lastRenderedSummaryText: String?
    private var lastRenderedPersistedCount: Int?
    private var isExporting = false
    private var bannerState: (message: String, isSuccess: Bool)?

    private let titleLabel = AppKitUI.makeLabel(
        String(localized: "Recent Events (Last 50)"),
        font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
        singleLine: true
    )
    private let summaryLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .secondaryLabelColor
    )

    private let copyReportButton = NSButton(title: String(localized: "Copy Diagnostic Report"), target: nil, action: nil)
    private let exportHistoryButton = NSButton(title: String(localized: "Export Event History…"), target: nil, action: nil)
    private let copyLogsButton = NSButton(title: String(localized: "Copy Logs"), target: nil, action: nil)
    private let clearButton = NSButton(title: String(localized: "Clear"), target: nil, action: nil)

    private let bannerDivider = AppKitUI.makeSeparator()
    private let bannerContainer = NSView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = AppKitUI.makeLabel("", font: .systemFont(ofSize: NSFont.smallSystemFontSize))
    private let bannerDismissButton = NSButton(title: String(localized: "Dismiss"), target: nil, action: nil)

    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyStateView = NSView()

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        reportCopyResetTask?.cancel()
        logsCopyResetTask?.cancel()
        exportTask?.cancel()
        clearTask?.cancel()
        if let observerID {
            let vm = viewModel
            Task { @MainActor in
                vm.removeObserver(observerID)
            }
        }
    }

    override func loadView() {
        let root = NSView()

        let header = makeHeader()
        setupBanner()
        let divider = AppKitUI.makeSeparator()
        let contentArea = NSView()
        contentArea.translatesAutoresizingMaskIntoConstraints = false

        setupTableView()
        setupEmptyState()

        contentArea.addSubview(scrollView)
        contentArea.addSubview(emptyStateView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: contentArea.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor),

            emptyStateView.topAnchor.constraint(equalTo: contentArea.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: contentArea.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: contentArea.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: contentArea.bottomAnchor)
        ])

        let mainStack = NSStackView(views: [header, bannerDivider, bannerContainer, divider, contentArea])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 0
        mainStack.detachesHiddenViews = true
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: root.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            header.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            bannerDivider.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            bannerContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            contentArea.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render(force: true)
        observerID = viewModel.addObserver { [weak self] in
            self?.render()
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    private func makeHeader() -> NSView {
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false

        copyReportButton.bezelStyle = .rounded
        copyReportButton.controlSize = .small
        copyReportButton.target = self
        copyReportButton.action = #selector(copyDiagnosticReportClicked)
        copyReportButton.setAccessibilityLabel(String(localized: "Copy secret-safe diagnostic report"))
        copyReportButton.translatesAutoresizingMaskIntoConstraints = false

        exportHistoryButton.bezelStyle = .rounded
        exportHistoryButton.controlSize = .small
        exportHistoryButton.target = self
        exportHistoryButton.action = #selector(exportHistoryClicked)
        exportHistoryButton.setAccessibilityLabel(String(localized: "Export retained event history as JSON"))
        exportHistoryButton.translatesAutoresizingMaskIntoConstraints = false

        copyLogsButton.bezelStyle = .rounded
        copyLogsButton.controlSize = .small
        copyLogsButton.target = self
        copyLogsButton.action = #selector(copyLogsClicked)
        copyLogsButton.setAccessibilityLabel(String(localized: "Copy recent log lines"))
        copyLogsButton.translatesAutoresizingMaskIntoConstraints = false

        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.setAccessibilityLabel(String(localized: "Clear visible and persisted event history"))
        clearButton.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSView()
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let buttonsStack = NSStackView(views: [copyReportButton, exportHistoryButton, copyLogsButton, clearButton])
        buttonsStack.orientation = .horizontal
        buttonsStack.alignment = .centerY
        buttonsStack.spacing = 6
        buttonsStack.translatesAutoresizingMaskIntoConstraints = false

        topRow.addSubview(titleLabel)
        topRow.addSubview(buttonsStack)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: topRow.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: buttonsStack.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: buttonsStack.leadingAnchor, constant: -12),

            buttonsStack.trailingAnchor.constraint(equalTo: topRow.trailingAnchor),
            buttonsStack.topAnchor.constraint(equalTo: topRow.topAnchor),
            buttonsStack.bottomAnchor.constraint(equalTo: topRow.bottomAnchor)
        ])

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [topRow, summaryLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            summaryLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        return header
    }

    private func setupBanner() {
        bannerDivider.isHidden = true
        bannerContainer.isHidden = true
        bannerContainer.translatesAutoresizingMaskIntoConstraints = false

        bannerIcon.translatesAutoresizingMaskIntoConstraints = false
        bannerIcon.setContentHuggingPriority(.required, for: .horizontal)

        bannerDismissButton.bezelStyle = .rounded
        bannerDismissButton.controlSize = .small
        bannerDismissButton.target = self
        bannerDismissButton.action = #selector(dismissBannerClicked)
        bannerDismissButton.translatesAutoresizingMaskIntoConstraints = false
        bannerDismissButton.setContentHuggingPriority(.required, for: .horizontal)

        bannerContainer.addSubview(bannerIcon)
        bannerContainer.addSubview(bannerLabel)
        bannerContainer.addSubview(bannerDismissButton)

        NSLayoutConstraint.activate([
            bannerIcon.leadingAnchor.constraint(equalTo: bannerContainer.leadingAnchor, constant: 16),
            bannerIcon.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor),
            bannerIcon.widthAnchor.constraint(equalToConstant: 14),
            bannerIcon.heightAnchor.constraint(equalToConstant: 14),

            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 6),
            bannerLabel.topAnchor.constraint(equalTo: bannerContainer.topAnchor, constant: 8),
            bannerLabel.bottomAnchor.constraint(equalTo: bannerContainer.bottomAnchor, constant: -8),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: bannerDismissButton.leadingAnchor, constant: -10),

            bannerDismissButton.trailingAnchor.constraint(equalTo: bannerContainer.trailingAnchor, constant: -16),
            bannerDismissButton.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor)
        ])
    }

    private func setupTableView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("LogColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.headerView = nil
        tableView.style = .inset
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.usesAutomaticRowHeights = true
        tableView.selectionHighlightStyle = .none
        tableView.dataSource = self
        tableView.delegate = self

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    private func setupEmptyState() {
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "text.alignleft", pointSize: 22)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = AppKitUI.makeLabel(
            String(localized: "No events logged yet."),
            color: .secondaryLabelColor,
            singleLine: true
        )

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor)
        ])
    }

    private func makeCurrentSummaryText() -> String {
        let totalShares = viewModel.shares.count
        let connectedCount = viewModel.shares.filter { viewModel.status(for: $0).isConnected }.count
        let activeDiagnostics = viewModel.diagnostics.values.filter { $0.stage != .paused }
        let inMemoryCount = viewModel.logs.count
        let persistedCount = viewModel.persistedHistoryCount

        var segments: [String] = [
            viewModel.networkSummary,
            String(localized: "\(connectedCount)/\(totalShares) connected")
        ]
        if !activeDiagnostics.isEmpty {
            segments.append(String(localized: "\(activeDiagnostics.count) diagnostic issue(s)"))
        }
        segments.append(String(localized: "In-memory: \(inMemoryCount)/50"))
        segments.append(String(localized: "Persisted: \(persistedCount)"))
        return segments.joined(separator: "  •  ")
    }

    private func render(force: Bool = false) {
        let logIDs = viewModel.logs.map(\.id)
        let summaryText = makeCurrentSummaryText()
        let persistedCount = viewModel.persistedHistoryCount

        summaryLabel.stringValue = summaryText

        let hasAnyLogs = !logIDs.isEmpty
        let hasAnyHistory = hasAnyLogs || persistedCount > 0
        copyReportButton.isEnabled = true
        exportHistoryButton.isEnabled = !isExporting && hasAnyHistory
        copyLogsButton.isEnabled = hasAnyLogs
        clearButton.isEnabled = !isExporting && hasAnyHistory

        updateBannerUI()

        guard force
            || logIDs != lastRenderedLogIDs
            || summaryText != lastRenderedSummaryText
            || persistedCount != lastRenderedPersistedCount else {
            return
        }

        lastRenderedSummaryText = summaryText
        lastRenderedPersistedCount = persistedCount

        if logIDs != lastRenderedLogIDs {
            lastRenderedLogIDs = logIDs
            let isEmpty = logIDs.isEmpty
            emptyStateView.isHidden = !isEmpty
            scrollView.isHidden = isEmpty
            tableView.reloadData()
        }
    }

    private func updateBannerUI() {
        if let bannerState {
            bannerDivider.isHidden = false
            bannerContainer.isHidden = false
            bannerIcon.image = AppKitUI.makeSymbolImage(
                named: bannerState.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                pointSize: 12
            )
            bannerIcon.contentTintColor = bannerState.isSuccess ? .statusSuccess : .statusError
            bannerLabel.stringValue = bannerState.message
            bannerLabel.textColor = bannerState.isSuccess ? .statusSuccess : .statusError
            bannerContainer.setAccessibilityLabel(bannerState.message)
        } else {
            bannerDivider.isHidden = true
            bannerContainer.isHidden = true
        }
    }

    @objc private func copyDiagnosticReportClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(viewModel.diagnosticReport(), forType: .string)
        copyReportButton.title = String(localized: "Copied")

        reportCopyResetTask?.cancel()
        reportCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.copyReportButton.title = String(localized: "Copy Diagnostic Report")
        }
    }

    @objc private func exportHistoryClicked() {
        guard !isExporting else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Event History")
        panel.prompt = String(localized: "Export")
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.allowedContentTypes = [.json]
        let dateStamp = Self.exportFilenameDateFormatter.string(from: Date())
        panel.nameFieldStringValue = "ShareKeeper-Event-History-\(dateStamp).json"

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            self.performExport(to: url)
        }

        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    private func performExport(to url: URL) {
        isExporting = true
        render()

        exportTask?.cancel()
        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let count = try await self.viewModel.exportEventHistory(to: url)
                let isCancelled = Task.isCancelled
                self.isExporting = false
                guard !isCancelled else { return }
                self.bannerState = (
                    String(localized: "Exported \(count) event(s) to \(url.lastPathComponent)."),
                    true
                )
                self.render(force: true)
            } catch {
                let isCancelled = Task.isCancelled
                self.isExporting = false
                guard !isCancelled else { return }
                self.bannerState = (
                    String(localized: "Could not export event history: \(error.localizedDescription)"),
                    false
                )
                self.render(force: true)
            }
        }
    }

    @objc private func copyLogsClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(viewModel.formattedLogsText(), forType: .string)
        copyLogsButton.title = String(localized: "Copied")

        logsCopyResetTask?.cancel()
        logsCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.copyLogsButton.title = String(localized: "Copy Logs")
        }
    }

    @objc private func clearClicked() {
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear Event History?")
        alert.informativeText = String(
            localized: "This removes both the recent visible events and the persisted on-disk event history. Your configured shares, preferences, and saved Keychain passwords will not be changed."
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Clear History"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            self.clearTask?.cancel()
            self.clearTask = Task { [weak self] in
                guard let self else { return }
                let cleared = await self.viewModel.clearLogs(includeHistory: true)
                guard !Task.isCancelled else { return }
                self.bannerState = cleared
                    ? (String(localized: "Cleared recent logs and persisted event history."), true)
                    : (String(localized: "Recent logs were cleared, but persisted history could not be removed."), false)
                self.render(force: true)
            }
        }

        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: handleResponse)
        } else {
            handleResponse(alert.runModal())
        }
    }

    @objc private func dismissBannerClicked() {
        bannerState = nil
        updateBannerUI()
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        viewModel.logs.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard viewModel.logs.indices.contains(row) else { return nil }
        let entry = viewModel.logs[row]

        let cell: LogRowCellView
        if let reused = tableView.makeView(withIdentifier: Self.rowIdentifier, owner: nil) as? LogRowCellView {
            cell = reused
        } else {
            cell = LogRowCellView()
            cell.identifier = Self.rowIdentifier
        }
        cell.configure(with: entry, timeText: Self.timeFormatter.string(from: entry.timestamp))
        return cell
    }
}

@MainActor
private final class LogRowCellView: NSTableCellView {
    private let timeLabel = AppKitUI.makeLabel(
        "",
        font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
        color: .secondaryLabelColor,
        singleLine: true
    )
    private let levelImageView = NSImageView()
    private let badgeView = ProtocolBadgeView()
    private let shareNameLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
        color: .labelColor,
        singleLine: true
    )
    private let messageLabel = AppKitUI.makeLabel(
        "",
        font: .systemFont(ofSize: NSFont.smallSystemFontSize),
        color: .labelColor
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        levelImageView.translatesAutoresizingMaskIntoConstraints = false
        levelImageView.setContentHuggingPriority(.required, for: .horizontal)

        shareNameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        messageLabel.isSelectable = true
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [timeLabel, levelImageView, badgeView, shareNameLabel, messageLabel])
        stack.orientation = .horizontal
        stack.alignment = .firstBaseline
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            shareNameLabel.widthAnchor.constraint(equalToConstant: 110),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6)
        ])
    }

    func configure(with entry: LogEntry, timeText: String) {
        timeLabel.stringValue = timeText
        levelImageView.image = AppKitUI.makeSymbolImage(named: entry.level.symbolName, pointSize: 11)
        levelImageView.contentTintColor = levelColor(entry.level)

        if let protocolLabel = entry.protocolLabel {
            badgeView.configure(label: protocolLabel)
            badgeView.isHidden = false
        } else {
            badgeView.isHidden = true
        }

        shareNameLabel.stringValue = entry.shareName
        messageLabel.stringValue = entry.message

        if let stage = entry.diagnosticStage {
            if let code = entry.statusCode {
                toolTip = "\(stage.title) (code \(code)): \(stage.defaultNextStep)"
            } else {
                toolTip = "\(stage.title): \(stage.defaultNextStep)"
            }
        } else {
            toolTip = nil
        }
    }

    private func levelColor(_ level: LogEntry.Level) -> NSColor {
        switch level {
        case .info:
            return .secondaryLabelColor
        case .success:
            return .statusSuccess
        case .warning:
            return .statusWarning
        case .error:
            return .statusError
        }
    }
}
