import AppKit

/// Lightweight AppKit helpers shared across the menu bar popover and settings tabs.
enum AppKitUI {
    static func makeLabel(
        _ text: String = "",
        font: NSFont = .systemFont(ofSize: NSFont.systemFontSize),
        color: NSColor = .labelColor,
        singleLine: Bool = false
    ) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.translatesAutoresizingMaskIntoConstraints = false
        if singleLine {
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
        } else {
            label.lineBreakMode = .byWordWrapping
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        return label
    }

    static func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    static func makeSymbolImage(
        named name: String,
        pointSize: CGFloat = 13,
        weight: NSFont.Weight = .regular,
        accessibilityDescription: String? = nil
    ) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        return NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(config)
    }

    static func isHighContrast(for appearance: NSAppearance) -> Bool {
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast {
            return true
        }
        let match = appearance.bestMatch(from: [
            .accessibilityHighContrastDarkAqua,
            .accessibilityHighContrastAqua,
            .darkAqua,
            .aqua
        ])
        return match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
    }
}

/// Flipped container view so NSScrollView documents anchor cleanly to the top edge.
final class FlippedClipDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Layer-backed surface view whose Asset Catalog fill and border update cleanly for
/// Light, Dark, and High Contrast appearances.
class ThemedSurfaceView: NSView {
    private let fillColor: NSColor?
    private let borderColor: NSColor?
    private let cornerRadius: CGFloat
    private let standardBorderWidth: CGFloat
    private let highContrastBorderWidth: CGFloat
    private var accessibilityTask: Task<Void, Never>?

    init(
        fillColor: NSColor? = nil,
        borderColor: NSColor? = nil,
        cornerRadius: CGFloat = 0,
        standardBorderWidth: CGFloat = 0.5,
        highContrastBorderWidth: CGFloat = 1,
        clipsToBounds: Bool = false
    ) {
        self.fillColor = fillColor
        self.borderColor = borderColor
        self.cornerRadius = cornerRadius
        self.standardBorderWidth = standardBorderWidth
        self.highContrastBorderWidth = highContrastBorderWidth
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        self.clipsToBounds = clipsToBounds
        accessibilityTask = Task { [weak self] in
            let notifications = NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
            )
            for await _ in notifications {
                guard !Task.isCancelled, let self else { break }
                self.needsDisplay = true
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        accessibilityTask?.cancel()
    }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let layer else { return }
            layer.cornerCurve = .continuous
            layer.cornerRadius = cornerRadius
            layer.backgroundColor = fillColor?.cgColor
            layer.borderColor = borderColor?.cgColor
            if borderColor != nil {
                let isHighContrast = AppKitUI.isHighContrast(for: effectiveAppearance)
                layer.borderWidth = isHighContrast ? highContrastBorderWidth : standardBorderWidth
            } else {
                layer.borderWidth = 0
            }
        }
    }
}

/// Rounded macOS Settings-style grouped card containing stacked rows separated by hairlines.
final class SettingsSectionView: NSView {
    private let titleLabel: NSTextField
    private let cardView = ThemedSurfaceView(
        fillColor: .cardBackground,
        borderColor: .cardBorder,
        cornerRadius: 10,
        standardBorderWidth: 0.5,
        highContrastBorderWidth: 1,
        clipsToBounds: true
    )
    private let rowsStack = NSStackView()
    private var rows: [(divider: NSView?, container: NSView)] = []

    init(title: String? = nil) {
        self.titleLabel = AppKitUI.makeLabel(
            title ?? "",
            font: .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold),
            color: .labelColor,
            singleLine: true
        )
        super.init(frame: .zero)
        setup(hasTitle: title != nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup(hasTitle: Bool) {
        translatesAutoresizingMaskIntoConstraints = false

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        cardView.addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.topAnchor.constraint(equalTo: cardView.topAnchor),
            rowsStack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor)
        ])

        addSubview(cardView)

        if hasTitle {
            addSubview(titleLabel)
            NSLayoutConstraint.activate([
                titleLabel.topAnchor.constraint(equalTo: topAnchor),
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
                cardView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
                cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
                cardView.trailingAnchor.constraint(equalTo: trailingAnchor),
                cardView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        } else {
            NSLayoutConstraint.activate([
                cardView.topAnchor.constraint(equalTo: topAnchor),
                cardView.leadingAnchor.constraint(equalTo: leadingAnchor),
                cardView.trailingAnchor.constraint(equalTo: trailingAnchor),
                cardView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
    }

    @discardableResult
    func addRow(_ view: NSView, insets: NSEdgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)) -> NSView {
        var dividerContainer: NSView?
        if !rows.isEmpty {
            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            let divider = AppKitUI.makeSeparator()
            container.addSubview(divider)
            NSLayoutConstraint.activate([
                divider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
                divider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
                divider.topAnchor.constraint(equalTo: container.topAnchor),
                divider.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
            rowsStack.addArrangedSubview(container)
            container.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            dividerContainer = container
        }

        let wrapper = NSView()
        wrapper.translatesAutoresizingMaskIntoConstraints = false
        view.translatesAutoresizingMaskIntoConstraints = false
        wrapper.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: insets.top),
            view.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor, constant: -insets.right),
            view.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor, constant: -insets.bottom)
        ])
        rowsStack.addArrangedSubview(wrapper)
        wrapper.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        rows.append((divider: dividerContainer, container: wrapper))
        syncDividerVisibility()
        return wrapper
    }

    func setRow(_ row: NSView?, hidden: Bool) {
        guard let row else { return }
        row.isHidden = hidden
        syncDividerVisibility()
    }

    private func syncDividerVisibility() {
        var hasVisiblePrecedingRow = false
        for entry in rows {
            if entry.container.isHidden {
                entry.divider?.isHidden = true
            } else {
                entry.divider?.isHidden = !hasVisiblePrecedingRow
                hasVisiblePrecedingRow = true
            }
        }
    }

    @discardableResult
    func addLabeledRow(
        title: String,
        control: NSView,
        alignment: NSLayoutConstraint.Attribute = .centerY,
        maxLabelWidth: CGFloat? = nil
    ) -> NSView {
        let container = NSView()
        let label = AppKitUI.makeLabel(
            title,
            font: .systemFont(ofSize: NSFont.systemFontSize),
            singleLine: maxLabelWidth != nil
        )
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        control.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(label)
        container.addSubview(control)

        var constraints: [NSLayoutConstraint] = [
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            control.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 12),
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            control.topAnchor.constraint(equalTo: container.topAnchor),
            control.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            NSLayoutConstraint(
                item: label,
                attribute: alignment,
                relatedBy: .equal,
                toItem: control,
                attribute: alignment,
                multiplier: 1,
                constant: 0
            )
        ]
        if let maxLabelWidth {
            constraints.append(label.widthAnchor.constraint(lessThanOrEqualToConstant: maxLabelWidth))
        }
        NSLayoutConstraint.activate(constraints)
        return addRow(container)
    }
}
