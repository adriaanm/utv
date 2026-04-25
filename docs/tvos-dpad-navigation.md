# tvOS d-pad Navigation Inside the WKWebView

Status: **phase 1 landed.** Host-side bridge (`UtvFocusHostView`) translates Siri Remote arrow / select / play-pause presses into JS calls against `window._utvFocus`, and the shim itself (`Resources/focus-shim.js`) is in place. Browsing — channel list, video list, filters — runs as native SwiftUI on a `NavigationStack`, so the shim is only required for the YouTube watch page itself.

### What works on the watch page now

- **YouTube chrome is fully hidden.** `injectMaximizeCSS` adds `.ytp-chrome-bottom`, gradients, end-screen cards, and pause overlays to the hide list — the video plays alone on screen, with no YouTube buttons fighting the focus engine.
- **Default focus is the `<video>` element.** Left/right seek (`±10s` on tap, `±5s` per 150ms while held). Tap select toggles play/pause; the dedicated remote play/pause button does the same.
- **Custom overlay bar (built by the shim, not YouTube).** Pressing **down** on the video summons a 3-button row at the bottom: **CC** (tap = toggle on/off via `loadModule/unloadModule('captions')`; long-press = language picker over `getOption('captions','tracklist')`), **Quality** (tap = toggle between the two highest available levels via `setPlaybackQualityRange`), and **Audio** (tap = picker over `getAvailableAudioTracks()`, hidden when only one track exists). Pressing **up** from any overlay button hides the bar and refocuses the video. Auto-hides after 4s of no interaction.
- **Pickers** (CC language, audio tracks) are centered modal lists drawn by the shim. Up/down navigates, select picks, left/right closes. Closing returns focus to the overlay button that opened it.
- **Tap vs hold for left/right.** Host defers the action until release: <350ms → `move(dir)` (seek 10s on video, navigate otherwise); ≥350ms → repeating `holdTick(dir)` (scrub on video, repeat-nav otherwise). Implemented as a pair of timers in `UtvFocusHostView`.
- **Tap vs long-press for select.** Tap → `activate()` (play/pause if on video; click otherwise). ≥650ms hold → `longPress()` (CC button → language picker; video → show overlay; otherwise → click).
- **Original audio track.** `preferOriginalAudio()` polls `#movie_player.getAvailableAudioTracks()` for ~20s after each `yt-navigate-finish`; when YouTube offers multiple tracks, switches to the one with `audioIsDefault: true`, falling back to a `displayName` containing "original". Avoids the auto-applied dub on multilingual videos.

### Why we own the chrome

We tried surfacing YouTube's own `.ytp-chrome-bottom` row via synthesized mousemove + a 2s keepalive. It worked but was finicky — chrome faded under us, the focus engine landed on buttons that scrolled themselves in unwanted ways, and we had no control over which controls were reachable. Drawing our own minimal bar gives us a stable, large-target, tvOS-shaped UI and lets us drive YouTube purely through the player API rather than poking its DOM chrome.

## Why

The Siri Remote talks to the tvOS focus engine, which only walks SwiftUI / UIKit views. WKWebView is a single opaque view from the focus engine's perspective — focus stops at its border and never enters the DOM. Concretely on Apple TV today:

