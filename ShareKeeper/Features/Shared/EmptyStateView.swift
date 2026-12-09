import AppKit

/// Shared empty-state placeholder: centered icon, title, wrapped subtitle, and an optional
/// action button. Used by the menu bar popover (no shares yet) and the Shares detail pane
/// (nothing selected), replacing two hand-stacked copies of the same layout.
@MainActor
final class EmptyStateView: NSView {
    private let iconView = NSImageView()
    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField
    let actionButton: NSButton?

    /// - Parameters:
    ///   - symbolName: SF Symbol for the hero icon.
    ///   - iconPointSize: Hero size; popovers use a slightly smaller glyph than panes.
    ///   - titleFont: Popover rows use compact titles, panes use row titles.
    ///   - action: Optional call-to-action; the view keeps a reference so callers can
    ///     target it without retaining extra state.
    init(
        symbolName: String,
        iconPointSize: CGFloat = Design.Icon.hero,
        title: String,
        titleFont: NSFont = Design.Typography.rowTitle,
        subtitle: String,
        action: NSButton? = nil,
        secondaryAction: NSButton? = nil
    ) {
        self.titleLabel = AppKitUI.makeLabel(title, font: titleFont, singleLine: true)
        self.subtitleLabel = AppKitUI.makeLabel(subtitle, color: .secondaryLabelColor)
        self.actionButton = action
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        iconView.image = AppKitUI.makeSymbolImage(named: symbolName, pointSize: iconPointSize)
        iconView.contentTintColor = .secondaryLabelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.alignment = .center
        subtitleLabel.textColor = .secondaryLabelColor

        var actionRowView: NSView?
        if let action, let secondaryAction {
            action.translatesAutoresizingMaskIntoConstraints = false
            secondaryAction.translatesAutoresizingMaskIntoConstraints = false
            let buttonRow = NSStackView(views: [action, secondaryAction])
            buttonRow.orientation = .horizontal
            buttonRow.alignment = .centerY
            buttonRow.spacing = Design.Spacing.standard
            buttonRow.translatesAutoresizingMaskIntoConstraints = false
            actionRowView = buttonRow
        } else if let action {
            action.translatesAutoresizingMaskIntoConstraints = false
            actionRowView = action
        } else if let secondaryAction {
            secondaryAction.translatesAutoresizingMaskIntoConstraints = false
            actionRowView = secondaryAction
        }

        let stack = NSStackView(views: [iconView, titleLabel, subtitleLabel] + (actionRowView.map { [$0] } ?? []))
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = Design.Spacing.standard
        stack.translatesAutoresizingMaskIntoConstraints = false
        if actionRowView != nil {
            stack.setCustomSpacing(Design.Spacing.row, after: subtitleLabel)
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Design.Spacing.group),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Design.Spacing.group),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Design.Spacing.card),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Design.Spacing.card),
            subtitleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            subtitleLabel.centerXAnchor.constraint(equalTo: stack.centerXAnchor)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(title). \(subtitle)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Swaps the subtitle text (the Shares pane alternates copy depending on adoptable mounts).
    func updateSubtitle(_ text: String) {
        subtitleLabel.stringValue = text
        setAccessibilityLabel("\(titleLabel.stringValue). \(text)")
    }
}
