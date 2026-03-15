#if os(macOS)
import Foundation
import WebKit

/// Extracts the video stream URL from a YouTube watch page using a headless WKWebView.
///
/// Loads the page just like the visible player (with ad blocking and consent cookie),
/// then polls `document.querySelector('video').currentSrc` to get the actual stream URL
/// that YouTube's own JS resolved. No innertube API or signature decryption needed.
@MainActor
final class StreamExtractor: NSObject, WKNavigationDelegate {

    enum ExtractionError: Error, LocalizedError {
        case timeout
        case noVideoElement

        var errorDescription: String? {
            switch self {
            case .timeout: return "Timed out waiting for video stream URL"
            case .noVideoElement: return "No video element found on page"
            }
        }
    }

    /// Shared pool of extractors to avoid creating a new WKWebView for every request.
    /// YouTube pages are heavy so we reuse them.
    private static var available: [StreamExtractor] = []
    private static var maxPool = 2

    static func acquire() -> StreamExtractor {
        if let extractor = available.popLast() {
            return extractor
        }
        return StreamExtractor()
    }

    static func release(_ extractor: StreamExtractor) {
        if available.count < maxPool {
            available.append(extractor)
        }
    }

    private var webView: WKWebView!
    private var window: NSWindow!
    private var continuation: CheckedContinuation<String, Error>?

    private override init() {
        super.init()

        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        AdBlocker.configure(config)

        // Create a real (but hidden) window so YouTube's JS sees a proper browser context.
        // A WKWebView not in a window hierarchy can be fingerprinted as a bot.
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
            styleMask: [],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.orderOut(nil)  // keep hidden

        webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        webView.navigationDelegate = self
        window.contentView?.addSubview(webView)
    }

