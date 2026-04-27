// utv tvOS d-pad focus shim + minimal player chrome.
//
// The tvOS focus engine doesn't walk the DOM, so the Siri Remote can't
// navigate inside a WKWebView on its own. This script keeps a "current
// focused element" pointer in the page, draws an outline ring around it,
// and exposes window._utvFocus.{move,activate,longPress,rescan} that
// UtvFocusHostView calls from pressesBegan:/pressesEnded:.
//
// Watch-page model: the <video> is the default focus, alone on screen —
// YouTube's chrome is hidden by maximize CSS in WebPlayerView.swift.
// Left/right tap = seek ±10s; left/right hold = scrub ±5s every 150ms.
// Pressing down or long-pressing select summons a CC toggle overlay;
// pressing up hides it. The button hides itself when the video has no
// caption tracks.
//
// Audio and Quality used to live here too. They were dropped after the
// 2026-04-27 capabilities probe confirmed tvOS WebKit has no MSE: every
// audio rendition past the default and any quality above 1080p require
// MSE+DASH, and YouTube falls back to single-track HLS-via-AVPlayer
// instead. See docs/tvos-yt-api-probe.md.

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
  var overlayHideTimer = null;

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

  function scan(scope) {
    var root = scope || document;
    var nodes = root.querySelectorAll(FOCUSABLE);
    var out = [];
    for (var i = 0; i < nodes.length; i++) {
      if (visible(nodes[i])) out.push(nodes[i]);
    }
    return out;
  }

  // Lightweight remote-debugging channel — posts to the WKScriptMessage
  // bridge so /just probe-grep can show focus/activate decisions while
  // we figure out picker behavior on hardware.
  function dlog(tag, msg) {
    try {
      var payload = '[' + tag + '] ' + msg;
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.utvProbe) {
        window.webkit.messageHandlers.utvProbe.postMessage(payload);
      } else {
        console.log(payload);
      }
    } catch (e) {}
  }

  function describe(el) {
    if (!el) return 'null';
    var tag = el.tagName || '?';
    var id = el.id ? '#' + el.id : '';
    var cls = (el.className && typeof el.className === 'string') ? '.' + el.className.split(/\s+/).slice(0, 2).join('.') : '';
    var text = '';
    try { text = (el.textContent || '').trim().slice(0, 30); } catch (e) {}
    return tag + id + cls + (text ? '[' + text + ']' : '');
  }

  function center(r) {
    return { x: (r.left + r.right) / 2, y: (r.top + r.bottom) / 2 };
  }

  function isVideo(el) { return !!(el && el.tagName === 'VIDEO'); }
  function inOverlay(el) { return !!(el && el.closest && el.closest('#utv-overlay')); }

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
    // Watch page: focus the <video> so the user is on the player from
    // arrival. Custom chrome is summoned via down / long-press.
    var v = document.querySelector('video');
    if (v && visible(v)) { setFocus(v); return; }
    var list = scan();
    if (list.length === 0) { current = null; return; }
    setFocus(list[0]);
  }

  function nearest(dir, scope) {
    if (!current || !document.contains(current)) { pickInitial(); return; }
    var list = scan(scope);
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
      var score = primary + secondary * 3;
      if (score < bestScore) { bestScore = score; best = el; }
    }
    if (best) setFocus(best);
  }

  // ===== Custom overlay (CC only) =====

  function buildOverlay() {
    if (document.getElementById('utv-overlay')) return;
    var bar = document.createElement('div');
    bar.id = 'utv-overlay';
    bar.style.cssText = [
      'position:fixed', 'left:0', 'right:0', 'bottom:0',
      'display:none', 'justify-content:center', 'gap:32px',
      'padding:60px 32px 80px',
      'z-index:99999',
      'background:linear-gradient(transparent, rgba(0,0,0,0.85))',
      'pointer-events:auto',
      'font-family:-apple-system,system-ui,sans-serif',
    ].join(';');

    function mkBtn(id, label) {
      var b = document.createElement('button');
      b.id = id;
      b.tabIndex = 0;
      b.textContent = label;
      b.style.cssText = [
        'padding:18px 36px',
        'font-size:34px',
        'font-weight:600',
        'border-radius:14px',
        'background:rgba(255,255,255,0.15)',
        'color:white',
        'border:none',
        'min-width:180px',
        'cursor:pointer',
      ].join(';');
      return b;
    }

    var bCc = mkBtn('utv-btn-cc', 'CC');
    bCc.addEventListener('click', function () { toggleCaptions(); refreshOverlay(); resetHideTimer(); });
    bar.appendChild(bCc);
    document.body.appendChild(bar);
  }

  function showOverlay() {
    buildOverlay();
    var bar = document.getElementById('utv-overlay');
    bar.style.display = 'flex';
    refreshOverlay();
    claimFocus(function () {
      var first = document.getElementById('utv-btn-cc');
      if (first && visible(first)) return first;
      var any = bar.querySelector('button');
      if (any && visible(any)) return any;
      return null;
    }, 'overlay');
    resetHideTimer();
  }

  // Synchronous focus + double-rAF retry. Required because picker/overlay
  // buttons are sometimes still laying out when the host's evaluateJavaScript
  // returns; a setTimeout(50) was unreliable on hardware. We also re-assert
  // focus once mutations settle to outlast YouTube's SPA scrubbing.
  function claimFocus(getTarget, tag) {
    var t1 = getTarget();
    if (t1) setFocus(t1);
    requestAnimationFrame(function () {
      requestAnimationFrame(function () {
        var t2 = getTarget();
        if (t2 && current !== t2) setFocus(t2);
        dlog('FocusClaim', tag + ' -> ' + describe(current));
      });
    });
  }

  function hideOverlay() {
    var bar = document.getElementById('utv-overlay');
    if (bar) bar.style.display = 'none';
    if (overlayHideTimer) { clearTimeout(overlayHideTimer); overlayHideTimer = null; }
  }

  function resetHideTimer() {
    if (overlayHideTimer) clearTimeout(overlayHideTimer);
    overlayHideTimer = setTimeout(function () {
      hideOverlay();
      var v = document.querySelector('video');
      if (v) setFocus(v);
    }, 4000);
  }

  function refreshOverlay() {
    var p = document.getElementById('movie_player');
    if (!p) return;

    var ccBtn = document.getElementById('utv-btn-cc');
    if (ccBtn) {
      var captionTracks = readCaptionTracks();
      if (captionTracks.length === 0) {
        ccBtn.style.display = 'none';
      } else {
        ccBtn.style.display = '';
        var ccOn = false;
        try { ccOn = !!(p.isSubtitlesOn && p.isSubtitlesOn()); } catch (e) {}
        ccBtn.textContent = ccOn ? 'CC · On' : 'CC';
        ccBtn.style.opacity = ccOn ? '1' : '0.7';
      }
    }

  }

  function readCaptionTracks() {
    // captionTracks live on ytInitialPlayerResponse — the player's own
    // getOption('captions','tracklist') is uncertain on tvOS, so go to
    // the source. See 2026-04-26 / 42-7exf6HrM finding.
    try {
      var r = window.ytInitialPlayerResponse;
      if (!r) return [];
      var c = r.captions && r.captions.playerCaptionsTracklistRenderer;
      if (!c || !c.captionTracks) return [];
      return c.captionTracks;
    } catch (e) { return []; }
  }

  function toggleCaptions() {
    var p = document.getElementById('movie_player');
    if (!p) return;
    try {
      if (p.toggleSubtitles) { p.toggleSubtitles(); return; }
    } catch (e) {}
    // Fallback: click YouTube's CC button if the API is uncooperative.
    var btn = document.querySelector('.ytp-subtitles-button');
    if (btn) btn.click();
  }

  function seekBy(seconds) {
    // Route through #movie_player.seekTo so seeks queue past pre-rolls
    // (touching <video>.currentTime would scrub the ad). See finding
    // 42-7exf6HrM in the probe doc.
    var p = document.getElementById('movie_player');
    var v = document.querySelector('video');
    try {
      if (p && p.getCurrentTime && p.seekTo) {
        var t = p.getCurrentTime();
        p.seekTo(t + seconds, true);
        return;
      }
    } catch (e) {}
    if (!v) return;
    try { v.currentTime = Math.max(0, Math.min(v.duration || Infinity, v.currentTime + seconds)); } catch (e) {}
  }

  // ===== Public API =====

  function move(dir) {
    dlog('Move', dir + ' from ' + describe(current));
    if (isVideo(current)) {
      if (dir === 'down')  { showOverlay(); return; }
      if (dir === 'left')  { seekBy(-10); return; }
      if (dir === 'right') { seekBy( 10); return; }
      return;
    }
    if (inOverlay(current)) {
      if (dir === 'up') {
        hideOverlay();
        var v = document.querySelector('video');
        if (v) setFocus(v);
        return;
      }
      if (dir === 'down') return;
      nearest(dir, document.getElementById('utv-overlay'));
      resetHideTimer();
      return;
    }
    nearest(dir);
  }

  // Called repeatedly by the host while the user holds left or right.
  function holdTick(dir) {
    if (isVideo(current)) {
      seekBy(dir === 'right' ? 5 : -5);
      return;
    }
    if (inOverlay(current)) {
      nearest(dir, document.getElementById('utv-overlay'));
      resetHideTimer();
      return;
    }
    nearest(dir);
  }

  function activate() {
    dlog('Activate', describe(current));
    if (!current) return;
    if (isVideo(current)) {
      if (current.paused) { try { current.play();  } catch (e) {} }
      else                { try { current.pause(); } catch (e) {} }
      return;
    }
    if (inOverlay(current)) resetHideTimer();
    try { current.click(); } catch (e) {}
    var ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true });
    current.dispatchEvent(ev);
  }

  function longPress() {
    dlog('LongPress', describe(current));
    if (isVideo(current)) {
      showOverlay();
      return;
    }
    activate();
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

  document.addEventListener('yt-navigate-finish', function () {
    setTimeout(pickInitial, 600);
  });

  window._utvFocus = {
    move: move,
    activate: activate,
    longPress: longPress,
    holdTick: holdTick,
    seekBy: seekBy,
    showOverlay: showOverlay,
    hideOverlay: hideOverlay,
    rescan: pickInitial,
  };
})();
