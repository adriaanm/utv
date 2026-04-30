import Foundation
import AVFoundation
import AVKit

// Phase 3b (macOS) and Phase 3c (tvOS) of docs/mse-shim.md.
//
// One MSELivePlayer per active MediaSource (msId). Accumulates per-stream
// fMP4 bytes in temp files (one per SourceBuffer), builds an AVMutableComposition
// once enough data is buffered, and presents AVPlayer. More data is appended
// to the temp files as it arrives; AVAsset reads from the files on demand.
//
// Uses temp files instead of AVAssetResourceLoaderDelegate because AVAsset
// caches contentLength from the initial contentInformationRequest and won't
// request bytes past it — incompatible with live streaming where the resource
// grows. File-URL AVURLAssets don't have this limitation: AVAsset reads the
// file's actual size via stat() each time, so a growing file works naturally.
//
// Lifecycle is driven by MSELiveRouter:
//   addStream(sbId:mime:) — called on JS `ms.addSourceBuffer`
//   append(sbId:data:)    — called on JS `sb.appendBuffer` capture
//   finish()              — called on JS `ms.endOfStream`
//   tearDown()            — called when a newer msId takes over, or on SPA nav

@MainActor
public final class MSELivePlayer {
    public let msId: Int

    private var streams: [Int: StreamState] = [:]   // sbId -> state
    private(set) var player: AVPlayer?
    #if os(macOS)
    private var window: NSWindow?
    #endif
    #if os(tvOS)
    private var playerVC: AVPlayerViewController?
    #endif
    private var started = false
    private var tmpDir: URL?

    public init(msId: Int) {
        self.msId = msId
    }

    public func addStream(sbId: Int, mime: String) {
        guard streams[sbId] == nil else { return }
        let kind = streamKind(forMime: mime)
        let dir = ensureTmpDir()
        let fileName = "sb\(sbId)-\(kind == .audio ? "audio" : "video").mp4"
        let fileURL = dir.appendingPathComponent(fileName)
        // Create empty file
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        streams[sbId] = StreamState(kind: kind, mime: baseMime(mime), fileURL: fileURL)
        NSLog("[MSELive] ms\(msId) sb\(sbId) add \(kind == .audio ? "audio" : "video") stream (\(mime))")
    }

    public func append(sbId: Int, data: Data) {
        guard streams[sbId] != nil else {
            NSLog("[MSELive] ms\(msId) sb\(sbId) append before addStream — dropping \(data.count) B")
            return
        }
        let fileURL = streams[sbId]!.fileURL
        // Append bytes to the temp file
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
        streams[sbId]!.byteCount += Int64(data.count)
        NSLog("[MSELive] ms\(msId) sb\(sbId) append \(data.count) B (total \(streams[sbId]!.byteCount))")
        startIfReady()
    }

    public func finish() {
        // No-op: temp files are complete, AVAsset can read the final size
    }

    public func tearDown() {
        player?.pause()
        #if os(macOS)
        window?.orderOut(nil)
        window = nil
        #endif
        #if os(tvOS)
        playerVC = nil
        #endif
        player = nil
        streams.removeAll()
        // Clean up temp files
        if let dir = tmpDir {
            try? FileManager.default.removeItem(at: dir)
        }
        tmpDir = nil
        NSLog("[MSELive] ms\(msId) torn down")
    }

    // MARK: - Private

    private struct StreamState {
        let kind: MSELiveStream.Kind
        let mime: String
        let fileURL: URL
        var byteCount: Int64 = 0
    }

