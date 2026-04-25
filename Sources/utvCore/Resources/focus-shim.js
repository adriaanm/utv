// utv tvOS d-pad focus shim.
//
// The tvOS focus engine doesn't walk the DOM, so the Siri Remote can't
// navigate inside a WKWebView on its own. This script keeps a "current
// focused element" pointer in the page, draws an outline ring around it,
// and exposes window._utvFocus.{move,activate,seekBy,holdTick,longPress}
// that the native host view (UtvFocusHostView) calls from
// pressesBegan:/pressesEnded:.
//
// Watch-page model: the <video> element is the default focus. Left/right
// seek; up/down move out to the player chrome row (CC, settings, mute,
// fullscreen, etc.). Tap select toggles play/pause; long-press select
// opens the YouTube settings menu. See docs/tvos-dpad-navigation.md.

(function () {
  if (window._utvFocus) return;

  var FOCUSABLE = [
    'a[href]',
    'button:not([disabled])',
    '[role="button"]:not([aria-disabled="true"])',
    '[tabindex]:not([tabindex="-1"])',
    'input:not([disabled])',
    'select:not([disabled])',
    'video',
  ].join(', ');

  var current = null;
  var rescanTimer = null;
  var chromeKeepaliveTimer = null;

  function visible(el) {
    if (el.disabled) return false;
    var r = el.getBoundingClientRect();
    if (r.width < 4 || r.height < 4) return false;
    var s = getComputedStyle(el);
    if (s.visibility === 'hidden' || s.display === 'none' || s.pointerEvents === 'none') return false;
    if (parseFloat(s.opacity || '1') < 0.05) return false;
    if (r.bottom < -200 || r.top > innerHeight + 200) return false;
    if (r.right < -200 || r.left > innerWidth + 200) return false;
    return true;
  }

  function scan() {
    var nodes = document.querySelectorAll(FOCUSABLE);
    var out = [];
    for (var i = 0; i < nodes.length; i++) {
      if (visible(nodes[i])) out.push(nodes[i]);
    }
    return out;
  }

  function center(r) {
    return { x: (r.left + r.right) / 2, y: (r.top + r.bottom) / 2 };
  }

  function isVideo(el) {
    return !!(el && el.tagName === 'VIDEO');
  }

  function setFocus(el) {
    if (current === el) return;
    if (current) current.classList.remove('utv-focused');
    current = el;
    if (el) {
      el.classList.add('utv-focused');
      el.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'smooth' });
      try { el.focus({ preventScroll: true }); } catch (e) {}
    }
  }

  function pickInitial() {
    // Watch page: focus the <video> so left/right seek immediately.
    var v = document.querySelector('video');
    if (v && visible(v)) { setFocus(v); return; }
    var list = scan();
    if (list.length === 0) { current = null; return; }
    setFocus(list[0]);
  }

  // YouTube only paints .ytp-chrome-bottom on mouse activity. Synthesize a
  // mousemove on the player so the bottom button row becomes focusable when
  // the user presses up from the video. Keep firing every 2s while focus
  // sits on a chrome button so it doesn't fade out under us.
  function pokeChrome() {
    var player = document.getElementById('movie_player');
    if (!player) return;
    try {
      var r = player.getBoundingClientRect();
      var ev = new MouseEvent('mousemove', {
        bubbles: true, cancelable: true,
        clientX: r.left + r.width / 2,
        clientY: r.bottom - 30,
      });
      player.dispatchEvent(ev);
    } catch (e) {}
  }

  function startChromeKeepalive() {
    if (chromeKeepaliveTimer) return;
    chromeKeepaliveTimer = setInterval(function () {
      if (!current || !current.closest || !current.closest('#movie_player')) {
        clearInterval(chromeKeepaliveTimer);
        chromeKeepaliveTimer = null;
        return;
      }
      if (!isVideo(current)) pokeChrome();
    }, 2000);
  }

  function nearest(dir) {
    if (!current || !document.contains(current)) { pickInitial(); return; }
    var list = scan();
    var fromR = current.getBoundingClientRect();
    var from = center(fromR);

    var best = null;
    var bestScore = Infinity;

    for (var i = 0; i < list.length; i++) {
      var el = list[i];
      if (el === current) continue;
      var r = el.getBoundingClientRect();
      var c = center(r);
      var dx = c.x - from.x;
      var dy = c.y - from.y;

      var inDir = false, primary = 0, secondary = 0;
      switch (dir) {
        case 'up':    inDir = dy < -2; primary = -dy; secondary = Math.abs(dx); break;
        case 'down':  inDir = dy >  2; primary =  dy; secondary = Math.abs(dx); break;
        case 'left':  inDir = dx < -2; primary = -dx; secondary = Math.abs(dy); break;
        case 'right': inDir = dx >  2; primary =  dx; secondary = Math.abs(dy); break;
      }
      if (!inDir) continue;
      // Penalize off-axis distance heavily so we hop to the next item in the
      // travel direction rather than diagonally jumping to a closer-overall
      // element on a different row/column.
      var score = primary + secondary * 3;
      if (score < bestScore) { bestScore = score; best = el; }
    }
    if (best) setFocus(best);
  }

  function seekBy(seconds) {
    var v = document.querySelector('video');
    if (!v || !isFinite(v.duration) || v.duration <= 0) return;
    v.currentTime = Math.max(0, Math.min(v.duration, v.currentTime + seconds));
  }

  function move(dir) {
    if (isVideo(current)) {
      if (dir === 'left')  { seekBy(-10); return; }
      if (dir === 'right') { seekBy( 10); return; }
      // up/down: surface the chrome row and hand off to nearest().
      pokeChrome();
      // The chrome buttons need a frame to mount before they're focusable.
      setTimeout(function () { nearest(dir); startChromeKeepalive(); }, 80);
      return;
    }
    nearest(dir);
  }

  // Called repeatedly by the host while the user holds left or right.
  function holdTick(dir) {
    if (isVideo(current)) {
      seekBy(dir === 'right' ? 5 : -5);
    } else {
      nearest(dir);
    }
  }

  function activate() {
    if (!current) return;
    if (isVideo(current)) {
      if (current.paused) { try { current.play(); } catch (e) {} }
      else                { try { current.pause(); } catch (e) {} }
      return;
    }
    // Synthetic click + keydown(Enter) covers most listeners. Some sites bind
    // to mousedown/mouseup separately — escalate later if YouTube needs it.
    try { current.click(); } catch (e) {}
    var ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true });
    current.dispatchEvent(ev);
  }

  function openSettings() {
    pokeChrome();
    setTimeout(function () {
      var btn = document.querySelector('.ytp-settings-button');
      if (btn) {
        btn.click();
        // The settings panel itself is focusable once mounted; let the user
        // navigate it with the d-pad. nearest() will pick it up on next move.
      }
    }, 80);
  }

  function longPress() {
    if (isVideo(current) || (current && current.closest && current.closest('#movie_player'))) {
      openSettings();
    } else {
      activate();
    }
  }

  // Audio-track preference: switch to the original (non-dubbed) track when
  // YouTube offers multiple. The player exposes getAvailableAudioTracks /
  // setAudioTrack; the original is marked audioIsDefault, falling back to
  // a displayName containing "original".
  function preferOriginalAudio() {
    var p = document.getElementById('movie_player');
    if (!p || !p.getAvailableAudioTracks || !p.setAudioTrack) return;
    var tracks;
    try { tracks = p.getAvailableAudioTracks(); } catch (e) { return; }
    if (!tracks || tracks.length < 2) return;

    var cur = null;
    try { cur = p.getAudioTrack(); } catch (e) {}
    if (cur && cur.audioIsDefault) return;

    var orig = null;
    for (var i = 0; i < tracks.length; i++) {
      if (tracks[i] && tracks[i].audioIsDefault) { orig = tracks[i]; break; }
    }
    if (!orig) {
      for (var j = 0; j < tracks.length; j++) {
        var t = tracks[j];
        var name = ((t && (t.displayName || t.name)) || '').toString().toLowerCase();
        if (name.indexOf('original') !== -1) { orig = t; break; }
      }
    }
    if (orig) {
      try { p.setAudioTrack(orig); } catch (e) {}
    }
  }

  function injectStyle() {
    if (document.getElementById('utv-focus-style')) return;
    var s = document.createElement('style');
    s.id = 'utv-focus-style';
    s.textContent =
      '.utv-focused { outline: 4px solid #ff5500 !important;' +
      ' outline-offset: 2px !important;' +
      ' box-shadow: 0 0 16px 4px rgba(255,85,0,0.55) !important;' +
      ' transition: outline 80ms ease, box-shadow 80ms ease !important; }';
    (document.head || document.documentElement).appendChild(s);
  }

  function bootstrap() {
    injectStyle();
    setTimeout(pickInitial, 600);
    // Audio tracks aren't available until the player initializes; poll for a
    // while, then back off. Re-armed on yt-navigate-finish.
    var audioAttempts = 0;
    var audioTimer = setInterval(function () {
      preferOriginalAudio();
      if (++audioAttempts > 40) clearInterval(audioTimer);
    }, 500);
    document.addEventListener('yt-navigate-finish', function () {
      audioAttempts = 0;
      if (!audioTimer) {
        audioTimer = setInterval(function () {
          preferOriginalAudio();
          if (++audioAttempts > 40) { clearInterval(audioTimer); audioTimer = null; }
        }, 500);
      }
      setTimeout(pickInitial, 600);
    });
  }
  if (document.readyState === 'complete' || document.readyState === 'interactive') {
    bootstrap();
  } else {
    document.addEventListener('DOMContentLoaded', bootstrap);
  }

  var observer = new MutationObserver(function () {
    if (rescanTimer) clearTimeout(rescanTimer);
    rescanTimer = setTimeout(function () {
      if (current && !document.contains(current)) {
        current = null;
        pickInitial();
      }
    }, 250);
  });
  observer.observe(document.documentElement, { childList: true, subtree: true });

  window._utvFocus = {
    move: move,
    activate: activate,
    seekBy: seekBy,
    holdTick: holdTick,
    longPress: longPress,
    openSettings: openSettings,
    preferOriginalAudio: preferOriginalAudio,
    rescan: pickInitial,
  };
})();
