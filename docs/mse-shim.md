# MSE shim → native AVPlayer bridge

Status: **Phase 3c in progress.** Phases 1-3b complete on macOS; now porting the shim to tvOS where MSE is unavailable and this bridge is the only playback path.

## Problem

tvOS WKWebView doesn't expose MSE: `typeof MediaSource === 'undefined'` (the IDL bindings are compiled out, confirmed 2026-04-28; see `project_tvos_webcodecs_dead.md` memory). YouTube's player falls back to progressive `videoplayback?...` URLs on `<video>`, which mostly works but stalls on some videos (long ones, livestream VODs, certain PoToken-gated streams).

WebCodecs is also exposed-but-useless on tvOS: `VideoDecoder` constructor is defined, but every `VideoDecoder.isConfigSupported(...)` returns `supported: false` for H.264 / HEVC / VP9 / AV1 at 1080p. So a JS-side decoder isn't viable.

But Swift has full hardware decode via AVPlayer / VideoToolbox. The bridge we need: JS-level shim that pretends to be `MediaSource`, captures `appendBuffer` chunks, ships them to Swift, and feeds them to AVPlayer.

## Architecture

```
YouTube player (compiled JS)
    │  new MediaSource(); src = URL.createObjectURL(ms)
    ▼
ShimMediaSource / ShimSourceBuffer  (our user script)
    │  appendBuffer(ArrayBuffer)
    ▼
fetch('utv://mse/seg', {method:'POST', body: chunk})
    │  WKURLSchemeHandler in Swift
    ▼
AVAssetResourceLoaderDelegate  (serves bytes for customscheme:// URL)
    │
    ▼
AVPlayer + AVPlayerLayer  (overlays the WebView; <video> hidden)
```

The shim doesn't decode anything in JS. It's a transport.

## Why macOS first

- Real MSE exists, so we can run a **transparent observer** wrapper alongside the native implementation and discover what YouTube's player actually calls. tvOS doesn't have that affordance.
- Faster iteration cycle: `swift run` vs `redeploy-tv`.
- Same WebKit/WKWebView surface — anything JS-level we get working ports to tvOS verbatim. The Swift side has minor differences (`AVPlayerView` vs `UIView`+`AVPlayerLayer`).
- A debug flag (`UserDefaults` key `utv.mseShim`, exposed as a menu-bar toggle) gates injection. Default off; flip on per-session for A/B against real MSE.

## How `MediaSource` overriding works

`MediaSource` is just a writable global. Inject a `WKUserScript` at `.atDocumentStart`, `forMainFrameOnly: false`, that runs before YouTube's bundle:

```js
const RealMS = window.MediaSource;       // keep for fallback / instanceof checks
const RealCreateObjectURL = URL.createObjectURL.bind(URL);

class ShimMediaSource extends EventTarget { /* ... */ }

window.MediaSource = ShimMediaSource;

URL.createObjectURL = function(obj) {
    if (obj instanceof ShimMediaSource) {
        const handle = registerShim(obj);
        return `blob:utv-shim/${handle}`;
    }
    return RealCreateObjectURL(obj);
};
```

Same playbook as the existing fullscreen override at `Sources/utvCore/WebPlayerView.swift:86`. The video element's subsequent `<video>.src = blob:utv-shim/...` is what the shim has to drive — see "State-machine fidelity" below.

## Phases

### Phase 1 — Observe (macOS) — **done 2026-04-29**

**Scope:** Wrap, don't replace. `ShimMediaSource` extends `MediaSource` and proxies every method/event with `console.log` (count + size only — don't dump segment bytes to console). Same for `SourceBuffer`.

**Goal:** Concrete log of what the player calls, in what order, at what cadence — `addSourceBuffer` codec strings, `appendBuffer` byte counts, `updateend` timing, `buffered`/`seekable` reads, `endOfStream`, quota errors, and any properties YouTube introspects we didn't anticipate.

**Deliverable:** `Sources/utvCore/Resources/mse-observer.js` (only injected when `utv.mseShim` is on). Trace captured via `just observe-mse`.

