import AppKit

/// Lightweight AppKit helpers shared across the menu bar popover and settings tabs.
enum AppKitUI {
    static func makeLabel(
        _ text: String = "",
        font: NSFont = Design.Typography.body,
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

    /// Whether a view is itself a focusable control VoiceOver can announce a title for.
    static func isInteractiveControl(_ view: NSView) -> Bool {
        switch view {
        case is NSTextField, is NSSwitch, is NSButton, is NSPopUpButton,
             is NSSegmentedControl, is NSSlider, is NSStepper:
            return true
        default:
            return false
        }
    }

    /// Gives the row title to controls inside a composite row that have no accessible name of
    /// their own (editable fields, steppers, switches). Buttons and pop-ups already carry titles
    /// or values VoiceOver announces, and static labels are not their own controls' names.
    static func assignTitle(_ title: String, toInteractiveDescendantsOf container: NSView) {
        for subview in container.subviews {
            if let field = subview as? NSTextField {
                if field.isEditable || field is NSSecureTextField {
                    field.setAccessibilityTitle(title)
                }
            } else if subview is NSStepper || subview is NSSwitch {
                subview.setAccessibilityTitle(title)
            }
            assignTitle(title, toInteractiveDescendantsOf: subview)
        }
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

    /// Whether the current appearance or the Increase Contrast option asks for a
    /// higher-contrast rendering. `AccessibilityDisplay` is observable, so reading it from a
    /// draw method registers that method with AppKit's automatic Observation tracking and the
    /// view redraws when the user toggles the setting — no per-view notification observer.
    static func isHighContrast(for appearance: NSAppearance) -> Bool {
        if AccessibilityDisplay.shared.increasesContrast {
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    /// Appearance changes redraw the layer. Contrast changes arrive through the central
    /// `AccessibilityDisplay` model, which `updateLayer()` reads via `AppKitUI.isHighContrast`.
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
        cornerRadius: Design.Radius.card,
        standardBorderWidth: 0.5,
        highContrastBorderWidth: 1,
        clipsToBounds: true
    )
    private let rowsStack = NSStackView()
    private var rows: [(divider: NSView?, container: NSView)] = []

    init(title: String? = nil) {
        self.titleLabel = AppKitUI.makeLabel(
            title ?? "",
            font: Design.Typography.sectionHeader,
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
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Design.Spacing.inset),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
                cardView.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: Design.Spacing.snug),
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
    func addRow(
        _ view: NSView,
        insets: NSEdgeInsets = NSEdgeInsets(
            top: Design.Spacing.row,
            left: Design.Spacing.gutter,
            bottom: Design.Spacing.row,
            right: Design.Spacing.gutter
        )
    ) -> NSView {
        var dividerContainer: NSView?
        if !rows.isEmpty {
            let container = NSView()
            container.translatesAutoresizingMaskIntoConstraints = false
            let divider = AppKitUI.makeSeparator()
            container.addSubview(divider)
            NSLayoutConstraint.activate([
                divider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Design.Spacing.gutter),
                divider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Design.Spacing.gutter),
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
            font: Design.Typography.body,
            singleLine: maxLabelWidth != nil
        )
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        control.translatesAutoresizingMaskIntoConstraints = false

        // VoiceOver needs the visible title associated with the control, not just adjacent
        // on screen; switches, pop-ups, and steppers carry no title of their own.
        label.setAccessibilityElement(false)
        control.setAccessibilityTitleUIElement(label)
        if !AppKitUI.isInteractiveControl(control) {
            // Composite rows (field + stepper, field + button) expose their inner controls
            // individually, so every unnamed interactive descendant gets the title directly.
            AppKitUI.assignTitle(title, toInteractiveDescendantsOf: control)
        }

        container.addSubview(label)
        container.addSubview(control)

        var constraints: [NSLayoutConstraint] = [
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            control.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: Design.Spacing.wide),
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
