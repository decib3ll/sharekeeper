import AppKit

/// Compact, centered feedback for update-check results, following the app's existing `NSAlert`
/// sheet idiom: presented as a sheet on the Settings window when one exists, otherwise as a
/// standalone centered alert. Automatic checks never invoke this; only explicit user actions
/// (a button press or badge click) do.
@MainActor
enum UpdateDialog {
    enum Button: Equatable {
        case dismiss
        case copyCommand
        case download
    }

    static func present(
        _ status: UpdateStatus,
        installSource: InstallSource,
        buildVersion: String = AppBuildMetadata.current.appVersionText,
        relativeTo window: NSWindow? = nil
    ) async {
        let plan = plan(for: status, installSource: installSource, buildVersion: buildVersion)

        let alert = NSAlert()
        alert.alertStyle = plan.style
        alert.messageText = plan.title
        alert.informativeText = plan.message
        if !plan.sections.isEmpty {
            alert.accessoryView = makeNotesView(for: plan.sections)
        }
        if plan.primaryAction != nil {
            alert.addButton(withTitle: plan.primaryAction == .download
                ? String(localized: "Download Update")
                : String(localized: "Copy Command"))
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.window.center()

        let response: NSApplication.ModalResponse
        if let window, window.isVisible {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = alert.runModal()
        }

        switch button(for: response, plan: plan) {
        case .dismiss:
            break
        case .copyCommand:
            if let command = installSource.brewUpgradeCommand {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        case .download:
            if case let .available(release) = status {
                NSWorkspace.shared.open(release.url)
            }
        }
    }

    nonisolated struct Plan {
        let title: String
        let message: String
        let style: NSAlert.Style
        let primaryAction: PrimaryAction?
        /// Structured changelog to render in an accessory view; empty falls back to `message`.
        var sections: [ReleaseNotesSection] = []

        enum PrimaryAction: Equatable {
            case copyCommand
            case download
        }
    }

    nonisolated static func button(for response: NSApplication.ModalResponse, plan: Plan) -> Button {
        switch response {
        case .alertFirstButtonReturn:
            switch plan.primaryAction {
            case .copyCommand: return .copyCommand
            case .download: return .download
            case nil: return .dismiss
            }
        default:
            return .dismiss
        }
    }

    /// Compact, selectable changelog view for the alert accessory area. Untrusted text is
    /// rendered as plain strings only—no links, no attributed markup.
    private static func makeNotesView(for sections: [ReleaseNotesSection]) -> NSView {
        let width: CGFloat = 360
        let maximumHeight: CGFloat = 220

        let attributed = NSMutableAttributedString()
        let headingAttributes: [NSAttributedString.Key: Any] = [
            .font: Design.Typography.emphasizedBody,
            .foregroundColor: NSColor.labelColor
        ]
        let lineAttributes: [NSAttributedString.Key: Any] = [
            .font: Design.Typography.secondary,
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        for (index, section) in sections.enumerated() {
            if index > 0 {
                attributed.append(NSAttributedString(string: "\n", attributes: lineAttributes))
            }
            attributed.append(NSAttributedString(string: section.heading + "\n", attributes: headingAttributes))
            for line in section.lines {
                attributed.append(NSAttributedString(string: "• \(line)\n", attributes: lineAttributes))
            }
        }

        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        guard let textView = scrollView.documentView as? NSTextView,
              let container = textView.textContainer,
              let layoutManager = textView.layoutManager else {
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: 80)
            return scrollView
        }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 0, height: 2)
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        container.lineFragmentPadding = 0
        textView.textStorage?.setAttributedString(attributed)

        layoutManager.ensureLayout(for: container)
        let glyphRange = layoutManager.glyphRange(for: container)
        let usedHeight = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container).height

        scrollView.frame = NSRect(x: 0, y: 0, width: width, height: min(usedHeight + 6, maximumHeight))
        return scrollView
    }

    nonisolated static func plan(
        for status: UpdateStatus,
        installSource: InstallSource,
        buildVersion: String
    ) -> Plan {
        switch status {
        case .upToDate:
            return Plan(
                title: String(localized: "You're up to date"),
                message: String(localized: "ShareKeeper \(buildVersion) is the latest release for this channel."),
                style: .informational,
                primaryAction: nil
            )

        case .upToDateButCaskMayLag:
            var message = String(
                localized: "ShareKeeper \(buildVersion) matches the newest tagged release. The Homebrew cask is published separately and may lag the tag."
            )
            if let command = installSource.brewUpgradeCommand {
                message += "\n\n\(command)"
            }
            return Plan(
                title: String(localized: "You're up to date"),
                message: message,
                style: .informational,
                primaryAction: installSource.brewUpgradeCommand != nil ? .copyCommand : nil
            )

        case .available(let release):
            var lines = [
                String(localized: "ShareKeeper \(release.displayVersion) is available. You have \(buildVersion).")
            ]
            if let publishedAt = release.publishedAt {
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .none
                lines.append(String(localized: "Released \(formatter.string(from: publishedAt))"))
            }
            // Structured sections render in the accessory view; the raw excerpt is the
            // fallback for bodies that don't follow the changelog template.
            if release.sections.isEmpty, let notes = release.notes, !notes.isEmpty {
                lines.append(notes)
            }
            if let sha = release.sha256 {
                lines.append(String(localized: "Zip SHA-256: \(sha)"))
            }
            let primaryAction: Plan.PrimaryAction
            switch installSource {
            case .homebrew:
                if let command = installSource.brewUpgradeCommand {
                    lines.append(String(localized: "Upgrade with Homebrew:"))
                    lines.append(command)
                }
                primaryAction = .copyCommand
            case .manual:
                primaryAction = .download
            }
            return Plan(
                title: String(localized: "Update available"),
                message: lines.joined(separator: "\n\n"),
                style: .informational,
                primaryAction: primaryAction,
                sections: release.sections
            )

        case .networkError:
            return Plan(
                title: String(localized: "Couldn't check for updates"),
                message: String(localized: "The network appears to be unavailable. ShareKeeper will try again with the next check."),
                style: .warning,
                primaryAction: nil
            )

        case .sourceUnavailable:
            return Plan(
                title: String(localized: "Update source unavailable"),
                message: String(localized: "Neither release source returned usable data. Try again later or check the release page manually."),
                style: .warning,
                primaryAction: nil
            )
        }
    }
}