#### Iteration setup

- `defaults write com.utv.app utv.mseShim -bool YES` — enable observer in WebPlayerView.
- `defaults write com.utv.app utv.autoPlayOnLaunch -bool YES` — ContentView auto-launches the most recent video on first appearance (ContentView.swift `.task` block).
- `just observe-mse [duration]` — bundles, sets both flags, launches `.app` via `open -n -F --stderr`, kills after `duration` seconds, prints `[Autoplay]` / `[MSE Observer]` / `[MSE]` summaries from `.build/mse-trace.log`. Self-driven; no manual clicks.
- `just observe-mse-off` — disable both flags after iterating.

#### Findings (one short clip, ~25s capture)

YouTube on macOS WKWebView uses MSE with **separate audio and video SourceBuffers**:
- Audio: `audio/webm; codecs="opus"`
- Video: `video/webm; codecs="vp09.00.51.08.01.01.01.01.00"` (VP9 1080p)

Codec probing fingerprints WebKit aggressively before construction (~80 `isTypeSupported` calls). YouTube tries weird inputs (`channels=99`, `decode-to-texture=true`, `eotf=catavision`, `cryptoblockformat=invalidformat`) — WebKit returns `true` for unrecognized parameters as long as the base type is supported. AV1 (`av01.*`) returns `false` on this Mac. So the shim's `isTypeSupported` must mirror what AVPlayer can actually decode, not what JS WebCodecs claims (since on tvOS WebCodecs lies — see `project_tvos_webcodecs_dead.md`).

Lifecycle for the trace captured (videoID `aLRpyyW4HBA`):
1. `new MediaSource()` → `URL.createObjectURL(ms)` → `blob:https://www.youtube.com/<uuid>` set on `<video>.src`.
2. `sourceopen` fires → two `addSourceBuffer` calls (audio sbId=1, video sbId=2).
3. `abort()` on each before first append (player resets state).
4. Init segment: `appendBuffer(221 bytes)` (video init), `appendBuffer(259 bytes)` (audio init).
5. First media segment: `appendBuffer(10.8 MB)` video — one large chunk, not many small ones. Audio segments are 12–130 KB.
6. Steady-state: video segments ~5–11 MB every ~6 s; audio segments 12–67 KB at higher cadence (~10 Hz around buffer fills).
7. `buffered` and `updating` are read once each (snitched on first read; player doesn't poll the wrappers — likely caches into compiled-player state machine).

So the shim's hot path is `appendBuffer` of large `ArrayBuffer`s. The bridge to native must avoid copying — `WKURLSchemeHandler` POST body delivery is `Data` already, but the JS side must hand off the underlying buffer (transferable, not structuredClone) to the `fetch` so the player doesn't pay a copy. **Validate this in phase 2.**

`endOfStream` was not observed in the 25 s trace (clip didn't finish). TODO: capture a full play-through.

### Phase 2 — Capture (macOS) — **done 2026-04-29**

**Scope:** Tee, don't replace. The phase-1 observer (`mse-observer.js`) base64-encodes early `appendBuffer` chunks and posts them through the existing `utvMSE` `WKScriptMessageHandler`. Swift-side `MSECaptureSink` decodes and writes them to disk for ffprobe sanity-check. Real `MediaSource` still drives playback — capture is non-destructive, so we can leave `utv.mseShim` on while iterating.

**Goal:** Confirm the byte path works; sanity-check dumps with `ffprobe`/QuickTime.

**Deliverable:** `Sources/utvCore/MSECaptureSchemeHandler.swift` (the `MSECaptureSink` singleton — name kept for git history; the WKURLSchemeHandler approach was dropped, see below). Captured early segments at `~/Library/Containers/com.utv.app/Data/Library/Caches/com.utv.app/mse-segments/<session>/ms<id>-sb<id>/<kind>-<seq>.bin`.

#### Transport pivot — CSP blocks custom-scheme `fetch`

The original plan was `fetch('utv://mse/...', {body: chunk})` answered by a `WKURLSchemeHandler`. YouTube's `Content-Security-Policy: connect-src` directive vetoes it: every fetch from `https://www.youtube.com` to `utv://` fails with `"Load failed"` before WebKit even consults the scheme handler. CSP can be patched at the response level (we already rewrite YouTube's `Set-Cookie` headers via `WKContentRuleList`), but stripping CSP would weaken the page's defenses against script injection on a logged-in origin. Not worth it for a debug capture path.

`WKScriptMessageHandler` is a WebKit primitive (registered in Swift, dispatched directly from the JS engine), not a network request, so CSP doesn't apply. Cost: base64 encode/decode and a JSON marshal per chunk. To keep that cost bounded, capture is throttled to the first `CAPTURE_PER_SB = 5` appends per `(msId, sbId)` — enough for init + a few media segments per stream, which is what `ffprobe` needs.

#### Findings

YouTube's `<video>.src = blob:https://www.youtube.com/<uuid>` lifecycle creates **two** MediaSources back-to-back during initial setup (msId=1 then msId=2; sb1/sb2 are the first MS's audio/video buffers, sb3/sb4 belong to the second). The first MS appears to be a dry run — both get init + media segments. Worth checking whether phase 3 needs to track which MS is "live" (the one bound to `<video>.src` at any moment) rather than assuming a single ms instance per session.

