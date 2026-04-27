import Foundation

// Rewrite YouTube's HLS master playlist for native AVPlayer consumption.
//
// Two changes:
//   1. Drop every #EXT-X-STREAM-INF whose YT-EXT-AUDIO-CONTENT-ID isn't either
//      absent (= the original-language variant) or "en-US.4" (= English
//      auto-dub when original isn't English). Same policy as
//      Resources/hls-rewriter.js, but here the rewrite happens in Swift before
//      the master ever reaches AVPlayer.
//   2. Inject standard `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions that point at
//      utv:// URLs (handled by YTAssetResourceLoader). Each kept STREAM-INF
//      gets a `SUBTITLES="..."` reference appended so AVPlayer pairs the
//      subtitles with whichever variant it picks.
//
// Segment URLs inside STREAM-INF lines are kept as real
// https://manifest.googlevideo.com URLs — AVPlayer fetches those directly,
// without going through the resource loader. Only the master itself, the subs
// sub-playlist, and the VTT data are synthesized.

enum YTHLSMaster {
    static let subtitlesGroupID = "utv-subs"

    // YouTube's master uses YT-EXT-AUDIO-CONTENT-ID to discriminate audio dubs.
    // Variants without this tag are the original; en-US.4 is the English
    // auto-dub used when the original is in a different language.
    static let originalAudioContentID = "en-US.4"

    struct SubtitleRendition {
        let displayName: String
        let languageCode: String   // BCP-47, e.g. "en"
        let isDefault: Bool
        let uri: String            // utv://subs/<lang>/<session>.m3u8
    }

    struct Output {
        let text: String
        let keptStreamInfCount: Int
        let droppedStreamInfCount: Int
    }

    static func rewrite(rawMaster: String, subtitleRenditions: [SubtitleRendition]) -> Output {
        var output: [String] = []
        var kept = 0
        var dropped = 0
        var dropNextURL = false
        var subtitlesInjected = false

        let lines = rawMaster.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            // YouTube serves with \r\n; strip the trailing \r so the joined
            // output is uniform LF.
            var s = String(line)
            if s.hasSuffix("\r") { s.removeLast() }
            return s
        }

        for line in lines {
            // Inject SUBTITLES renditions just before the first STREAM-INF.
            // Earlier injection (right after #EXTM3U) would also work, but the
            // master starts with global tags (#EXT-X-INDEPENDENT-SEGMENTS); we
            // wait for the variant block so the renditions sit alongside it.
            if !subtitlesInjected, line.hasPrefix("#EXT-X-STREAM-INF") {
                for rendition in subtitleRenditions {
                    output.append(formatMediaRendition(rendition))
                }
                subtitlesInjected = true
            }

            if line.hasPrefix("#EXT-X-STREAM-INF") {
                if let id = audioContentID(in: line), id != originalAudioContentID {
                    dropped += 1
                    dropNextURL = true
                    continue
                }
                let attributed = subtitleRenditions.isEmpty
                    ? line
                    : appendSubtitlesAttribute(to: line)
                output.append(attributed)
                kept += 1
                dropNextURL = false
            } else if dropNextURL {
                // Each STREAM-INF is followed by exactly one URL line; drop it
                // when its STREAM-INF was filtered out.
                dropNextURL = false
                continue
            } else {
                output.append(line)
            }
        }

        return Output(
            text: output.joined(separator: "\n"),
            keptStreamInfCount: kept,
            droppedStreamInfCount: dropped
        )
    }

    private static func formatMediaRendition(_ r: SubtitleRendition) -> String {
        // FORCED=NO — these are full transcripts, not "forced" event-only
        // captions. AUTOSELECT mirrors DEFAULT so a system-language match
        // surfaces our default track when the user hasn't explicitly chosen.
        let defaultFlag = r.isDefault ? "YES" : "NO"
        return [
            "#EXT-X-MEDIA:TYPE=SUBTITLES",
            "GROUP-ID=\"\(subtitlesGroupID)\"",
            "NAME=\"\(escapeAttribute(r.displayName))\"",
            "LANGUAGE=\"\(r.languageCode)\"",
            "DEFAULT=\(defaultFlag)",
            "AUTOSELECT=\(defaultFlag)",
            "FORCED=NO",
            "URI=\"\(r.uri)\"",
        ].joined(separator: ",")
    }

    private static func appendSubtitlesAttribute(to streamInf: String) -> String {
        if streamInf.contains("SUBTITLES=") { return streamInf }
        return streamInf + ",SUBTITLES=\"\(subtitlesGroupID)\""
    }

    // Pull the YT-EXT-AUDIO-CONTENT-ID="<value>" out of a STREAM-INF line.
    private static func audioContentID(in line: String) -> String? {
        guard let range = line.range(of: #"YT-EXT-AUDIO-CONTENT-ID="([^"]*)""#,
                                     options: .regularExpression) else { return nil }
        let attribute = String(line[range])
        guard let openQuote = attribute.firstIndex(of: "\""),
              let closeQuote = attribute.lastIndex(of: "\""),
              openQuote != closeQuote else { return nil }
        return String(attribute[attribute.index(after: openQuote)..<closeQuote])
    }

    // HLS attribute strings are double-quoted. The spec doesn't cover quote
    // escaping, but stripping them out of our `NAME=` payload keeps the
    // output well-formed across parsers.
    private static func escapeAttribute(_ s: String) -> String {
        s.replacingOccurrences(of: "\"", with: "")
    }
}
