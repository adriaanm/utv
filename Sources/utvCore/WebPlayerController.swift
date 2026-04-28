#if os(tvOS)
import Foundation
import WebKit

// SwiftUI-side handle on the WKWebView player. Hand one of these to
// WebPlayerView via the controller: parameter; the view binds its
// internal WKWebView into webView once created. Methods evaluate JS
// against #movie_player so seeks queue past pre-roll ads.
//
// All methods are no-ops if the WebView hasn't been created yet
// (early-frame SwiftUI calls before makeUIView).
@MainActor
final class WebPlayerController: ObservableObject {
    weak var webView: WKWebView?

    func play() {
        eval("""
            (function(){
              var v = document.querySelector('video');
              if (!v) return;
              if (v.paused || v.ended) {
                var p = v.play();
                if (p && p.catch) p.catch(function(){
                  var mp = document.getElementById('movie_player');
                  if (mp && mp.playVideo) mp.playVideo();
                });
              }
            })();
        """)
    }

    func pause() {
        eval("document.querySelector('video')?.pause()")
    }

    func seekBy(_ delta: Double) {
        NSLog("[Player] seekBy %.1f", delta)
        eval("""
            (function(){
              var mp = document.getElementById('movie_player');
              if (mp && typeof mp.seekBy === 'function') { mp.seekBy(\(delta)); return; }
              if (mp && typeof mp.getCurrentTime === 'function' && typeof mp.seekTo === 'function') {
                mp.seekTo(mp.getCurrentTime() + (\(delta)), true); return;
              }
              var v = document.querySelector('video');
              if (v) v.currentTime = (v.currentTime || 0) + (\(delta));
            })();
        """)
    }

    func seekTo(_ time: Double) {
        eval("""
            (function(){
              var mp = document.getElementById('movie_player');
              if (mp && typeof mp.seekTo === 'function') { mp.seekTo(\(time), true); return; }
              var v = document.querySelector('video');
              if (v) v.currentTime = \(time);
            })();
        """)
    }

    // Reads the current ad state from the YT player API. Returns
    // (isAd, remainingSeconds). Both fields are zero/false if the
    // player isn't ready or no ad is playing.
    func adState() async -> (isAd: Bool, remaining: Double) {
        let js = """
            (function(){
              var mp = document.getElementById('movie_player');
              var ad = false, rem = 0;
              try { if (mp && typeof mp.getAdState === 'function') ad = mp.getAdState() === 1; } catch(_) {}
              if (!ad) {
                try { ad = mp && mp.classList && mp.classList.contains('ad-showing'); } catch(_) {}
              }
              try { if (mp && typeof mp.getAdDurationRemaining === 'function') rem = mp.getAdDurationRemaining(); } catch(_) {}
              return { isAd: !!ad, remaining: +rem || 0 };
            })();
        """
        return await withCheckedContinuation { cont in
            guard let webView else {
                NSLog("[Player] adState webView=nil")
                cont.resume(returning: (false, 0))
                return
            }
            webView.evaluateJavaScript(js) { result, error in
                if let error {
                    NSLog("[Player] adState eval error: %@", String(describing: error))
                }
                let dict = result as? [String: Any]
                // JS booleans come back as NSNumber; `as? Bool` returns nil for
                // 0/1, silently masking ad detection. Go through NSNumber.
                let isAd = (dict?["isAd"] as? NSNumber)?.boolValue ?? false
                let rem = (dict?["remaining"] as? NSNumber)?.doubleValue ?? 0
                NSLog("[Player] adState isAd=%@ rem=%.1f raw=%@",
                      isAd ? "true" : "false", rem,
                      dict.map { String(describing: $0) } ?? "nil")
                cont.resume(returning: (isAd, rem))
            }
        }
    }

    private func eval(_ js: String) {
        webView?.evaluateJavaScript(js)
    }
}
#endif
