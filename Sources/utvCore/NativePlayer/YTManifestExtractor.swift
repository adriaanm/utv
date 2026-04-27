import Foundation

// Resolves a YouTube videoID into a YTPlayback ready for AVPlayer. Two
// HTTP calls, combined for their respective strengths:
//
//  1. Watch page (Safari/Mac UA) — gives us `streamingData.hlsManifestUrl`
//     and the `VISITOR_DATA` cookie material. The watch page is the only
//     surface that returns hlsManifestUrl unconditionally; InnerTube clients
//     (ANDROID_VR, TVHTML5) only emit DASH adaptive formats.
//
//  2. InnerTube `/youtubei/v1/player` with ANDROID_VR client — gives us
//     working caption track URLs. The watch page's `captionTracks[].baseUrl`
//     is gated by an `exp=xpe` experiment that returns HTTP 200 with an
//     empty body, regardless of `fmt=`. ANDROID_VR's URLs lack that gate
//     and return real WebVTT.
//
// Both calls are required. visitorData from the watch page is forwarded to
// InnerTube via `X-Goog-Visitor-Id` and inside the context — without it the
// ANDROID_VR endpoint replies LOGIN_REQUIRED ("confirm you're not a bot").
//
// A WKWebView fallback is *designed in* for the day YouTube starts gating
// hlsManifestUrl behind PoToken minting. It isn't implemented yet because the
// direct watch-page fetch works today and adding a hidden WKWebView pulls the
// runtime-loaded VendoredWebKit dance into a code path that doesn't need it.
// If watch-page extraction starts returning .noManifest in the wild, this is
// where the fallback plugs in.

enum YTExtractError: Error, CustomStringConvertible {
    case httpStatus(Int)
    case responseNotFound       // ytInitialPlayerResponse missing in HTML
    case decodeFailed(String)
    case noManifest             // streamingData.hlsManifestUrl absent
    case unplayable(String)     // playabilityStatus.status != "OK"

    var description: String {
        switch self {
        case .httpStatus(let code):       return "watch page HTTP \(code)"
        case .responseNotFound:           return "ytInitialPlayerResponse not in HTML"
        case .decodeFailed(let detail):   return "decode failed: \(detail)"
        case .noManifest:                 return "streamingData.hlsManifestUrl absent"
        case .unplayable(let status):     return "playabilityStatus=\(status)"
        }
    }
}

enum YTManifestExtractor {
    // Same UA WebPlayerView uses for the embedded surface. Determines which
    // streaming pathways YouTube exposes — Safari/Mac sees hlsManifestUrl
    // populated; the default Foundation UA does not.
    static let watchPageUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    // Versions kept current with yt-dlp's android_vr defaults. ANDROID_VR is
    // the lowest-friction InnerTube client: no JS challenge, no PoToken, no
    // auth — it's effectively the public Quest-app API.
    static let androidVrClientVersion = "1.65.10"
    static let androidVrUserAgent =
        "com.google.android.apps.youtube.vr.oculus/\(androidVrClientVersion) " +
        "(Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"

    static func extract(videoID: String) async throws -> YTPlayback {
        let watch = try await fetchWatchPage(videoID: videoID)

        // playabilityStatus comes from the watch page; we surface the specific
        // status so the caller can fall back (e.g. LIVE_STREAM_OFFLINE → web).
        if let status = watch.parsed.playabilityStatus?.status, status != "OK" {
            throw YTExtractError.unplayable(status)
        }

        // ANDROID_VR captions are best-effort: missing captions shouldn't
        // block playback. If the call fails or returns nothing, we fall back
        // to the watch-page captionTracks — those URLs return empty bodies
        // today, but the metadata (display name, language code) still lets
        // the UI render a track list with placeholder cues.
        let cleanCaptions = (try? await fetchInnerTubeCaptionTracks(
            videoID: videoID, visitorData: watch.visitorData
        )) ?? []

        guard let playback = YTPlayback(from: watch.parsed, overrideCaptions: cleanCaptions)
        else {
            throw YTExtractError.noManifest
        }
        return playback
    }

    private struct WatchPageResult {
        let parsed: YTPlayerResponse
        let visitorData: String?
    }

