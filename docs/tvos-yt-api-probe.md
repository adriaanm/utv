# tvOS YouTube Player API Probe

Status: **active investigation.** The first attempt at replacing YouTube's player chrome on tvOS (commits `51fcd71` / `1de84bb`, both reverted at `4360d33` / `981391d`) wired up a custom CC / Quality / Audio bar against assumed JS APIs (`getAvailableAudioTracks`, `setAudioTrack`, `getOption('captions','tracklist')`). On hardware those calls didn't behave the same way they do on the macOS-served YouTube — multi-track audio in particular doesn't appear to be exposed under the same names. Rather than guess, we now reverse-engineer the surface that the watch page actually exposes inside our tvOS WKWebView and build the chrome against verified facts.

This doc is the **lab notebook** for that effort. New findings are appended under [Findings](#findings); the experimental scaffolding lives under [How the probe works](#how-the-probe-works) and is a permanent fixture (gated behind a debug toggle, not removed) so we can re-introspect after every YouTube SPA change.

## Why a probe, not assumptions

The watch page that YouTube serves into our WKWebView depends on:

1. **User-Agent.** We pin a Mac UA string in `WebPlayerView.makeWebView`, so YouTube *should* serve the desktop player. But UA isn't the only signal.
2. **Viewport / device characteristics.** `window.innerWidth × innerHeight`, devicePixelRatio, `navigator.maxTouchPoints`, the absence of mouse events, etc. Some of these YouTube reads to gate UI (e.g. a "TV mode" can be enabled separately from the leanback `/tv` shell when YT detects a non-pointer device).
3. **WebKit feature flags.** Our tvOS bridge enables `_setMediaSourceEnabled:` / `_setManagedMediaSourceEnabled:` / `_setMediaCapabilityGrantsEnabled:` (see `UtvWebKitTV.m`). Different MSE settings can change which adaptive formats the player negotiates — and therefore whether multi-audio is even loaded into the page.
4. **Content rules + scriptlets.** Our ad blocker injects uBO scriptlets that monkey-patch parts of YouTube. None *should* touch player APIs, but proving that is part of the probe.

Layered on top, the YouTube watch page is a moving target — selectors and player methods rotate every few weeks. We need a tool that tells us **what's actually present right now**, not what worked in a tutorial from 2019.

## What we want to control (the eventual chrome)

- **Captions.** On / off; pick a language; pick "auto-translate to" target.
- **Quality.** Cycle / pick from available levels. Hide when only one level exists. Show the active level.
- **Audio track.** Pick from available tracks (especially: switch off YouTube's auto-applied dubbed track and choose the original). Hide when only one track exists.

Each control needs *both* a getter (to render current state) and a setter (to change it).

## How the probe works

Two pieces:

1. **`Sources/utvCore/Resources/yt-probe.js`** — injected on tvOS only as a `WKUserScript` at `documentEnd`. On every `yt-navigate-finish`, and on demand via `window._utvProbe.run()`, it walks the player surface and posts a JSON object to the `utvProbe` message handler.
2. **`utvProbe` `WKScriptMessageHandler`** in `WebPlayerView.Coordinator` — receives the JSON and `NSLog`s it in chunks with a `[YTProbe]` prefix, so the payload appears in `just iterate-tv` / `just probe-tv` console output. Long fields are split across lines so no single `NSLog` is truncated.

The probe is non-destructive: it observes via reflection (`Object.getOwnPropertyNames`, `typeof`), never calls setters, and runs a `getOption(module, key)` only for keys we explicitly enumerate. Settings-menu DOM probing programmatically clicks `.ytp-settings-button` and immediately re-clicks it to close — so it does flicker the menu briefly. That probe is opt-in, not on every navigate-finish.

### Probe payload shape

```jsonc
{
  "ts": <Date.now()>,
  "url": "https://www.youtube.com/watch?v=…",
  "videoID": "…",
  "ua": navigator.userAgent,
  "viewport": { "w": innerWidth, "h": innerHeight, "dpr": devicePixelRatio },
  "capabilities": {
    "maxTouchPoints": …,
    "vendor": navigator.vendor,
    "mediaSource": typeof MediaSource !== "undefined",
    "managedMediaSource": typeof ManagedMediaSource !== "undefined"
  },
  "videoElement": {
    "duration": …,
    "currentTime": …,
    "videoWidth": …, "videoHeight": …,
    "audioTracks": [{ "id", "label", "language", "kind", "enabled" }],
    "textTracks":  [{ "id", "label", "language", "kind", "mode" }]
  },
  "moviePlayer": {
    "exists": true,
    "ownProps":   ["…"],
    "protoMethods": ["…"]            // names with typeof === "function"
  },
  "modules": ["captions", "annotations", …],   // moviePlayer.getOptions()
  "options": {
    "captions": {
      "track":        { ok: true,  value: {…} | null,  err?: "…" },
      "tracklist":    { ok: true,  value: [{…}],       err?: "…" },
      "translationLanguages": { … },
      "displaySettings":      { … },
      "reload":               { … },
      "audiotrack":  { … },        // speculative — proves whether audio leaks via captions module
      "audiotracks": { … }
    },
    "audio":       { /* same shape, all keys we know to try */ },
    "annotations": { /* same */ }
  },
  "playerResponse": {
    "captionTracks": [
      { "languageCode", "name", "vssId", "kind", "isTranslatable" }
    ],
    "audioTracks": [
      { "audioTrackId", "displayName", "audioIsDefault", "captionTrackIndices", "id" }
    ],
    "adaptiveFormatsAudio": [
      { "itag", "audioTrack": {…}, "mimeType", "bitrate" }    // first 10 only
    ],
    "qualityLabels": ["…"]      // unique values across adaptiveFormats
  },
  "settingsMenu": null | {
    "openable": true,
    "items": [
      { "label", "ariaLabel", "ariaHasPopup", "value", "hasSubmenu" }
    ]
  },
  "qualityApi": {
    "available": [...],          // getAvailableQualityLevels()
    "current":   "…"             // getPlaybackQuality()
  }
}
```

Anything that throws is captured as `{ ok: false, err: "<message>" }` rather than aborting the whole probe.

### How to run it

1. Build + deploy: `just iterate-tv` — streams the device console.
2. Wait for the consent gate to clear and the watch page to load. The first `[YTProbe]` block appears within a few seconds of `yt-navigate-finish`.
3. Long-press select on the video to re-run the probe at any time (handled by the focus shim — see "On-demand probe" below).
4. Filter:

   ```sh
   just probe-tv 2>&1 | tee .build/tv-console.log    # captures the whole session
   grep -E '\[YTProbe' .build/tv-console.log         # just the probe payloads
   ```

The on-demand probe is what we use to capture menu state — open YT's own settings menu manually first (so it's painted), *then* long-press select. The probe re-snapshots the live menu DOM without re-clicking the toggle.

### Test stimuli

To map the surface fully we need probe payloads for at least:

| Stimulus                                         | Why                                                      | Status                  |
|--------------------------------------------------|----------------------------------------------------------|-------------------------|
| Single audio, no CC, single quality (rare)       | baseline of "all features absent"                        | TODO                    |
| Single audio, English CC available, multi-quality | CC API + quality API exercise                            | TODO                    |
| Multi-audio (e.g. a Veritasium / Mr Beast dub)   | the actual unsolved case — "is audio exposed at all?"    | TODO                    |
| 4K-capable video                                 | confirm `hd2160` appears in `getAvailableQualityLevels`  | TODO                    |
| Live stream                                      | edge case — duration reporting, available qualities      | TODO (low priority)     |

The user supplies the stimulus (navigates to each video on the TV); the probe captures the response.

### On-demand probe

`window._utvProbe.run()` triggers a fresh capture. The focus shim long-press handler will be wired to call it (replacing the reverted long-press → settings-menu logic). Until that wiring lands, the probe runs unconditionally on every `yt-navigate-finish` and 2s + 8s after, so we get three snapshots per page (early hydration / late hydration / fully settled).

## Findings

### 2026-04-26 — `lOci1JYbPkM` — MSE is OFF in the tvOS WKWebView, which collapses the entire player surface

- **Stimulus**: a single watch URL, played end-to-end, 18 probe snapshots captured (six page-load events × three timing offsets each).
- **`capabilities.mediaSource: false`** — `typeof MediaSource === 'undefined'` in the page. Confirmed across all 18 snapshots; not a hydration race.
- **`capabilities.managedMediaSource: false`** — same.
- **`qualityApi.available: ["medium", "auto"]`** on every snapshot, while `playerResponse.qualityLabels` lists `["1080p","1440p","144p","2160p","240p","360p","480p","720p"]`. The streaming data has every quality; the player just can't load them without MSE.
- **`audioApi.hasGetAvailableAudioTracks: true`** — the method exists. **`audioApi.available.value: []`** — but it returns nothing because there are no audio tracks attached without MSE. (Truth source `playerResponse.audioTracksFromCaptionsRoot[0].captionTrackIndices: [0]` confirmed this video is single-audio anyway, so the empty array is the right answer for *this* stimulus — but the absence of MSE means we won't be able to discriminate single-vs-multi-audio with this surface even when it matters.)
- **`videoElement.videoWidth/videoHeight: 0`** despite playback progressing (`currentTime` advances, `duration` populated). The `<video>` element in the DOM is decoupled from whatever surface is actually rendering frames — likely tvOS' AVFoundation-backed playback path that bypasses the DOM compositor.
- **`yt-probe.js settingsMenu.itemCount: 0`** — when the probe tries to open YT's `.ytp-settings-button` programmatically, no menu items render. Probably a side-effect of MSE-off (no quality menu, no speed menu, etc.) plus desktop-chrome being absent on this rendering path.
- **`ytcfg INNERTUBE_CONTEXT_CLIENT_NAME: 1`** + version `2.20260424.01.00` — YouTube *is* serving us the desktop ("WEB", client name 1) shell. So this isn't the leanback / TV client; the watch page is the regular desktop player, just running with the player's MSE-required code paths disabled.

**Implication for chrome.** The reverted commits' assumptions weren't wrong about which methods to call — they were wrong about which methods *return data*. With MSE off, `getAvailableAudioTracks` exists but returns `[]`; `getAvailableQualityLevels` exists but returns `["medium","auto"]`. There's nothing to switch among, so a CC/Quality/Audio chrome built on the player API has nothing to drive. **Fixing MSE is the prerequisite for the chrome-replacement task.**

### 2026-04-26 — `xQUMjW9SHjE` (4K-capable video) — bridge prefs all responded; MSE still off

- **Stimulus**: a known-4K video. `playerResponse.qualityLabels` shows `["1080p50","1440p50","144p","2160p50","240p","360p","480p","720p","720p50"]` — full ladder including 4K HFR. Two CC tracks. Single audio (default).
- **Bridge log** (instrumented this round):
  ```
  [UtvBridge] WKPreferences media prefs: MSE=1 MMS=1 MedCap=1 enabled
  [UtvBridge] WKPreferences private media-related setters:
    _setAllowsPictureInPictureMediaPlayback:,
    _setGetUserMediaRequiresFocus:,
    _setInactiveMediaCaptureStreamRepromptIntervalInMinutes:,
    _setInactiveMediaCaptureStreamRepromptWithoutUserGestureIntervalInMinutes:,
    _setManagedMediaSourceEnabled:,
    _setManagedMediaSourceHighThreshold:,
    _setManagedMediaSourceLowThreshold:,
    _setMediaCapabilityGrantsEnabled:,
    _setMediaCaptureRequiresSecureConnection:,
    _setMediaDevicesEnabled:,
    _setMediaPreferredFullscreenWidth:,
    _setMediaSessionEnabled:,
    _setMediaSourceEnabled:,
    _setMediaStreamEnabled:
  ```
  All three private prefs we already call **respond on tvOS** (the `respondsToSelector:` checks all returned YES). We *are* setting `_setMediaSourceEnabled:YES`, `_setManagedMediaSourceEnabled:YES`, `_setMediaCapabilityGrantsEnabled:YES`. No silent skip.
- **JS probe still reports**:
  ```
  capabilities.mediaSource:        false   // typeof MediaSource
  capabilities.managedMediaSource: false   // typeof window.ManagedMediaSource
  capabilities.webkitMediaSource:  false   // typeof window.WebKitMediaSource
  capabilities.sourceBuffer:       false   // typeof window.SourceBuffer
  ```
  All MSE constructors absent from `window`.
- **`<video>.canPlayType` confirms codec support is *present*** at the bare-`<video>` level: `'video/mp4; codecs="avc1.640028"'` → `"probably"`, AAC → `"probably"`. But VP9 and Opus return empty (no support without MSE). H.264 progressive playback *would* work — and indeed the video plays — but YouTube no longer serves progressive at >360p, so we're capped at `medium`.

**Conclusion.** Setting the private MSE preferences on tvOS' `WKPreferences` is a no-op at the JS-binding layer. Either:
1. tvOS' WebKit was compiled with MSE genuinely disabled (the constructor isn't exported regardless of preferences).
2. Or there's a *separate* feature-flag table — `_WKFeature` / `_WKExperimentalFeatures` — that gates MSE independently of the typed setter, and the typed setter only takes effect when the feature is also enabled in that table.

**Implication for chrome.** Without MSE, the chrome we'd want to build (Quality / Audio switcher) has nothing to switch among. The reverted commits' assumptions about which methods to call were correct; the methods just always return empty arrays on this code path. So either:
- **Path A — fix MSE.** Probe the `_WKFeature` / `_WKExperimentalFeatures` route on tvOS, try to enable MSE through the feature-flag table. If successful, full audio-track + quality APIs become populated and the original chrome plan unblocks.
- **Path B — build chrome around the MSE-off limits.** Captions still work (the CC API doesn't need MSE). Quality and audio switching don't. The chrome would be CC-only, plus playback / seek / scrub controls. Quality stays at YouTube's progressive 360p.

Path A has the better payoff but more spelunking risk. Path B can ship today but is a permanently degraded experience.

### 2026-04-26 — `42-7exf6HrM` (long doc, single audio, full ladder including 4K) — playback works at 1080p without MSE; full player API method surface present

This is the breakthrough finding that flips the design from Path A (fix MSE) to Path B (build chrome on the actual surface). It also rejects the "ad blocker is breaking MSE" hypothesis.

**A/B test against the ad blocker.** Built a tvOS-only variant that skipped `AdBlocker.configure(config)` (uBO scriptlets + content rules + cosmetic CSS), redeployed, and re-probed the same video. **MSE remained off.** `typeof MediaSource === 'undefined'`, `mseTypeSupport.h264 === false`, `qualityApi.available === ["medium","auto"]`. Identical readout with and without the ad blocker. The ad blocker is *not* the cause of MSE absence. (As an aside: with the ad blocker disabled, an actual pre-roll appears, and our `seekTo(startAt)` was scrubbing into the ad's `<video>` element and confusing the ad/main player switch — fixed in the same patch by routing seeks through `#movie_player.seekTo(target, true)` so the YT player queues them until after the ad.)

**Playback works without MSE.** While probing this video at active playback (`currentTime > 0`, post-startAt-seek):

```
videoElement.exists:        true
videoElement.duration:      3422.226
videoElement.currentTime:   22.92         // playback advancing
videoElement.videoWidth:    1920          // <— 1080p RENDER
videoElement.videoHeight:   1080
qualityApi.current:         "hd1080"      // getPlaybackQuality()
qualityApi.available:       ["medium","auto"]
capabilities.mediaSource:   false         // typeof MediaSource
capabilities.canPlayType.h264: "probably"
```

The video element has a real width/height (the lOci1JYbPkM finding above saw 0/0 — turns out that was due to either the maximize CSS not having applied yet, or the video being paused mid-ad). Here it's clearly 1920×1080 with `currentTime` advancing. **The conclusion has to be that tvOS WKWebView is playing the YouTube video via native AVPlayer-backed HLS** (the `<video>` element accepts an HLS m3u8 directly, no MSE/SourceBuffer needed). YouTube already serves HLS to iOS Safari for the same reason. Server-side `playerResponse.qualityLabels` includes 1080p50 / 1440p50 / 2160p50, so 4K is available on the server, but the player JS settles on `hd1080` automatically. We're not getting 4K, but 1080p is fine for personal use.

**Full method surface is present.** `#movie_player` has 239 own properties and 362 prototype methods. Filtering for the chrome we want:

| Surface | Methods exposed |
|---|---|
| **Audio**    | `getAvailableAudioTracks`, `getAudioTrack`, `setAudioTrack`, `getAudioTrackState`, `getAudioQualitySettingState`, `getUserAudioQualitySetting`, `setUserAudioQualitySetting`, `hasDrcAudioTrack`, `hasHqaAudioTrack`, `supportsGaplessAudio` |
| **Captions** | `toggleSubtitles`, `toggleSubtitlesOn`, `isSubtitlesOn`, `getSubtitlesUserSettings`, `updateSubtitlesUserSettings`, `resetSubtitlesUserSettings`, `getCaptionWindowContainerId` |
| **Quality**  | `getAvailableQualityLevels`, `getAvailableQualityData`, `getAvailableQualityLabels`, `getMaxPlaybackQuality`, `getPlaybackQuality`, `getPlaybackQualityLabel`, `getPreferredQuality`, `setPlaybackQuality`, `setPlaybackQualityRange`, `getUserPlaybackQualityPreference` |
| **Modules**  | `getOption`, `setOption`, `loadModule`, `unloadModule`, `getOptions` |
| **Seek**     | `seekTo`, `seekBy` (use these instead of `<video>.currentTime` so seeks queue past ads) |

The reverted commits weren't wrong about which method names exist — they were wrong about *when those methods return data*. With HLS-via-AVPlayer playback, `getAvailableQualityLevels` returns `["medium","auto"]` because the player isn't doing the format negotiation itself (AVPlayer is). `getAvailableAudioTracks` returns `[]` for a single-audio video — the right answer for *this* video, but we don't yet know whether it returns tracks for a multi-audio video served via HLS. **Next stimulus must be a multi-audio video.**

**Implication for chrome.** Path B is viable today:

- **Captions**: drive via `toggleSubtitles()` for on/off; list languages from `playerResponse.captions.playerCaptionsTracklistRenderer.captionTracks`; pick a language by writing into `updateSubtitlesUserSettings({...})` (need to verify exact key shape via `getSubtitlesUserSettings()` on a video where CC is on).
- **Audio track**: blocked on the multi-audio test. If `getAvailableAudioTracks()` populates for a multi-audio HLS stream, build the chrome on top. If not, fall back to the YT settings-menu DOM (which would be ugly but workable).
- **Quality**: skip. The HLS stream is auto-bitrate-adaptive at the AVPlayer layer; the player JS API only exposes a binary switch (`medium` / `auto`). Don't build a quality picker; just show whatever `getPlaybackQualityLabel()` reports as a passive label.
- **Seek**: route `seekTo` through `#movie_player.seekTo(t, true)` (already fixed). `<video>.currentTime = t` works on the main video but interferes with ads.

This is enough to drop Path A. We're not going to chase the `_WKFeature` table; even if MSE turns on, the AVPlayer HLS path probably stays (and gives us 1080p plus better battery). The chrome can be built on the surface we already verified.

### 2026-04-26 — multi-audio dubbed video: tracks live only in `playerResponse.streamingData.adaptiveFormats[].audioTrack`

- **Stimulus**: a French-original video YouTube has auto-dubbed to English. Two language tracks expected.
- **`#movie_player.getAvailableAudioTracks()` returns `[]`**. Confirmed: the YT player API does not enumerate alternate audio renditions on tvOS HLS-via-AVPlayer.
- **`#movie_player.getAudioTrack()` returns `{id: "und", xtags: "", ...}`** — a stub track with `id: "und"` (undetermined). YT's player JS doesn't know which rendition AVPlayer is actually playing.
- **`<video>.audioTracks` exposes only the active track**, with empty `label`, empty `language`, empty `kind`, `id: "8"`, `enabled: true`. AVPlayer doesn't expose alternates to the DOM until selected. (And we have no reliable way to select them via HTML5, since they're not in the list.)
- **Truth source: `ytInitialPlayerResponse.streamingData.adaptiveFormats[].audioTrack`**. Each adaptive format that's an audio rendition carries `{ id, displayName, audioIsDefault, isAutoDubbed }`. Multiple itags duplicate the same track at different audio qualities; dedup by `id`. For this stimulus, two unique ids: `"en-US.10"` (audioIsDefault, isAutoDubbed) and `"fr-FR.4"` (the original).
- **`playerResponse.captions.playerCaptionsTracklistRenderer.audioTracks`** also lists the IDs (`{ captionTrackIndices, audioTrackId }`) but without displayName — useful as a sanity-check, not as the primary source.
- **Write path: unverified yet.** `setAudioTrack` exists on the prototype; we ship a `tryWriteAudioTrack(prTrack)` that calls it with four shape attempts (`{id, xtags:""}`, `{id, displayName, audioIsDefault, isAutoDubbed}`, `{id}`, the playerResponse track verbatim) and posts an `[AudioWrite]` payload after each so we can see which (if any) sticks. Run the picker, pick the original track, and read the log to find out.

**Implication for chrome.** Audio picker now reads from `adaptiveFormats[].audioTrack` (deduped). The button's current-track label looks up `getAudioTrack().id` against that list — but since the id is usually `"und"`, the label falls back to whichever playerResponse track has `audioIsDefault: true` (typically the auto-dubbed track on multi-audio videos). The user complaint that triggered this finding was the picker showing "Track 1" for both tracks: that came from `<video>.audioTracks[0].id === "8"` being the only data we had. Now the picker is sourced from the right place.

The `[AudioWrite]` instrumentation will tell us whether `setAudioTrack` is even effective. If it's not, the next iteration is a different write surface — likely the YT chrome's `.ytp-audio-tracks-button` clicked programmatically, or a URL-level reload with a language preference.

### 2026-04-26 — next experiment: probe WebKit's `_WKFeature` table on tvOS — DEFERRED

Deferred because the 42-7exf6HrM finding shows playback works at 1080p without MSE (HLS via native AVPlayer). The chrome we want to build only needs the player JS surface that's already populated, not MSE. Coming back to `_WKFeature` would only matter if we discover the audio-track API is also empty for genuinely multi-audio videos *and* the only path to populate it is MSE-on. Punt until the multi-audio stimulus actually fails.

Stimuli still wanted:
- **Multi-audio video** (Veritasium dub, MrBeast multi-language) — does `getAvailableAudioTracks()` populate when the HLS stream has multiple audio renditions? This is the gating question for Path B's audio chrome.
- A CC-on stimulus where we manually toggled CC before probing — to capture `getSubtitlesUserSettings()` output and confirm the shape of `updateSubtitlesUserSettings()`.

When entering a finding here, prefer the form:

```
### YYYY-MM-DD — <video ID> — <one-line takeaway>

- Stimulus: <description>
- Surface present: <list of methods/keys that returned non-error>
- Surface absent: <list of expected methods that threw / returned undefined>
- Truth source for X: <where the data actually lives, even if the API hides it>
- Implication for chrome: <what we now know to build / not build>
```

The goal of each finding is a sentence we can paste into the chrome implementation as a justification for a code path.

## Mapping findings → chrome design

The verified surface (as of 2026-04-26) supports the following implementation
plan. Each step cites the finding that justifies its API choice, so a future
YouTube SPA shift that breaks an assumption sends us back to the lab notebook
rather than to a fresh round of guessing.

### Step 1 — Captions chrome (no probe blockers)

Methods available, all verified in 42-7exf6HrM finding:

- `p.toggleSubtitles()` — on/off
- `p.isSubtitlesOn()` — current state for rendering
- `p.getSubtitlesUserSettings()` — current settings shape (capture under "CC-on probe" stimulus)
- `p.updateSubtitlesUserSettings(settings)` — write language/style

Track listing comes from `ytInitialPlayerResponse.captions.playerCaptionsTracklistRenderer.captionTracks` (already in the probe payload). Translation targets from `translationLanguages` on the same renderer.

UX: long-press select on the video opens a CC menu with: Off, each `captionTracks[i]`, then the translation submenu (large — populate lazily). Toggling cancels by re-pressing select. Cite this finding when shipping.

### Step 2 — Audio track switcher (gated on multi-audio probe)

Conditional on the next finding (multi-audio video stimulus):

- **If `p.getAvailableAudioTracks()` populates** under HLS multi-audio: resurrect the `preferOriginalAudio()` behavior from reverted commit `1de84bb` (poll the list on yt-navigate-finish, switch to `audioIsDefault: true`, fallback to displayName containing "original"). Plus a manual picker on long-press select, sub-row of the CC menu.
- **If `p.getAvailableAudioTracks()` returns `[]`** even for multi-audio HLS: the player JS isn't doing track negotiation; AVPlayer is. Audio chrome would have to drive YouTube's native settings-menu DOM (click `.ytp-settings-button`, walk menuitems, click "Audio track"). This is fragile but workable — the probe already captures menu DOM via `probeSettingsMenu({ openMenu: true })`.

### Step 3 — Skip quality picker

Justified by the 42-7exf6HrM finding: HLS via AVPlayer auto-adapts. `getAvailableQualityLevels()` returns `["medium","auto"]` regardless of the actual rendition. There's nothing meaningful to pick. Show `getPlaybackQualityLabel()` as a passive label if at all.

### Step 4 — Seek/scrub UX (independent of player API)

The reverted commit `1de84bb` had nice tap-vs-hold semantics on the d-pad: tap left/right = seek 10s, hold = scrub at 5s/150ms. The implementation lived in `UtvFocusHostView.swift` (Swift-side gesture handling) and `focus-shim.js` (JS-side seek dispatch). Now that `seekTo` is verified to route through `#movie_player.seekTo(t, true)` (ad-aware), the host-side gesture handling can be resurrected on its own — this isn't gated on any probe.

### Step 5 — `preferOriginalAudio` resurrection

After Step 2 confirms the audio API populates, lift the polling logic from commit `1de84bb` (`preferOriginalAudio()` in focus-shim.js) and call it on `yt-navigate-finish`. The behavior is "if multi-audio, switch from auto-applied dub to original" — high user value, low surface area. Cite the multi-audio finding.

### What's actually shipped

A three-button overlay bar lives in `Sources/utvCore/Resources/focus-shim.js`,
summoned by pressing down or long-pressing select on the `<video>`,
hidden by pressing up or after 4s of inactivity:

- **CC** — tap calls `#movie_player.toggleSubtitles()` (verified). Hidden
  when `ytInitialPlayerResponse.captions` has no tracks. Language picker
  deferred until the CC-on probe captures `updateSubtitlesUserSettings()`'s
  shape on tvOS.
- **Audio** — always visible. Picker reads from both
  `getAvailableAudioTracks()` (YT player API, write via `setAudioTrack`)
  and `<video>.audioTracks` (HTML5 API, write via `track.enabled = true`).
  When neither populates the picker shows "Single track — no alternates
  exposed" and posts an `[AudioProbe]` payload to the `utvProbe` message
  handler so the next iteration has data. The HTML5 fallback exists
  specifically to handle the case where HLS-via-AVPlayer exposes audio
  renditions to the DOM but not to YT's player API.
- **Quality** — always visible as a passive label confirming the active
  rendition (`getPlaybackQualityLabel()` or `<video>.videoHeight`). The
  picker shows whatever `getAvailableQualityLevels()` returns plus a
  "Now playing" header line. Useful for confirming what AVPlayer is
  actually serving us; setting a level is best-effort since AVPlayer
  drives the negotiation.

Left/right tap on the `<video>` seeks ±10s; left/right hold scrubs at
±5s every 150ms. Both routes go through `#movie_player.seekTo(t, true)`
so seeks queue past pre-rolls.

### What NOT to build (yet)

- Language picker for CC. Blocked on CC-on probe.
- `preferOriginalAudio()` automatic switch. Blocked on the `[AudioProbe]`
  payload showing where audio tracks actually live on multi-audio
  videos in this WKWebView.
- "Open in browser" bridge from tvOS. There's no companion browser; macOS
  retains this affordance.

## Out of scope

- **Probing the macOS player.** We already know macOS works with `getAvailableAudioTracks` / `setAudioTrack`. The probe is tvOS-only. If a finding suggests macOS divergence is interesting, add a manual one-shot probe in Safari devtools rather than baking the probe into the macOS build.
- **Network-level inspection** (mitmproxy on the streamingData JSON). Useful as a last resort if the in-page surface is genuinely empty, but the WKWebView already parses `ytInitialPlayerResponse` for us — let's exhaust the in-page path first.
- **Replacing the player itself.** Out of scope for the whole tvOS port — see [project memory](../.claude/projects/-Users-adriaan-g-utv/memory/project_tvos_port_strategy.md).

## When done

This doc rewrites itself: "How the probe works" stays as the smoke-test recipe for future YouTube redesigns; "Findings" condenses into a single "Current API surface (verified YYYY-MM-DD)" section; the chrome implementation cites it.
