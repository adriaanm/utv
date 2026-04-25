#if os(tvOS)
import UIKit
import WebKit

// Hosts a WKWebView and translates Siri Remote d-pad presses into JS calls
// against the focus shim (Resources/focus-shim.js). The tvOS focus engine
// only walks UIKit views — it doesn't see DOM elements — so without this
// bridge a WKWebView is uninhabitable by anything but the touch surface,
// and even that doesn't reach most clickable elements on YouTube.
//
// Left/right are deferred until release so we can distinguish a tap from
// a hold: tap → _utvFocus.move (which seeks ±10 on the video, navigates
// otherwise); hold → repeating _utvFocus.holdTick (which scrubs ±5 every
// 150ms on the video, repeats nav otherwise). Select tap → _utvFocus.activate;
// select long-press (≥650ms) → _utvFocus.longPress (opens settings on the
// video). Up/down are tap-only and call _utvFocus.move directly.
//
// See docs/tvos-dpad-navigation.md for the full plan.
final class UtvFocusHostView: UIView {
    private(set) weak var webView: WKWebView?

    // When the native SwiftUI overlay is visible, give up focus to it so the
    // d-pad navigates buttons instead of seeking the video. Toggled from
    // WebPlayerView.updateUIView when controlsBridge.overlayVisible changes.
    var overlayActive: Bool = false {
        didSet {
            guard oldValue != overlayActive else { return }
            setNeedsFocusUpdate()
            updateFocusIfNeeded()
        }
    }

    override var canBecomeFocused: Bool { !overlayActive }
    override var preferredFocusEnvironments: [UIFocusEnvironment] {
        overlayActive ? [] : [self]
    }

    // Left/right press tracking
    private var horizontalDirection: String?
    private var horizontalHoldTimer: Timer?
    private var horizontalScrubTimer: Timer?
    private var horizontalDidScrub = false

    // Select press tracking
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
        if overlayActive {
            super.pressesBegan(presses, with: event)
            return
        }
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
        if overlayActive {
            super.pressesEnded(presses, with: event)
            return
        }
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
        if overlayActive {
            super.pressesCancelled(presses, with: event)
            return
        }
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
        // Guard against duplicate begin events (OS key-repeat or simultaneous
        // arrow presses) — we only track one direction at a time.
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
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.longPress()")
    }

    private func endSelect() {
        selectLongPressTimer?.invalidate()
        selectLongPressTimer = nil
        let longFired = selectLongFired
        selectLongFired = false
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
        // Drive the <video> element directly. YouTube also exposes the player
        // via #movie_player.{playVideo,pauseVideo}, but querying the raw
        // HTMLVideoElement works regardless of which embedded player surface
        // YouTube hands us (watch page, mobile fallback, embed iframe).
        webView?.evaluateJavaScript("""
            (function(){
              var v = document.querySelector('video');
              if (!v) return;
              if (v.paused) v.play(); else v.pause();
            })();
        """)
    }
}
#endif
