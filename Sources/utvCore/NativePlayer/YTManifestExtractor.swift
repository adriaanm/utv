import Foundation

// Pulls `ytInitialPlayerResponse` out of a YouTube watch page and resolves it
// into a YTPlayback ready for AVPlayer. Direct URLSession fetch is the default;
// the page HTML inlines the JSON for any plain-Safari client, no JavaScript
// execution required.
//
// A WKWebView fallback is *designed in* for the day YouTube starts gating
// `streamingData.hlsManifestUrl` behind PoToken minting (the page would mint it
// in JS; we'd read the populated DOM). It isn't implemented yet because direct
// fetch works today and adding a hidden WKWebView pulls the runtime-loaded
// VendoredWebKit dance into a code path that doesn't need it. If the direct
// path starts returning .responseNotFound or .noManifest in the wild, this is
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

    static func extract(videoID: String) async throws -> YTPlayback {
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

        // We look at playabilityStatus before YTPlayback.init so the caller
        // gets a specific error to fall back on (e.g. live → WebPlayerView).
        if let status = parsed.playabilityStatus?.status, status != "OK" {
            throw YTExtractError.unplayable(status)
        }
        guard let playback = YTPlayback(from: parsed) else {
            throw YTExtractError.noManifest
        }
        return playback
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
