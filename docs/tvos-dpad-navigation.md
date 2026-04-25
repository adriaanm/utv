# tvOS d-pad Navigation Inside the WKWebView

Status: **phase 1 landed.** Host-side bridge (`UtvFocusHostView`) translates Siri Remote arrow / select / play-pause presses into JS calls against `window._utvFocus`, and the shim itself (`Resources/focus-shim.js`) is in place. The player chrome (CC / Quality / Audio) is now a **native SwiftUI overlay** drawn on top of the WebView (`PlayerControlsOverlay.swift`); the shim only handles in-page focus + provides JSON state/apply functions the overlay calls into. Browsing — channel list, video list, filters — runs as native SwiftUI on a `NavigationStack`, so the shim is only required for the YouTube watch page itself.

### What works on the watch page now

- **YouTube chrome is fully hidden.** `injectMaximizeCSS` adds `.ytp-chrome-bottom`, gradients, end-screen cards, and pause overlays to the hide list — the video plays alone on screen, with no YouTube buttons fighting the focus engine.
- **Default focus is the `<video>` element.** Left/right seek (`±10s` on tap, `±5s` per 150ms while held). Tap select toggles play/pause; the dedicated remote play/pause button does the same.
- **Native SwiftUI controls overlay.** Pressing **down** on the video posts a `utvOverlay` script message; `WebPlayerView.Coordinator` flips `PlayerControlsBridge.overlayVisible`, and `FullScreenPlayer` layers `PlayerControlsOverlay` on top of the WebView in a `ZStack`. The overlay shows a 3-button row — **CC**, **Quality**, **Audio** — drawn with `.buttonStyle(.card)`. Tapping any button refreshes the corresponding state (`captionsState()` / `qualityState()` / `audioState()` over `evaluateJavaScript`) and pushes into a sub-list of options. Selecting an option calls back into `applyCaptions/applyQuality/applyAudio` and returns to the root row. Pressing **up** from any root button or **menu** dismisses the overlay (menu pops to root first if a sub-list is open). Focus returns to the WebView automatically.
- **Tap vs hold for left/right.** Host defers the action until release: <350ms → `move(dir)` (seek 10s on video, navigate otherwise); ≥350ms → repeating `holdTick(dir)` (scrub on video, repeat-nav otherwise). Implemented as a pair of timers in `UtvFocusHostView`.
- **Tap vs long-press for select.** Tap → `activate()` (play/pause if on video; click otherwise). ≥650ms hold → `longPress()` (video → show overlay; otherwise → click).

### Why native controls instead of HTML chrome

The first cut drew the CC/Quality/Audio bar inside the DOM and routed Siri Remote presses into a JS focus engine. It worked, but: focus rings, picker layout, and animations all had to be reimplemented in JS; pickers couldn't use real tvOS focus traversal; and the `<video>` element's chrome had to coexist with our overlay in the same focus model. Switching to a SwiftUI overlay outside the WebView gets the focus engine, blur backgrounds, and `.onExitCommand` handling for free. The shim now only owns three things: focus inside the page (for non-watch routes like the consent banner), translating Down on the video into a native message, and exposing JSON state/apply functions that the overlay calls.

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
- **Player chrome.** ~~YouTube's player has its own keyboard handler (`k` for play/pause, `f` for fullscreen, arrows for seek). The bridge needs to map Siri Remote → those keys when focus is on the video element, instead of trying to walk DOM siblings.~~ Resolved: when focus is on the `<video>` we bypass the keyboard shim and drive `<video>.currentTime` / `<video>.{play,pause}` directly. Captions / quality / audio tracks live in the native SwiftUI overlay (`PlayerControlsOverlay`), which talks to `#movie_player` via the JS-side helpers in `focus-shim.js` (`captionsState/applyCaptions`, `qualityState/applyQuality`, `audioState/applyAudio`).
- **Back button (`menu`).** YouTube's SPA pushes history. Should `menu` go back inside the SPA, or exit the WebView? Probably: SPA-back if `history.length > 1`, otherwise exit. Bridge to SwiftUI via a script-message handler. ~~When a picker is open, `menu` should close the picker rather than pop the player view — needs a Swift-side cached "overlay open" flag so the host can decide synchronously whether to bubble the press to UIKit.~~ Native overlay handles this for free: while the overlay is in the SwiftUI hierarchy, it owns focus, so `.onExitCommand` runs first and pops to root or dismisses the overlay before the menu press would bubble back to the NavigationStack.
- **Video controls overlay.** ~~`.ytp-chrome-bottom` only appears on mouse move.~~ Resolved differently: we hide YouTube's chrome entirely and draw our own native SwiftUI overlay on top of the WebView.
- **Multilingual audio.** YouTube auto-applies the dubbed track for the user's UI locale on multilingual videos (e.g. an English video served with a French dub). Currently no auto-correction — pick the original track manually from the Audio button on the overlay. (An earlier `preferOriginalAudio()` poll is gone; it was unreliable and the manual control is now one click away.)

