#if os(tvOS)
import UIKit
import WebKit
import AVKit
import AVFoundation

// Hosts a WKWebView and translates Siri Remote d-pad presses into JS calls
// against the focus shim (Resources/focus-shim.js). The tvOS focus engine
// only walks UIKit views — it doesn't see DOM elements — so without this
// bridge a WKWebView is uninhabitable by anything but the touch surface,
// and even that doesn't reach most clickable elements on YouTube.
//
// Phase 1: arrow keys → window._utvFocus.move(...), select → activate().
// Menu / playPause / touchpad gestures are left to bubble up to UIKit so
// SwiftUI's parent navigation behaves normally. See
// docs/tvos-dpad-navigation.md for the full plan.
//
// Phase 3c: Also hosts the MSE bridge - presents AVPlayerViewController
// when the MSELivePlayer is ready with captured segments.
final class UtvFocusHostView: UIView {
    private(set) weak var webView: WKWebView?
    private var playerVC: AVPlayerViewController?

    // MARK: - Init

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupPlayerObserver()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - WebView attachment

    override var canBecomeFocused: Bool { true }
    override var preferredFocusEnvironments: [UIFocusEnvironment] { [self] }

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

    // MARK: - Player presentation

    private func setupPlayerObserver() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerReady(_:)),
            name: NSNotification.Name("MSELivePlayerReady"),
            object: nil
        )
    }

    @objc private func playerReady(_ notification: Notification) {
        guard let msId = notification.userInfo?["msId"] as? Int,
              let player = notification.object as? AVPlayer else {
            NSLog("[UtvFocusHostView] playerReady: missing player or msId")
            return
        }
        presentPlayer(player, msId: msId)
    }

    private func presentPlayer(_ player: AVPlayer, msId: Int) {
        // Hide the WebView during MSE playback - it drives the player but doesn't render
        webView?.isHidden = true

        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = true
        vc.allowsPictureInPicturePlayback = false

        playerVC = vc
        NSLog("[MSELive] ms\(msId) presenting AVPlayerViewController")

        // Walk the responder chain to find our own view controller — reliable
        // regardless of how SwiftUI wraps the hierarchy.
        guard let hostVC = nearestViewController() else {
            NSLog("[MSELive] ms\(msId) could not find presenting view controller")
            return
        }
        hostVC.present(vc, animated: true) {
            player.play()
        }
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }

    func tearDownPlayer() {
        playerVC?.dismiss(animated: false)
        playerVC = nil
        webView?.isHidden = false
    }

    // MARK: - D-pad handling

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            switch press.type {
            case .upArrow:    forward(direction: "up")
            case .downArrow:  forward(direction: "down")
            case .leftArrow:  forward(direction: "left")
            case .rightArrow: forward(direction: "right")
            case .select:     activate()
            default:          unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    private func forward(direction: String) {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.move('\(direction)')")
    }

    private func activate() {
        webView?.evaluateJavaScript("window._utvFocus && window._utvFocus.activate()")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}
#endif