    /// Extract the stream URL for a video by loading it in a headless WKWebView.
    ///
    /// YouTube uses MediaSource (MSE) to play videos, so `video.currentSrc` returns a blob URL.
    /// Instead, we inject a script that intercepts `fetch()`/`XMLHttpRequest` calls to capture
    /// the actual googlevideo.com URLs that YouTube's JS fetches for video data.
    func extract(videoID: String) async throws -> String {
        // Ensure consent cookie is injected
        await ConsentManager.shared.ensureConsent()

        // Intercept fetch() to capture player API response + extract n-decipher function
        let interceptorJS = """
        window.__utvStreamData = null;
        window.__utvNDecipher = null;
        (function() {
            // Intercept fetch() to capture player API response
            const origFetch = window.fetch;
            window.fetch = function(input, init) {
                const url = (typeof input === 'string') ? input : (input.url || '');
                const result = origFetch.apply(this, arguments);

                if (url.includes('/youtubei/v1/player')) {
                    result.then(function(resp) {
                        return resp.clone().json();
                    }).then(function(data) {
                        if (data && data.streamingData) {
                            window.__utvStreamData = data.streamingData;
                        }
                    }).catch(function(e) {});
                }

                // Also intercept base.js to extract the n-decipher function
                if (url.includes('/s/player/') && url.includes('base.js')) {
                    result.then(function(resp) {
                        return resp.clone().text();
                    }).then(function(text) {
                        extractNDecipher(text);
                    }).catch(function(e) {});
                }

                return result;
            };

            // Intercept XHR for player API and base.js
            const origXHROpen = XMLHttpRequest.prototype.open;
            const origXHRSend = XMLHttpRequest.prototype.send;
            XMLHttpRequest.prototype.open = function(method, url) {
                this.__utvUrl = url;
                return origXHROpen.apply(this, arguments);
            };
            XMLHttpRequest.prototype.send = function() {
                var self = this;
                if (this.__utvUrl) {
                    if (this.__utvUrl.includes('/youtubei/v1/player')) {
                        this.addEventListener('load', function() {
                            try {
                                var data = JSON.parse(self.responseText);
                                if (data && data.streamingData) {
                                    window.__utvStreamData = data.streamingData;
                                }
                            } catch(e) {}
                        });
                    }
                }
                return origXHRSend.apply(this, arguments);
            };

            function extractNDecipher(baseJs) {
                // Find the n-parameter transform function in base.js.
                // Pattern: var XX={...};...function(a){...a=a.split("")...}
                // yt-dlp uses: b=a.split("") ... return b.join("")
                // The function is typically referenced like: &&(b=a.get("n"))&&(b=XX[0](b),a.set("n",b))
                // We look for the function name and extract it.
                try {
                    // Pattern 1: Enhanced (2024+): var _nfunc=[funcName];
                    // Pattern 2: b=a.get("n"))&&(b=XX[YY](b)
                    var match = baseJs.match(/\\.get\\("n"\\)\\)&&\\(b=([a-zA-Z0-9$]+)(?:\\[(\\d+)\\])?\\(b\\)/);
                    if (match) {
                        var funcName = match[1];
                        var index = match[2];
                        if (index !== undefined) {
                            // It's an array reference like XX[0](b), find the array
                            var arrPattern = new RegExp('var ' + funcName.replace(/\\$/g, '\\\\$') + '\\\\s*=\\\\s*\\\\[([a-zA-Z0-9$]+)\\\\]');
                            var arrMatch = baseJs.match(arrPattern);
                            if (arrMatch) {
                                funcName = arrMatch[1];
                            }
                        }
                        // Now find the function definition
                        // Try: funcName=function(a){...}
                        var funcPattern = new RegExp(funcName.replace(/\\$/g, '\\\\$') + '\\\\s*=\\\\s*function\\\\(a\\\\)\\\\{');
                        var funcMatch = funcPattern.exec(baseJs);
                        if (funcMatch) {
                            var start = funcMatch.index;
                            // Find matching closing brace
                            var depth = 0;
                            var funcStart = baseJs.indexOf('{', start);
                            for (var i = funcStart; i < baseJs.length; i++) {
                                if (baseJs[i] === '{') depth++;
                                if (baseJs[i] === '}') depth--;
                                if (depth === 0) {
                                    var funcBody = baseJs.substring(funcStart, i + 1);
                                    window.__utvNDecipher = new Function('a', funcBody.slice(1, -1));
                                    break;
                                }
                            }
                        }
                    }
                } catch(e) {
                    // Decipher extraction failed, will use URL as-is
                }
            }
        })();
        """
        let userScript = WKUserScript(source: interceptorJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        webView.configuration.userContentController.addUserScript(userScript)

        let url = URL(string: "https://www.youtube.com/watch?v=\(videoID)")!
        webView.load(URLRequest(url: url))

        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pollForStreamURL()
    }

    // MARK: - Polling

    private var pollCount = 0

    private func pollForStreamURL() {
        pollCount = 0
        doPoll()
    }

    private func doPoll() {
        guard continuation != nil else { return }
        pollCount += 1

        if pollCount > 60 { // 30 seconds max
            let cont = continuation
            continuation = nil
            // Clean up interceptor
            webView.configuration.userContentController.removeAllUserScripts()
            AdBlocker.configure(webView.configuration)
            cont?.resume(throwing: ExtractionError.timeout)
            return
        }

        // Check for streaming data and decipher 'n' parameter using base.js
        let js = """
        (function() {
            var sd = window.__utvStreamData;
            if (!sd) {
                return JSON.stringify({status: 'waiting'});
            }

            var af = sd.adaptiveFormats || [];
            var cf = sd.formats || [];
            var allFormats = af.concat(cf);

            // Find best video/mp4 format
            var best = null;
            for (var i = 0; i < allFormats.length; i++) {
                var f = allFormats[i];
                if (f.url && f.mimeType && f.mimeType.indexOf('video/mp4') === 0) {
                    if (!best || (f.height || 0) > (best.height || 0)) {
                        best = f;
                    }
                }
            }
            if (!best) {
                for (var i = 0; i < allFormats.length; i++) {
                    if (allFormats[i].url) { best = allFormats[i]; break; }
                }
            }
            if (!best || !best.url) {
                return JSON.stringify({status: 'no_url', count: allFormats.length});
            }

            // Check if we have the decipher function yet
            if (!window.__utvNDecipher && !window.__utvNDecipherFailed) {
                // Find base.js URL from script tags and fetch it
                if (!window.__utvFetchingBaseJs) {
                    window.__utvFetchingBaseJs = true;
                    var scripts = document.querySelectorAll('script[src]');
                    var baseJsUrl = null;
                    for (var s = 0; s < scripts.length; s++) {
                        if (scripts[s].src.includes('/s/player/') && scripts[s].src.includes('base.js')) {
                            baseJsUrl = scripts[s].src;
                            break;
                        }
                    }
                    if (baseJsUrl) {
                        fetch(baseJsUrl).then(function(r) { return r.text(); }).then(function(text) {
                            try {
                                // Find the n-transform function.
                                // Pattern: b=a.get("n"))&&(b=FUNC(b),a.set("n",b)
                                // or: b=a.get("n"))&&(b=ARRAY[0](b),a.set("n",b)
                                var match = text.match(/\\.get\\("n"\\)\\)&&\\(b=([a-zA-Z0-9$]+)(?:\\[(\\d+)\\])?\\(b\\)/);
                                if (!match) {
                                    window.__utvNDecipherFailed = 'no_pattern_match';
                                    return;
                                }
                                var funcName = match[1];
                                var index = match[2];

                                if (index !== undefined) {
                                    // Array reference: find var ARRAY=[actualFunc]
                                    var esc = funcName.replace(/\\$/g, '\\\\$');
                                    var arrRe = new RegExp('var\\\\s+' + esc + '\\\\s*=\\\\s*\\\\[([a-zA-Z0-9$]+)\\\\]');
                                    var arrMatch = text.match(arrRe);
                                    if (arrMatch) funcName = arrMatch[1];
                                }

                                // Find function body: funcName=function(a){...}
                                var esc2 = funcName.replace(/\\$/g, '\\\\$');
                                var funcRe = new RegExp('(?:^|[;,])\\\\s*' + esc2 + '\\\\s*=\\\\s*function\\\\(a\\\\)\\\\{');
                                var funcMatch = funcRe.exec(text);
                                if (!funcMatch) {
                                    window.__utvNDecipherFailed = 'no_func_' + funcName;
                                    return;
                                }
                                var braceStart = text.indexOf('{', funcMatch.index + funcMatch[0].length - 1);
                                var depth = 0;
                                for (var i = braceStart; i < text.length && i < braceStart + 50000; i++) {
                                    if (text[i] === '{') depth++;
                                    if (text[i] === '}') { depth--; if (depth === 0) {
                                        var body = text.substring(braceStart + 1, i);
                                        window.__utvNDecipher = new Function('a', body);
                                        break;
                                    }}
                                }
                                if (!window.__utvNDecipher) {
                                    window.__utvNDecipherFailed = 'no_body';
                                }
                            } catch(e) {
                                window.__utvNDecipherFailed = 'error: ' + e.message;
                            }
                        }).catch(function(e) {
                            window.__utvNDecipherFailed = 'fetch_error: ' + e.message;
                        });
                    } else {
                        window.__utvNDecipherFailed = 'no_base_js';
                    }
                }
                // Still loading, wait
                return JSON.stringify({status: 'loading_decipher'});
            }

            // Apply n-decipher if available
            var url = best.url;
            var nDeciphered = false;
            var nError = window.__utvNDecipherFailed || null;
            try {
                if (window.__utvNDecipher) {
                    var urlObj = new URL(url);
                    var nParam = urlObj.searchParams.get('n');
                    if (nParam) {
                        var deciphered = window.__utvNDecipher(nParam);
                        if (deciphered && deciphered !== nParam) {
                            urlObj.searchParams.set('n', deciphered);
                            url = urlObj.toString();
                            nDeciphered = true;
                        }
                    }
                }
            } catch(e) {
                nError = 'decipher_call: ' + e.message;
            }

            return JSON.stringify({
                status: 'ok',
                url: url,
                itag: '' + best.itag,
                quality: best.qualityLabel || '',
                width: best.width || 0,
                height: best.height || 0,
                nDeciphered: nDeciphered,
                nError: nError
            });
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, self.continuation != nil else { return }

            if let jsonString = result as? String,
               let data = jsonString.data(using: .utf8),
               let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {

                let status = info["status"] as? String ?? "unknown"

                if status == "ok", let url = info["url"] as? String {
                    let itag = info["itag"] as? String ?? "?"
                    let nDec = info["nDeciphered"] as? Bool ?? false
                    let nErr = info["nError"] as? String
                    NSLog("[StreamExtractor] found URL: itag=\(itag) \(info["quality"] as? String ?? "") nDeciphered=\(nDec)\(nErr.map { " nError=\($0)" } ?? "") after \(self.pollCount) polls")
                    let cont = self.continuation
                    self.continuation = nil
                    cont?.resume(returning: url)
                    return
                }

                if self.pollCount <= 5 || self.pollCount % 10 == 0 {
                    NSLog("[StreamExtractor] poll \(self.pollCount): \(String(jsonString.prefix(300)))")
                }
            }

            // Retry after 500ms
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.doPoll()
            }
        }
    }
}
#endif
