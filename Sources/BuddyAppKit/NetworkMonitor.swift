import Network
import Observation

/// Defaults to online until the first system path arrives.
@MainActor
@Observable
public final class NetworkMonitor {
    public static let shared = NetworkMonitor()
    public private(set) var isOffline = false
    @ObservationIgnored private var started = false

    init() {}

    /// The shared monitor lasts for the process lifetime. A single consumer
    /// applies path updates in order, even when the main actor is busy.
    public func start() {
        guard !started else { return }
        started = true
        Task {
            for await path in NWPathMonitor() {
                update(path.status)
            }
        }
    }

    func update(_ status: NWPath.Status) {
        let offline = status != .satisfied
        if isOffline != offline {
            isOffline = offline
        }
    }
}
