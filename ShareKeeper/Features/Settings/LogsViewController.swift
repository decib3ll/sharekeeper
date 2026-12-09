import AppKit
import os
import UniformTypeIdentifiers

/// Unified Logging-aware event browser for the Logs settings tab.
///
/// The view keeps the bounded in-memory and persisted event history front and center
/// while adding native search/filter controls, a compact health summary, and direct
/// access to the same events in the macOS Unified Logging System.
@MainActor
final class LogsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, HH:mm"
        return formatter
    }()

    private static let exportFilenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let timeColumnID = NSUserInterfaceItemIdentifier("LogTimeColumn")
    private static let levelColumnID = NSUserInterfaceItemIdentifier("LogLevelColumn")
    private static let shareColumnID = NSUserInterfaceItemIdentifier("LogShareColumn")
    private static let categoryColumnID = NSUserInterfaceItemIdentifier("LogCategoryColumn")
    private static let messageColumnID = NSUserInterfaceItemIdentifier("LogMessageColumn")

    private static let timeCellID = NSUserInterfaceItemIdentifier("LogTimeCell")
    private static let levelCellID = NSUserInterfaceItemIdentifier("LogLevelCell")
    private static let shareCellID = NSUserInterfaceItemIdentifier("LogShareCell")
    private static let categoryCellID = NSUserInterfaceItemIdentifier("LogCategoryCell")
    private static let messageCellID = NSUserInterfaceItemIdentifier("LogMessageCell")

    private static var logStreamCommand: String {
        "log stream --style compact --level debug --predicate 'subsystem == \"\(AppLog.subsystem)\"'"
    }

    private let viewModel: AppViewModel
    private var tracker: ObservationTracker?
    private var bannerRow: NSView?

    private let overviewSection = SettingsSectionView(title: String(localized: "Overview"))
    private let eventsSection = SettingsSectionView(title: String(localized: "Events"))
    private let unifiedSection = SettingsSectionView(title: String(localized: "Unified Logging"))

    private var filter = LogFilter()
    private var availableShareNames: [String] = []
    private var renderedLogs: [LogEntry] = []

    private var reportCopyResetTask: Task<Void, Never>?
    private var logsCopyResetTask: Task<Void, Never>?
    private var commandCopyResetTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var clearTask: Task<Void, Never>?

    private var lastRenderedLogIDs: [UUID]?
    private var lastRenderedFilterState: LogFilter?
    private var isExporting = false
    private var bannerState: (message: String, isSuccess: Bool)?

    private let copyReportButton = NSButton(title: String(localized: "Copy Report"), target: nil, action: nil)
    private let exportHistoryButton = NSButton(title: String(localized: "Export…"), target: nil, action: nil)
    private let copyLogsButton = NSButton(title: String(localized: "Copy Logs"), target: nil, action: nil)
    private let clearButton = NSButton(title: String(localized: "Clear"), target: nil, action: nil)

    private let bannerContainer = NSView()
    private let bannerIcon = NSImageView()
    private let bannerLabel = AppKitUI.makeLabel("", font: Design.Typography.secondary)
    private let bannerDismissButton = NSButton(title: String(localized: "Dismiss"), target: nil, action: nil)

    private let networkMetric = LogMetricView(symbolName: "network")
    private let connectedMetric = LogMetricView(symbolName: "externaldrive.connected.to.line.below")
    private let recentMetric = LogMetricView(symbolName: "clock.arrow.circlepath")
    private let retainedMetric = LogMetricView(symbolName: "archivebox")
    private let diagnosticsMetric = LogMetricView(symbolName: "stethoscope")

    private let searchField = NSSearchField()
    private let levelPopUp = NSPopUpButton()
    private let categoryPopUp = NSPopUpButton()
    private let sharePopUp = NSPopUpButton()
    private let resetFiltersButton = NSButton(title: String(localized: "Reset"), target: nil, action: nil)

    private let tableContainer = NSView()
    private let visibleCountLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor,
        singleLine: true
    )

    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyStateView = NSView()
    private let emptyStateIcon = NSImageView()
    private let emptyStateLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor
    )
    private let emptyStateResetButton = NSButton(
        title: String(localized: "Reset Filters"),
        target: nil,
        action: nil
    )

    private let openConsoleButton = NSButton(title: String(localized: "Open Console"), target: nil, action: nil)
    private let copyCommandButton = NSButton(title: String(localized: "Copy Command"), target: nil, action: nil)

    private var visibleLogs: [LogEntry] {
        filter.apply(to: viewModel.logs)
    }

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
        commandCopyResetTask?.cancel()
        exportTask?.cancel()
        clearTask?.cancel()
        tracker?.cancel()
    }

    override func loadView() {
        let root = NSView()

        let overview = makeOverviewSection()
        let events = makeEventsSection()
        let unified = makeUnifiedLoggingSection()

        let contentStack = NSStackView(views: [overview, events, unified])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 18
        contentStack.detachesHiddenViews = true
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20),

            overview.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            events.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            unified.widthAnchor.constraint(equalTo: contentStack.widthAnchor)
        ])

        // Keep the compact sections at their natural height and let the Events card
        // absorb the remaining space so the stream stays the primary focus.
        overview.setContentHuggingPriority(.required, for: .vertical)
        unified.setContentHuggingPriority(.required, for: .vertical)
        events.setContentHuggingPriority(.defaultLow, for: .vertical)
        events.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render(force: true)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        startTrackingModelChanges(in: &tracker, viewModel: viewModel) { [weak self] in
            self?.render()
        }
        render(force: true)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopTrackingModelChanges(in: &tracker)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        tableView.sizeLastColumnToFit()
    }

    // MARK: - Layout

    private func setupBanner() {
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
            bannerIcon.leadingAnchor.constraint(equalTo: bannerContainer.leadingAnchor, constant: 4),
            bannerIcon.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor),
            bannerIcon.widthAnchor.constraint(equalToConstant: Design.Icon.frameInline),
            bannerIcon.heightAnchor.constraint(equalToConstant: Design.Icon.frameInline),

            bannerLabel.leadingAnchor.constraint(equalTo: bannerIcon.trailingAnchor, constant: 6),
            bannerLabel.topAnchor.constraint(equalTo: bannerContainer.topAnchor, constant: 2),
            bannerLabel.bottomAnchor.constraint(equalTo: bannerContainer.bottomAnchor, constant: -2),
            bannerLabel.trailingAnchor.constraint(lessThanOrEqualTo: bannerDismissButton.leadingAnchor, constant: -10),

            bannerDismissButton.trailingAnchor.constraint(equalTo: bannerContainer.trailingAnchor),
            bannerDismissButton.centerYAnchor.constraint(equalTo: bannerContainer.centerYAnchor)
        ])
    }

    private func makeOverviewSection() -> SettingsSectionView {
        let metrics = NSStackView(
            views: [networkMetric, connectedMetric, recentMetric, retainedMetric, diagnosticsMetric]
        )
        metrics.orientation = .horizontal
        metrics.distribution = .fillEqually
        metrics.alignment = .centerY
        metrics.spacing = 12
        metrics.translatesAutoresizingMaskIntoConstraints = false

        overviewSection.addRow(metrics)
        return overviewSection
    }

    private func makeEventsSection() -> SettingsSectionView {
        setupBanner()
        let addedBanner = eventsSection.addRow(bannerContainer)
        bannerRow = addedBanner
        addedBanner.setContentHuggingPriority(.required, for: .vertical)
        eventsSection.setRow(addedBanner, hidden: true)

        let filters = makeFilterBar()
        let filterRow = eventsSection.addRow(
            filters,
            insets: NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        )
        filterRow.setContentHuggingPriority(.required, for: .vertical)

        let table = makeTableContainer()
        let tableRow = eventsSection.addRow(
            table,
            insets: NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        )
        tableRow.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableRow.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let actions = makeEventsActionRow()
        let actionRow = eventsSection.addRow(
            actions,
            insets: NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
        )
        actionRow.setContentHuggingPriority(.required, for: .vertical)

        return eventsSection
    }

    private func makeFilterBar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        searchField.placeholderString = String(localized: "Search events")
        searchField.controlSize = .small
        searchField.font = Design.Typography.secondary
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.setAccessibilityLabel(String(localized: "Search log events"))

        levelPopUp.controlSize = .small
        levelPopUp.addItem(withTitle: String(localized: "All Levels"))
        levelPopUp.addItems(withTitles: LogEntry.Level.allCases.map(\.displayName))
        levelPopUp.target = self
        levelPopUp.action = #selector(levelFilterChanged)
        levelPopUp.translatesAutoresizingMaskIntoConstraints = false
        levelPopUp.setAccessibilityLabel(String(localized: "Filter by log level"))

        categoryPopUp.controlSize = .small
        categoryPopUp.addItem(withTitle: String(localized: "All Categories"))
        categoryPopUp.addItems(withTitles: LogCategory.allCases.map(\.displayName))
        categoryPopUp.target = self
        categoryPopUp.action = #selector(categoryFilterChanged)
        categoryPopUp.translatesAutoresizingMaskIntoConstraints = false
        categoryPopUp.setAccessibilityLabel(String(localized: "Filter by category"))

        sharePopUp.controlSize = .small
        sharePopUp.addItem(withTitle: String(localized: "All Shares"))
        sharePopUp.target = self
        sharePopUp.action = #selector(shareFilterChanged)
        sharePopUp.translatesAutoresizingMaskIntoConstraints = false
        sharePopUp.setAccessibilityLabel(String(localized: "Filter by share"))

        resetFiltersButton.bezelStyle = .rounded
        resetFiltersButton.controlSize = .small
        resetFiltersButton.target = self
        resetFiltersButton.action = #selector(resetFiltersClicked)
        resetFiltersButton.translatesAutoresizingMaskIntoConstraints = false
        resetFiltersButton.setContentHuggingPriority(.required, for: .horizontal)
        resetFiltersButton.setAccessibilityLabel(String(localized: "Reset log filters"))

        let stack = NSStackView(views: [searchField, levelPopUp, categoryPopUp, sharePopUp, resetFiltersButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: bar.topAnchor),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor),
            searchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 160)
        ])
        return bar
    }

    private func makeTableContainer() -> NSView {
        setupTableView()
        setupEmptyState()

        tableContainer.translatesAutoresizingMaskIntoConstraints = false
        tableContainer.addSubview(scrollView)
        tableContainer.addSubview(emptyStateView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: tableContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor),

            emptyStateView.topAnchor.constraint(equalTo: tableContainer.topAnchor),
            emptyStateView.leadingAnchor.constraint(equalTo: tableContainer.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: tableContainer.trailingAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: tableContainer.bottomAnchor),

            tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 200)
        ])

        tableContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        return tableContainer
    }

    private func makeEventsActionRow() -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        visibleCountLabel.translatesAutoresizingMaskIntoConstraints = false
        visibleCountLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for button in [copyLogsButton, exportHistoryButton, copyReportButton, clearButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.translatesAutoresizingMaskIntoConstraints = false
        }

        copyLogsButton.target = self
        copyLogsButton.action = #selector(copyLogsClicked)
        copyLogsButton.setAccessibilityLabel(String(localized: "Copy visible log lines"))
        copyLogsButton.toolTip = String(localized: "Copy the currently visible log lines.")

        exportHistoryButton.target = self
        exportHistoryButton.action = #selector(exportHistoryClicked)
        exportHistoryButton.setAccessibilityLabel(String(localized: "Export retained event history as JSON"))
        exportHistoryButton.toolTip = String(localized: "Export the full retained event history as JSON.")

        copyReportButton.target = self
        copyReportButton.action = #selector(copyDiagnosticReportClicked)
        copyReportButton.setAccessibilityLabel(String(localized: "Copy secret-safe diagnostic report"))
        copyReportButton.toolTip = String(localized: "Copy a secret-safe diagnostic report.")

        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.setAccessibilityLabel(String(localized: "Clear visible and persisted event history"))
        clearButton.toolTip = String(localized: "Clear recent events and persisted history.")

        let buttonsStack = NSStackView(
            views: [copyLogsButton, exportHistoryButton, copyReportButton, clearButton]
        )
        buttonsStack.orientation = .horizontal
        buttonsStack.alignment = .centerY
        buttonsStack.spacing = 6
        buttonsStack.translatesAutoresizingMaskIntoConstraints = false
        buttonsStack.setContentHuggingPriority(.required, for: .horizontal)

        row.addSubview(visibleCountLabel)
        row.addSubview(buttonsStack)

        NSLayoutConstraint.activate([
            visibleCountLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            visibleCountLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            visibleCountLabel.trailingAnchor.constraint(lessThanOrEqualTo: buttonsStack.leadingAnchor, constant: -12),

            buttonsStack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            buttonsStack.topAnchor.constraint(equalTo: row.topAnchor),
            buttonsStack.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])

        return row
    }

    private func setupTableView() {
        let timeColumn = NSTableColumn(identifier: Self.timeColumnID)
        timeColumn.title = String(localized: "Time")
        timeColumn.width = 68
        timeColumn.minWidth = 64
        timeColumn.maxWidth = 96
        tableView.addTableColumn(timeColumn)

        let levelColumn = NSTableColumn(identifier: Self.levelColumnID)
        levelColumn.title = String(localized: "Level")
        levelColumn.width = 46
        levelColumn.minWidth = 46
        levelColumn.maxWidth = 58
        tableView.addTableColumn(levelColumn)

        let shareColumn = NSTableColumn(identifier: Self.shareColumnID)
        shareColumn.title = String(localized: "Share")
        shareColumn.width = 180
        shareColumn.minWidth = 120
        tableView.addTableColumn(shareColumn)

        let categoryColumn = NSTableColumn(identifier: Self.categoryColumnID)
        categoryColumn.title = String(localized: "Category")
        categoryColumn.width = 110
        categoryColumn.minWidth = 88
        tableView.addTableColumn(categoryColumn)

        let messageColumn = NSTableColumn(identifier: Self.messageColumnID)
        messageColumn.title = String(localized: "Message")
        messageColumn.width = 320
        messageColumn.minWidth = 180
        messageColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(messageColumn)

        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.style = .fullWidth
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.usesAutomaticRowHeights = true
        tableView.selectionHighlightStyle = .none
        tableView.allowsColumnReordering = false
        tableView.allowsColumnSelection = false
        tableView.gridStyleMask = []
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
    }

    private func setupEmptyState() {
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false

        emptyStateIcon.translatesAutoresizingMaskIntoConstraints = false
        emptyStateIcon.contentTintColor = .secondaryLabelColor

        emptyStateResetButton.bezelStyle = .rounded
        emptyStateResetButton.controlSize = .small
        emptyStateResetButton.target = self
        emptyStateResetButton.action = #selector(resetFiltersClicked)
        emptyStateResetButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [emptyStateIcon, emptyStateLabel, emptyStateResetButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false

        emptyStateView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyStateView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyStateView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateView.trailingAnchor, constant: -20)
        ])
    }

    private func makeUnifiedLoggingSection() -> SettingsSectionView {
        let icon = NSImageView()
        icon.image = AppKitUI.makeSymbolImage(named: "terminal", pointSize: Design.Icon.row)
        icon.contentTintColor = .secondaryLabelColor
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let caption = AppKitUI.makeLabel(
            String(localized: "Events are also written to Console under subsystem \(AppLog.subsystem)."),
            font: Design.Typography.secondary,
            color: .secondaryLabelColor
        )
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        openConsoleButton.bezelStyle = .rounded
        openConsoleButton.controlSize = .small
        openConsoleButton.target = self
        openConsoleButton.action = #selector(openConsoleClicked)
        openConsoleButton.translatesAutoresizingMaskIntoConstraints = false
        openConsoleButton.setContentHuggingPriority(.required, for: .horizontal)
        openConsoleButton.toolTip = String(localized: "Open Console.app to inspect system logs.")

        copyCommandButton.bezelStyle = .rounded
        copyCommandButton.controlSize = .small
        copyCommandButton.target = self
        copyCommandButton.action = #selector(copyLogCommandClicked)
        copyCommandButton.translatesAutoresizingMaskIntoConstraints = false
        copyCommandButton.setContentHuggingPriority(.required, for: .horizontal)
        copyCommandButton.toolTip = Self.logStreamCommand

        let buttonsStack = NSStackView(views: [openConsoleButton, copyCommandButton])
        buttonsStack.orientation = .horizontal
        buttonsStack.alignment = .centerY
        buttonsStack.spacing = 6
        buttonsStack.translatesAutoresizingMaskIntoConstraints = false
        buttonsStack.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(icon)
        row.addSubview(caption)
        row.addSubview(buttonsStack)

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            icon.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            caption.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            caption.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            caption.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor),
            caption.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor),
            caption.trailingAnchor.constraint(lessThanOrEqualTo: buttonsStack.leadingAnchor, constant: -12),

            buttonsStack.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            buttonsStack.topAnchor.constraint(equalTo: row.topAnchor),
            buttonsStack.bottomAnchor.constraint(equalTo: row.bottomAnchor)
        ])

        unifiedSection.addRow(row)
        unifiedSection.toolTip = String(
            localized: "Events are also written to Console under subsystem \(AppLog.subsystem)."
        )
        return unifiedSection
    }

    // MARK: - Rendering

    private func render(force: Bool = false) {
        refreshShareMenuIfNeeded()

        let visible = visibleLogs
        let visibleIDs = visible.map(\.id)
        let filterState = filter

        updateSummary()
        updateActionButtons()
        updateBannerUI()
        updateFilterControls()

        let needsReload = force
            || visibleIDs != lastRenderedLogIDs
            || filterState != lastRenderedFilterState

        updateVisibleCount(visibleCount: visible.count)
        updateEmptyState(isEmpty: visible.isEmpty)

        guard needsReload else { return }
        lastRenderedLogIDs = visibleIDs
        lastRenderedFilterState = filterState
        renderedLogs = visible
        tableView.reloadData()
    }

    private func updateSummary() {
        let totalShares = viewModel.shares.count
        let connectedCount = viewModel.shares.filter { viewModel.status(for: $0).isConnected }.count
        let activeDiagnostics = viewModel.diagnostics.values.filter { $0.stage != .paused }.count

        networkMetric.configure(
            value: viewModel.networkSummary,
            caption: String(localized: "Network"),
            tint: .controlAccentColor,
            toolTip: viewModel.networkSummary
        )
        connectedMetric.configure(
            value: "\(connectedCount)/\(totalShares)",
            caption: String(localized: "Connected"),
            tint: connectedCount == totalShares ? .statusSuccess : .statusWarning
        )
        recentMetric.configure(
            value: "\(viewModel.logs.count)/50",
            caption: String(localized: "Recent"),
            tint: .secondaryLabelColor
        )
        retainedMetric.configure(
            value: "\(viewModel.persistedHistoryCount)",
            caption: String(localized: "Retained"),
            tint: .secondaryLabelColor
        )
        diagnosticsMetric.configure(
            value: "\(activeDiagnostics)",
            caption: String(localized: "Diagnostics"),
            tint: activeDiagnostics == 0 ? .statusSuccess : .statusWarning
        )
    }

    private func updateActionButtons() {
        let hasAnyLogs = !viewModel.logs.isEmpty
        let hasAnyHistory = hasAnyLogs || viewModel.persistedHistoryCount > 0

        copyReportButton.isEnabled = true
        exportHistoryButton.isEnabled = !isExporting && hasAnyHistory
        copyLogsButton.isEnabled = !visibleLogs.isEmpty
        clearButton.isEnabled = !isExporting && hasAnyHistory
        resetFiltersButton.isEnabled = filter.isActive
        resetFiltersButton.isHidden = !filter.isActive
    }

    private func updateFilterControls() {
        let levelIndex = filter.level.flatMap { LogEntry.Level.allCases.firstIndex(of: $0) }
        levelPopUp.selectItem(at: levelIndex.map { $0 + 1 } ?? 0)

        let categoryIndex = filter.category.flatMap { LogCategory.allCases.firstIndex(of: $0) }
        categoryPopUp.selectItem(at: categoryIndex.map { $0 + 1 } ?? 0)

        if let shareName = filter.shareName,
           let index = availableShareNames.firstIndex(of: shareName) {
            sharePopUp.selectItem(at: index + 1)
        } else {
            sharePopUp.selectItem(at: 0)
        }
        sharePopUp.isEnabled = !availableShareNames.isEmpty
    }

    private func updateVisibleCount(visibleCount: Int) {
        if filter.isActive {
            visibleCountLabel.stringValue = String(
                localized: "\(visibleCount) of \(viewModel.logs.count) events shown"
            )
        } else {
            visibleCountLabel.stringValue = String(localized: "\(visibleCount) events")
        }
    }

    private func updateEmptyState(isEmpty: Bool) {
        scrollView.isHidden = isEmpty
        emptyStateView.isHidden = !isEmpty
        guard isEmpty else { return }

        emptyStateIcon.image = AppKitUI.makeSymbolImage(
            named: filter.isActive ? "line.3.horizontal.decrease.circle" : "text.alignleft",
            pointSize: 22
        )
        emptyStateLabel.stringValue = filter.isActive
            ? String(localized: "No events match the current filters.")
            : String(localized: "No events logged yet.")
        emptyStateResetButton.isHidden = !filter.isActive
    }

    private func refreshShareMenuIfNeeded() {
        let configuredNames = viewModel.shares.map(\.effectiveDisplayName)
        let loggedNames = viewModel.logs.map(\.shareName).filter { !$0.isEmpty }
        let names = Array(Set(configuredNames).union(loggedNames)).sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }
        guard names != availableShareNames else { return }
        availableShareNames = names

        sharePopUp.removeAllItems()
        sharePopUp.addItem(withTitle: String(localized: "All Shares"))
        sharePopUp.addItems(withTitles: names)

        if let selectedShare = filter.shareName {
            if let index = names.firstIndex(of: selectedShare) {
                sharePopUp.selectItem(at: index + 1)
            } else {
                filter.shareName = nil
                sharePopUp.selectItem(at: 0)
            }
        } else {
            sharePopUp.selectItem(at: 0)
        }
        sharePopUp.isEnabled = !names.isEmpty
    }

    private func updateBannerUI() {
        guard let bannerRow else { return }
        if let bannerState {
            bannerContainer.isHidden = false
            eventsSection.setRow(bannerRow, hidden: false)
            bannerIcon.image = AppKitUI.makeSymbolImage(
                named: bannerState.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                pointSize: Design.Icon.caption
            )
            bannerIcon.contentTintColor = bannerState.isSuccess ? .statusSuccess : .statusError
            bannerLabel.stringValue = bannerState.message
            bannerLabel.textColor = bannerState.isSuccess ? .statusSuccess : .statusError
            bannerContainer.setAccessibilityLabel(bannerState.message)
        } else {
            eventsSection.setRow(bannerRow, hidden: true)
            bannerContainer.isHidden = true
        }
    }

    private func timeText(for timestamp: Date) -> String {
        if Calendar.current.isDateInToday(timestamp) {
            return Self.timeFormatter.string(from: timestamp)
        }
        return Self.shortDateFormatter.string(from: timestamp)
    }

    // MARK: - Actions

    @objc private func copyDiagnosticReportClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(viewModel.diagnosticReport(), forType: .string)
        AppLog.settings.debug("Copied the diagnostic report to the pasteboard.")
        copyReportButton.title = String(localized: "Copied")

        reportCopyResetTask?.cancel()
        reportCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.copyReportButton.title = String(localized: "Copy Report")
        }
    }

    @objc private func exportHistoryClicked() {
        guard !isExporting else { return }
        AppLog.settings.debug("Presenting event history export panel.")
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
                AppLog.eventHistory.notice("Exported \(count, privacy: .public) events to the selected file.")
                self.bannerState = (
                    String(localized: "Exported \(count) events to \(url.lastPathComponent)."),
                    true
                )
                self.render(force: true)
            } catch {
                let isCancelled = Task.isCancelled
                self.isExporting = false
                guard !isCancelled else { return }
                AppLog.eventHistory.error(
                    "Could not export event history: \(error.localizedDescription, privacy: .private)"
                )
                self.bannerState = (
                    String(localized: "Could not export event history: \(error.localizedDescription)"),
                    false
                )
                self.render(force: true)
            }
        }
    }

    @objc private func copyLogsClicked() {
        let visibility = filter.isActive ? "visible" : "recent"
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(viewModel.formattedLogsText(for: visibleLogs), forType: .string)
        AppLog.settings.debug("Copied \(visibility, privacy: .public) log lines to the pasteboard.")
        copyLogsButton.title = String(localized: "Copied")

        logsCopyResetTask?.cancel()
        logsCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.copyLogsButton.title = String(localized: "Copy Logs")
        }
    }

    @objc private func copyLogCommandClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(Self.logStreamCommand, forType: .string)
        AppLog.settings.debug("Copied the Unified Logging stream command to the pasteboard.")
        copyCommandButton.title = String(localized: "Copied")

        commandCopyResetTask?.cancel()
        commandCopyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.copyCommandButton.title = String(localized: "Copy Command")
        }
    }

    @objc private func openConsoleClicked() {
        let consoleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Console")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        AppLog.settings.debug("Opening Console for Unified Logging inspection.")
        NSWorkspace.shared.openApplication(
            at: consoleURL,
            configuration: NSWorkspace.OpenConfiguration()
        ) { [weak self] _, error in
            guard let error else { return }
            let message = error.localizedDescription
            AppLog.settings.error(
                "Could not open Console: \(message, privacy: .private)"
            )
            Task { @MainActor [weak self] in
                self?.bannerState = (
                    String(localized: "Could not open Console: \(message)"),
                    false
                )
                self?.render(force: true)
            }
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
            AppLog.settings.notice("Clearing recent and persisted event history.")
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

    @objc private func levelFilterChanged() {
        let index = levelPopUp.indexOfSelectedItem
        if index <= 0 {
            filter.level = nil
        } else if LogEntry.Level.allCases.indices.contains(index - 1) {
            filter.level = LogEntry.Level.allCases[index - 1]
        }
        render(force: true)
    }

    @objc private func categoryFilterChanged() {
        let index = categoryPopUp.indexOfSelectedItem
        if index <= 0 {
            filter.category = nil
        } else if LogCategory.allCases.indices.contains(index - 1) {
            filter.category = LogCategory.allCases[index - 1]
        }
        render(force: true)
    }

    @objc private func shareFilterChanged() {
        let index = sharePopUp.indexOfSelectedItem
        if index <= 0 {
            filter.shareName = nil
        } else if availableShareNames.indices.contains(index - 1) {
            filter.shareName = availableShareNames[index - 1]
        }
        render(force: true)
    }

    @objc private func resetFiltersClicked() {
        filter = LogFilter()
        searchField.stringValue = ""
        render(force: true)
    }

    // MARK: - NSSearchFieldDelegate

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === searchField else { return }
        filter.searchText = searchField.stringValue
        render(force: true)
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        renderedLogs.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard renderedLogs.indices.contains(row), let tableColumn else { return nil }
        let entry = renderedLogs[row]

        switch tableColumn.identifier {
        case Self.timeColumnID:
            let cell = reusableTextCell(id: Self.timeCellID, wraps: false)
            cell.configure(
                text: timeText(for: entry.timestamp),
                font: .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                color: .secondaryLabelColor,
                selectable: false,
                toolTip: entry.timestamp.formatted(date: .abbreviated, time: .standard)
            )
            return cell

        case Self.levelColumnID:
            let cell = reusableLevelCell()
            cell.configure(level: entry.level)
            return cell

        case Self.shareColumnID:
            let cell = reusableShareCell()
            cell.configure(with: entry)
            return cell

        case Self.categoryColumnID:
            let cell = reusableCategoryCell()
            cell.configure(category: entry.category)
            return cell

        case Self.messageColumnID:
            let cell = reusableTextCell(id: Self.messageCellID, wraps: true)
            var toolTip = entry.message
            if let stage = entry.diagnosticStage {
                let codeSuffix = entry.statusCode.map { " (code \($0))" } ?? ""
                toolTip += "\n\n\(stage.title)\(codeSuffix): \(stage.defaultNextStep)"
            }
            cell.configure(
                text: entry.message,
                font: Design.Typography.secondary,
                color: .labelColor,
                selectable: true,
                toolTip: toolTip
            )
            cell.setAccessibilityLabel(
                "\(entry.level.displayName), \(entry.shareName): \(entry.message)"
            )
            return cell

        default:
            return nil
        }
    }

    private func reusableTextCell(id: NSUserInterfaceItemIdentifier, wraps: Bool) -> LogTextCellView {
        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? LogTextCellView {
            reused.setWraps(wraps)
            return reused
        }
        let cell = LogTextCellView(wraps: wraps)
        cell.identifier = id
        return cell
    }

    private func reusableLevelCell() -> LogLevelCellView {
        if let reused = tableView.makeView(withIdentifier: Self.levelCellID, owner: nil) as? LogLevelCellView {
            return reused
        }
        let cell = LogLevelCellView()
        cell.identifier = Self.levelCellID
        return cell
    }

    private func reusableShareCell() -> LogShareCellView {
        if let reused = tableView.makeView(withIdentifier: Self.shareCellID, owner: nil) as? LogShareCellView {
            return reused
        }
        let cell = LogShareCellView()
        cell.identifier = Self.shareCellID
        return cell
    }

    private func reusableCategoryCell() -> LogCategoryCellView {
        if let reused = tableView.makeView(withIdentifier: Self.categoryCellID, owner: nil) as? LogCategoryCellView {
            return reused
        }
        let cell = LogCategoryCellView()
        cell.identifier = Self.categoryCellID
        return cell
    }
}

