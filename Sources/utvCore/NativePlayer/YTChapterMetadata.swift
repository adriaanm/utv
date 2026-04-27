import AVFoundation
#if canImport(AVKit) && !os(macOS)
import AVKit
#endif

// Translates YTPlayback.Chapter[] into the AVFoundation metadata shape
// AVPlayerViewController consumes for chapter scrub (tvOS) and the chapter
// list overlay. Each chapter becomes an AVTimedMetadataGroup carrying a
// localized title; together they go on AVPlayerItem.navigationMarkerGroups.
//
// macOS doesn't expose AVNavigationMarkersGroup — that surface is iOS/tvOS
// only. utv's native AVPlayer path is tvOS-only too (macOS keeps the
// WKWebView player), so the type guard here just keeps the file compiling
// on macOS without the chapter helpers being callable there.

#if os(tvOS) || os(iOS) || os(visionOS)
enum YTChapterMetadata {
    static func navigationMarkerGroups(for chapters: [YTPlayback.Chapter])
        -> [AVNavigationMarkersGroup]
    {
        guard !chapters.isEmpty else { return [] }

        let markers: [AVTimedMetadataGroup] = chapters.map { chapter in
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = chapter.title as NSString
            title.extendedLanguageTag = "und"

            let start = CMTime(seconds: chapter.startSeconds, preferredTimescale: 600)
            // AVNavigationMarkersGroup uses end times to find the next marker
            // when the user presses the chapter-skip button. Clamp to >= start
            // so a degenerate chapter (zero-length) doesn't produce an
            // invalid CMTimeRange that AVFoundation rejects silently.
            let end = CMTime(
                seconds: max(chapter.endSeconds, chapter.startSeconds + 0.001),
                preferredTimescale: 600
            )
            let range = CMTimeRange(start: start, end: end)
            return AVTimedMetadataGroup(items: [title], timeRange: range)
        }

        return [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: markers)]
    }
}
#endif
