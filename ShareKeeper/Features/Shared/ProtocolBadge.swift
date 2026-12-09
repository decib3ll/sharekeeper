import AppKit

/// Compact protocol pill shared by the menu bar, share list, and log rows.
final class ProtocolBadgeView: NSView {
    private let textField = NSTextField(labelWithString: "")

    /// Set to `true` when hosted inside an emphasized (selected) table row so the pill
    /// maintains accessible contrast over the selection highlight.
    var isEmphasized = false {
        didSet {
            guard oldValue != isEmphasized else { return }
            updateTextColor()
            needsDisplay = true
        }
    }

    init(protocolType: ShareProtocol) {
        super.init(frame: .zero)
        setupViews()
        configure(protocolType: protocolType)
    }

    init(label: String, accessibilityLabel: String? = nil) {
        super.init(frame: .zero)
        setupViews()
        configure(label: label, accessibilityLabel: accessibilityLabel)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var wantsUpdateLayer: Bool { true }

    override var firstBaselineOffsetFromTop: CGFloat {
        textField.firstBaselineOffsetFromTop + 1
    }

    override var lastBaselineOffsetFromBottom: CGFloat {
        textField.lastBaselineOffsetFromBottom + 1
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay

        textField.font = Design.Typography.badge
        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.setContentHuggingPriority(.required, for: .horizontal)
        textField.setContentCompressionResistancePriority(.required, for: .horizontal)

        addSubview(textField)
        NSLayoutConstraint.activate([
            textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            textField.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            textField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1)
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        // Contrast changes are observed centrally by `AccessibilityDisplay`; `updateLayer`
        // reads it through `AppKitUI.isHighContrast`, so AppKit redraws this badge on change.
        updateTextColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateTextColor()
        needsDisplay = true
    }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            guard let layer else { return }
            let isHighContrast = AppKitUI.isHighContrast(for: effectiveAppearance)
            layer.cornerCurve = .continuous
            layer.cornerRadius = Design.Radius.badge

            if isEmphasized {
                layer.backgroundColor = NSColor.alternateSelectedControlTextColor
                    .withAlphaComponent(isHighContrast ? 0.28 : 0.20).cgColor
                layer.borderColor = NSColor.alternateSelectedControlTextColor
                    .withAlphaComponent(isHighContrast ? 0.80 : 0.0).cgColor
                layer.borderWidth = isHighContrast ? 1 : 0
            } else {
                layer.backgroundColor = NSColor.badgeBackground.cgColor
                layer.borderColor = NSColor.badgeBorder.cgColor
                layer.borderWidth = isHighContrast ? 1 : 0
            }
        }
    }

    private func updateTextColor() {
        let isHighContrast = AppKitUI.isHighContrast(for: effectiveAppearance)
        if isEmphasized {
            textField.textColor = .alternateSelectedControlTextColor
        } else {
            textField.textColor = isHighContrast ? .labelColor : .secondaryLabelColor
        }
    }

    func configure(protocolType: ShareProtocol) {
        configure(label: protocolType.shortBadge, accessibilityLabel: protocolType.displayName)
    }

    func configure(label: String, accessibilityLabel: String? = nil) {
        textField.stringValue = label
        // The badge is one spoken element: the decorative pill text must not double-announce.
        textField.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(accessibilityLabel ?? label)
    }
}
