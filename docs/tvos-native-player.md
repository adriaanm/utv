# tvOS native AVPlayer port

**Status:** planning. Direction confirmed 2026-04-27 — option A from the architecture
discussion: headless WKWebView extracts the manifest, native `AVPlayerViewController`
renders. Browse path stays on WKWebView.

**Why:** the embedded WKWebView player on tvOS has structural limits we can't paper
over indefinitely:

- AVPlayer (which WebKit hands HLS off to on tvOS — there's no MSE) picks audio
  variants by `BANDWIDTH`/`CODECS` only; YouTube's master encodes language as a
  vendor extension AVPlayer ignores. We've had to ship a manifest-rewriter shim
  (`Resources/hls-rewriter.js`) just to remove dub variants so the random pick
  has nothing to choose between.
- The YT player's chrome doesn't compose well with the focus engine; we maintain
  a focus shim and a custom overlay just to make CC/quality reachable.
- Mid-roll ads aren't reliably suppressed by uBO inside the player surface.
- The "old-school TV" feel utv aims for is what `AVPlayerViewController` gives
  away for free — chapter scrub, focus-correct seek bar, system CC styling.

The crux: the URL on `<video>.src` is fully baked by YouTube's own page JS by the
time we see it. n-sig decryption, PoToken minting, client-version forging — all
happens inside the page. We don't need to reimplement any of it. WebView remains
the auth/decryption oracle. AVPlayer is the renderer.

This stays well clear of yt-dlp territory (which is precisely the cliff of
reverse-engineering YouTube's protection layer).

## Why this works (and how it could stop)

Skepticism warranted: if it's this easy, why does yt-dlp exist? Honest answer
— yt-dlp solves a much larger problem.

- **Format coverage**: yt-dlp prefers DASH for higher quality (4K+, AV1,
  separate streams). DASH URLs carry a ciphered `n=` parameter that throttles
  to ~50KB/s without decryption. yt-dlp ships a JS interpreter just for
  un-ciphering. **HLS master and sub-playlist URLs don't carry `n=`** — they're
  signed (`sig=`, `expire=`) but plaintext-fetchable. That's the structural
  break we exploit.
- **Client surface**: HLS is served to TV/iOS clients only. Posing as Safari/Mac
  gives us `hlsManifestUrl` in `streamingData`; the default WEB client doesn't
  see it.
- **Login / private content / member-only**: yt-dlp does cookies + OAuth. We
  don't. Anything requiring login is out of scope.
- **File output / post-processing**: yt-dlp does ffmpeg muxing, subtitle
  rendering, thumbnail extraction. We just stream.
- **Multi-site framework**: yt-dlp supports hundreds of sites. We don't.

What could revoke our easy path:

- **PoToken on `hlsManifestUrl`**: YouTube has been ratcheting up PoToken
  requirements on DASH; HLS-on-TV is less defended but not promised to stay so.
  Mitigation: WKWebView fallback in the extractor — the page JS already mints
  PoToken; we just read the result from the DOM. Still no protocol RE.
- **Per-IP signing (`ip=` param)**: URL is bound to the requester's IP. Mac and
  Apple TV on the same home network share an egress IP, so this is fine for
  utv. Cross-network playback would break.
- **`expire=` TTL (~6h)**: short-lived, fine for a watch session; long-paused
  resumes need re-extraction (we have `lastPosition`, so no UX cost).
- **SSAI manifests**: YouTube has experimented with server-side ad insertion
  on TV. All masters we've sampled are `playlist_type/CLEAN/`. If SSAI shows
  up, this approach degrades.

Empirical sanity check: the current `hls-rewriter.js` already fetches the
master in-page and feeds AVPlayer rewritten manifests. AVPlayer fetches
segments and plays them on tvOS today, no cipher work. If `n=` throttling were
biting HLS, we'd see it now.

In short: the easy path is a real but precarious TV-shaped hole in YouTube's
defenses. Acceptable as long as the WebView extractor fallback stays designed
in.

## Architecture

```
WKWebView (hidden, tvOS UA)
  └─ load watch?v=<id>
  └─ wait for ytInitialPlayerResponse
  └─ extract: streamingData.hlsManifestUrl, captions.captionTracks, chapters
  └─ tear down
        ↓ (model object)
YTPlayback { masterURL, captions, chapters, videoDetails }
        ↓
AVAssetResourceLoaderDelegate
  ├─ utv://master/<id>           → synthesized HLS master (en-US.4 only,
  │                                 quality-capped, +SUBTITLES rendition)
  ├─ utv://subs/<lang>/<id>.m3u8 → tiny subs sub-playlist (one VTT segment)
  └─ utv://subs/<lang>/<id>.vtt  → fetched from timedtext, converted to WebVTT
        ↓
AVPlayerItem
  + navigationMarkerGroups (chapters → native scrub UI)
  + customAVAssetURL = utv://master/<id>
        ↓
AVPlayerViewController (UIViewControllerRepresentable in SwiftUI)
```

## File layout

```
Sources/utvCore/NativePlayer/
  YTPlayerResponse.swift       Decodable subset of ytInitialPlayerResponse:
                               streamingData, captions, chapters, videoDetails,
                               playabilityStatus
  YTManifestExtractor.swift    Hidden WKWebView; loads watch page; polls for
                               ytInitialPlayerResponse; emits YTPlayback or error;
                               closes WebView on success or timeout
  YTHLSMaster.swift            Parse YT master; filter STREAM-INF by
                               YT-EXT-AUDIO-CONTENT-ID; resolution cap;
                               serialize synthesized master with SUBTITLES rendition
  YTTimedTextLoader.swift      Fetch baseUrl?fmt=vtt; cache by URL+lang;
                               return WebVTT bytes
  YTAssetResourceLoader.swift  AVAssetResourceLoaderDelegate handling utv:// scheme:
                               serves synthesized master, subs m3u8, VTT
  YTChapterMetadata.swift      playerResponse → AVNavigationMarkersGroup;
                               fallback: regex over videoDetails.shortDescription
                               for "0:00 Title" lines
  NativePlayerView.swift       UIViewControllerRepresentable wrapping
                               AVPlayerViewController; periodic time observer →
                               onPositionUpdate (existing callback)
```

## Migration

- Browse path (`ContentView`, channel/video lists, `WebPlayerView` for play on macOS):
  unchanged.
- tvOS: tapping a video pushes `NativePlayerView` instead of `WebPlayerView`.
- `Resources/hls-rewriter.js` becomes redundant for tvOS playback. Keep it
  flag-gated as a fallback path for live streams (where the native extractor
  may not work cleanly) and for "open in WebView" diagnostic mode.
- `UtvFocusHostView` stays — still needed for browse. The native player has
  its own focus handling.
- macOS `WebPlayerView` unchanged.

## Ad strategy

The simpler-than-expected approach: read `streamingData.hlsManifestUrl` straight
from `ytInitialPlayerResponse`. That URL is the *content* manifest. YouTube's
ad-pod videos on the web are separate full videos played sequentially by the
page's player — they have their own `<video>.src` swaps but their own
playerResponse. The `hlsManifestUrl` on the watch page's playerResponse is for
the requested videoID, content only.

Server-side ad insertion (SSAI) does exist in YT experiments but the
manifests we've sampled all have `playlist_type/CLEAN/`. If we encounter SSAI,
we'd need a different strategy (segment filtering by duration heuristics).
For now: treat SSAI as out-of-scope, fall back to WebPlayerView if detected.

## Closed captions

Source: `playerResponse.captions.playerCaptionsTracklistRenderer.captionTracks[]`
- `baseUrl` — `https://www.youtube.com/api/timedtext?...`. Append `&fmt=vtt`.
- `vssId` — `.en` (authored) vs. `a.en` (auto-generated). Prefer authored.
- `name.simpleText` — display label.
- `languageCode` — BCP-47.

`AVAssetResourceLoaderDelegate` integration:

```
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",
            DEFAULT=YES,AUTOSELECT=YES,URI="utv://subs/en/<videoID>.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=...,SUBTITLES="subs",...
<original https://manifest.googlevideo.com URL kept as-is>
```

The loader serves three resource types under `utv://`:
1. `utv://master/<id>` → synthesized master (cached per session).
2. `utv://subs/<lang>/<id>.m3u8` → fixed subs sub-playlist:
   ```
   #EXTM3U
   #EXT-X-TARGETDURATION:<duration>
   #EXTINF:<duration>,
   utv://subs/<lang>/<id>.vtt
   #EXT-X-ENDLIST
   ```
3. `utv://subs/<lang>/<id>.vtt` → lazy fetch + convert from timedtext.

Segment URLs in the master remain real `manifest.googlevideo.com` URLs — AVPlayer
fetches them directly without going through our delegate. Only synthesized
resources go through the delegate.

## Chapters

Path: `playerResponse.playerOverlays.playerOverlayRenderer.decoratedPlayerBarRenderer
.decoratedPlayerBarRenderer.playerBar.multiMarkersPlayerBarRenderer.markersMap[]`
→ entry with `key == "DESCRIPTION_CHAPTERS"` → `value.chapters[]` → each has
`chapterRenderer.title.simpleText` and `timeRangeStartMillis`.

Fallback for description chapters not surfaced structurally: regex over
`videoDetails.shortDescription` for lines matching `^(\d+:\d+(:\d+)?)\s+(.+)$`.

`AVPlayerItem.navigationMarkerGroups`:
```swift
let chapters = chapters.map { ch in
  AVTimedMetadataGroup(
    items: [
      AVMutableMetadataItem.title(ch.title),
    ],
    timeRange: CMTimeRange(start: ch.start, end: ch.end)
  )
}
playerItem.navigationMarkerGroups = [AVNavigationMarkersGroup(title: nil, timedNavigationMarkers: chapters)]
```

`AVPlayerViewController` on tvOS uses these for chapter scrub + chapter list.

## Edge cases

Out of scope — these can break and that's fine:

- Live streams
- Premieres / scheduled
- Member-only / age-gated / private

In scope:

| Case | Detection | Action |
|---|---|---|
| URL expired (>6h) | AVPlayer fails with 403 | Re-run extractor; resume from `lastPosition` |
| Extraction fails (no `hlsManifestUrl` in HTML) | Direct fetch returns no match | Fall back to WKWebView extraction path |
| PoToken required (future YouTube tightening) | Direct fetch returns no match, WebView extraction succeeds | WebView extractor becomes default |

## Preconditions to validate before coding

1. **`hlsManifestUrl` is in `playerResponse` on tvOS UA without PoToken.**
   - **Verified 2026-04-27**: a plain `curl` with the Mac/Safari UA against
     `youtube.com/watch?v=...` returns HTML that contains the
     `hlsManifestUrl` field inline in the `ytInitialPlayerResponse` JSON.
     No JS execution, no cookies, no PoToken. Direct `URLSession` fetch
     suffices for the extractor; WKWebView is fallback only.
2. **`timedtext` URL is fetchable with no cookies.**
   - `curl -A "<UA>" "<baseUrl>&fmt=vtt"` and confirm WebVTT comes back.
3. **AVAssetResourceLoaderDelegate handles a mixed master.**
   - 50-line tvOS smoke test: synthesize a tiny custom-scheme master that
     references real public segment URLs; confirm playback starts.

If 1 fails, extractor needs a longer wait + JS poke to trigger PoToken before
reading. If 2 fails, captions need cookies forwarded from WebView. If 3 fails,
we'd need to proxy through a local HTTP server instead of the resource loader.

## Open questions

- Does `AVPlayerViewController` on tvOS expose chapter skip buttons in the
  playback HUD by default, or only in the chapter-list overlay? (Apple docs are
  thin; smoke test will tell us.)
- Does `AVAssetResourceLoaderDelegate` allow synchronous master responses, or
  do we have to wait for `loadingRequest.finishLoading()` in a specific order
  to avoid deadlock?
- For VTT cues with positioning metadata (YT timedtext supports x/y/align hints):
  can we preserve them through our converter? Probably yes; matters for
  "lyric-style" karaoke captions that some channels use.

## Implementation order

1. Validate preconditions 1–3 (half a day).
2. `YTPlayerResponse.swift` + `YTManifestExtractor.swift` — get to a point where
   we can print a `YTPlayback` from a videoID. (Half a day.)
3. `YTAssetResourceLoader.swift` + `YTHLSMaster.swift` + `NativePlayerView.swift`
   — first playback with audio language pinned, no CC, no chapters. (One day.)
4. `YTTimedTextLoader.swift` + wire CC into the loader. (Half a day.)
5. `YTChapterMetadata.swift` + wire into AVPlayerItem. (A few hours.)
6. Integrate into the tvOS browse → play flow; retire `hls-rewriter.js` from the
   default path. (A few hours.)
7. Edge-case handling (live, premieres, expiration). (Half a day.)

Total estimate: 3 days of focused work.