`ffprobe` on `cat init+first-media-segment` for one (ms, sb) confirms intact bytes:
- Audio sb: `Audio: opus, 48000 Hz, stereo, fltp` — 122 KB media segment.
- Video sb: `Video: vp9 (Profile 0), yuv420p, 3840x2160, 24 fps` — 6.6 MB media segment (4K!).

Container is WebM/Matroska (`1A 45 DF A3` EBML magic), not fMP4 — matches what the observer logged in phase 1 (`video/webm; codecs="vp09..."`). Phase 3 needs to feed Matroska into AVAssetResourceLoaderDelegate, not fMP4. AVFoundation does support Matroska on macOS Sonoma+, but VP9 hardware decode coverage and tvOS support is the remaining unknown — verify before phase 5.

#### Iteration

`just observe-mse [duration]` continues to be the loop. Capture sink path is logged at `[MSE Observer] installed` so it's easy to find for each session. `[MSE]` log lines redact the `b64` field (substitute `<N base64 chars>`) so the trace stays readable; the actual bytes are on disk only.

### JS↔Swift transport — probe results (2026-04-29)

Two cheap experiments to find a zero-encode path before committing to a heavier mechanism. Both negative; base64-over-`WKScriptMessageHandler` stays as the steady-state path until we either eat the encoding cost or implement a document-proxy CSP rewrite.

**Probe A — isolated `WKContentWorld` fetch.** Hypothesis: WebKit grants its named isolated worlds the same CSP exemption Chromium gives extension content scripts, so `fetch('utvprobe://...')` from `WKContentWorld.world(name: "utvProbe")` would reach a `WKURLSchemeHandler` even when YouTube's `connect-src` forbids it. Result: **blocked.** Both `page` and `isolated` worlds catch a `TypeError: Load failed` on the fetch promise, and the scheme handler is never invoked. WebKit isolates the JS heap but not the network policy.

**Probe B — binary `postMessage` body.** Hypothesis: WKScriptMessageHandler structured-cloning of `Uint8Array` / `ArrayBuffer` produces `NSData` (single copy, no encoding). Result: **degenerate marshaling.** A `Uint8Array` arrives as `NSDictionary` with one numeric-key entry per byte (`{0: 222, 1: 173, …}`); an `ArrayBuffer` arrives as an empty dictionary. Reconstructing bytes is technically possible from the Uint8Array form but at ~1 NSDictionary entry per byte — orders of magnitude worse than base64 for the 5–11 MB video chunks.

