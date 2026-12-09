import Foundation
import os
import Testing
@testable import ShareKeeper

struct LogFilterTests {
    private let entries: [LogEntry] = [
        makeTestLogEntry(
            shareName: "Media",
            protocolLabel: "SMB",
            level: .success,
            message: "Mounted at /Volumes/Media.",
            category: .connection
        ),
        makeTestLogEntry(
            shareName: "Archive",
            protocolLabel: "NFS",
            level: .warning,
            message: "Server is unreachable.",
            category: .diagnostic,
            diagnosticStage: .hostReachability,
            statusCode: 65
        ),
        makeTestLogEntry(
            shareName: "Media",
            protocolLabel: "SMB",
            level: .error,
            message: "Authentication failed.",
            category: .credentials
        )
    ]

    @Test func inactiveFilterReturnsAllEntriesInOrder() {
        let filter = LogFilter()
        #expect(!filter.isActive)
        #expect(filter.apply(to: entries).map(\.id) == entries.map(\.id))
    }

    @Test func filtersByLevel() {
        var filter = LogFilter()
        filter.level = .warning

        let results = filter.apply(to: entries)
        #expect(results.count == 1)
        #expect(results.first?.message == "Server is unreachable.")
    }

    @Test func filtersByCategory() {
        var filter = LogFilter()
        filter.category = .credentials

        let results = filter.apply(to: entries)
        #expect(results.count == 1)
        #expect(results.first?.level == .error)
    }

    @Test func filtersByShareName() {
        var filter = LogFilter()
        filter.shareName = "Media"

        #expect(filter.apply(to: entries).count == 2)
    }

    @Test func searchMatchesMessageShareProtocolLevelAndStage() {
        var filter = LogFilter()

        filter.searchText = "unreachable"
        #expect(filter.apply(to: entries).count == 1)

        filter.searchText = "NFS"
        #expect(filter.apply(to: entries).count == 1)

        filter.searchText = "media"
        #expect(filter.apply(to: entries).count == 2)

        filter.searchText = "warning"
        #expect(filter.apply(to: entries).count == 1)

        filter.searchText = "Server Unreachable"
        #expect(filter.apply(to: entries).count == 1)
    }

    @Test func combinesSearchLevelAndShareFilters() {
        var filter = LogFilter()
        filter.searchText = "mounted"
        filter.level = .success
        filter.shareName = "Media"
        filter.category = .connection

        #expect(filter.isActive)
        #expect(filter.apply(to: entries).count == 1)

        filter.level = .error
        #expect(filter.apply(to: entries).isEmpty)
    }

    @Test func whitespaceOnlySearchDoesNotActivateFilter() {
        var filter = LogFilter()
        filter.searchText = "   \n"

        #expect(!filter.isActive)
        #expect(filter.apply(to: entries).count == entries.count)
    }

    @Test func logLevelsMapToRecommendedUnifiedLoggingTypes() {
        #expect(LogEntry.Level.info.osLogType == .info)
        #expect(LogEntry.Level.success.osLogType == .info)
        #expect(LogEntry.Level.warning.osLogType == .default)
        #expect(LogEntry.Level.error.osLogType == .error)
    }

    @Test func logCategoryRawValuesRemainStableUnifiedLoggingCategories() {
        #expect(LogCategory.allCases.map(\.rawValue) == [
            "connection",
            "disconnect",
            "diagnostic",
            "configuration",
            "system",
            "network",
            "credentials"
        ])
    }
}
