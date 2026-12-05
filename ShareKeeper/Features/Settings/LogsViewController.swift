import AppKit

/// Displays the last 50 timestamped mount/disconnect diagnostic events with Copy and Clear actions.
@MainActor
final class LogsViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let rowIdentifier = NSUserInterfaceItemIdentifier("LogEntryRow")

    private let viewModel: AppViewModel
    private var observerID: UUID?
    private var copyResetTask: Task<Void, Never>?
    private var lastRenderedLogIDs: [UUID]?

    private let copyButton = NSButton(title: String(localized: "Copy Logs"), target: nil, action: nil)
    private let clearButton = NSButton(title: String(localized: "Clear"), target: nil, action: nil)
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
        copyResetTask?.cancel()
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

        root.addSubview(header)
        root.addSubview(divider)
        root.addSubview(contentArea)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            divider.topAnchor.constraint(equalTo: header.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            contentArea.topAnchor.constraint(equalTo: divider.bottomAnchor),
            contentArea.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentArea.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentArea.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        self.view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        render()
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

        let titleLabel = AppKitUI.makeLabel(
            String(localized: "Recent Mount & Disconnect Events (Last 50)"),
            font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
            singleLine: true
        )

        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyClicked)
        copyButton.translatesAutoresizingMaskIntoConstraints = false

        clearButton.bezelStyle = .rounded
        clearButton.target = self
        clearButton.action = #selector(clearClicked)
        clearButton.translatesAutoresizingMaskIntoConstraints = false

        header.addSubview(titleLabel)
        header.addSubview(copyButton)
        header.addSubview(clearButton)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: copyButton.leadingAnchor, constant: -12),

            copyButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -8),
            copyButton.topAnchor.constraint(equalTo: header.topAnchor, constant: 10),
            copyButton.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: -10),

            clearButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
            clearButton.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor)
        ])

        return header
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

    private func render() {
        let logIDs = viewModel.logs.map(\.id)
        guard logIDs != lastRenderedLogIDs else { return }
        lastRenderedLogIDs = logIDs

        let isEmpty = logIDs.isEmpty
        copyButton.isEnabled = !isEmpty
        clearButton.isEnabled = !isEmpty
        emptyStateView.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
        tableView.reloadData()
    }

    @objc private func copyClicked() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(viewModel.formattedLogsText(), forType: .string)
        copyButton.title = String(localized: "Copied")

        copyResetTask?.cancel()
        copyResetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.copyButton.title = String(localized: "Copy Logs")
        }
    }

    @objc private func clearClicked() {
        Task {
            await viewModel.clearLogs()
        }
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
