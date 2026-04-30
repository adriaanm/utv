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

        // MSE observer + bridge (phases 1-3 of docs/mse-shim.md). Gated by
        // UserDefaults `utv.mseShim`; routing mode (`utv.mseBridge`) selects
        // between capture-to-disk, live AVPlayer, or both.
        let bridge = MSEBridgeMode.current
        if bridge != .off,
           let observerURL = utvResource("mse-observer", withExtension: "js"),
           let observerSource = try? String(contentsOf: observerURL, encoding: .utf8),
           let observer = makePageUserScript(source: observerSource, injectionTime: .atDocumentStart, forMainFrameOnly: false) {
            config.userContentController.addUserScript(observer)
            config.userContentController.add(context.coordinator, name: "utvMSE")
            NSLog("[MSE Observer] installed (mode=%@, capture sink: %@)",
                  bridge.rawValue, MSECaptureSink.shared.captureRoot.path)
        }
        #endif

        #if os(tvOS)
        // MSE shim for tvOS (Phase 3c). tvOS has no native MediaSource, so we
        // install a replacement shim that captures appendBuffer and routes to
        // AVPlayerViewController via MSELiveRouter. The hidden WKWebView still
        // drives the YouTube player, but MSE chunks feed native playback.
        let bridge = MSEBridgeMode.current
        if bridge != .off,
           let shimURL = utvResource("mse-shim-tvos", withExtension: "js"),
           let shimSource = try? String(contentsOf: shimURL, encoding: .utf8),
           let shim = makePageUserScript(source: shimSource, injectionTime: .atDocumentStart, forMainFrameOnly: false) {
            config.userContentController.addUserScript(shim)
            config.userContentController.add(context.coordinator, name: "utvMSE")
            NSLog("[MSE Shim tvOS] installed (mode=%@)", bridge.rawValue)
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
                handleMSEMessage(message)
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

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            // Real navigations away (not SPA URL changes — those don't fire
            // this delegate) tear down any live MSE players. SPA route changes
            // within YouTube are handled by msId eviction in MSELiveRouter.
            Task { @MainActor in MSELiveRouter.shared.handleNavigationAway() }
        }

        // MARK: - MSE message dispatch

        // Routes utvMSE events from the JS observer/shim to MSECaptureSink
        // and/or MSELiveRouter based on the `utv.mseBridge` mode.
        // Capture frames carry a base64-encoded segment alongside log fields;
        // we peel b64 off the log line so stderr doesn't get smeared with
        // binary, but pass the decoded bytes through to the live router when
        // the bridge is .live or .both.
        fileprivate func handleMSEMessage(_ message: WKScriptMessage) {
            guard let s = message.body as? String,
                  let json = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any]
            else {
                NSLog("[MSE] %@", String(describing: message.body))
                return
            }
            let kind = (json["kind"] as? String) ?? "?"
            let bridge = MSEBridgeMode.current

            switch kind {
            case "capture":
                guard let b64 = json["b64"] as? String,
                      let msId = json["msId"] as? Int,
                      let sbId = json["sbId"] as? Int
                else { return }
                if bridge == .capture || bridge == .both {
                    MSECaptureSink.shared.write(payload: json, base64: b64)
                }
                if bridge == .live || bridge == .both,
                   let bytes = Data(base64Encoded: b64) {
                    Task { @MainActor in
                        MSELiveRouter.shared.handleAppendBuffer(msId: msId, sbId: sbId, data: bytes)
                    }
                }
                var redacted = json
                redacted["b64"] = "<\(b64.count) base64 chars>"
                NSLog("[MSE] %@", String(describing: redacted))

            case "ms.addSourceBuffer":
                if bridge == .live || bridge == .both,
                   let msId = json["msId"] as? Int,
                   let sbId = json["sbId"] as? Int,
                   let type = json["type"] as? String {
                    Task { @MainActor in
                        MSELiveRouter.shared.handleAddSourceBuffer(msId: msId, sbId: sbId, type: type)
                    }
                }
                NSLog("[MSE] %@", String(describing: json))

            case "ms.endOfStream":
                if bridge == .live || bridge == .both,
                   let msId = json["msId"] as? Int {
                    Task { @MainActor in
                        MSELiveRouter.shared.handleEndOfStream(msId: msId)
                    }
                }
                NSLog("[MSE] %@", String(describing: json))

            default:
                NSLog("[MSE] %@", String(describing: json))
            }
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
