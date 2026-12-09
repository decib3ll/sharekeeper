import AppKit
import Foundation

/// `VolumeObserving` backed by the shared `NSWorkspace` volume notifications.
///
/// Uses the same async-sequence pattern as `MountEngine`'s workspace observer so the stream
/// stays usable from any isolation domain, and removes the system observers when the stream
/// terminates.
nonisolated struct WorkspaceVolumeMonitor: VolumeObserving {
    func volumeChanges() -> AsyncStream<VolumeChange> {
        let center = NSWorkspace.shared.notificationCenter
        return AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            let task = Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for await notification in center.notifications(named: NSWorkspace.didMountNotification) {
                            if Task.isCancelled { break }
                            guard let url = Self.volumeURL(from: notification) else { continue }
                            continuation.yield(.mounted(url: url))
                        }
                    }
                    group.addTask {
                        for await notification in center.notifications(named: NSWorkspace.didUnmountNotification) {
                            if Task.isCancelled { break }
                            guard let url = Self.volumeURL(from: notification) else { continue }
                            continuation.yield(.unmounted(url: url))
                        }
                    }
                    await group.waitForAll()
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    /// `didMount`/`didUnmount` carry the volume under the standard userInfo key; some
    /// unmount broadcasts only report a device path.
    private static func volumeURL(from notification: Notification) -> URL? {
        if let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
            return url.standardizedFileURL
        }
        if let path = notification.userInfo?["NSDevicePath"] as? String {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return nil
    }
}
