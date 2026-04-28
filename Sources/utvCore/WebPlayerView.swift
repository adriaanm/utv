import SwiftUI
import WebKit
import UtvWebKitTV

#if os(macOS)
struct WebPlayerView: NSViewRepresentable {
    let videoID: String?
    var maximized: Bool = false
    var startAt: Double = 0
    var onPositionUpdate: ((Double, Double) -> Void)?

    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ webView: WKWebView, context: Context) { updateWebView(webView, context: context) }
    func makeCoordinator() -> Coordinator { Coordinator() }
}
#else
struct WebPlayerView: UIViewRepresentable {
    let videoID: String?
    var maximized: Bool = false
    var startAt: Double = 0
    var onPositionUpdate: ((Double, Double) -> Void)?
    var controller: WebPlayerController? = nil
    var onLongPress: (() -> Void)? = nil

    func makeUIView(context: Context) -> UtvFocusHostView {
        let host = UtvFocusHostView()
        let webView = makeWebView(context: context)
        host.attach(webView)
        controller?.webView = webView
        host.onLongPress = onLongPress
        return host
    }

    func updateUIView(_ host: UtvFocusHostView, context: Context) {
        host.onLongPress = onLongPress
        if let webView = host.webView {
            updateWebView(webView, context: context)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
}
#endif

// MARK: - Shared Implementation

extension WebPlayerView {
    func makeWebView(context: Context) -> WKWebView {
        _ = UtvWebKitBootstrap()

        #if os(tvOS)
        let config = UtvWebKitMakeConfiguration()!
        #else
        let config = WKWebViewConfiguration()
        #endif
        config.preferences.setValue(true, forKey: "developerExtrasEnabled")
        config.mediaTypesRequiringUserActionForPlayback = []
        UtvWebKitEnableYouTubeMediaPrefs(config)

        AdBlocker.configure(config)

        // Message handlers
        config.userContentController.add(context.coordinator, name: "utvPosition")
        config.userContentController.add(context.coordinator, name: "utvFullscreen")
        #if os(tvOS)
        // tvOS-only: the YT player API probe (Resources/yt-probe.js). See
        // docs/tvos-yt-api-probe.md — payloads land here and are NSLogged
        // chunked so they show up in `just iterate-tv` console output.
        config.userContentController.add(context.coordinator, name: "utvProbe")
        // Ad observer (Resources/ad-observer.js) — posts on every ad-state
        // transition + 30s heartbeat. NSLogged as [AdObserve] for
        // correlation against [Overlay]/[Player] timestamps.
        config.userContentController.add(context.coordinator, name: "utvAdObserve")
        #endif

        // Disable autoplay-next: set YouTube's preference before page loads
        if let disableAutoplay = makePageUserScript(source: """
            (function() {
                try {
                    const val = JSON.stringify({"autoplay": false});
                    localStorage.setItem('yt-player-autoplay', val);
                    localStorage.setItem('yt.autonav::advancement_mode', '0');
                } catch(e) {}
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true) {
            config.userContentController.addUserScript(disableAutoplay)
        }

        #if os(tvOS)
        // HLS master-playlist rewriter — see Resources/hls-rewriter.js and
        // docs/tvos-yt-api-probe.md. On tvOS WebKit (no MSE) YouTube hands
        // AVPlayer a master m3u8 with one #EXT-X-STREAM-INF per (resolution,
        // language) pair; AVPlayer can't read the YT-EXT-AUDIO-CONTENT-ID
        // discriminator and picks among them at random — we've observed
        // Polish, then Hindi, on the same video across loads. The shim
        // intercepts <video>.src, fetches the master, drops every variant
        // whose audio-content-id isn't en-US.4, and feeds AVPlayer a Blob
        // URL containing only English-original variants. Must run at
        // document start, before YouTube's player JS captures references
        // to the original src setter.
        if let rewriterURL = Bundle.module.url(forResource: "hls-rewriter", withExtension: "js"),
           let rewriterSource = try? String(contentsOf: rewriterURL, encoding: .utf8),
           let rewriter = makePageUserScript(source: rewriterSource, injectionTime: .atDocumentStart, forMainFrameOnly: true) {
            config.userContentController.addUserScript(rewriter)
        } else {
            NSLog("[WebPlayer] hls-rewriter.js not found in bundle — auto-dub stripping disabled")
        }
        // d-pad focus shim — see UtvFocusHostView for the host-side bridge and
        // docs/tvos-dpad-navigation.md for the design. Injected at document start,
        // every frame, so iframes (when we get to them) inherit it for free.
        if let shimURL = Bundle.module.url(forResource: "focus-shim", withExtension: "js"),
           let shimSource = try? String(contentsOf: shimURL, encoding: .utf8),
           let shim = makePageUserScript(source: shimSource, injectionTime: .atDocumentStart, forMainFrameOnly: false) {
            config.userContentController.addUserScript(shim)
        } else {
            NSLog("[WebPlayer] focus-shim.js not found in bundle — d-pad navigation disabled")
        }
        // YT player API probe — see docs/tvos-yt-api-probe.md. Document end
        // so #movie_player + ytInitialPlayerResponse exist by the time it
        // installs the navigate-finish hook.
        if let probeURL = Bundle.module.url(forResource: "yt-probe", withExtension: "js"),
           let probeSource = try? String(contentsOf: probeURL, encoding: .utf8),
           let probe = makePageUserScript(source: probeSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true) {
            config.userContentController.addUserScript(probe)
        } else {
            NSLog("[WebPlayer] yt-probe.js not found in bundle — YT API probe disabled")
        }
        // Ad-state observer — see Resources/ad-observer.js. Document end so
        // #movie_player exists; falls through gracefully if not.
        if let observerURL = Bundle.module.url(forResource: "ad-observer", withExtension: "js"),
           let observerSource = try? String(contentsOf: observerURL, encoding: .utf8),
           let observer = makePageUserScript(source: observerSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true) {
            config.userContentController.addUserScript(observer)
        } else {
            NSLog("[WebPlayer] ad-observer.js not found in bundle")
        }
        #endif

        // Override fullscreen API at document start, before YouTube captures references.
        if let fsOverride = makePageUserScript(source: """
            (function() {
                const toggle = function() {
                    window.webkit.messageHandlers.utvFullscreen.postMessage('toggle');
                    return Promise.resolve();
                };
                Element.prototype.requestFullscreen = toggle;
                Element.prototype.webkitRequestFullscreen = toggle;
                Element.prototype.webkitRequestFullScreen = toggle;
                HTMLVideoElement.prototype.webkitEnterFullscreen = toggle;
                HTMLVideoElement.prototype.webkitEnterFullScreen = toggle;

                Object.defineProperty(document, 'fullscreenEnabled', { get: () => true, configurable: true });
                Object.defineProperty(document, 'webkitFullscreenEnabled', { get: () => true, configurable: true });

                Document.prototype.exitFullscreen = toggle;
                Document.prototype.webkitExitFullscreen = toggle;
                Document.prototype.webkitCancelFullScreen = toggle;
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false) {
            config.userContentController.addUserScript(fsOverride)
        }

        #if os(tvOS)
        let webView = UtvWebKitMakeWebView(.zero, config)!
        #else
        let webView = WKWebView(frame: .zero, configuration: config)
        #endif
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        // Surface this WKWebView to Safari's Develop menu (Mac → iOS/tvOS
        // remote inspector). Required separately from `developerExtrasEnabled`
        // since iOS/tvOS 16.4. Lets us attach DevTools (network, console,
        // breakpoints in YT JS) instead of round-tripping through deploy + log.
        webView.isInspectable = true

        context.coordinator.webView = webView
        context.coordinator.maximized = maximized
        context.coordinator.onPositionUpdate = onPositionUpdate
        webView.navigationDelegate = context.coordinator
        return webView
    }

    func updateWebView(_ webView: WKWebView, context: Context) {
        context.coordinator.maximized = maximized
        context.coordinator.onPositionUpdate = onPositionUpdate

        guard let videoID = videoID,
              videoID != context.coordinator.currentVideoID else { return }
        context.coordinator.startAt = startAt
        context.coordinator.load(videoID: videoID)
    }
}

// MARK: - Coordinator

extension WebPlayerView {
    class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        weak var webView: WKWebView?
        var currentVideoID: String?
        var maximized = false
        var startAt: Double = 0
        var onPositionUpdate: ((Double, Double) -> Void)?

        func load(videoID: String) {
            currentVideoID = videoID
            guard let webView = webView else { return }
            // hl/gl + persist_* ask YouTube to lock the page (and the
            // Innertube player call) to English/US. On tvOS this also
            // matters for HLS audio-rendition selection: without these
            // params YouTube's manifest exposes auto-dub renditions in
            // multiple languages, and AVPlayer picks one non-deterministically
            // (we've observed Polish, then Hindi on the same video).
            var urlString = "https://www.youtube.com/watch?v=\(videoID)&hl=en&persist_hl=1&gl=US&persist_gl=1"
            if startAt > 0 {
                urlString += "&t=\(Int(startAt))s"
            }
            let url = URL(string: urlString)!
            webView.load(URLRequest(url: url))
        }

        func pause() {
            webView?.evaluateJavaScript("document.querySelector('video')?.pause()")
        }

        // MARK: - WKScriptMessageHandler

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            if message.name == "utvFullscreen" {
                #if os(macOS)
                if let window = webView?.window {
                    window.toggleFullScreen(nil)
                }
                #endif
                return
            }

            #if os(tvOS)
            if message.name == "utvProbe" {
                if let json = message.body as? String { logProbe(json) }
                return
            }
            if message.name == "utvAdObserve" {
                if let json = message.body as? String {
                    NSLog("[AdObserve] %@", json)
                }
                return
            }
            #endif

            guard message.name == "utvPosition",
                  let body = message.body as? [String: Double],
                  let pos = body["currentTime"],
                  let dur = body["duration"],
                  dur > 0 else { return }
            onPositionUpdate?(pos, dur)
        }

        #if os(tvOS)
        // NSLog has a per-line limit; chunk long probe payloads so nothing is
        // truncated by the syslog daemon. Also stamp a sequence id so the
        // reader can re-stitch them in order. See docs/tvos-yt-api-probe.md.
        private func logProbe(_ json: String) {
            let chunkSize = 800
            let id = Int.random(in: 1000...9999)
            var i = json.startIndex
            var n = 0
            let total = (json.count + chunkSize - 1) / chunkSize
            while i < json.endIndex {
                let next = json.index(i, offsetBy: chunkSize, limitedBy: json.endIndex) ?? json.endIndex
                NSLog("[YTProbe %04d %02d/%02d] %@", id, n + 1, total, String(json[i..<next]))
                i = next
                n += 1
            }
        }
        #endif

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            NSLog("[WebPlayer] didFinish %@", webView.url?.absoluteString ?? "(nil)")
            disableAutoplayNext(webView)
            if maximized {
                injectPositionTracker(webView)
                if startAt > 0 {
                    seekTo(startAt, in: webView)
                }
                #if os(tvOS)
                // Force-play first; once playback is rolling the maximize CSS
                // doesn't re-trigger AVPlayer. Maximizing too early correlated
                // with YT/AVPlayer reloading the manifest mid-startup and the
                // <video> ending up paused at t≈16.6 (observed 2026-04-28).
                forcePlay(webView)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak webView] in
                    guard let webView else { return }
                    NSLog("[WebPlayer] deferred maximize CSS")
                    self.injectMaximizeCSS(webView)
                }
                #else
                injectMaximizeCSS(webView)
                #endif
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            NSLog("[WebPlayer] didFail %@: %@ (domain=%@ code=%ld)",
                  webView.url?.absoluteString ?? "(nil)", error.localizedDescription, ns.domain, ns.code)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let ns = error as NSError
            NSLog("[WebPlayer] didFailProvisional %@: %@ (domain=%@ code=%ld)",
                  webView.url?.absoluteString ?? "(nil)", error.localizedDescription, ns.domain, ns.code)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            NSLog("[WebPlayer] WebContent process terminated; reloading %@", webView.url?.absoluteString ?? "(nil)")
            webView.reload()
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            // Block navigation away from the current watch page (YouTube SPA clicks)
            if maximized,
               navigationAction.navigationType == .linkActivated,
               url.host?.contains("youtube.com") == true,
               !url.absoluteString.contains("watch?v=\(currentVideoID ?? "")") {
                decisionHandler(.cancel)
                return
            }

            decisionHandler(.allow)
        }

        // MARK: - JS Injection

        private func disableAutoplayNext(_ webView: WKWebView) {
            let js = """
            (function() {
                function tryDisable(attempts) {
                    if (attempts <= 0) return;
                    // Click the autoplay toggle if it's on
                    const toggle = document.querySelector('.ytp-autonav-toggle-button');
                    if (toggle && toggle.getAttribute('aria-checked') === 'true') {
                        toggle.click();
                        return;
                    }
                    setTimeout(() => tryDisable(attempts - 1), 1000);
                }
                tryDisable(10);
            })();
            """
            webView.evaluateJavaScript(js)
        }

        #if os(tvOS)
        // tvOS WKWebView doesn't autoplay even with mediaTypesRequiringUserActionForPlayback=[].
        // YouTube's player JS sets up the <video> blob src but never calls play() on its own
        // here — likely because the page never sees a user gesture. Poll until #movie_player
        // is ready, then nudge it via the API; fall back to <video>.play() if that's all
        // that's available. NSLogged so we can correlate against [AdObserve] heartbeats.
        private func forcePlay(_ webView: WKWebView) {
            let js = """
            (function() {
                if (window._utvForcePlay) return;
                window._utvForcePlay = true;
                var attempts = 0;
                function tag(s) {
                    try {
                        window.webkit.messageHandlers.utvAdObserve.postMessage(
                            JSON.stringify({tag: 'FORCE_PLAY', snap: {ts: Date.now(), note: s, attempt: attempts}}));
                    } catch(_) {}
                }
                function tryPlay() {
                    attempts++;
                    if (attempts > 40) { tag('giveup'); return; }
                    var mp = document.getElementById('movie_player');
                    var v = document.querySelector('video');
                    if (mp && typeof mp.playVideo === 'function') {
                        try { mp.playVideo(); tag('mp.playVideo'); } catch(e) { tag('mp.playVideo throw ' + e); }
                    }
                    if (v && (v.paused || v.ended)) {
                        try {
                            var p = v.play();
                            if (p && p.then) p.then(function(){ tag('v.play ok'); })
                                              .catch(function(e){ tag('v.play reject ' + (e && e.name)); });
                            else tag('v.play sync');
                        } catch(e) { tag('v.play throw ' + e); }
                    }
                    if (v && !v.paused && v.currentTime > 0) { tag('playing'); return; }
                    setTimeout(tryPlay, 500);
                }
                setTimeout(tryPlay, 500);
            })();
            """
            webView.evaluateJavaScript(js)
        }
        #endif

        private func seekTo(_ seconds: Double, in webView: WKWebView) {
            // Use #movie_player.seekTo so an ongoing ad doesn't get scrubbed
            // (touching v.currentTime directly seeks whichever video is
            // currently playing — including the ad). The player queues seeks
            // until the main video starts. Fall back to v.currentTime only
            // if the YT player API isn't available.
            let js = """
            (function() {
                const target = \(seconds);
                let attempts = 0;
                function trySeek() {
                    if (attempts >= 20) return;
                    attempts++;
                    const p = document.getElementById('movie_player');
                    if (p && typeof p.seekTo === 'function') {
                        try { p.seekTo(target, true); return; } catch(_) {}
                    }
                    const v = document.querySelector('video');
                    if (v && v.readyState >= 1) {
                        try { v.currentTime = target; return; } catch(_) {}
                    }
                    setTimeout(trySeek, 500);
                }
                trySeek();
            })();
            """
            webView.evaluateJavaScript(js)
        }

        private func injectPositionTracker(_ webView: WKWebView) {
            let js = """
            (function() {
                if (window._utvTracker) return;
                window._utvTracker = setInterval(function() {
                    const v = document.querySelector('video');
                    if (v && v.duration) {
                        window.webkit.messageHandlers.utvPosition.postMessage({
                            currentTime: v.currentTime,
                            duration: v.duration
                        });
                    }
                }, 3000);
            })();
            """
            webView.evaluateJavaScript(js)
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak webView] in
                webView?.evaluateJavaScript(js)
            }
        }

        private func injectMaximizeCSS(_ webView: WKWebView) {
            let css = """
            #masthead-container, #masthead,
            #below, #secondary, #related,
            #guide, #guide-button,
            ytd-mini-guide-renderer,
            #comments, #meta,
            tp-yt-app-drawer,
            ytd-popup-container,
            .ytp-chrome-top,
            .ytp-chrome-bottom,
            .ytp-gradient-top,
            .ytp-gradient-bottom,
            .ytp-pause-overlay,
            .ytp-pause-overlay-container,
            .ytp-ce-element,
            .ytp-cards-teaser,
            .ytp-iv-player-content,
            .ytp-cued-thumbnail-overlay,
            .ytp-suggested-action,
            #chat { display: none !important; }

            ytd-app { overflow: hidden !important; }
            ytd-watch-flexy { padding: 0 !important; margin: 0 !important; max-width: 100% !important; }
            #columns { max-width: 100% !important; padding: 0 !important; }
            #primary { max-width: 100% !important; padding: 0 !important; margin: 0 !important; }
            #player-container-outer { max-width: 100% !important; }
            #player-container-inner { max-width: 100% !important; padding: 0 !important; }
            #movie_player {
                position: fixed !important;
                top: 0 !important; left: 0 !important;
                width: 100vw !important; height: 100vh !important;
                z-index: 9999 !important;
            }
            .html5-video-container { width: 100% !important; height: 100% !important; }
            video.html5-main-video { width: 100% !important; height: 100% !important; object-fit: contain !important; }

            """

            let js = """
            (function() {
                let style = document.getElementById('utv-maximize');
                if (!style) {
                    style = document.createElement('style');
                    style.id = 'utv-maximize';
                    document.head.appendChild(style);
                }
                style.textContent = `\(css.replacingOccurrences(of: "\n", with: " "))`;

                const player = document.getElementById('movie_player');
                if (player && player.setInternalSize) {
                    player.setInternalSize();
                }

                // Fullscreen override is injected at document start (WKUserScript)
            })();
            """

            webView.evaluateJavaScript(js)

            #if os(macOS)
            // Re-inject after YouTube's SPA hydration. tvOS skips these:
            // the second maximize re-trigger (+5s) coincided with AVPlayer
            // pausing mid-startup (observed 2026-04-28). On tvOS we instead
            // defer the *first* injection by 2s in didFinish, after the
            // forcePlay watchdog has had a chance to start playback.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak webView] in
                webView?.evaluateJavaScript(js)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak webView] in
                webView?.evaluateJavaScript(js)
            }
            #endif
        }
    }
}
