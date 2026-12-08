import Foundation
import Testing
@testable import ShareKeeper

struct NetworkMonitorTests {
    @Test func realNetworkMonitorSkipsIPLiteralsAndRejectsInvalidHost() async {
        let monitor = NetworkMonitor()

        let ipv4 = await monitor.resolveHost("127.0.0.1", timeoutSeconds: 1.0)
        #expect(ipv4 == .resolved(addresses: ["127.0.0.1"], skippedIPLiteral: true))

        let ipv6 = await monitor.resolveHost("::1", timeoutSeconds: 1.0)
        #expect(ipv6 == .resolved(addresses: ["::1"], skippedIPLiteral: true))

        let bracketedIPv6 = await monitor.resolveHost("[fe80::1]", timeoutSeconds: 1.0)
        #expect(bracketedIPv6 == .resolved(addresses: ["fe80::1"], skippedIPLiteral: true))

        let empty = await monitor.resolveHost("   ", timeoutSeconds: 1.0)
        #expect(empty == .invalidHost)

        let badChars = await monitor.resolveHost("bad host name!", timeoutSeconds: 1.0)
        #expect(badChars == .invalidHost)
    }

    @Test func realNetworkMonitorDetectsLoopbackTCPListenerAndClosedPort() async throws {
        let server = try await LoopbackTCPServer()
        let boundPort = server.port

        let monitor = NetworkMonitor()
        let reachable = await monitor.isTCPReachable(
            host: "127.0.0.1",
            port: boundPort,
            timeoutSeconds: 1.0
        )
        #expect(reachable == true)

        await server.stopAndWait()

        let closed = await monitor.isTCPReachable(
            host: "127.0.0.1",
            port: boundPort,
            timeoutSeconds: 0.5
        )
        #expect(closed == false)
    }

    @Test func realNetworkMonitorStreamsInitialPathSnapshot() async throws {
        let monitor = NetworkMonitor()
        let stream = monitor.pathUpdates()

        let snapshot: NetworkSnapshot? = try await withThrowingTaskGroup(of: NetworkSnapshot?.self) { group in
            group.addTask {
                for await item in stream {
                    return item
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }

        let received = try #require(snapshot)
        #expect(!received.summaryDescription.isEmpty)
        #expect(await monitor.currentPathSnapshot() == received)
    }
}
