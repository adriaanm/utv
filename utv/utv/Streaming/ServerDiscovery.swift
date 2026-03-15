import Foundation
import Network
import OSLog

/// Discovers utv stream servers on the local network via Bonjour.
///
/// Uses `NWBrowser` to find `_utv._tcp` services. Auto-selects the first
/// server found. Primarily used on tvOS but available on all platforms.
@MainActor
final class ServerDiscovery: ObservableObject {
    static let shared = ServerDiscovery()

    private let logger = Logger(subsystem: "com.utv.app", category: "ServerDiscovery")
    private var browser: NWBrowser?

    @Published private(set) var servers: [Server] = []
    @Published private(set) var isSearching = false

    struct Server: Identifiable, Hashable {
        let id: String
        let name: String
        let endpoint: NWEndpoint
    }

    private init() {}

    func start() {
        let params = NWParameters()
        params.includePeerToPeer = true
        browser = NWBrowser(for: .bonjour(type: "_utv._tcp", domain: nil), using: params)

        browser?.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isSearching = true
                    self.logger.info("Browsing for utv servers...")
                case .failed(let error):
                    self.logger.error("Browse failed: \(error)")
                    self.isSearching = false
                case .cancelled:
                    self.isSearching = false
                default:
                    break
                }
            }
        }

        browser?.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.servers = results.map { result in
                    let name: String
                    switch result.endpoint {
                    case .service(let n, _, _, _):
                        name = n
                    default:
                        name = "utv server"
                    }
                    return Server(
                        id: "\(result.endpoint)",
                        name: name,
                        endpoint: result.endpoint
                    )
                }
                if !self.servers.isEmpty {
                    self.logger.info("Found \(self.servers.count) server(s)")
                }
            }
        }

        browser?.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        servers = []
        isSearching = false
    }

    /// The first discovered server, if any.
    var selectedServer: Server? { servers.first }
}
