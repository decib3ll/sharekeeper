import Foundation

/// A network-volume transition reported by the system.
nonisolated enum VolumeChange: Equatable, Sendable {
    case mounted(url: URL)
    case unmounted(url: URL)
}

/// Abstraction over the system's volume mount/unmount notifications so UI and services can
/// react to mounts without registering their own `NSWorkspace` observers.
protocol VolumeObserving: Sendable {
    /// Streams volume transitions. Each subscription owns one system observer, which is torn
    /// down when the stream terminates.
    func volumeChanges() -> AsyncStream<VolumeChange>
}
