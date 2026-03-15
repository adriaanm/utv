#if os(macOS)
import Foundation
import Network
import SwiftData
import OSLog

/// Minimal HTTP server that resolves YouTube video IDs to stream URLs and serves HLS manifests.
///
/// Advertises via Bonjour as `_utv._tcp` so tvOS clients can discover it.
/// Endpoints:
/// - `GET /channels` → returns JSON array of channels with their videos
/// - `GET /stream/<videoID>` → extracts streams, returns JSON with HLS manifest URL
/// - `GET /hls/<videoID>.m3u8` → serves a generated HLS manifest pointing to YouTube's adaptive streams
@MainActor
final class StreamServer: ObservableObject {
    private let logger = Logger(subsystem: "com.utv.app", category: "StreamServer")
    private var listener: NWListener?
    @Published private(set) var port: UInt16 = 0
    var modelContainer: ModelContainer?

    /// Cached manifests: videoID → (manifest string, timestamp)
    private var manifestCache: [String: (manifest: String, created: Date)] = [:]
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
        } else if path.hasPrefix("/hls/") && path.hasSuffix(".m3u8") {
            let videoID = String(path.dropFirst("/hls/".count).dropLast(".m3u8".count))
            handleHLSRequest(videoID: videoID, connection: connection)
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
            // Extract streams and generate manifest if not cached
            if !hasCachedManifest(videoID: videoID) {
                let formats = try await StreamExtractor.extract(videoID: videoID)
                let manifest = generateHLSManifest(from: formats)
                manifestCache[videoID] = (manifest, Date())
            }

            let hlsURL = "http://localhost:\(port)/hls/\(videoID).m3u8"
            let json = #"{"url":"\#(hlsURL)","videoID":"\#(videoID)"}"#
            sendResponse(connection: connection, status: "200 OK",
                        contentType: "application/json", body: json)
        } catch {
            logger.error("Stream extraction failed for \(videoID): \(error)")
            let errorJSON = #"{"error":"\#(error.localizedDescription)"}"#
            sendResponse(connection: connection, status: "502 Bad Gateway",
                        contentType: "application/json", body: errorJSON)
        }
    }

    // MARK: - /hls/<videoID>.m3u8

    private func handleHLSRequest(videoID: String, connection: NWConnection) {
        guard let cached = manifestCache[videoID] else {
            sendResponse(connection: connection, status: "404 Not Found",
                        contentType: "application/json",
                        body: #"{"error":"No manifest for \#(videoID). Call /stream/\#(videoID) first."}"#)
            return
        }

        sendResponse(connection: connection, status: "200 OK",
                    contentType: "application/vnd.apple.mpegurl", body: cached.manifest)
    }

    // MARK: - HLS manifest generation

    /// Generate a master HLS manifest from YouTube's adaptive formats.
    ///
    /// Picks the best video streams (by resolution) and best audio stream,
    /// creating variant entries that AVPlayer can switch between.
    private func generateHLSManifest(from formats: [StreamFormat]) -> String {
        let videoFormats = formats
            .filter { !$0.isAudio && $0.width != nil && $0.height != nil }
            .sorted { $0.bitrate > $1.bitrate }

        let audioFormats = formats
            .filter { $0.isAudio }
            .sorted { $0.bitrate > $1.bitrate }

        // If we have adaptive formats, build a proper master playlist
        if !videoFormats.isEmpty, let bestAudio = audioFormats.first {
            return buildMasterPlaylist(videoFormats: videoFormats, audio: bestAudio)
        }

        // Fallback: combined formats (muxed audio+video)
        let combined = formats.filter { !$0.isAudio && $0.qualityLabel != nil }
            .sorted { $0.bitrate > $1.bitrate }
        if let best = combined.first {
            return buildSimplePlaylist(url: best.url)
        }

        // Last resort: just use the highest bitrate stream
        if let any = formats.max(by: { $0.bitrate < $1.bitrate }) {
            return buildSimplePlaylist(url: any.url)
        }

        return "#EXTM3U\n#EXT-X-ENDLIST\n"
    }

    private func buildMasterPlaylist(videoFormats: [StreamFormat], audio: StreamFormat) -> String {
        var lines = ["#EXTM3U"]

        // Audio group
        let audioURI = audio.url.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? audio.url
        lines.append("""
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="default",DEFAULT=YES,AUTOSELECT=YES,URI="\(audioURI)"
        """.trimmingCharacters(in: .whitespaces))

        // Deduplicate by resolution, keeping highest bitrate per resolution
        var seen = Set<String>()
        for video in videoFormats {
            guard let w = video.width, let h = video.height else { continue }
            let key = "\(w)x\(h)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=\(video.bitrate),RESOLUTION=\(w)x\(h),AUDIO=\"audio\"")
            lines.append(video.url)
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private func buildSimplePlaylist(url: String) -> String {
        """
        #EXTM3U
        #EXT-X-TARGETDURATION:36000
        #EXTINF:36000,
        \(url)
        #EXT-X-ENDLIST
        """
    }

    // MARK: - Helpers

    private func hasCachedManifest(videoID: String) -> Bool {
        guard let cached = manifestCache[videoID] else { return false }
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