- The user can't click YouTube's GDPR consent banner. (Currently sidestepped by syncing the SOCS cookie from the Mac — see [docs/sync-design.md](sync-design.md) — but that's a one-time bypass for *one* unclickable element.)
- The user can't pick a quality, toggle captions, scrub the timeline, click "Watch on YouTube", or interact with anything else inside the page.

Channel and video browsing was originally planned as HTML inside the same WebView, which would have made d-pad-in-DOM a prerequisite for any UI. Browsing is now native SwiftUI (see `ContentView.swift`'s tvOS branch); the shim's scope is narrower — get the watch page itself usable.

## Approach

The standard pattern (as used by [tvosbrowser](https://github.com/jvanakker/tvosbrowser)) is to translate Siri Remote presses into synthetic DOM events:

1. **Capture remote input.** Override `pressesBegan:withEvent:` (or use a `GCController` listener — `GCMicroGamepad` exposes the d-pad and select cleanly) on the `UIView` hosting the `WKWebView`, intercept `UIPress.PressType` values for `.upArrow`, `.downArrow`, `.leftArrow`, `.rightArrow`, `.select`, `.menu`, `.playPause`. Don't forward to `super` for events we handle — that prevents the focus engine from collapsing back to whatever SwiftUI view sits behind the WebView.
2. **Maintain focus state in JS.** A user-script injected at document start keeps a list of focusable elements (`a[href]`, `button`, `[tabindex]:not([tabindex="-1"])`, `input`, `select`, `[role="button"]`, `video`), tracks one as "focused", and draws a focus ring (CSS outline + scrollIntoView). Re-scan on DOM mutations (`MutationObserver`) so SPA navigation doesn't strand the cursor on a stale node.
3. **Bridge presses → JS.** From the `UIPressesEvent` handler, `evaluateJavaScript("window.utvFocus.move('up')")` etc. The JS picks the next focusable in that direction (geometric nearest-neighbor by bounding rect, or DOM-order fallback) and updates focus. `select` dispatches a synthetic `click` plus a `keydown`/`keyup` for `Enter`. `menu` either pops a navigation history entry or hands control back to SwiftUI (e.g. exits the player view).
4. **Visual feedback.** A persistent focus indicator that survives YouTube's own CSS — outline + box-shadow on `:focus-visible`, plus a custom class the JS toggles. Animate transitions so the user can see where focus moved.

### Edge cases that need design decisions

- **Form fields.** When focus lands on an `<input>`, what does pressing select do? Pop a SwiftUI text-entry sheet? Forward to a UIKit `TVTextInputController`? YouTube's search box is the obvious test surface.
- **Iframes.** YouTube uses `<iframe>` for embedded content (and shadow DOM throughout). Cross-origin iframes are not reachable from the parent's user script — we'd need to inject the focus shim into every frame via `WKUserScript` with `forMainFrameOnly: false`. Even then, shadow DOM walks need explicit `node.shadowRoot` traversal.
- **Scroll containers.** Long lists scroll, but we never want the d-pad to scroll past a focusable element. Focus first, scroll the focused element into view second; only fall back to scroll-only when there's no next focusable in that direction.
- **Player chrome.** ~~YouTube's player has its own keyboard handler (`k` for play/pause, `f` for fullscreen, arrows for seek). The bridge needs to map Siri Remote → those keys when focus is on the video element, instead of trying to walk DOM siblings.~~ Resolved: when focus is on the `<video>` we bypass the keyboard shim and drive `<video>.currentTime` / `<video>.{play,pause}` directly. Captions / quality / audio tracks live on our own overlay bar, which talks to `#movie_player` via the player API (`getOption('captions',…)`, `setPlaybackQualityRange`, `setAudioTrack`).
- **Back button (`menu`).** YouTube's SPA pushes history. Should `menu` go back inside the SPA, or exit the WebView? Probably: SPA-back if `history.length > 1`, otherwise exit. Bridge to SwiftUI via a script-message handler. Also: when a picker is open, `menu` should close the picker rather than pop the player view — needs a Swift-side cached "overlay open" flag so the host can decide synchronously whether to bubble the press to UIKit.
- **Video controls overlay.** ~~`.ytp-chrome-bottom` only appears on mouse move.~~ Resolved differently: we hide YouTube's chrome entirely and draw our own. See "Why we own the chrome" above.
- **Multilingual audio.** YouTube auto-applies the dubbed track for the user's UI locale on multilingual videos (e.g. an English video served with a French dub). The shim polls `getAvailableAudioTracks()` after each navigation and switches to the track marked `audioIsDefault: true`, falling back to a `displayName` containing "original".

### Alternatives considered

- **Apple's `_setEditable:` private API.** Makes WKWebView take focus and accept hardware keyboard input. Routes through WebKit's own focus model rather than building our own. But: same private-SPI fragility cost as the media prefs we already vendor, and YouTube's d-pad handling under that mode hasn't been verified — possibly we'd be debugging YouTube's keyboard shim rather than building our own. Worth a quick spike before committing to the full DIY shim.
- **Native UI for everything except the player.** Build the channel/video browser in SwiftUI, only use the WKWebView for the watch page. Sidesteps most d-pad-in-DOM work but needs a YouTube-data layer reachable from tvOS (probably the same `ChannelBrowser` scrape we already have on macOS) and gives up the "WKWebView is the source of truth" simplification. Closest to a real product, biggest scope.

The current bet is on the JS shim because it's incremental (each fix is a small JS addition, no protocol redesign) and reuses everything from macOS. If the shim turns out to be a tar pit (likely culprits: iframes, shadow DOM, YouTube's own keyboard handler racing ours), pivot to native UI for browsing and keep WKWebView only for playback.

## Reference

- [tvosbrowser](https://github.com/jvanakker/tvosbrowser) — full-page d-pad-driven WKWebView browser. Read its focus-shim JS and `pressesBegan:` translator first; it has handled most of the edge cases above.
- WebKit private API survey for tvOS — particularly `_setEditable:`, `_focusController`, `WKFocusedFormControlView`. None are used in utv yet.

## Definition of done

1. ✅ Player controls (play/pause, seek ±10s, hold-to-scrub) respond to remote presses while focus is on the video.
2. ✅ Captions toggle + language picker reachable via the custom overlay bar.
3. ✅ Quality toggle reachable; tap cycles between top two available levels.
4. ✅ Audio track picker reachable; original track auto-selected on multilingual videos.
5. `menu` button closes any open picker / hides the overlay bar before exiting back to the SwiftUI parent view.
6. ✅ No regressions on macOS — the shim is `#if os(tvOS)` only.
7. Doc is rewritten as a guide ("how the focus shim + overlay work") once `menu` handling lands, per [CLAUDE.md](../CLAUDE.md) working principles.

Search box / text entry and YouTube cards/recommendations are deliberately out of scope — the watch page on tvOS is minimal-by-design (`injectMaximizeCSS` hides everything but the video). Discovery happens in the native SwiftUI browser, not on the watch page.

## Out of scope

- Replacing YouTube's player with native AVPlayer. Stream-extraction was rejected at the start of the tvOS port — see [project memory](../.claude/projects/-Users-adriaan-g-utv/memory/project_tvos_port_strategy.md).
- A general-purpose tvOS web browser. We only need utv's specific YouTube flows to work.