    private static func fetchWatchPage(videoID: String) async throws -> WatchPageResult {
        // hl/persist_hl/gl/persist_gl ask YouTube to lock the response to en-US.
        // It's the same hint WebPlayerView passes; carrying it here keeps the
        // captionTracks list shaped consistently with the rest of utv.
        let url = URL(string: "https://www.youtube.com/watch?v=\(videoID)&hl=en&persist_hl=1&gl=US&persist_gl=1")!
        var request = URLRequest(url: url)
        request.setValue(watchPageUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YTExtractError.httpStatus(http.statusCode)
        }
        guard let html = String(data: data, encoding: .utf8) else {
            throw YTExtractError.decodeFailed("response not UTF-8")
        }

        guard let jsonString = extractJSONLiteral(named: "ytInitialPlayerResponse", in: html) else {
            throw YTExtractError.responseNotFound
        }
        let parsed: YTPlayerResponse
        do {
            parsed = try JSONDecoder().decode(YTPlayerResponse.self, from: Data(jsonString.utf8))
        } catch {
            throw YTExtractError.decodeFailed("\(error)")
        }
        return WatchPageResult(parsed: parsed, visitorData: extractVisitorData(in: html))
    }

    // VISITOR_DATA appears multiple times in the page, both inside ytcfg.set
    // and as a top-level key. We scan for the literal key — any occurrence is
    // the same value, the first match wins.
    private static func extractVisitorData(in source: String) -> String? {
        guard let range = source.range(of: #""VISITOR_DATA":"([^"]+)""#,
                                       options: .regularExpression) else { return nil }
        let match = String(source[range])
        guard let openQuote = match.range(of: "\":\"")?.upperBound,
              let closeQuote = match.range(of: "\"", options: .backwards)?.lowerBound,
              openQuote < closeQuote
        else { return nil }
        return String(match[openQuote..<closeQuote])
    }

    private static func fetchInnerTubeCaptionTracks(
        videoID: String,
        visitorData: String?
    ) async throws -> [YTPlayback.CaptionTrack] {
        var request = URLRequest(url: URL(string:
            "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(androidVrUserAgent, forHTTPHeaderField: "User-Agent")
        if let visitorData {
            request.setValue(visitorData, forHTTPHeaderField: "X-Goog-Visitor-Id")
        }
        request.httpBody = innerTubeBody(videoID: videoID, visitorData: visitorData)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YTExtractError.httpStatus(http.statusCode)
        }
        let parsed = try JSONDecoder().decode(YTPlayerResponse.self, from: data)
        if let status = parsed.playabilityStatus?.status, status != "OK" {
            throw YTExtractError.unplayable(status)
        }
        return (parsed.captions?.playerCaptionsTracklistRenderer?.captionTracks ?? [])
            .compactMap(YTPlayback.CaptionTrack.init(from:))
    }

    private static func innerTubeBody(videoID: String, visitorData: String?) -> Data {
        // The body shape mirrors yt-dlp's ANDROID_VR config. The visitorData
        // entry inside `context.client` matches the X-Goog-Visitor-Id header;
        // either alone is sometimes enough, both together is what we observed
        // working consistently across videos.
        var client: [String: Any] = [
            "clientName": "ANDROID_VR",
            "clientVersion": androidVrClientVersion,
            "deviceMake": "Oculus",
            "deviceModel": "Quest 3",
            "androidSdkVersion": 32,
            "osName": "Android",
            "osVersion": "12L",
            "hl": "en",
            "gl": "US",
        ]
        if let visitorData {
            client["visitorData"] = visitorData
        }
        let payload: [String: Any] = [
            "context": ["client": client],
            "videoId": videoID,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        return (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data()
    }

    // Find `<name> = {...}` in the source and return the braced JSON literal.
    // Walks the brace tree while respecting string escapes so a `}` inside a
    // string literal doesn't fool the matcher. YouTube emits multiple JSON
    // assignments (ytInitialData, ytInitialPlayerResponse, ytcfg.set({...})),
    // and the `name = {` anchor disambiguates which one we want.
    static func extractJSONLiteral(named: String, in source: String) -> String? {
        guard let anchor = source.range(of: "\(named) = {") else { return nil }
        let start = source.index(before: anchor.upperBound)  // points at the opening '{'
        var depth = 0
        var inString = false
        var escape = false
        var i = start
        while i < source.endIndex {
            let c = source[i]
            if escape {
                escape = false
            } else if inString {
                if c == "\\" { escape = true }
                else if c == "\"" { inString = false }
            } else {
                switch c {
                case "\"": inString = true
                case "{":  depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(source[start...i])
                    }
                default: break
                }
            }
            i = source.index(after: i)
        }
        return nil
    }
}
