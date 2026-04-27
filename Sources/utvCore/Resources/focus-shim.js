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
// Left/right tap = seek ±10s; left/right hold = scrub ±5s every 150ms.
// Pressing down or long-pressing select summons our overlay bar (CC /
// Audio / Quality); pressing up hides it. Audio and Quality buttons are
// always visible; their pickers degrade ("Single track", "Now playing:
// 1080p") when YT exposes nothing pickable. CC hides when the video has
// no caption tracks.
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

  // ===== Custom overlay (CC / Audio / Quality) =====
  //
  // Quality is shown as a passive label/picker rather than a switcher:
  // tvOS WKWebView plays YouTube via native AVPlayer-backed HLS, so
  // getAvailableQualityLevels() returns the YT-side ladder
  // (["medium","auto"]) while getPlaybackQualityLabel() reports the
  // actual rendition (e.g. "1080p"). The button confirms what we're
  // getting; clicking opens a picker for whatever YT exposes.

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
    var bQuality = mkBtn('utv-btn-quality', 'Quality');

    bCc.addEventListener('click',      function () { toggleCaptions(); refreshOverlay(); resetHideTimer(); });
    bAudio.addEventListener('click',   function () { showAudioPicker(); });
    bQuality.addEventListener('click', function () { showQualityPicker(); });

    bar.appendChild(bCc);
    bar.appendChild(bAudio);
    bar.appendChild(bQuality);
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
      // Always visible per user request — the picker shows whatever we
      // can find across both the YT player API and the HTML5
      // <video>.audioTracks surface, or "Single track" if neither
      // populates. The label reflects the active track when known.
      aBtn.style.display = '';
      var current = currentAudioLabel();
      aBtn.textContent = current || 'Audio';
    }

    var qBtn = document.getElementById('utv-btn-quality');
    if (qBtn) {
      qBtn.style.display = '';
      qBtn.textContent = currentQualityLabel() || 'Quality';
    }
  }

  // Pick the first non-empty string field — ignores numeric IDs that
  // would otherwise leak into the UI as an opaque number.
  function pickStringField(obj, keys) {
    if (!obj) return null;
    for (var i = 0; i < keys.length; i++) {
      var v = obj[keys[i]];
      if (typeof v === 'string' && v.length > 0) return v;
    }
    return null;
  }

  var AUDIO_TRACK_NAME_KEYS = ['displayName', 'name', 'languageName', 'label', 'language'];
  var HTML5_AUDIO_NAME_KEYS = ['label', 'language', 'kind'];

  function readAudioTracksFromPlayerResponse() {
    // Truth source: streamingData.adaptiveFormats lists every audio
    // rendition (often duplicated across audio qualities — itag 140 mp4
    // + itag 249 opus + itag 251 opus). Dedup by audioTrack.id.
    // Confirmed via [AudioProbe] dump on 2026-04-26 dubbed video:
    // getAvailableAudioTracks() returns []; <video>.audioTracks exposes
    // only the active track with empty label. This is the only place
    // the language list actually lives on tvOS HLS-via-AVPlayer.
    try {
      var pr = window.ytInitialPlayerResponse;
      if (!pr || !pr.streamingData) return [];
      var formats = pr.streamingData.adaptiveFormats || [];
      var byId = {};
      for (var i = 0; i < formats.length; i++) {
        var f = formats[i];
        if (!f.audioTrack || !f.audioTrack.id) continue;
        var t = f.audioTrack;
        if (!byId[t.id]) {
          byId[t.id] = {
            id: t.id,
            displayName: t.displayName || '',
            audioIsDefault: !!t.audioIsDefault,
            isAutoDubbed: !!t.isAutoDubbed,
          };
        }
      }
      var out = [];
      for (var k in byId) out.push(byId[k]);
      return out;
    } catch (e) { return []; }
  }

  function currentAudioLabel() {
    var p = document.getElementById('movie_player');
    var prTracks = readAudioTracksFromPlayerResponse();

    // YT's getAudioTrack() typically returns {id: "und"} on tvOS HLS, so
    // its track id alone isn't reliable. Try it first anyway in case
    // setAudioTrack has updated the state.
    var ytTrackId = null;
    try {
      if (p && p.getAudioTrack) {
        var t = p.getAudioTrack();
        if (t && typeof t.id === 'string' && t.id !== 'und' && t.id.length > 0) {
          ytTrackId = t.id;
        }
        var s = pickStringField(t, AUDIO_TRACK_NAME_KEYS);
        if (s) return s;
      }
    } catch (e) {}
    if (ytTrackId) {
      for (var i = 0; i < prTracks.length; i++) {
        if (prTracks[i].id === ytTrackId) return prTracks[i].displayName || ytTrackId;
      }
      return ytTrackId;
    }

    // Fall back to HTML5 audioTracks if YT exposed nothing.
    try {
      var v = document.querySelector('video');
      if (v && v.audioTracks) {
        for (var i = 0; i < v.audioTracks.length; i++) {
          if (v.audioTracks[i].enabled) {
            var lbl = pickStringField(v.audioTracks[i], HTML5_AUDIO_NAME_KEYS);
            if (lbl) return lbl;
          }
        }
      }
    } catch (e) {}

    // Default assumption: whichever playerResponse track is marked
    // audioIsDefault is what AVPlayer is rendering. On a multi-audio
    // video this surfaces e.g. "English (US)" instead of "Audio".
    for (var i = 0; i < prTracks.length; i++) {
      if (prTracks[i].audioIsDefault && prTracks[i].displayName) {
        return prTracks[i].displayName;
      }
    }
    return null;
  }

  function currentQualityLabel() {
    // videoHeight is the AVPlayer truth source — when YT serves HLS to
    // tvOS' native player, getPlaybackQualityLabel() can stay stuck on
    // "Medium" while the video is actually rendering at 1080p. Read the
    // dimensions first.
    try {
      var v = document.querySelector('video');
      if (v && v.videoHeight > 0) return v.videoHeight + 'p';
    } catch (e) {}
    var p = document.getElementById('movie_player');
    try {
      if (p && p.getPlaybackQualityLabel) {
        var s = p.getPlaybackQualityLabel();
        if (typeof s === 'string' && s.length > 0) return s;
      }
    } catch (e) {}
    return null;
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
    var prTracks = readAudioTracksFromPlayerResponse();

    var ytTracks = [];
    try { if (p && p.getAvailableAudioTracks) ytTracks = p.getAvailableAudioTracks() || []; } catch (e) {}

    var v = document.querySelector('video');
    var html5Tracks = [];
    try { if (v && v.audioTracks) for (var i = 0; i < v.audioTracks.length; i++) html5Tracks.push(v.audioTracks[i]); } catch (e) {}

    logAudioState(ytTracks, html5Tracks);

    var ytCurrent = null;
    try { ytCurrent = p && p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
    var ytCurrentId = (ytCurrent && typeof ytCurrent.id === 'string' && ytCurrent.id !== 'und') ? ytCurrent.id : null;

    var items = [];
    if (prTracks.length >= 2) {
      items = prTracks.map(function (t) {
        var label = t.displayName || t.id;
        if (t.audioIsDefault) label += ' (Default)';
        if (t.isAutoDubbed)   label += ' · auto-dubbed';
        var checked = ytCurrentId === t.id;
        if (checked) label = '✓ ' + label;
        return { label: label, kind: 'pr', value: t };
      });
    } else if (ytTracks.length >= 2) {
      items = ytTracks.map(function (t, i) {
        var label = pickStringField(t, AUDIO_TRACK_NAME_KEYS) || ('Track ' + (i + 1));
        if (t.audioIsDefault) label += ' (Default)';
        return { label: label, kind: 'yt', value: t };
      });
    } else if (html5Tracks.length >= 2) {
      items = html5Tracks.map(function (t, i) {
        var label = pickStringField(t, HTML5_AUDIO_NAME_KEYS) || ('Track ' + (i + 1));
        if (t.kind === 'main') label += ' (Main)';
        return { label: label, kind: 'html5', value: t };
      });
    }

    if (items.length === 0) {
      showPicker([{ label: 'Single track — no alternates exposed', value: null }], function () {});
      return;
    }
    showPicker(items, function (item) {
      if (!item) return;
      try {
        if (item.kind === 'pr') {
          tryWriteAudioTrack(item.value);
        } else if (item.kind === 'yt') {
          p.setAudioTrack(item.value);
        } else if (item.kind === 'html5') {
          for (var j = 0; j < v.audioTracks.length; j++) v.audioTracks[j].enabled = false;
          item.value.enabled = true;
        }
      } catch (e) {}
      refreshOverlay();
    });
  }

  // Try every known write path with several track shapes — we don't
  // know which (if any) the YT API accepts from outside under
  // HLS-via-AVPlayer. Each attempt logs its post-state through dlog
  // so we can see which path (if any) moves getAudioTrack().id.
  function tryWriteAudioTrack(prTrack) {
    var p = document.getElementById('movie_player');
    if (!p) { dlog('AudioWrite', 'no movie_player'); return; }
    var shapes = [
      { id: prTrack.id, xtags: '' },
      { id: prTrack.id, displayName: prTrack.displayName, audioIsDefault: prTrack.audioIsDefault, isAutoDubbed: prTrack.isAutoDubbed },
      { id: prTrack.id },
      prTrack,
    ];

    function snapshot() {
      try { return p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
      return null;
    }

    var n = 0;
    function logAfter(method, shape, delay) {
      var idx = n++;
      setTimeout(function () {
        var after = snapshot();
        dlog('AudioWrite', 'attempt=' + idx + ' method=' + method +
             ' shape=' + JSON.stringify(shape) +
             ' afterId=' + (after && after.id) +
             ' afterKeys=' + (after ? Object.keys(after).join(',') : 'null') +
             ' wantId=' + prTrack.id);
      }, delay);
    }

    // Path 1: setAudioTrack(shape)
    if (p.setAudioTrack) {
      shapes.forEach(function (s, i) {
        try { p.setAudioTrack(s); } catch (e) { dlog('AudioWriteErr', 'setAudioTrack ' + e.message); }
        logAfter('setAudioTrack', s, 300 + i * 150);
      });
    } else {
      dlog('AudioWrite', 'no setAudioTrack on player');
    }

    // Path 2: setOption('audio','track',shape) — symmetric with the
    // captions API (setOption('captions','track', track)).
    if (p.setOption) {
      try { if (p.loadModule) p.loadModule('audio'); } catch (e) {}
      shapes.forEach(function (s, i) {
        try { p.setOption('audio', 'track', s); }
        catch (e) { dlog('AudioWriteErr', 'setOption ' + e.message); }
        logAfter('setOption', s, 1200 + i * 150);
      });
    } else {
      dlog('AudioWrite', 'no setOption on player');
    }

    // Path 3: click YT's own audio-track button if it surfaces — no
    // tvOS sighting yet, but worth a probe so we know.
    var ytBtn = document.querySelector('.ytp-audio-tracks-button, .ytp-audio-button');
    dlog('AudioWrite', ytBtn ? ('found YT audio button: ' + describe(ytBtn))
                              : 'no .ytp-audio-tracks-button in DOM');
  }

  function logAudioState(ytTracks, html5Tracks) {
    try {
      var p = document.getElementById('movie_player');
      var pr = window.ytInitialPlayerResponse || {};
      var prAudioTracks = (pr.captions && pr.captions.playerCaptionsTracklistRenderer && pr.captions.playerCaptionsTracklistRenderer.audioTracks) || [];
      var current = null;
      try { current = p && p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
      var data = {
        ytCurrent: shallowDump(current),
        ytCurrentKeys: current ? Object.keys(current) : [],
        ytAvailable: ytTracks.map(shallowDump),
        ytAvailableKeys: ytTracks.map(function (t) { return t ? Object.keys(t) : []; }),
        html5Available: html5Tracks.map(function (t) {
          return { id: t.id, label: t.label, language: t.language, kind: t.kind, enabled: t.enabled, sourceBuffer: !!t.sourceBuffer };
        }),
        playerResponseAudioTracks: prAudioTracks,
        adaptiveFormatsAudio: ((pr.streamingData && pr.streamingData.adaptiveFormats) || [])
          .filter(function (f) { return f.mimeType && f.mimeType.indexOf('audio') === 0; })
          .map(function (f) { return { itag: f.itag, audioTrack: f.audioTrack, mimeType: f.mimeType }; })
          .slice(0, 10),
      };
      var msg = '[AudioProbe] ' + JSON.stringify(data);
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.utvProbe) {
        window.webkit.messageHandlers.utvProbe.postMessage(msg);
      } else {
        console.log(msg);
      }
    } catch (e) {}
  }

  function shallowDump(o) {
    if (!o || typeof o !== 'object') return o;
    var out = {};
    for (var k in o) {
      try {
        var v = o[k];
        var t = typeof v;
        if (t === 'function') continue;
        if (t === 'object' && v !== null) { out[k] = '[object]'; continue; }
        out[k] = v;
      } catch (e) {}
    }
    return out;
  }

  function showQualityPicker() {
    var p = document.getElementById('movie_player');
    var levels = [];
    var labels = null;
    var current = null;
    try { if (p && p.getAvailableQualityLevels) levels = p.getAvailableQualityLevels() || []; } catch (e) {}
    try { if (p && p.getAvailableQualityLabels) labels = p.getAvailableQualityLabels(); } catch (e) {}
    try { if (p && p.getPlaybackQuality) current = p.getPlaybackQuality(); } catch (e) {}
    var currentLabel = currentQualityLabel();

    var items = [];
    if (levels.length > 0) {
      items = levels.map(function (q, i) {
        var label = (labels && labels[i]) || qualityLabel(q);
        if (q === current) label += ' · current';
        return { label: label, value: q };
      });
    }
    items.unshift({ label: 'Now playing: ' + (currentLabel || 'unknown'), value: null });

    showPicker(items, function (item) {
      var q = item && item.value;
      if (!q) return;
      try {
        if (p.setPlaybackQualityRange) p.setPlaybackQualityRange(q, q);
        else if (p.setPlaybackQuality) p.setPlaybackQuality(q);
      } catch (e) {}
      refreshOverlay();
    });
  }

  function qualityLabel(q) {
    var map = {
      hd2160: '4K', hd1440: '1440p', hd1080: '1080p',
      hd720:  '720p', large: '480p', medium: '360p',
      small:  '240p', tiny:  '144p', auto:   'Auto',
    };
    return map[q] || (q || 'Quality');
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
        try { onPick(item); } catch (e) {}
        closePicker();
      });
      modal.appendChild(b);
    });
    document.body.appendChild(modal);
    claimFocus(function () { return modal.querySelector('button'); }, 'picker');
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
    dlog('Move', dir + ' from ' + describe(current));
    if (isVideo(current)) {
      if (dir === 'down')  { showOverlay(); return; }
      if (dir === 'left')  { seekBy(-10); return; }
      if (dir === 'right') { seekBy( 10); return; }
      return;
    }
    if (inPicker(current)) {
      if (dir === 'left' || dir === 'right') {
        closePicker();
        return;
      }
      nearest(dir, document.getElementById('utv-picker'));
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
    if (inPicker(current)) {
      nearest(dir, document.getElementById('utv-picker'));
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