### Alternatives considered

- **Apple's `_setEditable:` private API.** Makes WKWebView take focus and accept hardware keyboard input. Routes through WebKit's own focus model rather than building our own. But: same private-SPI fragility cost as the media prefs we already vendor, and YouTube's d-pad handling under that mode hasn't been verified — possibly we'd be debugging YouTube's keyboard shim rather than building our own. Worth a quick spike before committing to the full DIY shim.
- **Native UI for everything except the player.** Build the channel/video browser in SwiftUI, only use the WKWebView for the watch page. Sidesteps most d-pad-in-DOM work but needs a YouTube-data layer reachable from tvOS (probably the same `ChannelBrowser` scrape we already have on macOS) and gives up the "WKWebView is the source of truth" simplification. Closest to a real product, biggest scope.

The current bet is on the JS shim because it's incremental (each fix is a small JS addition, no protocol redesign) and reuses everything from macOS. If the shim turns out to be a tar pit (likely culprits: iframes, shadow DOM, YouTube's own keyboard handler racing ours), pivot to native UI for browsing and keep WKWebView only for playback.

## Reference

- [tvosbrowser](https://github.com/jvanakker/tvosbrowser) — full-page d-pad-driven WKWebView browser. Read its focus-shim JS and `pressesBegan:` translator first; it has handled most of the edge cases above.
- WebKit private API survey for tvOS — particularly `_setEditable:`, `_focusController`, `WKFocusedFormControlView`. None are used in utv yet.

## Definition of done

1. ✅ Player controls (play/pause, seek ±10s, hold-to-scrub) respond to remote presses while focus is on the video.
2. ✅ Captions list reachable from the native overlay; current track marked.
3. ✅ Quality picker reachable; tap shows all available levels with the current one marked.
4. ✅ Audio track picker reachable; current track marked. Manual selection only — no auto-prefer.
5. ✅ `menu` button closes any open picker / dismisses the overlay before exiting back to the SwiftUI parent — handled by SwiftUI's `.onExitCommand` while the overlay is in the hierarchy.
6. ✅ No regressions on macOS — the shim and overlay are `#if os(tvOS)` only.
7. Doc is rewritten as a guide ("how the focus shim + overlay work") once a multi-week run on hardware has shaken out remaining edge cases, per [CLAUDE.md](../CLAUDE.md) working principles.

Search box / text entry and YouTube cards/recommendations are deliberately out of scope — the watch page on tvOS is minimal-by-design (`injectMaximizeCSS` hides everything but the video). Discovery happens in the native SwiftUI browser, not on the watch page.

## Out of scope

- Replacing YouTube's player with native AVPlayer. Stream-extraction was rejected at the start of the tvOS port — see [project memory](../.claude/projects/-Users-adriaan-g-utv/memory/project_tvos_port_strategy.md).
- A general-purpose tvOS web browser. We only need utv's specific YouTube flows to work.
