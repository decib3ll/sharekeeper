import Darwin

/// NetFS status codes shared by the mount, diagnostics, and presentation layers.
nonisolated enum NetFSStatus {
    /// `userCanceledErr`, returned when the user dismisses the standard NetFS share picker.
    static let userCanceled: Int32 = -128

    /// Returns whether a status represents a cooperative or user cancellation rather than a failure.
    static func isCancellation(_ status: Int32) -> Bool {
        status == ECANCELED || status == userCanceled
    }
}
