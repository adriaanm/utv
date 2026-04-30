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

    func makeUIView(context: Context) -> UtvFocusHostView {
        let host = UtvFocusHostView()
        host.attach(makeWebView(context: context))
        return host
    }

    func updateUIView(_ host: UtvFocusHostView, context: Context) {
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

        #if os(macOS)
        // CSP-bypass probe — does an isolated WKContentWorld bypass page CSP for
        // fetches? See docs/mse-shim.md "Open questions". Two probes fire from
        // every YouTube document: page-world (control, expect blocked by
        // connect-src) and isolated-world (test). The scheme handler logs hits.
        if UserDefaults.standard.bool(forKey: "utv.mseShim") {
            config.setURLSchemeHandler(MSEProbeHandler(), forURLScheme: "utvprobe")
            // Register utvProbe message handler in BOTH worlds so each probe
            // can report its own outcome through its own world's bridge.
            config.userContentController.add(context.coordinator,
                                             contentWorld: .page,
                                             name: "utvProbe")
            config.userContentController.add(context.coordinator,
                                             contentWorld: .world(name: "utvProbe"),
                                             name: "utvProbe")
            let probeBody = """
                (function(world) {
                    function send(body) {
                        try { window.webkit.messageHandlers.utvProbe.postMessage(body); } catch (e) {}
                    }
                    send({ phase: 'start', world: world, href: location.href });
                    // Option 3 probe: can WKScriptMessageHandler carry binary
                    // without base64? Send a Uint8Array, an ArrayBuffer, and a
                    // Blob — Swift logs the resulting type/byte-count for each.
                    var u8 = new Uint8Array([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04]);
                    try { send({ phase: 'binU8', world: world, payload: u8 }); }
                    catch (e) { send({ phase: 'binU8.err', world: world, error: String(e && e.message || e) }); }
                    try { send({ phase: 'binAB', world: world, payload: u8.buffer }); }
                    catch (e) { send({ phase: 'binAB.err', world: world, error: String(e && e.message || e) }); }
                    // Option 1 probe: fetch to custom scheme (expected: blocked
                    // in both worlds — see prior run; kept as a regression check).
                    var url = 'utvprobe://probe/?world=' + world + '&t=' + Date.now();
                    try {
                        fetch(url, { method: 'POST', body: u8.buffer })
                            .then(function(r) { send({ phase: 'fetch.ok', world: world, status: r.status }); })
                            .catch(function(e) { send({ phase: 'fetch.catch', world: world, error: String(e && e.message || e) }); });
                    } catch (e) {
                        send({ phase: 'fetch.throw', world: world, error: String(e && e.message || e) });
                    }
                })
                """
            if let pageProbe = makePageUserScript(
                source: "(\(probeBody))('page');",
                injectionTime: .atDocumentEnd, forMainFrameOnly: true) {
                config.userContentController.addUserScript(pageProbe)
            }
            let isoProbe = makeIsolatedUserScript(
                source: "(\(probeBody))('isolated');",
                injectionTime: .atDocumentEnd, forMainFrameOnly: true,
                worldName: "utvProbe")
            config.userContentController.addUserScript(isoProbe)
            NSLog("[MSE Probe] installed (page + isolated world fetch probes)")
        }

        // MSE observer + capture (phases 1-2 of docs/mse-shim.md). Gated by
        // UserDefaults `utv.mseShim` so the macOS Debug menu can flip it for
        // A/B testing. No-op on tvOS — there's no real MediaSource to wrap.
        // Bytes ride through the utvMSE message channel (CSP blocks fetch()
        // to custom schemes from a YouTube page) and land on disk via
        // MSECaptureSink — see Sources/utvCore/MSECaptureSchemeHandler.swift.
        if UserDefaults.standard.bool(forKey: "utv.mseShim"),
           let observerURL = utvResource("mse-observer", withExtension: "js"),
           let observerSource = try? String(contentsOf: observerURL, encoding: .utf8),
           let observer = makePageUserScript(source: observerSource, injectionTime: .atDocumentStart, forMainFrameOnly: false) {
            config.userContentController.addUserScript(observer)
            config.userContentController.add(context.coordinator, name: "utvMSE")
            NSLog("[MSE Observer] installed (utv.mseShim=on, capture sink: %@)",
                  MSECaptureSink.shared.captureRoot.path)
        }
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
        // d-pad focus shim — see UtvFocusHostView for the host-side bridge and
        // docs/tvos-dpad-navigation.md for the design. Injected at document start,
        // every frame, so iframes (when we get to them) inherit it for free.
        if let shimURL = utvResource("focus-shim", withExtension: "js"),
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

        func load(videoID: String) {
            currentVideoID = videoID
            guard let webView = webView else { return }
            var urlString = "https://www.youtube.com/watch?v=\(videoID)"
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

            if message.name == "utvProbe" {
                let worldStr = message.world == .page ? "page" : "isolated"
                let body = message.body
                let typeStr = String(describing: type(of: body))
                if let data = body as? Data {
                    let head = data.prefix(8).map { String(format: "%02x", $0) }.joined()
                    NSLog("[MSE Probe] msg world=%@ type=Data(%d) head=%@",
                          worldStr, data.count, head)
                } else if let dict = body as? [String: Any], let payload = dict["payload"] {
                    let payloadType = String(describing: type(of: payload))
                    var size = -1
                    var head = ""
                    if let d = payload as? Data { size = d.count; head = d.prefix(8).map { String(format: "%02x", $0) }.joined() }
                    if let arr = payload as? [Any] { size = arr.count; head = "[arr] " + String(describing: arr.prefix(8)) }
                    if let dictPayload = payload as? [AnyHashable: Any] { head = "[dict keys] " + dictPayload.keys.map(String.init(describing:)).joined(separator: ",") }
                    NSLog("[MSE Probe] msg world=%@ phase=%@ payloadType=%@ size=%d head=%@",
                          worldStr,
                          dict["phase"] as? String ?? "?",
                          payloadType, size, head)
                } else {
                    NSLog("[MSE Probe] msg world=%@ type=%@ body=%@",
                          worldStr, typeStr, String(describing: body))
                }
                return
            }

            if message.name == "utvMSE" {
                #if os(macOS)
                // Capture frames carry a base64-encoded segment alongside the
                // log fields. Peel the b64 off so we don't smear binary data
                // across stderr; the rest of the payload still gets logged.
                if let s = message.body as? String,
                   let json = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                   (json["kind"] as? String) == "capture",
                   let b64 = json["b64"] as? String {
                    MSECaptureSink.shared.write(payload: json, base64: b64)
                    var redacted = json
                    redacted["b64"] = "<\(b64.count) base64 chars>"
                    NSLog("[MSE] %@", String(describing: redacted))
                    return
                }
                #endif
                NSLog("[MSE] %@", String(describing: message.body))
                return
            }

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
            .ytp-pause-overlay,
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