    private func ensureTmpDir() -> URL {
        if let dir = tmpDir { return dir }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("utv-mse-live-\(msId)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tmpDir = dir
        return dir
    }

    private func startIfReady() {
        guard !started else { return }
        // Wait for the video stream to have substantial data before starting.
        // Audio is much smaller per second (128 kbps vs 4-6 Mbps video), so
        // we only gate on the video stream having ~2 MB (~2-4 seconds).
        guard !streams.isEmpty else { return }
        let videoBytes = streams.values
            .filter { $0.kind == .video }
            .map { $0.byteCount }
            .max() ?? 0
        guard videoBytes >= 2_000_000 else { return }
        started = true
        Task { await start() }
    }

    private func start() async {
        NSLog("[MSELive] ms\(msId) start() — streams=\(streams.count)")
        for sbId in streams.keys.sorted() {
            NSLog("[MSELive] ms\(msId) sb\(sbId) byteCount=\(streams[sbId]?.byteCount ?? -1)")
        }

        let composition = AVMutableComposition()
        var insertedAny = false
        for sbId in streams.keys.sorted() {
            guard let state = streams[sbId] else { continue }
            let asset = AVURLAsset(url: state.fileURL)
            do {
                let tracks = try await asset.load(.tracks)
                let duration = try await asset.load(.duration)
                let range = CMTimeRange(start: .zero, duration: duration)
                for track in tracks {
                    let mediaType = track.mediaType
                    let dstType: AVMediaType?
                    switch (state.kind, mediaType) {
                    case (.video, .video): dstType = .video
                    case (.audio, .audio): dstType = .audio
                    default:               dstType = nil
                    }
                    guard let dst = dstType,
                          let dstTrack = composition.addMutableTrack(
                            withMediaType: dst, preferredTrackID: kCMPersistentTrackID_Invalid)
                    else { continue }
                    try dstTrack.insertTimeRange(range, of: track, at: .zero)
                    insertedAny = true
                    NSLog("[MSELive] ms\(msId) sb\(sbId) track inserted (\(state.kind == .audio ? "audio" : "video")) duration=\(String(format: "%.2f", duration.seconds))s")
                }
            } catch {
                NSLog("[MSELive] ms\(msId) sb\(sbId) asset load failed: \(error)")
            }
        }

        guard insertedAny else {
            NSLog("[MSELive] ms\(msId) no playable tracks")
            return
        }

        let item = AVPlayerItem(asset: composition)
        let player = AVPlayer(playerItem: item)
        self.player = player
        present(player: player)
        player.play()
        NSLog("[MSELive] ms\(msId) player.play() called")
    }

    private func present(player: AVPlayer) {
        #if os(macOS)
        let view = AVPlayerView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
        view.player = player
        view.controlsStyle = .floating
        let win = NSWindow(contentRect: view.frame,
                           styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "MSE Live: ms\(msId)"
        win.contentView = view
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win
        #endif
        #if os(tvOS)
        // On tvOS, store the player and notify the coordinator to present AVPlayerViewController
        self.player = player
        playerVC = nil
        NSLog("[MSELive] ms\(msId) player ready, notifying coordinator")
        NotificationCenter.default.post(
            name: NSNotification.Name("MSELivePlayerReady"),
            object: player,
            userInfo: ["msId": msId]
        )
        #endif
    }

    private func streamKind(forMime mime: String) -> MSELiveStream.Kind {
        mime.lowercased().hasPrefix("audio/") ? .audio : .video
    }

    private func baseMime(_ mime: String) -> String {
        mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? mime
    }

    // MARK: - Disk replay test

    /// Replay a captured session from disk through the live streaming pipeline.
    public static func replayFromDisk() {
        let root = MSECaptureSink.shared.captureRoot
        guard let session = latestSession(in: root) else {
            NSLog("[MSELive] replay: no capture sessions in %@", root.path)
            return
        }
        NSLog("[MSELive] replay: session %@", session.lastPathComponent)
        Task { @MainActor in
            await replaySession(session)
        }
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

    private static func replaySession(_ session: URL) async {
        let sbDirs = (try? FileManager.default.contentsOfDirectory(
            at: session, includingPropertiesForKeys: nil)) ?? []
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let player = MSELivePlayer(msId: 1)
        for sbDir in sbDirs {
            let name = sbDir.lastPathComponent
            let sbId: Int
            if let dash = name.lastIndex(of: "-") {
                sbId = Int(name[name.index(after: dash)...]) ?? 1
            } else {
                sbId = 1
            }
            let kind = detectKind(in: sbDir)
            let mime = kind == .audio ? "audio/mp4" : "video/mp4"
            player.addStream(sbId: sbId, mime: mime)
        }

        for sbDir in sbDirs {
            let name = sbDir.lastPathComponent
            let sbId: Int
            if let dash = name.lastIndex(of: "-") {
                sbId = Int(name[name.index(after: dash)...]) ?? 1
            } else {
                sbId = 1
            }
            let files = ((try? FileManager.default.contentsOfDirectory(
                at: sbDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "bin" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in files {
                if let data = try? Data(contentsOf: file) {
                    player.append(sbId: sbId, data: data)
                }
            }
        }
    }

    private static func detectKind(in sbDir: URL) -> MSELiveStream.Kind {
        let name = sbDir.lastPathComponent
        if name.contains("sb1") { return .audio }
        if name.contains("sb2") { return .video }
        return .video
    }
}
