#if os(tvOS)
import SwiftUI
import AVKit

/// Native AVPlayer-based video player for tvOS.
///
/// Resolves a video ID via the utv stream server, then plays it using AVPlayer.
/// Tracks playback position and saves it to the Video model.
struct TVPlayerView: View {
    let video: Video
    let onBack: () -> Void

    @EnvironmentObject private var discovery: ServerDiscovery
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
            savePosition()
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
        guard let server = discovery.selectedServer else {
            error = "No utv server found. Make sure the macOS app is running."
            isLoading = false
            return
        }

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

            // Seek to saved position
            if video.lastPosition > 0 {
                let time = CMTime(seconds: video.lastPosition, preferredTimescale: 1)
                await avPlayer.seek(to: time)
            }

            avPlayer.play()

            // Track position every 5 seconds
            let interval = CMTime(seconds: 5, preferredTimescale: 1)
            timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                let pos = time.seconds
                guard pos.isFinite && pos > 0 else { return }
                video.lastPosition = pos
                if let duration = avPlayer.currentItem?.duration.seconds, duration.isFinite {
                    video.duration = duration
                }
            }
        } catch {
            self.error = error.localizedDescription
            isLoading = false
        }
    }

    private func savePosition() {
        guard let player else { return }
        let pos = player.currentTime().seconds
        if pos.isFinite && pos > 0 {
            video.lastPosition = pos
        }
        if let duration = player.currentItem?.duration.seconds, duration.isFinite {
            video.duration = duration
        }
    }
}
#endif
