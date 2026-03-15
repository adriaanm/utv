import Foundation

/// Codable types for the channel/video data sent from the macOS server to tvOS clients.
/// These mirror the SwiftData models but are plain structs for JSON transport.

struct RemoteChannel: Codable, Identifiable, Hashable {
    let channelID: String
    let handle: String
    let displayName: String
    let videos: [RemoteVideo]

    var id: String { channelID }

    var unwatchedCount: Int {
        videos.filter { !$0.watched && !$0.isShort }.count
    }
}

struct RemoteVideo: Codable, Identifiable, Hashable {
    let videoID: String
    let title: String
    let publishedAt: Date
    let thumbnailURL: String?
    let isShort: Bool
    let watched: Bool
    let lastPosition: Double
    let duration: Double

    var id: String { videoID }
}
