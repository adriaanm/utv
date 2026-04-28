#if os(tvOS)
import UIKit
import WebKit

// Hosts a WKWebView and translates Siri Remote d-pad presses into JS calls
// against the focus shim (Resources/focus-shim.js). The tvOS focus engine
// only walks UIKit views — it doesn't see DOM elements — so without this
// bridge a WKWebView is uninhabitable by anything but the touch surface,
// and even that doesn't reach most clickable elements on YouTube.
//
// Up/down → window._utvFocus.move(dir). Left/right are deferred until
// release so we can distinguish a tap (seek ±10 on video, navigate
// otherwise) from a hold (scrub at ±5 every 150ms). Select tap →
// activate(); select long-press (≥650ms) → longPress() (summons the
// custom CC/Audio/Quality overlay on the video). Play/Pause toggles the
// <video> directly.
//
// See docs/tvos-dpad-navigation.md and docs/tvos-yt-api-probe.md.
final class UtvFocusHostView: UIView {
    private(set) weak var webView: WKWebView?

    // When set, long-press select fires this callback instead of the
    // JS-side _utvFocus.longPress() handler. Used to summon the native
    // SwiftUI overlay sitting above the WebView.
    var onLongPress: (() -> Void)?

    override var canBecomeFocused: Bool { true }
    override var preferredFocusEnvironments: [UIFocusEnvironment] { [self] }

    override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
        let nextName = context.nextFocusedItem.map { String(describing: type(of: $0)) } ?? "nil"
        let prevName = context.previouslyFocusedItem.map { String(describing: type(of: $0)) } ?? "nil"
        let selfHas = (context.nextFocusedItem as? UIView) === self
        NSLog("[Focus] didUpdate self=%@ prev=%@ next=%@", selfHas ? "yes" : "no", prevName, nextName)
    }

    private var horizontalDirection: String?
    private var horizontalHoldTimer: Timer?
    private var horizontalScrubTimer: Timer?
    private var horizontalDidScrub = false

    private var selectLongPressTimer: Timer?
    private var selectLongFired = false

    private static let holdThreshold: TimeInterval = 0.35
    private static let scrubInterval: TimeInterval = 0.15
    private static let longPressThreshold: TimeInterval = 0.65

    func attach(_ webView: WKWebView) {
        self.webView = webView
        webView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: topAnchor),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            switch press.type {
            case .upArrow:    forward(direction: "up")
            case .downArrow:  forward(direction: "down")
            case .leftArrow:  startHorizontal("left")
            case .rightArrow: startHorizontal("right")
            case .select:     startSelect()
            case .playPause:  togglePlayPause()
            default:          unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            switch press.type {
            case .leftArrow, .rightArrow: endHorizontal()
            case .select:                 endSelect()
            default:                      unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesEnded(unhandled, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            switch press.type {
            case .leftArrow, .rightArrow: cancelHorizontal()
            case .select:                 cancelSelect()
            default:                      unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesCancelled(unhandled, with: event)
        }
    }

    // MARK: - Horizontal (left/right) tap-vs-hold

    private func startHorizontal(_ direction: String) {
        if horizontalDirection != nil { return }
        horizontalDirection = direction
        horizontalDidScrub = false
        horizontalHoldTimer?.invalidate()
        horizontalHoldTimer = Timer.scheduledTimer(withTimeInterval: Self.holdThreshold, repeats: false) { [weak self] _ in
            self?.beginScrub()
        }
    }

    private func beginScrub() {
        guard let direction = horizontalDirection else { return }
        horizontalDidScrub = true
        scrubTick(direction: direction)
        horizontalScrubTimer?.invalidate()
        horizontalScrubTimer = Timer.scheduledTimer(withTimeInterval: Self.scrubInterval, repeats: true) { [weak self] _ in
            guard let self = self, let dir = self.horizontalDirection else { return }
            self.scrubTick(direction: dir)
        }
    }

    private func scrubTick(direction: String) {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.holdTick('\(direction)')")
    }

    private func endHorizontal() {
        horizontalHoldTimer?.invalidate()
        horizontalScrubTimer?.invalidate()
        horizontalHoldTimer = nil
        horizontalScrubTimer = nil
        let didScrub = horizontalDidScrub
        let direction = horizontalDirection
        horizontalDirection = nil
        horizontalDidScrub = false
        if !didScrub, let direction {
            forward(direction: direction)
        }
    }

    private func cancelHorizontal() {
        horizontalHoldTimer?.invalidate()
        horizontalScrubTimer?.invalidate()
        horizontalHoldTimer = nil
        horizontalScrubTimer = nil
        horizontalDirection = nil
        horizontalDidScrub = false
    }

    // MARK: - Select tap-vs-long-press

    private func startSelect() {
        if selectLongPressTimer != nil { return }
        selectLongFired = false
        selectLongPressTimer = Timer.scheduledTimer(withTimeInterval: Self.longPressThreshold, repeats: false) { [weak self] _ in
            self?.fireLongPress()
        }
    }

    private func fireLongPress() {
        selectLongFired = true
        NSLog("[Focus] longPress callback=%@", onLongPress == nil ? "nil" : "set")
        if let onLongPress {
            onLongPress()
        } else {
            webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.longPress()")
        }
    }

    private func endSelect() {
        selectLongPressTimer?.invalidate()
        selectLongPressTimer = nil
        let longFired = selectLongFired
        selectLongFired = false
        NSLog("[Focus] select long=%@", longFired ? "true" : "false")
        if !longFired { activate() }
    }

    private func cancelSelect() {
        selectLongPressTimer?.invalidate()
        selectLongPressTimer = nil
        selectLongFired = false
    }

    // MARK: - JS bridge primitives

    private func forward(direction: String) {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.move('\(direction)')")
    }

    private func activate() {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.activate()")
    }

    private func togglePlayPause() {
        // Drive the <video> element directly so play/pause works whether or
        // not the YT player API is responsive. Falls back to #movie_player
        // if the raw element rejects play() (some embed surfaces).
        webView?.evaluateJavaScript("""
            (function(){
              var v = document.querySelector('video');
              if (!v) return;
              if (v.paused || v.ended) {
                var p = v.play();
                if (p && p.catch) p.catch(function(){
                  var mp = document.getElementById('movie_player');
                  if (mp && mp.playVideo) mp.playVideo();
                });
              } else {
                v.pause();
              }
            })();
        """)
    }
}
#endif
