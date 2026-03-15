#if os(macOS)
import Foundation

/// Represents a single audio or video stream from YouTube's player response.
struct StreamFormat: Codable, Sendable {
    let itag: Int
    let url: String
    let mimeType: String        // "video/mp4; codecs=...", "audio/mp4; codecs=..."
    let qualityLabel: String?   // "1080p", "720p" (nil for audio)
    let width: Int?
    let height: Int?
    let bitrate: Int
    let isAudio: Bool           // derived from mimeType
}

/// Extracts direct stream URLs from YouTube watch pages.
///
/// Follows the same pattern as `ChannelBrowser.extractYtInitialData()`:
/// fetch HTML, find embedded JSON via brace-depth matching, parse streaming data.
struct StreamExtractor {

    enum ExtractionError: Error, LocalizedError {
        case fetchFailed
        case noPlayerResponse
        case noStreamingData
        case noPlayableStreams

        var errorDescription: String? {
            switch self {
            case .fetchFailed: return "Failed to fetch watch page"
            case .noPlayerResponse: return "Could not find ytInitialPlayerResponse"
            case .noStreamingData: return "No streaming data in player response"
            case .noPlayableStreams: return "No playable stream URLs found"
            }
        }
    }

    /// Extract all available stream formats for a video.
    static func extract(videoID: String) async throws -> [StreamFormat] {
        let html = try await fetchWatchPage(videoID: videoID)
        let playerResponse = try extractPlayerResponse(from: html)
        return try parseStreamingData(from: playerResponse)
    }

    // MARK: - Private

    private static func fetchWatchPage(videoID: String) async throws -> String {
        let url = URL(string: "https://www.youtube.com/watch?v=\(videoID)")!
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        await ConsentManager.shared.applyToRequest(&request)

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let html = String(data: data, encoding: .utf8) else {
            throw ExtractionError.fetchFailed
        }
        return html
    }

    /// Extract `ytInitialPlayerResponse` JSON from the HTML using brace-depth matching.
    private static func extractPlayerResponse(from html: String) throws -> [String: Any] {
        guard let startRange = html.range(of: "var ytInitialPlayerResponse = ") else {
            throw ExtractionError.noPlayerResponse
        }
        let jsonStart = startRange.upperBound
        let remaining = html[jsonStart...]

        var depth = 0
        var endIndex = remaining.startIndex
        for i in remaining.indices {
            let c = remaining[i]
            if c == "{" { depth += 1 }
            else if c == "}" {
                depth -= 1
                if depth == 0 {
                    endIndex = remaining.index(after: i)
                    break
                }
            }
        }

        guard depth == 0, endIndex > remaining.startIndex else {
            throw ExtractionError.noPlayerResponse
        }

        let jsonString = remaining[remaining.startIndex..<endIndex]
        guard let data = jsonString.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExtractionError.noPlayerResponse
        }
        return dict
    }

    /// Parse streamingData.adaptiveFormats[] and streamingData.formats[] into StreamFormat array.
    private static func parseStreamingData(from playerResponse: [String: Any]) throws -> [StreamFormat] {
        guard let streamingData = playerResponse["streamingData"] as? [String: Any] else {
            throw ExtractionError.noStreamingData
        }

        var formats: [StreamFormat] = []

        // Adaptive formats (separate audio/video, supports 1080p+)
        if let adaptive = streamingData["adaptiveFormats"] as? [[String: Any]] {
            formats.append(contentsOf: adaptive.compactMap { parseFormat($0) })
        }

        // Combined formats (muxed audio+video, max 720p) as fallback
        if let combined = streamingData["formats"] as? [[String: Any]] {
            formats.append(contentsOf: combined.compactMap { parseFormat($0) })
        }

        guard !formats.isEmpty else {
            throw ExtractionError.noPlayableStreams
        }

        return formats
    }

    private static func parseFormat(_ dict: [String: Any]) -> StreamFormat? {
        guard let itag = dict["itag"] as? Int,
              let url = dict["url"] as? String,
              let mimeType = dict["mimeType"] as? String,
              let bitrate = dict["bitrate"] as? Int else {
            return nil
        }

        return StreamFormat(
            itag: itag,
            url: url,
            mimeType: mimeType,
            qualityLabel: dict["qualityLabel"] as? String,
            width: dict["width"] as? Int,
            height: dict["height"] as? Int,
            bitrate: bitrate,
            isAudio: mimeType.hasPrefix("audio/")
        )
    }
}
#endif
