import Foundation
import NetFS
import os

/// Options that affect how NetFS opens and mounts a share.
nonisolated struct NetFSMountOptions: Sendable {
    /// Show the standard NetFS share picker when the URL does not identify a mountable root.
    var allowUI: Bool
    var isGuest: Bool
    var allowLoopback: Bool
}

/// Result reported by a completed NetFS mount request.
nonisolated struct NetFSMountReport: Sendable {
    let status: Int32
    let mountPoints: [URL]
}

/// Result of starting an asynchronous NetFS mount request.
nonisolated enum NetFSMountStartResult: Sendable {
    /// The request started; `cancel` aborts it. NetFS does not invoke the completion
    /// handler after a successful cancel.
    case started(cancel: @Sendable () -> Void)
    /// The request failed to start synchronously; NetFS will not invoke the completion handler.
    case failed(Int32)
}

/// Abstraction over `NetFSMountURLAsync` so the mount state machine can be tested without NetFS.
nonisolated protocol NetFSClient: Sendable {
    func startMount(
        url: URL,
        username: String?,
        password: String?,
        options: NetFSMountOptions,
        queue: DispatchQueue,
        completion: @escaping @Sendable (NetFSMountReport) -> Void
    ) -> NetFSMountStartResult
}

/// Production `NetFSClient` backed by `NetFSMountURLAsync` / `NetFSMountURLCancel`.
nonisolated struct SystemNetFSClient: NetFSClient {
    func startMount(
        url: URL,
        username: String?,
        password: String?,
        options: NetFSMountOptions,
        queue: DispatchQueue,
        completion: @escaping @Sendable (NetFSMountReport) -> Void
    ) -> NetFSMountStartResult {
        let openOptions = NSMutableDictionary()
        // A server-only SMB URL has no mountable root on most servers. Letting
        // NetFS show its standard share picker is the only way to complete that
        // mount; named shares still use NoUI so background retries stay silent.
        openOptions[kNAUIOptionKey] = options.allowUI ? kNAUIOptionAllowUI : kNAUIOptionNoUI
        if options.isGuest {
            openOptions[kNetFSUseGuestKey] = true
        }
        if options.allowLoopback {
            openOptions[kNetFSAllowLoopbackKey] = true
        }

        let mountOptions = NSMutableDictionary()
        mountOptions[kNetFSSoftMountKey] = true
        mountOptions[kNetFSAllowSubMountsKey] = true

        let cfUser: CFString? = options.isGuest ? nil : username.flatMap { trimmed -> CFString? in
            let clean = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : (clean as CFString)
        }
        let cfPass: CFString? = options.isGuest ? nil : password.flatMap {
            $0.isEmpty ? nil : ($0 as CFString)
        }

        AppLog.netFS.debug(
            "Starting NetFS mount for \(url.absoluteString, privacy: .private) (guest: \(options.isGuest, privacy: .public), allowUI: \(options.allowUI, privacy: .public))."
        )

        var requestID: AsyncRequestID?
        let startStatus = NetFSMountURLAsync(
            url as CFURL,
            nil,
            cfUser,
            cfPass,
            openOptions as CFMutableDictionary,
            mountOptions as CFMutableDictionary,
            &requestID,
            queue
        ) { status, _, mountPoints in
            let report = NetFSMountReport(
                status: status,
                mountPoints: Self.parseMountPoints(mountPoints)
            )
            AppLog.netFS.debug(
                "NetFS mount finished with status \(status, privacy: .public) and \(report.mountPoints.count, privacy: .public) mount point(s)."
            )
            completion(report)
        }

        guard startStatus == 0 else {
            // NetFSMountURLAsync does not invoke the completion handler when returning non-zero.
            AppLog.netFS.error("NetFSMountURLAsync could not start (status \(startStatus, privacy: .public)).")
            return .failed(startStatus)
        }

        guard let requestID else {
            AppLog.netFS.debug("NetFSMountURLAsync started without a cancellable request identifier.")
            return .started(cancel: {})
        }

        // Keep the request address as a Sendable value; the pointer itself is only
        // reconstructed inside the cancel closure.
        let requestAddress = UInt(bitPattern: requestID)
        return .started(cancel: {
            guard let request = UnsafeMutableRawPointer(bitPattern: requestAddress) else {
                return
            }
            let cancelStatus = NetFSMountURLCancel(request)
            if cancelStatus != 0 {
                AppLog.netFS.debug("NetFSMountURLCancel returned \(cancelStatus, privacy: .public)")
            }
        })
    }

    private static func parseMountPoints(_ mountPoints: CFArray?) -> [URL] {
        guard let items = mountPoints as? [Any] else {
            return []
        }
        var urls: [URL] = []
        urls.reserveCapacity(items.count)
        for item in items {
            if let path = item as? String, !path.isEmpty {
                urls.append(URL(fileURLWithPath: path).standardizedFileURL)
            } else if let url = item as? URL {
                urls.append(url.standardizedFileURL)
            }
        }
        return urls
    }
}
