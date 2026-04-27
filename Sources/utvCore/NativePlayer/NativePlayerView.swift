#if os(tvOS)
import AVFoundation
import AVKit
import SwiftUI

// SwiftUI shell for AVPlayerViewController on tvOS. Mirrors WebPlayerView's
// public surface (videoID, startAt, onPositionUpdate) so the FullScreenPlayer
// switch is a one-liner.
//
// Lifecycle:
//   1. makeUIViewController spins up a bare AVPlayerViewController.
//   2. updateUIViewController kicks off extraction the first time we see a
//      videoID, or when the videoID changes.
//   3. Extraction returns a YTPlayback; we build an AVURLAsset around
//      utv://master/<videoID>.m3u8 with YTAssetResourceLoader as its delegate,
//      attach navigation markers from chapters, and set the player item.
//   4. A periodic time observer fires onPositionUpdate every second so the
//      caller can persist watch progress (matches WebPlayerView's contract).
//
// Live streams / member-only / age-gated are intentionally out of scope —
// extraction will throw .unplayable and the player surface will be blank
// until the user backs out. Restoring those flows means falling back to
// WebPlayerView; that wiring isn't here yet.

struct NativePlayerView: UIViewControllerRepresentable {
    let videoID: String?
    var startAt: Double = 0
    var onPositionUpdate: ((Double, Double) -> Void)?

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.allowsPictureInPicturePlayback = false
        vc.modalPresentationStyle = .fullScreen
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.update(
            controller: vc,
            videoID: videoID,
            startAt: startAt,
            onPositionUpdate: onPositionUpdate
        )
    }

    static func dismantleUIViewController(_ vc: AVPlayerViewController,
                                          coordinator: Coordinator) {
        coordinator.tearDown(controller: vc)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private var loadedVideoID: String?
        private var assetLoader: YTAssetResourceLoader?
        private var timeObserverToken: Any?
        private var player: AVPlayer?
        private var onPositionUpdate: ((Double, Double) -> Void)?
        private var hasSeekedToStart = false

        func update(controller: AVPlayerViewController,
                    videoID: String?,
                    startAt: Double,
                    onPositionUpdate: ((Double, Double) -> Void)?) {
            self.onPositionUpdate = onPositionUpdate
            guard let videoID, !videoID.isEmpty else {
                tearDown(controller: controller)
                return
            }
            guard videoID != loadedVideoID else { return }
            loadedVideoID = videoID
            hasSeekedToStart = false
            Task { [weak self, weak controller] in
                guard let self, let controller else { return }
                await self.load(videoID: videoID, startAt: startAt, into: controller)
            }
        }

        private func load(videoID: String,
                          startAt: Double,
                          into controller: AVPlayerViewController) async {
            do {
                let playback = try await YTManifestExtractor.extract(videoID: videoID)
                guard videoID == loadedVideoID else { return }  // user navigated away
                attach(playback: playback, startAt: startAt, to: controller)
            } catch {
                print("[NativePlayer] extraction failed for \(videoID): \(error)")
            }
        }

        private func attach(playback: YTPlayback,
                            startAt: Double,
                            to controller: AVPlayerViewController) {
            // The asset URL we hand AVPlayer is synthetic — only the scheme
            // matters, since YTAssetResourceLoader.parse(url:) keys off it.
            // The path encodes videoID for visibility in HTTP traces and to
            // disambiguate between concurrent loaders if Apple ever caches.
            let assetURL = YTAssetURL.masterURL(videoID: playback.videoID)
            let asset = AVURLAsset(url: assetURL, options: [
                "AVURLAssetHTTPUserAgentKey": YTManifestExtractor.watchPageUserAgent,
            ])
            let loader = YTAssetResourceLoader(playback: playback)
            asset.resourceLoader.setDelegate(loader, queue: loader.delegateQueue)
            self.assetLoader = loader

            let item = AVPlayerItem(asset: asset)
            item.navigationMarkerGroups =
                YTChapterMetadata.navigationMarkerGroups(for: playback.chapters)

            // External metadata surfaces the title in AVPlayerViewController's
            // chrome (now-playing area, system UI). It's the standard hook
            // for "video without an ID3 tag" — works without us touching the
            // asset itself.
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = playback.title as NSString
            title.extendedLanguageTag = "und"
            item.externalMetadata = [title]

            let player = AVPlayer(playerItem: item)
            player.appliesMediaSelectionCriteriaAutomatically = true
            controller.player = player
            self.player = player

            installTimeObserver(on: player, duration: playback.durationSeconds)
            seekIfNeeded(player: player, to: startAt)

            player.play()
        }

        private func seekIfNeeded(player: AVPlayer, to startAt: Double) {
            guard startAt > 1, !hasSeekedToStart else { return }
            hasSeekedToStart = true
            let target = CMTime(seconds: startAt, preferredTimescale: 600)
            // Tolerance: AVPlayer's exact seek is expensive. ±1s is well
            // inside the user's perception window, and matches what
            // WebPlayerView's JS-layer resume does today.
            player.seek(to: target,
                        toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                        toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }

        private func installTimeObserver(on player: AVPlayer, duration: Double) {
            removeTimeObserver(from: player)
            let interval = CMTime(seconds: 1, preferredTimescale: 600)
            let token = player.addPeriodicTimeObserver(forInterval: interval,
                                                       queue: .main) { [weak self, weak player] time in
                // We dispatched on .main, so the closure already runs on the
                // main thread; assumeIsolated lets us touch MainActor state
                // without crossing an actor hop the compiler can't see.
                MainActor.assumeIsolated {
                    guard let self, let player else { return }
                    let position = time.seconds
                    let assetDuration = player.currentItem?.duration.seconds ?? 0
                    let actualDuration = (assetDuration.isFinite && assetDuration > 0)
                        ? assetDuration : duration
                    if position.isFinite, actualDuration.isFinite, actualDuration > 0 {
                        self.onPositionUpdate?(position, actualDuration)
                    }
                }
            }
            self.timeObserverToken = token
        }

        private func removeTimeObserver(from player: AVPlayer) {
            if let token = timeObserverToken {
                player.removeTimeObserver(token)
                timeObserverToken = nil
            }
        }

        func tearDown(controller: AVPlayerViewController) {
            if let player {
                player.pause()
                removeTimeObserver(from: player)
            }
            controller.player = nil
            self.player = nil
            self.assetLoader = nil
            self.loadedVideoID = nil
            self.hasSeekedToStart = false
        }
    }
}
#endif
