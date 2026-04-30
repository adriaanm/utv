#if os(macOS)
import Foundation
import WebKit

// CSP-bypass probe. Fetches from `WKContentWorld.page` are governed by the
// page's CSP `connect-src` (YouTube blocks `utvprobe://`). Fetches from a
// named isolated world *may* bypass CSP — that's what we're checking. If
// requests with `from=isolated` arrive here while `from=page` ones are
// blocked, isolated-world fetch is our zero-copy transport for phase 3.
final class MSEProbeHandler: NSObject, WKURLSchemeHandler {
    private let lock = NSLock()
    private var active = Set<ObjectIdentifier>()

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        lock.lock(); active.insert(ObjectIdentifier(urlSchemeTask)); lock.unlock()

        let req = urlSchemeTask.request
        let bodyLen = req.httpBody?.count ?? 0
        NSLog("[MSE Probe] HIT %@ %@ body=%d bytes",
              req.httpMethod ?? "GET",
              req.url?.absoluteString ?? "<no url>",
              bodyLen)

        let resp = HTTPURLResponse(
            url: req.url ?? URL(string: "utvprobe:///")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/plain",
                "Access-Control-Allow-Origin": "*",
                "Content-Length": "2",
            ])!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(Data("ok".utf8))
        urlSchemeTask.didFinish()

        lock.lock(); active.remove(ObjectIdentifier(urlSchemeTask)); lock.unlock()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        lock.lock(); active.remove(ObjectIdentifier(urlSchemeTask)); lock.unlock()
    }
}
#endif
