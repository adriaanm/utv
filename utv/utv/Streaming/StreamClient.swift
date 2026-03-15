import Foundation
import Network
import OSLog

/// Client for the utv stream server. Resolves a video ID to a playable stream URL.
struct StreamClient {
    private static let logger = Logger(subsystem: "com.utv.app", category: "StreamClient")

    struct StreamInfo: Codable {
        let url: String
        let videoID: String
    }

    enum ClientError: Error, LocalizedError {
        case noServer
        case resolveFailed
        case requestFailed(String)

        var errorDescription: String? {
            switch self {
            case .noServer: return "No utv server found on the network"
            case .resolveFailed: return "Could not resolve server address"
            case .requestFailed(let msg): return "Stream request failed: \(msg)"
            }
        }
    }

    /// Resolve a video ID to a stream URL via the utv server.
    @MainActor
    static func resolve(videoID: String, server: ServerDiscovery.Server) async throws -> StreamInfo {
        let (host, port) = try await resolveEndpoint(server.endpoint)
        let url = URL(string: "http://\(host):\(port)/stream/\(videoID)")!

        logger.info("Requesting stream for \(videoID) from \(host):\(port)")

        let (data, response) = try await URLSession.shared.data(from: url)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClientError.requestFailed("Invalid response")
        }

        if httpResponse.statusCode != 200 {
            if let errorJSON = try? JSONDecoder().decode([String: String].self, from: data),
               let errorMsg = errorJSON["error"] {
                throw ClientError.requestFailed(errorMsg)
            }
            throw ClientError.requestFailed("HTTP \(httpResponse.statusCode)")
        }

        let info = try JSONDecoder().decode(StreamInfo.self, from: data)

        // Rewrite localhost URLs to use the actual server host
        let rewrittenURL = info.url.replacingOccurrences(of: "localhost", with: host)
        return StreamInfo(url: rewrittenURL, videoID: info.videoID)
    }

    // MARK: - Endpoint resolution

    /// Resolve a Bonjour NWEndpoint to a host:port pair.
    private static func resolveEndpoint(_ endpoint: NWEndpoint) async throws -> (String, UInt16) {
        return try await withCheckedThrowingContinuation { continuation in
            let connection = NWConnection(to: endpoint, using: .tcp)
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let innerEndpoint = connection.currentPath?.remoteEndpoint,
                       case .hostPort(let host, let port) = innerEndpoint {
                        let hostString: String
                        switch host {
                        case .ipv4(let addr):
                            hostString = "\(addr)"
                        case .ipv6(let addr):
                            hostString = "\(addr)"
                        case .name(let name, _):
                            hostString = name
                        @unknown default:
                            hostString = "\(host)"
                        }
                        connection.cancel()
                        continuation.resume(returning: (hostString, port.rawValue))
                    } else {
                        connection.cancel()
                        continuation.resume(throwing: ClientError.resolveFailed)
                    }
                case .failed(let error):
                    connection.cancel()
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            connection.start(queue: .main)
        }
    }
}
