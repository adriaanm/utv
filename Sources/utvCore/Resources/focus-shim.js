// utv tvOS d-pad focus shim + custom player chrome.
//
// The tvOS focus engine doesn't walk the DOM, so the Siri Remote can't
// navigate inside a WKWebView on its own. This script keeps a "current
// focused element" pointer in the page, draws an outline ring around it,
// and exposes window._utvFocus.{move,activate,longPress,rescan} that
// UtvFocusHostView calls from pressesBegan:/pressesEnded:.
//
// Watch-page model: the <video> is the default focus, alone on screen —
// YouTube's chrome is hidden by maximize CSS in WebPlayerView.swift.
// Pressing down or long-pressing select summons a minimal bar (CC /
// Audio); pressing up hides it. CC tap toggles captions; Audio tap opens
// a track picker. Both buttons hide gracefully when their underlying
// data isn't available (no captions, single audio).
//
// API choices and which-method-when are documented in
// docs/tvos-yt-api-probe.md (the lab notebook). When YouTube's SPA
// breaks an assumption here, go back to the probe before guessing.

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
  var pickerInvoker = null;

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

  function isVideo(el) { return !!(el && el.tagName === 'VIDEO'); }
  function inOverlay(el) { return !!(el && el.closest && el.closest('#utv-overlay')); }
  function inPicker(el)  { return !!(el && el.closest && el.closest('#utv-picker')); }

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
      var score = primary + secondary * 3;
      if (score < bestScore) { bestScore = score; best = el; }
    }
    if (best) setFocus(best);
  }

  // ===== Custom overlay (CC / Audio) =====
  //
  // Quality is intentionally absent: tvOS WKWebView plays YouTube via
  // native AVPlayer-backed HLS, so getAvailableQualityLevels() only ever
  // returns ["medium","auto"] and there's nothing meaningful to switch
  // among. See 2026-04-26 / 42-7exf6HrM finding in the probe doc.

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
    var bAudio = mkBtn('utv-btn-audio', 'Audio');

    bCc.addEventListener('click',    function () { toggleCaptions(); refreshOverlay(); resetHideTimer(); });
    bAudio.addEventListener('click', function () { showAudioPicker(); });

    bar.appendChild(bCc);
    bar.appendChild(bAudio);
    document.body.appendChild(bar);
  }

  function showOverlay() {
    buildOverlay();
    var bar = document.getElementById('utv-overlay');
    bar.style.display = 'flex';
    refreshOverlay();
    setTimeout(function () {
      var first = document.getElementById('utv-btn-cc');
      if (first && visible(first)) { setFocus(first); return; }
      var any = bar.querySelector('button');
      if (any && visible(any)) setFocus(any);
    }, 50);
    resetHideTimer();
  }

  function hideOverlay() {
    var bar = document.getElementById('utv-overlay');
    if (bar) bar.style.display = 'none';
    if (overlayHideTimer) { clearTimeout(overlayHideTimer); overlayHideTimer = null; }
    closePicker();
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

    var aBtn = document.getElementById('utv-btn-audio');
    if (aBtn) {
      var tracks = [];
      try { tracks = (p.getAvailableAudioTracks && p.getAvailableAudioTracks()) || []; } catch (e) {}
      if (!tracks || tracks.length < 2) {
        aBtn.style.display = 'none';
      } else {
        aBtn.style.display = '';
        var atrack = null;
        try { atrack = p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
        var label = (atrack && (atrack.displayName || atrack.name)) || 'Audio';
        aBtn.textContent = label;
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

  function showAudioPicker() {
    var p = document.getElementById('movie_player');
    if (!p || !p.getAvailableAudioTracks) return;
    var list = [];
    try { list = p.getAvailableAudioTracks() || []; } catch (e) {}
    if (list.length < 2) return;
    var items = list.map(function (t) {
      var label = t.displayName || t.name || t.id || 'Unknown';
      if (t.audioIsDefault) label += ' (Original)';
      return { label: label, value: t };
    });
    showPicker(items, function (v) {
      try { p.setAudioTrack(v); } catch (e) {}
      refreshOverlay();
    });
  }

  function showPicker(items, onPick) {
    closePicker();
    pickerInvoker = current;
    if (overlayHideTimer) { clearTimeout(overlayHideTimer); overlayHideTimer = null; }

    var modal = document.createElement('div');
    modal.id = 'utv-picker';
    modal.style.cssText = [
      'position:fixed', 'left:50%', 'top:50%',
      'transform:translate(-50%,-50%)',
      'z-index:100000',
      'background:rgba(0,0,0,0.92)', 'color:white',
      'padding:24px', 'border-radius:18px',
      'min-width:520px', 'max-height:70vh', 'overflow:auto',
      'display:flex', 'flex-direction:column', 'gap:12px',
      'font-family:-apple-system,system-ui,sans-serif',
    ].join(';');

    items.forEach(function (item) {
      var b = document.createElement('button');
      b.tabIndex = 0;
      b.textContent = item.label;
      b.style.cssText = [
        'padding:18px 28px',
        'font-size:30px',
        'border-radius:10px',
        'background:rgba(255,255,255,0.1)',
        'color:white', 'border:none',
        'text-align:left', 'cursor:pointer',
      ].join(';');
      b.addEventListener('click', function () {
        try { onPick(item.value); } catch (e) {}
        closePicker();
      });
      modal.appendChild(b);
    });
    document.body.appendChild(modal);
    setTimeout(function () {
      var first = modal.querySelector('button');
      if (first) setFocus(first);
    }, 50);
  }

  function closePicker() {
    var m = document.getElementById('utv-picker');
    if (m) m.remove();
    var invoker = pickerInvoker;
    pickerInvoker = null;
    if (invoker && document.contains(invoker)) {
      setFocus(invoker);
    }
    var bar = document.getElementById('utv-overlay');
    if (bar && bar.style.display !== 'none') resetHideTimer();
  }

  // ===== Public API =====

  function move(dir) {
    if (isVideo(current)) {
      if (dir === 'down') { showOverlay(); return; }
      // up/left/right: nothing yet — left/right scrub is a follow-up.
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
      nearest(dir);
      resetHideTimer();
      return;
    }
    if (inPicker(current)) {
      if (dir === 'left' || dir === 'right') {
        closePicker();
        return;
      }
      nearest(dir);
      return;
    }
    nearest(dir);
  }

  function activate() {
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
    showOverlay: showOverlay,
    hideOverlay: hideOverlay,
    rescan: pickInitial,
  };
})();
