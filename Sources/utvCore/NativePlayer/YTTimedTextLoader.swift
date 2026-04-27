import Foundation

// Fetches caption tracks from YouTube's `/api/timedtext` endpoint and returns
// WebVTT bytes ready to hand to AVPlayer.
//
// YouTube serves multiple formats via the `fmt` query param. `fmt=vtt` is the
// path of least resistance — server-side conversion to WebVTT, no parsing on
// our end. Empty bodies happen for tracks that exist in the metadata but have
// no actual cues (e.g. a placeholder language entry); we return a minimal
// valid VTT in that case so AVPlayer still acknowledges the track.

actor YTTimedTextLoader {
    private var cache: [URL: Data] = [:]

    func vttData(for trackBaseURL: URL) async throws -> Data {
        if let cached = cache[trackBaseURL] { return cached }

        let url = trackBaseURL.appendingFmtVtt()
        var request = URLRequest(url: url)
        request.setValue(YTManifestExtractor.watchPageUserAgent,
                         forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw YTExtractError.httpStatus(http.statusCode)
        }

        let result: Data
        if data.isEmpty || !looksLikeVTT(data) {
            // YouTube returns an empty 200 when a track has no cues; AVPlayer
            // rejects an empty subs segment, so emit a minimal valid VTT.
            result = Data("WEBVTT\n\n".utf8)
        } else {
            result = data
        }
        cache[trackBaseURL] = result
        return result
    }

    private func looksLikeVTT(_ data: Data) -> Bool {
        // First six bytes are "WEBVTT" for any valid file. We don't care about
        // a UTF-8 BOM here — YouTube doesn't emit one, but if it did, the
        // server already returned exactly what we'll pass to AVPlayer.
        let prefix = data.prefix(6)
        return prefix == Data("WEBVTT".utf8)
    }
}

private extension URL {
    func appendingFmtVtt() -> URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false)
        else { return self }
        var items = components.queryItems ?? []
        items.removeAll(where: { $0.name == "fmt" })
        items.append(URLQueryItem(name: "fmt", value: "vtt"))
        components.queryItems = items
        return components.url ?? self
    }
}
