import Foundation

/// Unique temporary directory under `FileManager.default.temporaryDirectory`
/// with explicit cleanup so tests never touch the user's Application Support folder.
nonisolated struct TempTestDirectory: Sendable {
    let url: URL

    func appendingPathComponent(_ component: String, isDirectory: Bool = false) -> URL {
        url.appendingPathComponent(component, isDirectory: isDirectory)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }
}

nonisolated func makeTestTempDirectory(name: String = "Test") throws -> TempTestDirectory {
    let sanitizedName = name
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "/", with: "-")
    let prefix = sanitizedName.isEmpty ? "Test" : sanitizedName
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ShareKeeperTests-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return TempTestDirectory(url: dir)
}