**Untested — `WKWebExtension` content script (macOS 15+ / iOS 18+).** Apple's first-class WebExtension API ships content scripts in their own world with their own origin (`safari-web-extension://<id>/`) and their own CSP. Unlike `WKContentWorld`, this is the mechanism Chrome extensions use to bypass page CSP, and WebKit replicates it. Two unanswered questions: (a) does an extension content script's `fetch('utv://...')` actually reach a host-registered `WKURLSchemeHandler`, or are extensions limited to http(s) + their own origin? (b) is `WKWebExtension` exposed on tvOS at all (likely no — it's the more locked-down WebKit sibling). The `WKWebExtensionMessagePort` *messaging* path doesn't help the data plane (JSON-only, same base64 problem); only direct extension-world `fetch` to a custom scheme wins. Cost: ~1–2 days to build a minimum extension (manifest, content script, message routing, .app packaging) before the probe even runs. Worth doing if the base64 path turns out to starve the renderer at 4K, otherwise defer.

**Implications.** Production transport choices reduce to:
1. **Status quo** — base64-over-postMessage. ~33% wire bloat + JSON wrap + main-thread encode. Fine for capture (throttled), painful for steady-state at 4K bitrates.
2. **Document proxy + CSP rewrite** — register a `WKURLSchemeHandler` for `https://www.youtube.com/*`, fetch upstream from Swift via `URLSession`, mutate `Content-Security-Policy` to permit `connect-src utv:`, stream body back. Substantial subsystem (cookie/HSTS/cache bridging). Once landed, hot-path is one zero-encode `fetch` per segment.
3. **Native pull** — `evaluateJavaScript("dequeue()")` from Swift on AVPlayer demand. Adds round-trip latency but provides natural backpressure. Doesn't avoid base64 by itself; only helps if combined with (1).

Phase 3 starts on (1) since the bytes path already works; (2) becomes the optimization once playback is wired and we see whether base64 actually starves the renderer at 4K.

The probe code lives behind `utv.mseShim` in `Sources/utvCore/MSEProbeHandler.swift` + WebPlayerView; safe to leave installed for re-running if WebKit ships new isolated-world or structured-clone semantics.

### Phase 2.5 — Force H.264 + AAC + fMP4 — **done 2026-04-30**

**Scope:** Lie in `MediaSource.isTypeSupported`. Return `false` for any `audio/webm` or `video/webm` MIME type, and for codec parameters outside `avc1.*` / `avc3.*` / `mp4a.*`. YouTube's player respects `isTypeSupported` when picking a stream; with WebM/VP9/Opus/AV1 marked unsupported, it downshifts to itag 137 + 140 (1080p H.264 video + AAC audio, both fMP4).

**Why this matters:** Phase 2 confirmed YouTube was serving WebM/VP9 4K — a container AVFoundation can't open and bitrates the base64 transport would struggle with. Forcing H.264 + AAC + fMP4 collapses two problems at once: (a) AVFoundation ingests fMP4 natively (no remuxing in Phase 3), and (b) 1080p H.264 ~4–6 Mbps fits comfortably inside the base64-over-`postMessage` budget on Apple TV 4K.

**Result:** `addSourceBuffer` in the trace went from `audio/webm; codecs="opus"` + `video/webm; codecs="vp09..."` (Phase 1/2) to `audio/mp4; codecs="mp4a.40.2"` + `video/mp4; codecs="avc1.640028"`. ffprobe on captured init+media segments confirms intact fMP4: `h264 (High) (avc1)` 1920×1080 24 fps 4639 kb/s and `aac (LC) (mp4a)` 44100 Hz stereo 128 kb/s.

**Caveats:**
- A small fraction of uploads have no 1080p H.264 (HDR, some modern reuploads). YouTube downgrades to 720p H.264 or fails. Fall back to "WKWebView native progressive" for that tail.
- Live VODs and long-form livestream archives are SABR-only — residual problem class even after this. Defer.

**Deliverable:** Codec filter in `Sources/utvCore/Resources/mse-observer.js` (`lieIsTypeSupported`).

### Phase 3a — Buffered playback MVP — **done 2026-04-30**

**Scope:** Prove AVFoundation can ingest the captured fMP4 segments end-to-end before tackling live streaming. Bumped `CAPTURE_PER_SB` from 5 to 9999 so a full session lands on disk; added `MSEPlayer.playLatestCapture()` (in `Sources/utvCore/MSEPlayer.swift`) that:

1. Picks the most recent session under `MSECaptureSink`'s capture root.
2. For each `(msId, sbId)` subdir, concatenates `*.bin` files in seq order into `concat.mp4`.
3. Wraps each concat as an `AVURLAsset`, loads its tracks asynchronously, and folds the audio + video tracks into one `AVMutableComposition`.
4. Plays the composition via `AVPlayer` in a borderless `AVPlayerView` window.

Trigger: Debug menu → "Play Latest MSE Capture" (or set `utv.mseAutoPlayCapture` and the app self-launches into playback on next start).

**Result:** `[MSEPlayer]` log shows audio+video tracks loaded with correct durations, AVPlayer plays the captured clip back. Confirms the H.264+AAC fMP4 codec lie really does produce a stream AVPlayer can decode without remuxing.

**Cross-platform note:** `AVMutableComposition`, `AVPlayer`, `AVPlayerLayer`, and `AVAssetResourceLoaderDelegate` (next phase) are all available on tvOS. Only `AVPlayerView` is macOS-only — on tvOS we'll swap it for `AVPlayerViewController`. The composition + player core ports verbatim.

### Phase 3b — Live streaming — **done 2026-04-30**

**Scope:** Replace "buffer whole session, then play" with streaming so playback starts as MSE appends arrive. AppendBuffer chunks are written to per-stream temp files; once the video stream has ~2 MB (~2-4 seconds), an AVMutableComposition is built from file-URL AVURLAssets and played via AVPlayer. Data continues appending to the temp files; AVAsset reads the growing files on demand via `stat()`.

**Why temp files, not AVAssetResourceLoaderDelegate:** The original plan was custom-scheme `AVURLAsset`s with `AVAssetResourceLoaderDelegate`. This failed because AVAsset caches `contentLength` from the initial `contentInformationRequest` and won't issue data requests past it. For a live stream, the resource grows beyond the initial reported length, so the delegate approach breaks:
- `contentLength = Int64.max` → `-12876` (kAudioFileInvalidFileError)
- `contentLength = -1` (HTTP unknown-length convention) → timeout
- `contentLength = currentLength` → works for `load(.tracks)` but AVPlayer can't play because it won't request past the reported length
- `contentLength = 10 GB` → AVAsset requests 1.4 GB chunks that can't be satisfied

Temp files avoid this entirely: AVAsset reads the file's actual size from the filesystem each time, so a growing file works naturally.

**Architecture:**

```
JS appendBuffer → base64 postMessage → Swift decode → MSELiveRouter
    → MSELivePlayer.append(sbId, data) → FileHandle.append to temp file
MSELivePlayer.start() → AVURLAsset(fileURL) → load(.tracks) → composition → AVPlayer
```

**Deliverable:** `MSELivePlayer.swift` (temp-file-based player), `MSELiveRouter.swift` (singleton routing), `MSELiveStream.swift` + `MSELiveResourceLoader.swift` (kept but unused; may be useful for tvOS).

#### Bridge modes

`utv.mseBridge` selects how captured bytes are routed:
- `capture` — tee to disk only (Phase 2)
- `live` — route to MSELiveRouter → MSELivePlayer for AVPlayer playback
- `both` — both sinks (useful during development for forensics alongside playback)

#### MSELiveRouter

Singleton (`MSELiveRouter.shared`) that routes JS events to the appropriate MSELivePlayer:
- `handleAddSourceBuffer(msId:sbId:type:)` — creates per-SourceBuffer temp file in MSELivePlayer
- `handleAppendBuffer(msId:sbId:data:)` — appends base64-decoded bytes; evicts older msId players (YouTube creates a dry-run msId before the live one)
- `handleEndOfStream(msId:)` — forwarded to player (currently no-op for temp-file approach)
- `handleNavigationAway()` — tears down all players

### Phase 3c — Port to tvOS — **in progress**

**Scope:** tvOS only. The `mse-observer.js` becomes a replacement `ShimMediaSource` on tvOS (not just a wrapper) — the current observer exits early when `typeof MediaSource === 'undefined'`. The JS creates blob URLs, captures `appendBuffer` chunks, and posts them via `utvMSE` message handler. Hide the on-page `<video>` via CSS (`opacity: 0`), mute audio, and position an `AVPlayerViewController` as a native overlay on top of the hidden WKWebView. The WebView captures MSE chunks and forwards them to the bridge; `AVPlayerViewController` provides all playback controls (play/pause, scrub, skip, fullscreen) natively.

The macOS implementation remains untouched — the shim was only a dev tool for iteration, not a user-facing feature. tvOS is the target since the WKWebView has no `MediaSource` global at all, making the shim the only way to drive MSE-gated content.

**Key change from original plan:** No SwiftUI overlay mode. Instead, go straight to tvOS with a hidden WKWebView (`opacity: 0`) and a floating `AVPlayerViewController` that receives the video URL directly from the MSE bridge. This bypasses:
1. The overlay coordination complexity (syncing play/pause between JS and native views)
2. The need to intercept and hide YouTube's player chrome via CSS

**Deliverable:** tvOS-native `MSELivePlayer` (tvOS target in same file via `#if os(tvOS)`) that uses `AVPlayerViewController` instead of `AVPlayerView`, hidden WKWebView for MSE capture, automatic fallback to progressive playback for H.264-less content.

**Approach:**
1. Create tvOS replacement shim — split `mse-observer.js` into `mse-observer.js` (macOS wrapper) and `mse-shim-tvos.js` (tvOS replacement inheriting from `EventTarget`, not `MediaSource`)
2. Add `#if os(tvOS)` block to `MSELivePlayer.swift` with `AVPlayerViewController` presentation
3. Core streaming logic (temp files, composition building) shares across platforms
4. Hide the WKWebView: `webView.setValue(true, forKey: "hidden")` + CSS `.ytp-player-content { opacity: 0 }`
5. The JS emits `window.utvMSEShimReady` event after constructing the fake blob URL; tvOS injects the player view
6. Audio/video sync works identically to macOS (separate streams in composition at time zero)

### Phase 4 — Subtitles (deferred)

**Scope:** Text track extraction and rendering via AVPlayerViewController's built-in subtitle support. Deferred until playback core is stable.

## Open questions / risks

- **`URL.createObjectURL` interception** — *mostly resolved.* Same pattern as fullscreen override works; YouTube's bundle creates blob URLs after our document-start script has installed `window.MediaSource = ShimMediaSource`. The macOS validation confirms this.
- **Live VODs / DASH dynamic manifests** — segment timeline can change mid-playback. Out of scope for prototype; document if it breaks.
- **Two MediaSources per session** — phase 2 saw msId=1 (dry-run?) constructed before msId=2 (the one bound to `<video>.src`). Phase 3c must track which MS is currently the live one; the router already evicts stale players but verify on tvOS that the dry-run doesn't trigger playback.
- **Hidden WKWebView performance on tvOS** — `opacity: 0` doesn't pause the WebView; does the Apple TV maintain 60fps while capturing MSE chunks? Monitor for thermal throttling during long sessions.
- **AVPlayerViewController sizing** — need to match the video aspect ratio (16:9 typical). Does the YouTube page provide dimensions we can read via JS, or do we default to fullscreen?
- **SABR-only livestreams** — still not playable after Phase 2.5; SABR POST bodies can't be shimmed with a codec lie.

## Out of scope (for now)

- DRM / EME (YouTube paid content uses Widevine — won't work via this path).
- Casting / AirPlay routing of the AVPlayer.
- Background audio / picture-in-picture.
- SABR-only livestreams — segment timeline delivered via POST body; the codec lie only works for DASH manifests.

## When done

This doc rewrites itself: "Architecture" stays as the canonical diagram, "Phases" collapses into a "How it works today" section, "Open questions" become validated decisions or known limitations.
