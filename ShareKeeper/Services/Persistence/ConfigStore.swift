import Foundation

/// Persistence failures are surfaced instead of being swallowed so the engine can
/// log them and the UI can tell the user that a change was not saved.
nonisolated enum ConfigStoreError: LocalizedError, Sendable {
    case readFailed(fileName: String, reason: String)
    case corruptedFile(fileName: String, backupURL: URL?, reason: String)
    case encodingFailed(fileName: String)
    case writeFailed(fileName: String, reason: String)
    case directoryCreationFailed(reason: String)

    var errorDescription: String? {
        switch self {
        case let .readFailed(fileName, reason):
            return String(localized: "Could not read \(fileName): \(reason)")
        case let .corruptedFile(fileName, backupURL, reason):
            if let backupURL {
                return String(localized: "\(fileName) was unreadable (\(reason)). A backup was saved as \(backupURL.lastPathComponent).")
            }
            return String(localized: "\(fileName) was unreadable: \(reason)")
        case let .encodingFailed(fileName):
            return String(localized: "Could not encode \(fileName).")
        case let .writeFailed(fileName, reason):
            return String(localized: "Could not save \(fileName): \(reason)")
        case let .directoryCreationFailed(reason):
            return String(localized: "Could not create the application support directory: \(reason)")
        }
    }
}

/// Persists share definitions and user preferences as JSON inside Application Support.
/// Corrupt files are moved aside before the app continues so a later save cannot
/// silently overwrite the user's only copy.
actor ConfigStore {
    private let directoryURL: URL
    private let sharesFileURL: URL
    private let preferencesFileURL: URL
    private let fileManager: FileManager

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private let decoder = JSONDecoder()

    init(
        applicationSupportDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        let baseDir = applicationSupportDirectory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)

        let appDir = baseDir.appendingPathComponent("ShareKeeper", isDirectory: true)
        self.directoryURL = appDir
        self.sharesFileURL = appDir.appendingPathComponent("shares.json", isDirectory: false)
        self.preferencesFileURL = appDir.appendingPathComponent("preferences.json", isDirectory: false)
    }

    func loadShares() throws -> [ShareConfig] {
        guard fileManager.fileExists(atPath: sharesFileURL.path) else {
            return []
        }

        let data: Data
        do {
            data = try Data(contentsOf: sharesFileURL)
        } catch {
            throw ConfigStoreError.readFailed(
                fileName: sharesFileURL.lastPathComponent,
                reason: error.localizedDescription
            )
        }

        do {
            return try decoder.decode([ShareConfig].self, from: data)
        } catch {
            let backupURL = try? quarantineCorruptFile(at: sharesFileURL)
            throw ConfigStoreError.corruptedFile(
                fileName: sharesFileURL.lastPathComponent,
                backupURL: backupURL,
                reason: error.localizedDescription
            )
        }
    }

    func saveShares(_ shares: [ShareConfig]) throws {
        let data: Data
        do {
            data = try encoder.encode(shares)
        } catch {
            throw ConfigStoreError.encodingFailed(fileName: sharesFileURL.lastPathComponent)
        }
        try write(data, to: sharesFileURL)
    }

    func loadPreferences() throws -> AppPreferences {
        guard fileManager.fileExists(atPath: preferencesFileURL.path) else {
            let defaults = AppPreferences()
            try savePreferences(defaults)
            return defaults
        }

        let data: Data
        do {
            data = try Data(contentsOf: preferencesFileURL)
        } catch {
            throw ConfigStoreError.readFailed(
                fileName: preferencesFileURL.lastPathComponent,
                reason: error.localizedDescription
            )
        }

        do {
            return try decoder.decode(AppPreferences.self, from: data)
        } catch {
            let backupURL = try? quarantineCorruptFile(at: preferencesFileURL)
            throw ConfigStoreError.corruptedFile(
                fileName: preferencesFileURL.lastPathComponent,
                backupURL: backupURL,
                reason: error.localizedDescription
            )
        }
    }

    func savePreferences(_ preferences: AppPreferences) throws {
        let data: Data
        do {
            data = try encoder.encode(preferences)
        } catch {
            throw ConfigStoreError.encodingFailed(fileName: preferencesFileURL.lastPathComponent)
        }
        try write(data, to: preferencesFileURL)
    }

    // MARK: - Private

    private func write(_ data: Data, to url: URL) throws {
        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
        } catch {
            throw ConfigStoreError.directoryCreationFailed(reason: error.localizedDescription)
        }

        do {
            try data.write(to: url, options: [.atomic])
            try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw ConfigStoreError.writeFailed(
                fileName: url.lastPathComponent,
                reason: error.localizedDescription
            )
        }
    }

    /// Moves the unusable file next to the original instead of deleting it. This
    /// preserves recoverable JSON for manual repair.
    private func quarantineCorruptFile(at url: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let base = url.deletingPathExtension().lastPathComponent
        var candidate = url.deletingLastPathComponent()
            .appendingPathComponent("\(base).corrupt-\(stamp).json", isDirectory: false)
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = url.deletingLastPathComponent()
                .appendingPathComponent("\(base).corrupt-\(stamp)-\(suffix).json", isDirectory: false)
            suffix += 1
        }
        try fileManager.moveItem(at: url, to: candidate)
        return candidate
    }

}
