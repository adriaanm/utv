#if os(tvOS)
import UIKit
import WebKit

// Hosts a WKWebView and translates Siri Remote d-pad presses into JS calls
// against the focus shim (Resources/focus-shim.js). The tvOS focus engine
// only walks UIKit views — it doesn't see DOM elements — so without this
// bridge a WKWebView is uninhabitable by anything but the touch surface,
// and even that doesn't reach most clickable elements on YouTube.
//
// Arrow keys → window._utvFocus.move(dir). Select tap → activate(); select
// long-press (≥650ms) → longPress(), which on the video summons the custom
// chrome overlay (CC / Audio). Menu / playPause / touchpad gestures bubble
// up to UIKit so SwiftUI's parent navigation behaves normally.
//
// See docs/tvos-dpad-navigation.md and docs/tvos-yt-api-probe.md.
final class UtvFocusHostView: UIView {
    private(set) weak var webView: WKWebView?

    override var canBecomeFocused: Bool { true }
    override var preferredFocusEnvironments: [UIFocusEnvironment] { [self] }

    private var selectLongPressTimer: Timer?
    private var selectLongFired = false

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
            case .leftArrow:  forward(direction: "left")
            case .rightArrow: forward(direction: "right")
            case .select:     startSelect()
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
            case .select: endSelect()
            default:      unhandled.insert(press)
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
            case .select: cancelSelect()
            default:      unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesCancelled(unhandled, with: event)
        }
    }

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

    private func forward(direction: String) {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.move('\(direction)')")
    }

    private func activate() {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.activate()")
    }
}
#endif