// MARK: - Summary Metric

@MainActor
private final class LogMetricView: NSView {
    private let iconView = NSImageView()
    private let valueLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondaryEmphasized,
        singleLine: true
    )
    private let captionLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.caption,
        color: .secondaryLabelColor,
        singleLine: true
    )

    init(symbolName: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        iconView.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: Design.Icon.row)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)

        valueLabel.translatesAutoresizingMaskIntoConstraints = false
        valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        captionLabel.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [valueLabel, captionLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 0
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textStack)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconView.topAnchor.constraint(equalTo: topAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Design.Icon.frameField),
            iconView.heightAnchor.constraint(equalToConstant: Design.Icon.frameField),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            textStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            textStack.topAnchor.constraint(equalTo: topAnchor),
            textStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(value: String, caption: String, tint: NSColor, toolTip: String? = nil) {
        valueLabel.stringValue = value
        captionLabel.stringValue = caption
        iconView.contentTintColor = tint
        self.toolTip = toolTip
        // One consolidated element: the icon and both labels would otherwise be three stops
        // that each read half the information.
        iconView.setAccessibilityElement(false)
        valueLabel.setAccessibilityElement(false)
        captionLabel.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(caption): \(value)")
    }
}

// MARK: - Table Cells

@MainActor
private final class LogTextCellView: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private var wraps: Bool

    init(wraps: Bool) {
        self.wraps = wraps
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        label.translatesAutoresizingMaskIntoConstraints = false
        label.isEditable = false
        label.isBordered = false
        label.drawsBackground = false
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        label.maximumNumberOfLines = wraps ? 0 : 1
        label.setContentCompressionResistancePriority(wraps ? .defaultLow : .required, for: .horizontal)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setWraps(_ wraps: Bool) {
        guard self.wraps != wraps else { return }
        self.wraps = wraps
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        label.maximumNumberOfLines = wraps ? 0 : 1
        label.setContentCompressionResistancePriority(wraps ? .defaultLow : .required, for: .horizontal)
    }

    func configure(
        text: String,
        font: NSFont,
        color: NSColor,
        selectable: Bool,
        toolTip: String?
    ) {
        label.stringValue = text
        label.font = font
        label.textColor = color
        label.isSelectable = selectable
        self.toolTip = toolTip
        setAccessibilityLabel(text)
    }
}

