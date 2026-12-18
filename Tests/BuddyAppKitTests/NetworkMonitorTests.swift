@testable import BuddyAppKit
import Network
import Testing

@MainActor
struct NetworkMonitorTests {
    @Test func `only a satisfied path restores connectivity`() {
        let monitor = NetworkMonitor()
        #expect(!monitor.isOffline)
        monitor.update(.unsatisfied)
        #expect(monitor.isOffline)
        monitor.update(.requiresConnection)
        #expect(monitor.isOffline)
        monitor.update(.satisfied)
        #expect(!monitor.isOffline)
    }
}
