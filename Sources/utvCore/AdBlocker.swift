import WebKit
import UtvWebKitTV

// On tvOS WebKit isn't link-time linked, so any static Swift class ref
// (e.g. `WKUserScript(...)` or `WKContentWorld.page`) makes dyld kill the
// process at launch. Construct via the UtvWebKitTV bridge instead, which
// resolves the class at runtime through NSClassFromString.
@inline(__always)
func makePageUserScript(
    source: String,
    injectionTime: WKUserScriptInjectionTime,
    forMainFrameOnly: Bool
) -> WKUserScript? {
    #if os(tvOS)
    return UtvWebKitMakeUserScript(source, injectionTime.rawValue, forMainFrameOnly)
    #else
    return WKUserScript(source: source, injectionTime: injectionTime, forMainFrameOnly: forMainFrameOnly, in: .page)
    #endif
}

#if os(macOS)
@inline(__always)
func makeIsolatedUserScript(
    source: String,
    injectionTime: WKUserScriptInjectionTime,
    forMainFrameOnly: Bool,
    worldName: String
) -> WKUserScript {
    WKUserScript(source: source, injectionTime: injectionTime, forMainFrameOnly: forMainFrameOnly,
                 in: .world(name: worldName))
}
#endif

// Resolve a packaged JS/JSON resource regardless of how the binary is launched:
// inside an .app bundle (Contents/Resources/, flat-copied by scripts/bundle-app.sh)
// vs. SwiftPM's `swift run` flow (Bundle.module). Bundle.module can't be used
// inside a real .app — the auto-generated accessor expects the bundle next to
// the executable, but codesign rejects unsealed content at the .app root.
@inline(__always)
func utvResource(_ name: String, withExtension ext: String) -> URL? {
    Bundle.main.url(forResource: name, withExtension: ext)
        ?? Bundle.module.url(forResource: name, withExtension: ext)
}

private let resourceBundle: Bundle = {
    if Bundle.main.url(forResource: "content-rules", withExtension: "json") != nil {
        return Bundle.main
    }
    return Bundle.module
}()

struct AdBlocker {
    /// Configure a WKWebViewConfiguration with content blocking rules and scriptlet injection.
    static func configure(_ config: WKWebViewConfiguration) {
        let userContentController = config.userContentController

        // 1. Compile WebKit content blocker rules
        compileContentRules(for: userContentController)

        // 2. Inject CSS hiding rules
        injectCSSHiding(into: userContentController)

        // 3. Inject uBO scriptlet bundle (the heavy lifter)
        injectScriptlets(into: userContentController)
    }

    // MARK: - Content Blocker Rules

    private static func compileContentRules(for controller: WKUserContentController) {
        guard let url = resourceBundle.url(forResource: "content-rules", withExtension: "json"),
              let jsonString = try? String(contentsOf: url, encoding: .utf8) else {
            NSLog("[AdBlocker] content-rules.json not found")
            return
        }

        #if os(tvOS)
        // tvOS: route through the UtvWebKitTV bridge so we don't embed a class ref to
        // WKContentRuleListStore (dyld eagerly binds those before UtvWebKitBootstrap
        // runs — see docs/tvos-port.md). The runtime class itself is shipped in
        // /System/Library/Frameworks/WebKit.framework on tvOS, just not exposed in
        // the public SDK headers; resolving via NSClassFromString works.
        UtvWebKitCompileContentRuleList(controller, "utv-rules", jsonString) { error in
            if let error = error {
                let ns = error as NSError
                NSLog("[AdBlocker] tvOS content rules unavailable: %@ (domain=%@ code=%ld userInfo=%@)",
                      error.localizedDescription, ns.domain, ns.code, String(describing: ns.userInfo))
            } else {
                NSLog("[AdBlocker] Content rules compiled and loaded (tvOS bridge)")
            }
        }
        #else
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "utv-rules",
            encodedContentRuleList: jsonString
        ) { ruleList, error in
            if let error = error {
                NSLog("[AdBlocker] Failed to compile content rules: \(error)")
                return
            }
            if let ruleList = ruleList {
                controller.add(ruleList)
                NSLog("[AdBlocker] Content rules compiled and loaded")
            }
        }
        #endif
    }

    // MARK: - CSS Hiding

    private static func injectCSSHiding(into controller: WKUserContentController) {
        let css = """
        #player-ads,
        ytd-display-ad-renderer,
        ytd-promoted-sparkles-web-renderer,
        ytd-promoted-video-renderer,
        ytd-ad-slot-renderer,
        ytd-in-feed-ad-layout-renderer,
        ytd-banner-promo-renderer,
        .ytp-ad-module,
        .ytp-ad-overlay-container,
        .ytp-ad-text-overlay,
        .ytp-ad-skip-button-container,
        .ytp-ad-player-overlay,
        #masthead-ad,
        #merch-shelf,
        #related ytd-promoted-video-renderer,
        tp-yt-paper-dialog:has(#sponsor-button),
        .ytd-mealbar-promo-renderer {
            display: none !important;
        }
        """

        let js = """
        (function() {
            const style = document.createElement('style');
            style.textContent = \(css.javaScriptStringLiteral());
            (document.head || document.documentElement).appendChild(style);
        })();
        """

        if let script = makePageUserScript(
            source: js,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ) {
            controller.addUserScript(script)
        } else {
            NSLog("[AdBlocker] WKUserScript unavailable — CSS hide skipped")
        }
    }

    // MARK: - Scriptlet Injection

    private static func injectScriptlets(into controller: WKUserContentController) {
        guard let url = resourceBundle.url(forResource: "ubo-scriptlets", withExtension: "js"),
              let bundle = try? String(contentsOf: url, encoding: .utf8) else {
            NSLog("[AdBlocker] ubo-scriptlets.js not found — run 'just sync' first")
            return
        }

        // The uBO scriptlet bundle is a self-contained IIFE that reads document.location
        // to determine which scriptlets to run. On youtube.com it will automatically
        // activate json-prune, prevent-fetch, prevent-xhr etc. to strip ad payloads.
        // CRITICAL: Must inject into .page world so scriptlets can intercept the page's
        // fetch/XHR/JSON.parse — the default .defaultClient world is isolated.
        if let script = makePageUserScript(
            source: bundle,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ) {
            controller.addUserScript(script)
            NSLog("[AdBlocker] Scriptlet bundle injected (\(bundle.count) bytes)")
        } else {
            NSLog("[AdBlocker] WKUserScript unavailable — scriptlet bundle skipped")
        }
    }
}

// MARK: - String Helper

private extension String {
    /// Escape a string for use as a JavaScript string literal (with backtick template).
    func javaScriptStringLiteral() -> String {
        let escaped = self
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "$", with: "\\$")
        return "`\(escaped)`"
    }
}
