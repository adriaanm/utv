// utv tvOS d-pad focus shim + custom player chrome.
//
// The tvOS focus engine doesn't walk the DOM, so the Siri Remote can't
// navigate inside a WKWebView on its own. This script keeps a "current
// focused element" pointer in the page, draws an outline ring around it,
// and exposes window._utvFocus.{move,activate,seekBy,holdTick,longPress}
// that UtvFocusHostView calls from pressesBegan:/pressesEnded:.
//
// Watch-page model: the <video> is the default focus, alone on screen —
// YouTube's chrome is fully hidden by maximize CSS (WebPlayerView.swift).
// Left/right seek; press down to summon our own minimal bar (CC / Quality
// / Audio); press up to hide it. CC long-press opens a language picker;
// Audio tap opens a track picker; Quality tap toggles between the two
// highest available levels. Auto-hide after ~4s of no interaction.
//
// See docs/tvos-dpad-navigation.md.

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

  // ===== Custom overlay (CC / Quality / Audio) =====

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
    var bQuality = mkBtn('utv-btn-quality', 'Quality');
    var bAudio = mkBtn('utv-btn-audio', 'Audio');

    bCc.addEventListener('click',     function () { toggleCaptions(); refreshOverlay(); resetHideTimer(); });
    bQuality.addEventListener('click', function () { toggleQuality();  refreshOverlay(); resetHideTimer(); });
    bAudio.addEventListener('click',   function () { showAudioPicker(); });

    bar.appendChild(bCc);
    bar.appendChild(bQuality);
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
      // Fall back to whichever overlay button is visible.
      var any = bar.querySelector('button:not([style*="display: none"])');
      if (any) setFocus(any);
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
      var ccOn = false, ccLabel = 'CC';
      try {
        var t = p.getOption && p.getOption('captions', 'track');
        ccOn = !!(t && Object.keys(t).length > 0);
        if (ccOn && t.displayName) ccLabel = 'CC · ' + t.displayName;
      } catch (e) {}
      ccBtn.textContent = ccOn ? ccLabel : 'CC';
      ccBtn.style.opacity = ccOn ? '1' : '0.7';
    }

    var qBtn = document.getElementById('utv-btn-quality');
    if (qBtn) {
      var levels = [];
      try { levels = (p.getAvailableQualityLevels && p.getAvailableQualityLevels()) || []; } catch (e) {}
      levels = levels.filter(function (q) { return q !== 'auto'; });
      if (levels.length < 2) {
        qBtn.style.display = 'none';
      } else {
        qBtn.style.display = '';
        var cur = null;
        try { cur = p.getPlaybackQuality && p.getPlaybackQuality(); } catch (e) {}
        qBtn.textContent = qualityLabel(cur);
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
        aBtn.textContent = (atrack && atrack.displayName) ? atrack.displayName : 'Audio';
      }
    }
  }

  function qualityLabel(q) {
    var map = {
      hd2160: '4K', hd1440: '1440p', hd1080: '1080p',
      hd720:  '720p', large: '480p', medium: '360p',
      small:  '240p', tiny:  '144p', auto:   'Auto',
    };
    return map[q] || (q || 'Quality');
  }

  function toggleQuality() {
    var p = document.getElementById('movie_player');
    if (!p || !p.getAvailableQualityLevels) return;
    var levels = (p.getAvailableQualityLevels() || []).filter(function (q) { return q !== 'auto'; });
    if (levels.length < 2) return;
    var hi = levels[0], lo = levels[1];
    var cur = null;
    try { cur = p.getPlaybackQuality && p.getPlaybackQuality(); } catch (e) {}
    var next = (cur === hi) ? lo : hi;
    try {
      if (p.setPlaybackQualityRange) p.setPlaybackQualityRange(next, next);
      else if (p.setPlaybackQuality) p.setPlaybackQuality(next);
    } catch (e) {}
  }

  function toggleCaptions() {
    var p = document.getElementById('movie_player');
    if (!p) return;
    try {
      var t = p.getOption && p.getOption('captions', 'track');
      if (t && Object.keys(t).length > 0) {
        p.unloadModule && p.unloadModule('captions');
        return;
      }
      p.loadModule && p.loadModule('captions');
      // Pick a default track once the module finishes loading.
      setTimeout(function () {
        try {
          var list = (p.getOption('captions', 'tracklist') || []);
          if (list.length > 0) p.setOption('captions', 'track', list[0]);
          refreshOverlay();
        } catch (e) {}
      }, 200);
    } catch (e) {
      // Fallback: click YouTube's CC button if the player API is uncooperative.
      var btn = document.querySelector('.ytp-subtitles-button');
      if (btn) btn.click();
    }
  }

  function showCaptionsPicker() {
    var p = document.getElementById('movie_player');
    if (!p) return;
    // The captions module is lazy — load it before reading the tracklist.
    try { p.loadModule && p.loadModule('captions'); } catch (e) {}
    setTimeout(function () {
      var list = [];
      try { list = (p.getOption('captions', 'tracklist') || []); } catch (e) {}
      if (list.length === 0) return;
      var items = [{ label: 'Off', value: null }];
      for (var i = 0; i < list.length; i++) {
        var t = list[i];
        items.push({
          label: t.displayName || t.languageName || t.languageCode || 'Unknown',
          value: t,
        });
      }
      showPicker(items, function (v) {
        try {
          if (v == null) p.unloadModule && p.unloadModule('captions');
          else p.setOption('captions', 'track', v);
        } catch (e) {}
        refreshOverlay();
      });
    }, 200);
  }

  function showAudioPicker() {
    var p = document.getElementById('movie_player');
    if (!p || !p.getAvailableAudioTracks) return;
    var list = [];
    try { list = p.getAvailableAudioTracks() || []; } catch (e) {}
    if (list.length < 2) return;
    var items = list.map(function (t) {
      return { label: t.displayName || t.name || t.id || 'Unknown', value: t };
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
      if (dir === 'left')  { seekBy(-10); return; }
      if (dir === 'right') { seekBy( 10); return; }
      if (dir === 'down')  { showOverlay(); return; }
      // up: nothing — nothing above the video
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

  function holdTick(dir) {
    if (isVideo(current)) {
      seekBy(dir === 'right' ? 5 : -5);
      return;
    }
    if (inOverlay(current) || inPicker(current)) {
      // Hold on overlay/picker isn't meaningful — repeat the nav.
      nearest(dir);
      if (inOverlay(current)) resetHideTimer();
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
    if (inOverlay(current)) resetHideTimer();
    try { current.click(); } catch (e) {}
    var ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true });
    current.dispatchEvent(ev);
  }

  function longPress() {
    if (current && current.id === 'utv-btn-cc') {
      showCaptionsPicker();
      return;
    }
    if (isVideo(current)) {
      showOverlay();
      return;
    }
    activate();
  }

  // Audio-track preference: switch to the original (non-dubbed) track when
  // YouTube offers multiple. Picks audioIsDefault, falling back to a
  // displayName containing "original".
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
    var attempts = 0;
    var audioTimer = setInterval(function () {
      preferOriginalAudio();
      if (++attempts > 40) clearInterval(audioTimer);
    }, 500);
    document.addEventListener('yt-navigate-finish', function () {
      attempts = 0;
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
    showOverlay: showOverlay,
    hideOverlay: hideOverlay,
    preferOriginalAudio: preferOriginalAudio,
    rescan: pickInitial,
  };
})();
