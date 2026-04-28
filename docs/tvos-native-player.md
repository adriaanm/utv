# tvOS native AVPlayer port — abandoned (2026-04-28)

**Do not re-attempt without re-running `just probe-potoken` and getting a
different answer.** This doc is a tombstone for the experiment so we
don't re-litigate it.

## What was tried

Replace the embedded WKWebView player on tvOS with a native
`AVPlayerViewController`. A direct `URLSession` fetch of the watch page
extracted `ytInitialPlayerResponse.streamingData.hlsManifestUrl`; an
`AVAssetResourceLoaderDelegate` (custom `utv://` scheme) rewrote the
master playlist to inject a SUBTITLES rendition; chapters came from
`AVPlayerItem.navigationMarkerGroups`. Captions were obtained via the
InnerTube `ANDROID_VR` client (the watch-page `captionTracks[].baseUrl`
returns empty bodies due to an `exp=xpe` experiment).

Code was feature-complete and lived under
`Sources/utvCore/NativePlayer/` (now removed; see git history before
this commit).

## Why it died

On-device, every `seg.ts` segment fetch returned **HTTP 403**, while
the master and variant playlists fetched fine.

Ruled out (each tested individually):
- IP family / IP rotation — same egress, same `ip=` token in URL.
- User-Agent — Foundation default, Safari/Mac, ANDROID_VR all 403.
- Cookies — `VISITOR_PRIVACY_METADATA`, `__Secure-YEC`, `YSC`, none help.
- Headers — `Range`, `Origin`, `Referer`, `Sec-Fetch-*`, no effect.
- TCP keepalive — same connection still gets `var=200, seg=403`.

The `just probe-potoken` recipe (offscreen `WKWebView`, monkey-patches
`fetch`/`XHR.open`, captures every `googlevideo.com/videoplayback` URL)
showed the **modern web player no longer carries PoToken in any URL
parameter**. 0/28 captured URLs had `pot=`. 18/28 were
decoy/prefetch URLs (`expire=6414021006` in year 2173). 10/28 were
real SABR endpoints (`sabr=1`) — POSTs with the format spec, byte
range, **and PoToken in the protobuf body**, returning a 31-byte
`sabr.malformed_config` reply on empty POST.

AVPlayer's HLS pipeline is GET-only by spec. It cannot speak SABR.

## What remains theoretically possible

A hidden `WKWebView` runs the YouTube player normally (issuing all
SABR POSTs with the in-page PoToken). Capture the response bodies and
expose them to AVPlayer through `AVAssetResourceLoaderDelegate`. Two
playheads, seek-mirroring, audio suppression on the WebView side, large
infrastructure. **Not attempted** — at that point the WebView is
already doing the playback and the AVPlayer in front of it is pure
ceremony. The simpler answer is to keep playback in the WebView and
own only the chrome natively.

## What we did instead

Reverted to WKWebView playback. Added a native SwiftUI overlay above
the WebView for chrome (CC, audio, scrub) so the focus engine fight
goes away. See `docs/tvos-port.md` and `docs/tvos-yt-api-probe.md`.

The `PoTokenProbe` source and `just probe-potoken` recipe were
removed alongside this revert. If YouTube changes serving stack and
this question is worth re-asking, the probe was ~150 lines of
`WKWebView` + `WKScriptMessageHandler` + a `parsePot` regex; rebuild
from scratch rather than reviving a stale snapshot.
