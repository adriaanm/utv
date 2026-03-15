#if os(macOS)
import Foundation
import Network
import SwiftData
import OSLog
import WebKit

/// HTTP server that proxies YouTube video streams for tvOS clients.
///
/// Advertises via Bonjour as `_utv._tcp` so tvOS clients can discover it.
/// Endpoints:
/// - `GET /channels` → JSON array of channels with their videos
/// - `GET /stream/<videoID>` → extracts stream URL via headless WKWebView, returns proxy URL
/// - `GET /proxy/<videoID>` → proxies the video bytes from YouTube to the client
@MainActor
final class StreamServer: ObservableObject {
    private let logger = Logger(subsystem: "com.utv.app", category: "StreamServer")
    private var listener: NWListener?
    @Published private(set) var port: UInt16 = 0
    var modelContainer: ModelContainer?

    /// Cached stream URLs: videoID → (googlevideo URL, timestamp)
    private var streamCache: [String: (url: String, created: Date)] = [:]
    private let cacheDuration: TimeInterval = 5 * 3600  // 5 hours

    func start() {
        do {
            let params = NWParameters.tcp
            listener = try NWListener(using: params)
            listener?.service = NWListener.Service(name: "utv", type: "_utv._tcp")
            print("[StreamServer] created listener, setting up handlers...")

            listener?.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        if let port = self.listener?.port?.rawValue {
                            self.port = port
                            print("[StreamServer] listening on port \(port)")
                        }
                    case .waiting(let error):
                        print("[StreamServer] waiting: \(error)")
                    case .failed(let error):
                        print("[StreamServer] failed: \(error)")
                    case .cancelled:
                        print("[StreamServer] cancelled")
                    default:
                        break
                    }
                }
            }

            listener?.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in
                    self?.handleConnection(connection)
                }
            }

            listener?.start(queue: .main)
        } catch {
            logger.error("Failed to start server: \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            Task { @MainActor [weak self] in
                guard let self, let data, error == nil else {
                    connection.cancel()
                    return
                }

                guard let requestLine = String(data: data, encoding: .utf8)?
                    .components(separatedBy: "\r\n").first else {
                    connection.cancel()
                    return
                }

                await self.routeRequest(requestLine, connection: connection)
            }
        }
    }

    private func routeRequest(_ requestLine: String, connection: NWConnection) async {
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" else {
            sendResponse(connection: connection, status: "400 Bad Request",
                        contentType: "application/json", body: #"{"error":"Bad request"}"#)
            return
        }

        let path = String(parts[1])

        if path == "/channels" {
            await handleChannelsRequest(connection: connection)
        } else if path.hasPrefix("/stream/") {
            let videoID = String(path.dropFirst("/stream/".count))
            await handleStreamRequest(videoID: videoID, connection: connection)
        } else if path.hasPrefix("/proxy/") {
            let videoID = String(path.dropFirst("/proxy/".count))
            await handleProxyRequest(videoID: videoID, connection: connection)
        } else if path.hasPrefix("/debug/") {
            let videoID = String(path.dropFirst("/debug/".count))
            if let cached = streamCache[videoID] {
                sendResponse(connection: connection, status: "200 OK",
                            contentType: "text/plain", body: cached.url)
            } else {
                sendResponse(connection: connection, status: "404 Not Found",
                            contentType: "text/plain", body: "No cached URL for \(videoID)")
            }
        } else {
            sendResponse(connection: connection, status: "404 Not Found",
                        contentType: "application/json", body: #"{"error":"Not found"}"#)
        }
    }

    // MARK: - /channels

    private func handleChannelsRequest(connection: NWConnection) async {
        guard let container = modelContainer else {
            sendResponse(connection: connection, status: "500 Internal Server Error",
                        contentType: "application/json", body: #"{"error":"No model container"}"#)
            return
        }

        do {
            let context = ModelContext(container)
            let descriptor = FetchDescriptor<Channel>(sortBy: [SortDescriptor(\.displayName)])
            let channels = try context.fetch(descriptor)

            let remote = channels.map { channel in
                RemoteChannel(
                    channelID: channel.channelID,
                    handle: channel.handle,
                    displayName: channel.displayName,
                    videos: channel.videos.map { video in
                        RemoteVideo(
                            videoID: video.videoID,
                            title: video.title,
                            publishedAt: video.publishedAt,
                            thumbnailURL: video.thumbnailURL,
                            isShort: video.isShort,
                            watched: video.watched,
                            lastPosition: video.lastPosition,
                            duration: video.duration
                        )
                    }
                )
            }

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(remote)
            let json = String(data: data, encoding: .utf8) ?? "[]"
            sendResponse(connection: connection, status: "200 OK",
                        contentType: "application/json", body: json)
        } catch {
            let errorJSON = #"{"error":"\#(error.localizedDescription)"}"#
            sendResponse(connection: connection, status: "500 Internal Server Error",
                        contentType: "application/json", body: errorJSON)
        }
    }

    // MARK: - /stream/<videoID>

    private func handleStreamRequest(videoID: String, connection: NWConnection) async {
        do {
            // Extract stream URL if not cached
            if !hasCachedStream(videoID: videoID) {
                let extractor = StreamExtractor.acquire()
                let streamURL = try await extractor.extract(videoID: videoID)
                StreamExtractor.release(extractor)
                streamCache[videoID] = (streamURL, Date())
                logger.info("Extracted stream URL for \(videoID)")
            }

            // Return a proxy URL — the TV will fetch video bytes through us
            let proxyURL = "http://localhost:\(port)/proxy/\(videoID)"
            let json = #"{"url":"\#(proxyURL)","videoID":"\#(videoID)"}"#
            sendResponse(connection: connection, status: "200 OK",
                        contentType: "application/json", body: json)
        } catch {
            logger.error("Stream extraction failed for \(videoID): \(error)")
            let errorJSON = #"{"error":"\#(error.localizedDescription)"}"#
            sendResponse(connection: connection, status: "502 Bad Gateway",
                        contentType: "application/json", body: errorJSON)
        }
    }

    // MARK: - /proxy/<videoID>

    /// Proxies video bytes from YouTube to the client.
    /// The Mac fetches from googlevideo.com and relays to the Apple TV.
    private func handleProxyRequest(videoID: String, connection: NWConnection) async {
        guard let cached = streamCache[videoID] else {
            sendResponse(connection: connection, status: "404 Not Found",
                        contentType: "application/json",
                        body: #"{"error":"No stream for \#(videoID). Call /stream/\#(videoID) first."}"#)
            return
        }

        guard let youtubeURL = URL(string: cached.url) else {
            sendResponse(connection: connection, status: "500 Internal Server Error",
                        contentType: "application/json", body: #"{"error":"Invalid cached URL"}"#)
            return
        }

        do {
            // Get cookies from WKWebView's cookie store to authenticate with YouTube
            let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            let ytCookies = cookies.filter { $0.domain.contains("youtube") || $0.domain.contains("google") }
            let cookieHeader = ytCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

            var request = URLRequest(url: youtubeURL)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
                           forHTTPHeaderField: "User-Agent")
            request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
            request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            if !cookieHeader.isEmpty {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }

            // Stream the response using bytes to avoid loading entire video into memory
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                sendResponse(connection: connection, status: "502 Bad Gateway",
                            contentType: "application/json", body: #"{"error":"Bad upstream response"}"#)
                return
            }

            if httpResponse.statusCode != 200 {
                sendResponse(connection: connection, status: "\(httpResponse.statusCode) Upstream Error",
                            contentType: "application/json",
                            body: #"{"error":"YouTube returned \#(httpResponse.statusCode)"}"#)
                return
            }

            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "video/mp4"
            let contentLength = httpResponse.value(forHTTPHeaderField: "Content-Length") ?? "0"

            // Send HTTP headers first
            let header = """
            HTTP/1.1 200 OK\r
            Content-Type: \(contentType)\r
            Content-Length: \(contentLength)\r
            Access-Control-Allow-Origin: *\r
            Connection: close\r
            \r

            """
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in })

            // Stream video data in chunks
            var buffer = Data()
            let chunkSize = 64 * 1024  // 64KB chunks
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= chunkSize {
                    let chunk = buffer
                    buffer = Data()
                    connection.send(content: chunk, completion: .contentProcessed { _ in })
                }
            }
            // Send remaining bytes
            if !buffer.isEmpty {
                connection.send(content: buffer, completion: .contentProcessed { _ in })
            }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                          completion: .contentProcessed { _ in connection.cancel() })
        } catch {
            let errorJSON = #"{"error":"Proxy fetch failed: \#(error.localizedDescription)"}"#
            sendResponse(connection: connection, status: "502 Bad Gateway",
                        contentType: "application/json", body: errorJSON)
        }
    }

    // MARK: - Helpers

    private func hasCachedStream(videoID: String) -> Bool {
        guard let cached = streamCache[videoID] else { return false }
        return Date().timeIntervalSince(cached.created) < cacheDuration
    }

    private func sendResponse(connection: NWConnection, status: String, contentType: String, body: String) {
        let bodyData = Data(body.utf8)
        let header = """
        HTTP/1.1 \(status)\r
        Content-Type: \(contentType)\r
        Content-Length: \(bodyData.count)\r
        Access-Control-Allow-Origin: *\r
        Connection: close\r
        \r

        """
        var responseData = Data(header.utf8)
        responseData.append(bodyData)

        connection.send(content: responseData, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
#endif
