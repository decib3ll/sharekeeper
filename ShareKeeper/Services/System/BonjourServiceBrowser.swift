import Darwin
import Foundation
import os

/// Live Bonjour browser for SMB (`_smb._tcp`), WebDAVS (`_webdavs._tcp`), and WebDAV
/// (`_webdav._tcp`). `NetServiceBrowser` and `NetService` are scheduled on `RunLoop.main`
/// inside an `@unchecked Sendable` session owned by this actor and torn down cleanly on `stop()`.
actor BonjourServiceBrowser: ServiceDiscovering {
    static let browseDomain = "local."
    static let resolveTimeoutSeconds: TimeInterval = 5.0

    static let supportedServiceTypes: [(type: String, protocolType: ShareProtocol)] = [
        ("_smb._tcp.", .smb),
        ("_webdavs._tcp.", .webdavs),
        ("_webdav._tcp.", .webdav)
    ]

    private var continuations: [UUID: AsyncStream<DiscoveryEvent>.Continuation] = [:]
    private var activeSession: BrowseSession?
    private var activeSessionID: UUID?
    private var currentState: DiscoveryState = .idle

    deinit {
        activeSession?.invalidateFromAnyContext()
        activeSession = nil
        activeSessionID = nil
        for continuation in continuations.values {
            continuation.finish()
        }
    }

    nonisolated func events() -> AsyncStream<DiscoveryEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            Task {
                await self.registerContinuation(continuation, id: id)
            }
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeContinuation(id: id)
                }
            }
        }
    }

    func start() async {
        await stopActiveSession()

        let sessionID = UUID()
        let session = BrowseSession { [weak self] event in
            Task {
                await self?.handleSessionEvent(event, sessionID: sessionID)
            }
        }
        activeSession = session
        activeSessionID = sessionID
        emit(.state(.discovering))

        await MainActor.run {
            session.startOnMainRunLoop()
        }
    }

    func stop() async {
        let hadSession = activeSession != nil || currentState != .idle
        await stopActiveSession()
        if hadSession {
            emit(.state(.idle))
        }
    }

    // MARK: - Stream Management

    private func registerContinuation(
        _ continuation: AsyncStream<DiscoveryEvent>.Continuation,
        id: UUID
    ) {
        continuations[id] = continuation
        continuation.yield(.state(currentState))
    }

    private func removeContinuation(id: UUID) async {
        continuations.removeValue(forKey: id)
        if continuations.isEmpty, activeSession != nil {
            await stopActiveSession()
            currentState = .idle
        }
    }

    private func stopActiveSession() async {
        let session = activeSession
        activeSession = nil
        activeSessionID = nil
        if let session {
            await MainActor.run {
                session.invalidateOnMainRunLoop()
            }
        }
    }

    private func handleSessionEvent(_ event: DiscoveryEvent, sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        emit(event)
    }

    private func emit(_ event: DiscoveryEvent) {
        if case let .state(state) = event {
            currentState = state
        }
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    // MARK: - Helpers

    nonisolated static func protocolType(forServiceType rawType: String) -> ShareProtocol? {
        let normalized = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmed = normalized.hasSuffix(".") ? normalized : normalized + "."
        return supportedServiceTypes.first { $0.type == trimmed }?.protocolType
    }

    nonisolated static func parseTXTPathHints(from txtData: Data?) -> [String] {
        guard let txtData, !txtData.isEmpty else {
            return []
        }
        let dict = NetService.dictionary(fromTXTRecord: txtData)
        var rawHints: [String] = []
        for (key, valueData) in dict where key.lowercased() == "path" {
            if let decoded = String(data: valueData, encoding: .utf8) {
                rawHints.append(decoded)
            }
        }
        return DiscoveryKey.normalizePathHints(rawHints)
    }

    nonisolated static func firstNumericHost(from addresses: [Data]?) -> String? {
        guard let addresses else { return nil }
        for addressData in addresses {
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status: Int32 = addressData.withUnsafeBytes { rawBuffer in
                guard let addrPtr = rawBuffer.baseAddress?.assumingMemoryBound(to: sockaddr.self) else {
                    return EAI_FAIL
                }
                return Darwin.getnameinfo(
                    addrPtr,
                    socklen_t(rawBuffer.count),
                    &hostBuffer,
                    socklen_t(hostBuffer.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
            }
            if status == 0 {
                let raw = String(cString: hostBuffer)
                // Strip IPv6 zone suffixes like `%en0` so NetFS URLs remain valid.
                let hostWithoutZone = raw.split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw
                let cleaned = DiscoveryKey.normalizeHost(hostWithoutZone)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return nil
    }
}

// MARK: - NetServiceBrowser / NetService Session

private nonisolated struct BrowseServiceIdentity: Hashable, Sendable {
    let name: String
    let type: String
    let domain: String

    init(service: NetService) {
        self.name = service.name
        self.type = service.type
        self.domain = service.domain
    }
}

/// Main-run-loop owner for one active Bonjour scan. All `NetServiceBrowser` and `NetService`
/// interactions and delegate callbacks execute strictly on the main thread/RunLoop, while the
/// `@unchecked Sendable` conformance lets the owning actor start and tear it down cleanly.
private nonisolated final class BrowseSession: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, @unchecked Sendable {
    private var isInvalidated = false
    private var browsers: [NetServiceBrowser] = []
    private var resolvingServices: [BrowseServiceIdentity: NetService] = [:]
    private var resolvedKeyByIdentity: [BrowseServiceIdentity: String] = [:]
    private var onEvent: (@Sendable (DiscoveryEvent) -> Void)?

    init(onEvent: @escaping @Sendable (DiscoveryEvent) -> Void) {
        self.onEvent = onEvent
        super.init()
    }

    func startOnMainRunLoop() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isInvalidated else { return }

        var createdBrowsers: [NetServiceBrowser] = []
        for entry in BonjourServiceBrowser.supportedServiceTypes {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.schedule(in: .main, forMode: .common)
            browser.searchForServices(ofType: entry.type, inDomain: BonjourServiceBrowser.browseDomain)
            createdBrowsers.append(browser)
        }
        browsers = createdBrowsers
    }

    func invalidateOnMainRunLoop() {
        dispatchPrecondition(condition: .onQueue(.main))
        isInvalidated = true
        onEvent = nil

        let servicesToStop = Array(resolvingServices.values)
        resolvingServices.removeAll()
        resolvedKeyByIdentity.removeAll()
        for service in servicesToStop {
            service.delegate = nil
            service.stop()
            service.remove(from: .main, forMode: .common)
        }

        let browsersToStop = browsers
        browsers.removeAll()
        for browser in browsersToStop {
            browser.delegate = nil
            browser.stop()
            browser.remove(from: .main, forMode: .common)
        }
    }

    func invalidateFromAnyContext() {
        if Thread.isMainThread {
            invalidateOnMainRunLoop()
        } else {
            DispatchQueue.main.async { [self] in
                self.invalidateOnMainRunLoop()
            }
        }
    }

    private func forward(_ event: DiscoveryEvent) {
        guard !isInvalidated else { return }
        onEvent?(event)
    }

    // MARK: NetServiceBrowserDelegate

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isInvalidated,
              BonjourServiceBrowser.protocolType(forServiceType: service.type) != nil else {
            return
        }
        let identity = BrowseServiceIdentity(service: service)
        if let previous = resolvingServices.removeValue(forKey: identity) {
            previous.delegate = nil
            previous.stop()
            previous.remove(from: .main, forMode: .common)
        }
        resolvingServices[identity] = service
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: BonjourServiceBrowser.resolveTimeoutSeconds)
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isInvalidated else { return }
        let identity = BrowseServiceIdentity(service: service)
        if let pending = resolvingServices.removeValue(forKey: identity) {
            pending.delegate = nil
            pending.stop()
            pending.remove(from: .main, forMode: .common)
        }
        if let removedKey = resolvedKeyByIdentity.removeValue(forKey: identity) {
            let stillBacked = resolvedKeyByIdentity.values.contains(removedKey)
            if !stillBacked {
                forward(.gone(discoveryKey: removedKey))
            }
        }
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard !isInvalidated else { return }
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        let message = String(localized: "Bonjour service discovery could not start (error \(code)).")
        AppLog.network.warning("Bonjour browser failed to search: code=\(code, privacy: .public)")
        forward(.state(.failed(message)))
    }

    // MARK: NetServiceDelegate

    func netServiceDidResolveAddress(_ sender: NetService) {
        dispatchPrecondition(condition: .onQueue(.main))
        let identity = BrowseServiceIdentity(service: sender)
        defer {
            resolvingServices.removeValue(forKey: identity)
            sender.delegate = nil
            sender.stop()
            sender.remove(from: .main, forMode: .common)
        }

        guard !isInvalidated,
              let protocolType = BonjourServiceBrowser.protocolType(forServiceType: sender.type) else {
            return
        }

        let resolvedHostName = sender.hostName.map(DiscoveryKey.normalizeHost)
        let host: String
        if let resolvedHostName, !resolvedHostName.isEmpty {
            host = resolvedHostName
        } else if let numericHost = BonjourServiceBrowser.firstNumericHost(from: sender.addresses) {
            host = numericHost
        } else {
            return
        }

        let port: UInt16
        if sender.port > 0, sender.port <= Int(UInt16.max) {
            port = UInt16(sender.port)
        } else {
            port = protocolType.defaultPort
        }

        let pathHints = BonjourServiceBrowser.parseTXTPathHints(from: sender.txtRecordData())
        let server = DiscoveredServer(
            protocolType: protocolType,
            host: host,
            port: port,
            instanceName: sender.name,
            candidatePaths: pathHints
        )

        resolvedKeyByIdentity[identity] = server.discoveryKey
        forward(.found(server))
    }

    func netService(
        _ sender: NetService,
        didNotResolve errorDict: [String: NSNumber]
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        let identity = BrowseServiceIdentity(service: sender)
        resolvingServices.removeValue(forKey: identity)
        sender.delegate = nil
        sender.stop()
        sender.remove(from: .main, forMode: .common)
    }
}
