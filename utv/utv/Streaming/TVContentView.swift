#if os(tvOS)
import SwiftUI
import AVKit

/// tvOS content view that fetches channels from the macOS server.
/// No local channel management — just browse and play.
struct TVContentView: View {
    @EnvironmentObject private var discovery: ServerDiscovery

    @State private var channels: [RemoteChannel] = []
    @State private var selectedChannel: RemoteChannel?
    @State private var playingVideo: RemoteVideo?
    @State private var isLoading = true
    @State private var error: String?

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .task {
            discovery.start()
            await waitForServerAndLoad()
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        Group {
            if isLoading {
                VStack(spacing: 16) {
                    ProgressView()
                    if discovery.selectedServer == nil {
                        Text("Looking for utv server...")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Loading channels...")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let error {
                ContentUnavailableView(
                    "Connection Error",
                    systemImage: "wifi.exclamationmark",
                    description: Text(error)
                )
            } else {
                List(channels, selection: $selectedChannel) { channel in
                    NavigationLink(value: channel) {
                        TVChannelRow(channel: channel)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await refreshChannels() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isLoading)
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let playingVideo, let server = discovery.selectedServer {
            TVRemotePlayerView(video: playingVideo, server: server) {
                self.playingVideo = nil
            }
        } else if let selectedChannel {
            TVVideoListView(channel: selectedChannel) { video in
                playingVideo = video
            }
        } else {
            ContentUnavailableView(
                "Select a Channel",
                systemImage: "tv",
                description: Text("Channels are managed on your Mac")
            )
        }
    }

    // MARK: - Loading

    private func waitForServerAndLoad() async {
        // Wait up to 10 seconds for server discovery
        for _ in 0..<20 {
            if discovery.selectedServer != nil { break }
            try? await Task.sleep(for: .milliseconds(500))
        }

        if discovery.selectedServer == nil {
            error = "No utv server found. Make sure the macOS app is running on your network."
            isLoading = false
            return
        }

        await refreshChannels()
    }

    private func refreshChannels() async {
        guard let server = discovery.selectedServer else { return }
        isLoading = true
        error = nil

        do {
            channels = try await StreamClient.fetchChannels(server: server)
            if selectedChannel == nil, let first = channels.first {
                selectedChannel = first
            }
        } catch {
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}

// MARK: - Channel Row

struct TVChannelRow: View {
    let channel: RemoteChannel

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(channel.handle)
                    .fontWeight(.medium)
                Text(channel.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if channel.unwatchedCount > 0 {
                Text("\(channel.unwatchedCount)")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.blue)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }
        }
    }
}

// MARK: - Video List

struct TVVideoListView: View {
    let channel: RemoteChannel
    let onPlay: (RemoteVideo) -> Void

    private var sortedVideos: [RemoteVideo] {
        channel.videos
            .filter { !$0.isShort }
            .sorted { $0.publishedAt > $1.publishedAt }
    }

    var body: some View {
        List {
            ForEach(sortedVideos) { video in
                Button { onPlay(video) } label: {
                    TVVideoRow(video: video)
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle(channel.displayName)
    }
}

struct TVVideoRow: View {
    let video: RemoteVideo

    var body: some View {
        HStack(spacing: 12) {
            if let urlString = video.thumbnailURL, let url = URL(string: urlString) {
                AsyncImage(url: url) { image in
                    image.resizable().aspectRatio(16/9, contentMode: .fit)
                } placeholder: {
                    Rectangle().fill(.quaternary).aspectRatio(16/9, contentMode: .fit)
                }
                .frame(width: 320)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(video.title)
                    .fontWeight(video.watched ? .regular : .semibold)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    Text(video.publishedAt, style: .relative)
                    if video.lastPosition > 0 && video.duration > 0 {
                        Text("·")
                        Text("\(formatTime(video.lastPosition)) / \(formatTime(video.duration))")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if video.lastPosition > 0 && video.duration > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.quaternary)
                            Rectangle()
                                .fill(.blue)
                                .frame(width: geo.size.width * min(video.lastPosition / video.duration, 1.0))
                        }
                    }
                    .frame(height: 4)
                    .clipShape(Capsule())
                }
            }

            Spacer()

            if !video.watched {
                Circle()
                    .fill(.blue)
                    .frame(width: 12, height: 12)
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Player (wraps TVPlayerView with RemoteVideo)

struct TVRemotePlayerView: View {
    let video: RemoteVideo
    let server: ServerDiscovery.Server
    let onBack: () -> Void

    @State private var player: AVPlayer?
    @State private var error: String?
    @State private var isLoading = true
    @State private var timeObserver: Any?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else if let error {
                ContentUnavailableView(
                    "Playback Error",
                    systemImage: "exclamationmark.triangle",
                    description: Text(error)
                )
            } else if isLoading {
                ProgressView("Connecting to server...")
            }
        }
        .task {
            await loadStream()
        }
        .onDisappear {
            if let timeObserver, let player {
                player.removeTimeObserver(timeObserver)
            }
            player?.pause()
            player = nil
        }
        .onExitCommand {
            onBack()
        }
    }

    private func loadStream() async {
        do {
            let info = try await StreamClient.resolve(videoID: video.videoID, server: server)
            guard let streamURL = URL(string: info.url) else {
                error = "Invalid stream URL"
                isLoading = false
                return
            }

            let avPlayer = AVPlayer(url: streamURL)
            self.player = avPlayer
            isLoading = false

            if video.lastPosition > 0 {
                let time = CMTime(seconds: video.lastPosition, preferredTimescale: 1)
                await avPlayer.seek(to: time)
            }

            avPlayer.play()

            let interval = CMTime(seconds: 5, preferredTimescale: 1)
            timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { _ in
                // Position tracking is view-only on tvOS for now
                // (no SwiftData to persist to)
            }
        } catch {
            self.error = error.localizedDescription
            isLoading = false
        }
    }
}
#endif
