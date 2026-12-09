import Foundation

/// UserDefaults-backed persistence for the update feature. Stores only non-sensitive settings:
/// the opt-in toggle, the date of the last check, and the kind of its result. Release payloads,
/// URLs, and notes are never persisted.
///
/// `UserDefaults` is documented thread-safe, hence the `@unchecked Sendable` conformance.
nonisolated final class UpdateSettingsStore: @unchecked Sendable {
    private enum Key {
        static let automaticChecksEnabled = "org.codeberg.bell.sharekeeper.updates.automaticChecksEnabled"
        static let lastCheckDate = "org.codeberg.bell.sharekeeper.updates.lastCheckDate"
        static let lastStatusKind = "org.codeberg.bell.sharekeeper.updates.lastStatusKind"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Opt-in only: first launch never schedules a network request.
        defaults.register(defaults: [Key.automaticChecksEnabled: false])
    }

    var automaticChecksEnabled: Bool {
        get { defaults.bool(forKey: Key.automaticChecksEnabled) }
        set { defaults.set(newValue, forKey: Key.automaticChecksEnabled) }
    }

    var lastCheckDate: Date? {
        get {
            let stored = defaults.double(forKey: Key.lastCheckDate)
            guard stored > 0 else { return nil }
            return Date(timeIntervalSince1970: stored)
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Key.lastCheckDate)
            } else {
                defaults.removeObject(forKey: Key.lastCheckDate)
            }
        }
    }

    var lastStatusKind: String? {
        get { defaults.string(forKey: Key.lastStatusKind) }
        set { defaults.set(newValue, forKey: Key.lastStatusKind) }
    }
}
