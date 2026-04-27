import AVFoundation
import Foundation

// AVAssetResourceLoaderDelegate that fronts AVPlayer with `utv://` URLs we
// synthesize on the fly. The asset URL we hand to AVPlayer is
// `utv://master/<videoID>.m3u8`; everything else (the rewritten master, the
// per-language subtitle sub-playlists, the WebVTT cue data) is generated
// inside this delegate as AVPlayer asks for it.
//
// HLS variant segment URLs in the master remain real
// `manifest.googlevideo.com` URLs — AVPlayer fetches those directly without
// our involvement. Only resources whose URLs use the `utv://` scheme route
// through this delegate.
//
// Three resource shapes:
//   utv://master/<videoID>.m3u8        → the rewritten HLS master.
//   utv://subs/<videoID>/<lang>.m3u8   → a one-segment HLS subs playlist.
//   utv://subs/<videoID>/<lang>.vtt    → the actual WebVTT cue data.

enum YTAssetURL {
    static let scheme = "utv"
    static let subtitlesGroupID = YTHLSMaster.subtitlesGroupID

    static func masterURL(videoID: String) -> URL {
        URL(string: "\(scheme)://master/\(videoID).m3u8")!
    }

    static func subsPlaylistURL(videoID: String, languageCode: String) -> String {
        "\(scheme)://subs/\(videoID)/\(languageCode).m3u8"
    }

    static func subsVTTURL(videoID: String, languageCode: String) -> URL {
        URL(string: "\(scheme)://subs/\(videoID)/\(languageCode).vtt")!
    }

    enum Resource {
        case master
        case subsPlaylist(languageCode: String)
        case subsVTT(languageCode: String)
    }

    // Decide which synthesized resource a request URL maps to. Returns nil
    // for anything we don't recognize so the delegate can refuse it cleanly
    // instead of producing garbage data.
    static func parse(_ url: URL) -> Resource? {
        guard url.scheme == scheme else { return nil }
        let host = url.host ?? ""
        let parts = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "master":
            return parts.first?.hasSuffix(".m3u8") == true ? .master : nil
        case "subs":
            // utv://subs/<videoID>/<lang>.{m3u8,vtt} → ["<videoID>", "<lang>.ext"]
            guard parts.count == 2 else { return nil }
            let leaf = parts[1]
            if leaf.hasSuffix(".m3u8") {
                return .subsPlaylist(languageCode: String(leaf.dropLast(".m3u8".count)))
            }
            if leaf.hasSuffix(".vtt") {
                return .subsVTT(languageCode: String(leaf.dropLast(".vtt".count)))
            }
            return nil
        default:
            return nil
        }
    }
}

final class YTAssetResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    private let playback: YTPlayback
    private let timedTextLoader = YTTimedTextLoader()
    private let urlSession: URLSession

    // AVAssetResourceLoader requires a delegate queue. We use a single
    // serial queue per loader so request bookkeeping doesn't need locks;
    // network/decoding work happens off-queue inside Task blocks.
    let delegateQueue = DispatchQueue(label: "utv.YTAssetResourceLoader")

    init(playback: YTPlayback,
         urlSession: URLSession = .shared) {
        self.playback = playback
        self.urlSession = urlSession
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              let resource = YTAssetURL.parse(url)
        else { return false }

        Task { [weak self] in
            await self?.handle(resource: resource, request: loadingRequest)
        }
        return true
    }

    private func handle(resource: YTAssetURL.Resource,
                        request: AVAssetResourceLoadingRequest) async {
        do {
            let body: Data
            let contentType: String
            switch resource {
            case .master:
                body = try await fetchAndRewriteMaster()
                contentType = "application/vnd.apple.mpegurl"
            case .subsPlaylist(let lang):
                body = synthesizeSubsPlaylist(languageCode: lang)
                contentType = "application/vnd.apple.mpegurl"
            case .subsVTT(let lang):
                body = try await fetchVTT(languageCode: lang)
                contentType = "text/vtt"
            }
            respond(request: request, data: body, contentType: contentType)
        } catch {
            request.finishLoading(with: error)
        }
    }

    private func respond(request: AVAssetResourceLoadingRequest,
                         data: Data,
                         contentType: String) {
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = false
        }
        if let dataRequest = request.dataRequest {
            // AVAssetResourceLoader only ever requests the full body for our
            // synthesized resources (no byte-range reads), so we can hand
            // over the whole thing in one shot regardless of the requested
            // offset/length window.
            dataRequest.respond(with: data)
        }
        request.finishLoading()
    }

    // MARK: - Master

    private func fetchAndRewriteMaster() async throws -> Data {
        var req = URLRequest(url: playback.masterURL)
        req.setValue(YTManifestExtractor.watchPageUserAgent,
                     forHTTPHeaderField: "User-Agent")
        let (data, response) = try await urlSession.data(for: req)
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            throw YTAssetLoaderError.upstream(http.statusCode)
        }
        guard let raw = String(data: data, encoding: .utf8) else {
            throw YTAssetLoaderError.invalidUpstream
        }

        let renditions = subtitleRenditions()
        let rewritten = YTHLSMaster.rewrite(rawMaster: raw,
                                            subtitleRenditions: renditions)
        return Data(rewritten.text.utf8)
    }

    private func subtitleRenditions() -> [YTHLSMaster.SubtitleRendition] {
        // One rendition per caption track. We default to the first track
        // (typically the user's preferred language; YouTube returns it first
        // when `hl=` is set during extraction). FORCED stays NO across the
        // board — these are full transcripts, not event-only overlays.
        playback.captionTracks.enumerated().map { index, track in
            YTHLSMaster.SubtitleRendition(
                displayName: track.displayName,
                languageCode: track.languageCode,
                isDefault: index == 0,
                uri: YTAssetURL.subsPlaylistURL(videoID: playback.videoID,
                                                 languageCode: track.languageCode)
            )
        }
    }

    // MARK: - Subtitles

    private func synthesizeSubsPlaylist(languageCode: String) -> Data {
        // Single-segment VOD playlist. AVPlayer needs an EXT-X-TARGETDURATION
        // and at least one EXTINF; we put the full video duration in both so
        // the player treats the cue file as one continuous segment.
        let duration = max(playback.durationSeconds, 1)
        let vttURL = YTAssetURL.subsVTTURL(videoID: playback.videoID,
                                           languageCode: languageCode)
        let lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:3",
            "#EXT-X-TARGETDURATION:\(Int(duration.rounded(.up)))",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXTINF:\(String(format: "%.3f", duration)),",
            vttURL.absoluteString,
            "#EXT-X-ENDLIST",
        ]
        return Data(lines.joined(separator: "\n").utf8)
    }

    private func fetchVTT(languageCode: String) async throws -> Data {
        guard let track = playback.captionTracks.first(where: { $0.languageCode == languageCode })
        else {
            throw YTAssetLoaderError.unknownLanguage(languageCode)
        }
        return try await timedTextLoader.vttData(for: track.baseUrl)
    }
}

enum YTAssetLoaderError: Error, CustomStringConvertible {
    case upstream(Int)
    case invalidUpstream
    case unknownLanguage(String)

    var description: String {
        switch self {
        case .upstream(let code):       return "upstream HTTP \(code)"
        case .invalidUpstream:          return "upstream not UTF-8"
        case .unknownLanguage(let lc):  return "no caption track for \(lc)"
        }
    }
}
