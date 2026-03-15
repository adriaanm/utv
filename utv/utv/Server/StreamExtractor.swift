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

/// Extracts direct stream URLs from YouTube using the innertube player API.
///
/// Uses the ANDROID_VR client identity which returns direct URLs (no signature
/// cipher) for all qualities up to 2160p.
struct StreamExtractor {

    enum ExtractionError: Error, LocalizedError {
        case requestFailed
        case notPlayable(String)
        case noStreamingData
        case noPlayableStreams

        var errorDescription: String? {
            switch self {
            case .requestFailed: return "Failed to fetch player response"
            case .notPlayable(let reason): return "Video not playable: \(reason)"
            case .noStreamingData: return "No streaming data in player response"
            case .noPlayableStreams: return "No playable stream URLs found"
            }
        }
    }

    /// Extract all available stream formats for a video.
    static func extract(videoID: String) async throws -> [StreamFormat] {
        let playerResponse = try await fetchPlayerResponse(videoID: videoID)
        return try parseStreamingData(from: playerResponse)
    }

    // MARK: - Private

    /// Fetch player response via the innertube player API using the ANDROID_VR client.
    private static func fetchPlayerResponse(videoID: String) async throws -> [String: Any] {
        let url = URL(string: "https://www.youtube.com/youtubei/v1/player?key=AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Linux; Android 12)", forHTTPHeaderField: "User-Agent")

        let body: [String: Any] = [
            "videoId": videoID,
            "context": [
                "client": [
                    "clientName": "ANDROID_VR",
                    "clientVersion": "1.57.29",
                ]
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExtractionError.requestFailed
        }

        // Check playability
        if let status = dict["playabilityStatus"] as? [String: Any],
           let statusStr = status["status"] as? String, statusStr != "OK" {
            let reason = status["reason"] as? String ?? statusStr
            throw ExtractionError.notPlayable(reason)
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
