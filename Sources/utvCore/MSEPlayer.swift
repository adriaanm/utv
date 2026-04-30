#if os(macOS)
import Foundation
import AVFoundation
import AVKit
import AppKit

// Phase 3 of docs/mse-shim.md — buffered playback MVP.
//
// Reads the most recent MSECaptureSink session, concatenates each
// (msId, sbId)'s `.bin` files into a single fMP4 file on disk, asks AVFoundation
// what's inside (audio vs video), composes the streams with AVMutableComposition,
// and plays the result in a borderless AVPlayer window. Validates that
// AVFoundation can actually ingest the YouTube-served H.264 + AAC fMP4 segments
// the codec lie elicits — see Phase 2.5 in docs/mse-shim.md.
//
// macOS-only (AVPlayerView / NSWindow). The composition + AVPlayer + AVPlayerLayer
// stack itself ports to tvOS verbatim; only the chrome (AVPlayerView →
// AVPlayerViewController) differs. Live-streaming via AVAssetResourceLoaderDelegate
// comes after this MVP proves AVPlayer ingestion.

@MainActor
public enum MSEPlayer {
    private static var presented: [MSEPlayerWindow] = []

    public static func playLatestCapture() {
        let root = MSECaptureSink.shared.captureRoot
        guard let session = latestSession(in: root) else {
            NSLog("[MSEPlayer] no capture sessions in %@", root.path)
            return
        }
        NSLog("[MSEPlayer] assembling session %@", session.lastPathComponent)
        Task { await assembleAndPlay(session: session) }
    }

    private static func latestSession(in root: URL) -> URL? {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        return dirs?.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            return da < db
        }
    }

    private static func assembleAndPlay(session: URL) async {
        let sbDirs = (try? FileManager.default.contentsOfDirectory(
            at: session, includingPropertiesForKeys: nil)) ?? []
        let sortedSbDirs = sbDirs.sorted { $0.lastPathComponent < $1.lastPathComponent }

        var assets: [(URL, AVURLAsset)] = []
        for sb in sortedSbDirs {
            guard let concat = concatenateBins(in: sb) else { continue }
            assets.append((concat, AVURLAsset(url: concat)))
        }

        let composition = AVMutableComposition()
        var videoInserted = false
        var audioInserted = false

        for (url, asset) in assets {
            do {
                let tracks = try await asset.load(.tracks)
                let duration = try await asset.load(.duration)
                let range = CMTimeRange(start: .zero, duration: duration)
                for track in tracks {
                    let mediaType = track.mediaType
                    if mediaType == .video, !videoInserted,
                       let dst = composition.addMutableTrack(
                            withMediaType: .video,
                            preferredTrackID: kCMPersistentTrackID_Invalid) {
                        try dst.insertTimeRange(range, of: track, at: .zero)
                        videoInserted = true
                        NSLog("[MSEPlayer] video track %@ duration=%.2fs",
                              url.lastPathComponent, duration.seconds)
                    } else if mediaType == .audio, !audioInserted,
                              let dst = composition.addMutableTrack(
                                withMediaType: .audio,
                                preferredTrackID: kCMPersistentTrackID_Invalid) {
                        try dst.insertTimeRange(range, of: track, at: .zero)
                        audioInserted = true
                        NSLog("[MSEPlayer] audio track %@ duration=%.2fs",
                              url.lastPathComponent, duration.seconds)
                    }
                }
            } catch {
                NSLog("[MSEPlayer] asset load failed for %@: %@",
                      url.path, error.localizedDescription)
            }
        }

        guard videoInserted || audioInserted else {
            NSLog("[MSEPlayer] no playable tracks in %@", session.path)
            return
        }

        let item = AVPlayerItem(asset: composition)
        let win = MSEPlayerWindow(item: item, title: session.lastPathComponent)
        presented.append(win)
        win.show()
    }

    /// Concatenate `*.bin` files in `dir` (numeric/lexicographic order matches
    /// the JS `appendSeq` so the init segment lands first) into `concat.mp4`.
    /// Returns the result URL, or nil if there are no bins.
    private static func concatenateBins(in dir: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        let bins = files.filter { $0.pathExtension == "bin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !bins.isEmpty else { return nil }

        let outURL = dir.appendingPathComponent("concat.mp4")
        try? FileManager.default.removeItem(at: outURL)
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: outURL) else { return nil }
        defer { try? handle.close() }
        var totalBytes = 0
        for bin in bins {
            guard let data = try? Data(contentsOf: bin) else { continue }
            do { try handle.write(contentsOf: data); totalBytes += data.count }
            catch { NSLog("[MSEPlayer] write failed: %@", error.localizedDescription) }
        }
        NSLog("[MSEPlayer] %@ → %d bins, %d bytes",
              dir.lastPathComponent, bins.count, totalBytes)
        return outURL
    }
}

@MainActor
private final class MSEPlayerWindow: NSObject {
    private let window: NSWindow
    private let player: AVPlayer

    init(item: AVPlayerItem, title: String) {
        self.player = AVPlayer(playerItem: item)
        let view = AVPlayerView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        view.player = player
        view.controlsStyle = .floating
        let win = NSWindow(contentRect: view.frame,
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "MSE Capture: \(title)"
        win.contentView = view
        win.center()
        self.window = win
        super.init()
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        player.play()
    }
}
#endif