@MainActor
private final class LogLevelCellView: NSTableCellView {
    private let iconView = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        addSubview(iconView)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: Design.Icon.frameRow),
            iconView.heightAnchor.constraint(equalToConstant: Design.Icon.frameRow)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(level: LogEntry.Level) {
        iconView.image = AppKitUI.makeSymbolImage(named: level.symbolName, pointSize: Design.Icon.caption)
        iconView.contentTintColor = LogLevelCellView.color(for: level)
        toolTip = level.displayName
        setAccessibilityLabel(level.displayName)
    }

    private static func color(for level: LogEntry.Level) -> NSColor {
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

@MainActor
private final class LogShareCellView: NSTableCellView {
    private let badgeView = ProtocolBadgeView(label: "")
    private let shareLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.font(for: .subheadline, weight: .medium),
        color: .labelColor,
        singleLine: true
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        badgeView.translatesAutoresizingMaskIntoConstraints = false
        badgeView.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [shareLabel, badgeView])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(with entry: LogEntry) {
        if let protocolLabel = entry.protocolLabel, !protocolLabel.isEmpty {
            badgeView.configure(label: protocolLabel)
            badgeView.isHidden = false
        } else {
            badgeView.isHidden = true
        }
        shareLabel.stringValue = entry.shareName
        toolTip = entry.protocolLabel.map { "\(entry.shareName) · \($0)" } ?? entry.shareName
        setAccessibilityLabel(entry.protocolLabel.map { "\(entry.shareName), \($0)" } ?? entry.shareName)
    }
}

@MainActor
private final class LogCategoryCellView: NSTableCellView {
    private let iconView = NSImageView()
    private let categoryLabel = AppKitUI.makeLabel(
        "",
        font: Design.Typography.secondary,
        color: .secondaryLabelColor,
        singleLine: true
    )

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.contentTintColor = .secondaryLabelColor

        let stack = NSStackView(views: [iconView, categoryLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            iconView.widthAnchor.constraint(equalToConstant: Design.Icon.frameSmall),
            iconView.heightAnchor.constraint(equalToConstant: Design.Icon.frameSmall)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(category: LogCategory?) {
        let name = category?.displayName ?? String(localized: "General")
        let symbol = category?.symbolName ?? "circle.dashed"
        iconView.image = AppKitUI.makeSymbolImage(named: symbol, pointSize: Design.Icon.badge)
        categoryLabel.stringValue = name
        setAccessibilityLabel(name)
    }
}
