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
    var controlsBridge: PlayerControlsBridge? = nil

    func makeUIView(context: Context) -> UtvFocusHostView {
        context.coordinator.controlsBridge = controlsBridge
        let host = UtvFocusHostView()
        let webView = makeWebView(context: context)
        controlsBridge?.webView = webView
        host.attach(webView)
        return host
    }

    func updateUIView(_ host: UtvFocusHostView, context: Context) {
        context.coordinator.controlsBridge = controlsBridge
        host.overlayActive = controlsBridge?.overlayVisible ?? false
        if let webView = host.webView {
            controlsBridge?.webView = webView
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
        config.userContentController.add(context.coordinator, name: "utvOverlay")
        config.userContentController.add(context.coordinator, name: "utvLog")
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

        // Pin client locale to en-US so YouTube doesn't auto-apply a localized
        // dub on multilingual videos. Apple TV's system locale leaks via
        // navigator.language and Accept-Language; YouTube uses both to pick
        // the default audio track. Forcing en-US here keeps the original
        // English audio as the default — manual override is still available
        // via the Audio button on the player overlay.
        //
        // We also fully wipe localStorage + sessionStorage on every page load
        // because an earlier shim called setAudioTrack() in a polling loop —
        // YouTube remembers that selection in localStorage and replays the
        // stuck dub on subsequent visits. Our own Swift-side state lives in
        // SwiftData; the only localStorage keys utv writes (yt-player-autoplay
        // and yt.autonav::advancement_mode) are re-set on every load by the
        // disableAutoplay user script, so wiping is safe.
        if let localeOverride = makePageUserScript(source: """
            (function() {
                function post(line) {
                    try {
                        var h = window.webkit && window.webkit.messageHandlers
                                && window.webkit.messageHandlers.utvLog;
                        if (h) h.postMessage(line);
                    } catch(e) {}
                }
                try {
                    Object.defineProperty(navigator, 'language', {
                        get: () => 'en-US', configurable: true
                    });
                    Object.defineProperty(navigator, 'languages', {
                        get: () => ['en-US', 'en'], configurable: true
                    });
                } catch(e) {}
                // Pre-wipe dump: confirm what was sticky from earlier sessions
                // (especially audio track prefs that cause the stuck-dub bug).
                try {
                    var dump = [];
                    for (var i = 0; i < localStorage.length; i++) {
                        var k = localStorage.key(i);
                        var v = localStorage.getItem(k);
                        if (v && v.length > 200) v = v.slice(0, 200) + '\\u2026';
                        dump.push([k, v]);
                    }
                    post('storage[' + location.host + ']: localStorage(n=' + localStorage.length + ')=' + JSON.stringify(dump));
                } catch(e) {}
                try {
                    post('storage[' + location.host + ']: cookie=' + document.cookie);
                } catch(e) {}
                try { localStorage.clear(); } catch(e) {}
                try { sessionStorage.clear(); } catch(e) {}
            })();
            """, injectionTime: .atDocumentStart, forMainFrameOnly: false) {
            config.userContentController.addUserScript(localeOverride)
        }

        #if os(tvOS)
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
        #if os(tvOS)
        weak var controlsBridge: PlayerControlsBridge?
        #endif

        func load(videoID: String) {
            currentVideoID = videoID
            guard let webView = webView else { return }
            // hl=en pins the UI language and biases YouTube toward the
            // original-English audio track on multilingual videos. Combined
            // with the navigator.language override, this keeps the dubbed
            // track from being auto-selected on tvOS.
            var urlString = "https://www.youtube.com/watch?v=\(videoID)&hl=en&persist_hl=1"
            if startAt > 0 {
                urlString += "&t=\(Int(startAt))s"
            }
            let url = URL(string: urlString)!
            // Force HTTP Accept-Language to en-US. tvOS otherwise sends the
            // system locale, and YouTube uses that to pick a server-side
            // auto-dubbed audio mix as the canonical track for the video —
            // which the player API can't switch away from because
            // isMultiChannelAudio: false (there's literally only one track,
            // and it's the dub).
            var request = URLRequest(url: url)
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            // Force PREF cookie to hl=en&gl=US before the request goes out.
            // YouTube derives PREF from the client IP on first contact and
            // includes a `tz=` (timezone) field that biases its auto-dub
            // selection toward the local language — this is the real source
            // of the stuck-dub bug, not the player API or localStorage. We
            // replace PREF with neutral US/English values; SOCS (GDPR
            // consent) is left untouched because the Mac→TV sync depends on
            // it.
            let pref = HTTPCookie(properties: [
                .domain: ".youtube.com",
                .path: "/",
                .name: "PREF",
                .value: "hl=en&gl=US",
                .secure: "TRUE",
                .expires: Date(timeIntervalSinceNow: 365 * 24 * 3600),
            ])
            let store = webView.configuration.websiteDataStore.httpCookieStore
            if let pref {
                store.setCookie(pref) { [weak webView] in
                    print("[WebPlayer] load \(urlString) Accept-Language=en-US PREF=hl=en&gl=US")
                    webView?.load(request)
                }
            } else {
                print("[WebPlayer] load \(urlString) Accept-Language=en-US (PREF cookie build failed)")
                webView.load(request)
            }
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
            if message.name == "utvOverlay" {
                Task { @MainActor in
                    self.controlsBridge?.overlayVisible = true
                }
                return
            }
            if message.name == "utvLog" {
                print("[utv-js] \(message.body)")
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

        // MARK: - WKNavigationDelegate

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            NSLog("[WebPlayer] didFinish %@", webView.url?.absoluteString ?? "(nil)")
            disableAutoplayNext(webView)
            if maximized {
                injectMaximizeCSS(webView)
                injectPositionTracker(webView)
                if startAt > 0 {
                    seekTo(startAt, in: webView)
                }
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

        private func seekTo(_ seconds: Double, in webView: WKWebView) {
            let js = """
            (function() {
                const target = \(seconds);
                let settled = false;
                let attempts = 0;
                function trySeek() {
                    if (settled || attempts >= 20) return;
                    attempts++;
                    const v = document.querySelector('video');
                    if (!v || v.readyState < 1) {
                        setTimeout(trySeek, 500);
                        return;
                    }
                    if (v.currentTime >= target - 2) {
                        settled = true;
                        return;
                    }
                    v.currentTime = target;
                    setTimeout(trySeek, 1000);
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

            // Re-inject after YouTube's SPA hydration
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak webView] in
                webView?.evaluateJavaScript(js)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak webView] in
                webView?.evaluateJavaScript(js)
            }
        }
    }
}
