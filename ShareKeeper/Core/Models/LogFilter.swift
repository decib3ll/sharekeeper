import Foundation

/// Pure, testable filter state for the Logs settings browser.
nonisolated struct LogFilter: Equatable, Sendable {
    /// Free-form search across share, protocol, category, level, stage, and message.
    var searchText: String = ""
    /// A single level selection; `nil` shows every level.
    var level: LogEntry.Level?
    /// A single category selection; `nil` shows every category.
    var category: LogCategory?
    /// Exact share name selection; `nil` shows events for every share.
    var shareName: String?

    var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isActive: Bool {
        !trimmedSearchText.isEmpty || level != nil || category != nil || shareName != nil
    }

    func matches(_ entry: LogEntry) -> Bool {
        if let level, entry.level != level {
            return false
        }
        if let category, entry.category != category {
            return false
        }
        if let shareName, entry.shareName != shareName {
            return false
        }

        let term = trimmedSearchText
        guard !term.isEmpty else { return true }

        let searchableFields = [
            entry.message,
            entry.shareName,
            entry.protocolLabel ?? "",
            entry.category?.displayName ?? "",
            entry.category?.rawValue ?? "",
            entry.level.displayName,
            entry.diagnosticStage?.title ?? ""
        ]
        return searchableFields.contains { $0.localizedCaseInsensitiveContains(term) }
    }

    func apply(to entries: [LogEntry]) -> [LogEntry] {
        guard isActive else { return entries }
        return entries.filter(matches)
    }
}
