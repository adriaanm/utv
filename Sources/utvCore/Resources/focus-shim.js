// utv tvOS d-pad focus shim.
//
// The tvOS focus engine doesn't walk the DOM, so the Siri Remote can't
// navigate inside a WKWebView on its own. This script keeps a "current
// focused element" pointer in the page, draws an outline ring around it,
// and exposes window._utvFocus.{move,activate,seekBy,holdTick,longPress}
// that UtvFocusHostView calls from pressesBegan:/pressesEnded:.
//
// Watch-page model: the <video> is the default focus, alone on screen —
// YouTube's chrome is fully hidden by maximize CSS (WebPlayerView.swift).
// Left/right seek; press down to ask the native side to show the player
// controls overlay (CC / Quality / Audio). The overlay is drawn natively
// in SwiftUI — see PlayerControlsOverlay.swift — and reaches back into
// the page via the JSON state/apply functions exposed below.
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

  function postNative(name, body) {
    try {
      var h = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[name];
      if (h) h.postMessage(body);
    } catch (e) {}
  }

  function log() {
    var parts = [];
    for (var i = 0; i < arguments.length; i++) {
      var a = arguments[i];
      try { parts.push(typeof a === 'string' ? a : JSON.stringify(a)); }
      catch (e) { parts.push(String(a)); }
    }
    var line = parts.join(' ');
    try { console.log('[utv-shim]', line); } catch (e) {}
    postNative('utvLog', line);
  }

  function showNativeOverlay() { postNative('utvOverlay', 'show'); }

  // ===== Public API =====

  function move(dir) {
    if (isVideo(current)) {
      if (dir === 'left')  { seekBy(-10); return; }
      if (dir === 'right') { seekBy( 10); return; }
      if (dir === 'down')  { showNativeOverlay(); return; }
      // up: nothing — nothing above the video
      return;
    }
    nearest(dir);
  }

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
    try { current.click(); } catch (e) {}
    var ev = new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true, cancelable: true });
    current.dispatchEvent(ev);
  }

  function longPress() {
    if (isVideo(current)) { showNativeOverlay(); return; }
    activate();
  }

  // ===== Native-overlay helpers =====
  //
  // The SwiftUI overlay calls these via evaluateJavaScript and decodes the
  // returned JSON. Track objects are stashed in module-local caches so we
  // can re-apply them by index without round-tripping opaque player handles
  // through the bridge.

  var _captionTracksCache = [];
  var _audioTracksCache = [];

  function captionsState() {
    var p = document.getElementById('movie_player');
    var state = { on: false, currentIndex: null, tracks: [] };
    if (!p) { log('captionsState: no #movie_player'); return JSON.stringify(state); }
    try { p.loadModule && p.loadModule('captions'); } catch (e) {}
    var list = [];
    try { list = p.getOption('captions', 'tracklist') || []; } catch (e) {}
    _captionTracksCache = list;
    state.tracks = list.map(function (t) {
      return {
        displayName: (t && (t.displayName || t.languageName || t.languageCode)) || 'Unknown',
        languageCode: (t && t.languageCode) || '',
      };
    });
    var cur = null;
    try { cur = p.getOption('captions', 'track'); } catch (e) {}
    if (cur && Object.keys(cur).length > 0) {
      state.on = true;
      var curCode = cur.languageCode || '';
      for (var i = 0; i < list.length; i++) {
        if (list[i] && (list[i].languageCode || '') === curCode) {
          state.currentIndex = i;
          break;
        }
      }
    }
    log('captionsState ->', { on: state.on, n: state.tracks.length, currentIndex: state.currentIndex });
    return JSON.stringify(state);
  }

  function applyCaptions(index) {
    var p = document.getElementById('movie_player');
    if (!p) return;
    if (index == null || index < 0) {
      try { p.unloadModule && p.unloadModule('captions'); } catch (e) {}
      return;
    }
    var t = _captionTracksCache[index];
    if (!t) return;
    try {
      p.loadModule && p.loadModule('captions');
      p.setOption('captions', 'track', t);
    } catch (e) {}
  }

  // YouTube's player exposes two quality APIs that disagree on tvOS WebKit:
  // `getAvailableQualityLevels()` (codes like "hd1080") returns a stale one-
  // element list, but `getAvailableQualityLabels()` (human strings like
  // "1080p60") and `getAvailableQualityData()` (objects with both) return the
  // full ladder. We prefer the data form so we can show the label to the user
  // while still passing the code to setPlaybackQualityRange.
  function qualityState() {
    var p = document.getElementById('movie_player');
    var state = { current: null, currentLabel: null, levels: [] };
    if (!p) { log('qualityState: no #movie_player'); return JSON.stringify(state); }
    var data = [];
    try {
      data = (p.getAvailableQualityData && p.getAvailableQualityData()) || [];
    } catch (e) { log('qualityState: getAvailableQualityData threw', e && e.message); }
    if (data.length > 0) {
      state.levels = data.map(function (d) {
        return {
          quality: d && (d.quality || d.qualityLevel) || null,
          label: d && (d.qualityLabel || d.label) || null,
        };
      }).filter(function (l) { return l.quality && l.quality !== 'auto'; });
    } else {
      var levels = [];
      try { levels = (p.getAvailableQualityLevels && p.getAvailableQualityLevels()) || []; } catch (e) {}
      var labels = [];
      try { labels = (p.getAvailableQualityLabels && p.getAvailableQualityLabels()) || []; } catch (e) {}
      state.levels = levels.map(function (q, i) {
        return { quality: q, label: labels[i] || null };
      }).filter(function (l) { return l.quality !== 'auto'; });
    }
    try { state.current = p.getPlaybackQuality && p.getPlaybackQuality(); } catch (e) {}
    try { state.currentLabel = p.getPlaybackQualityLabel && p.getPlaybackQualityLabel(); } catch (e) {}
    log('qualityState ->', state);
    return JSON.stringify(state);
  }

  function applyQuality(level) {
    var p = document.getElementById('movie_player');
    if (!p || !level) return;
    try {
      if (p.setPlaybackQualityRange) p.setPlaybackQualityRange(level, level);
      else if (p.setPlaybackQuality) p.setPlaybackQuality(level);
    } catch (e) {}
  }

  // Audio track availability is populated lazily — `getAvailableAudioTracks()`
  // returns only the currently-selected track immediately after navigation,
  // and the alternative tracks (e.g. original-language vs dub) appear seconds
  // later. The picker reads from this cache, which is grown by a background
  // poll started in bootstrap() and on yt-navigate-finish.
  var _audioPollTimer = null;
  var _audioDefaultApplied = false;
  function trackBrief(t) {
    if (!t) return null;
    return {
      id: t.id || null,
      displayName: t.displayName || t.name || null,
      audioIsDefault: !!t.audioIsDefault,
      languageCode: t.languageCode || null,
    };
  }

  // YouTube's #movie_player.getAvailableAudioTracks() returns [] on tvOS
  // WebKit even when the page response carries every language alternate. We
  // synthesize the tracklist by walking getPlayerResponse().streamingData.
  // adaptiveFormats[*].audioTrack and deduping by track id (the same id
  // appears once per audio bitrate — itag 140/249/250/251 etc).
  function tracksFromPlayerResponse() {
    var p = document.getElementById('movie_player');
    if (!p || !p.getPlayerResponse) return [];
    var pr = null;
    try { pr = p.getPlayerResponse(); } catch (e) { return []; }
    if (!pr || !pr.streamingData || !pr.streamingData.adaptiveFormats) return [];
    var seen = {};
    var out = [];
    var fmts = pr.streamingData.adaptiveFormats;
    for (var i = 0; i < fmts.length; i++) {
      var f = fmts[i];
      if (!f || !f.audioTrack || !f.audioTrack.id) continue;
      // Skip DRC variants; we want one entry per language. DRC is a
      // separate `isDrc:true` mix YouTube ships alongside the regular one
      // and would just appear as a duplicate in the picker.
      if (f.isDrc) continue;
      var id = f.audioTrack.id;
      if (seen[id]) continue;
      seen[id] = true;
      // Preserve the raw audioTrack object — setAudioTrack may rely on
      // identity / additional fields (lang, displayName) that we'd lose if
      // we forwarded only the brief.
      out.push({
        displayName: f.audioTrack.displayName || id,
        id: id,
        audioIsDefault: !!f.audioTrack.audioIsDefault,
        isAutoDubbed: !!f.audioTrack.isAutoDubbed,
        _raw: f.audioTrack,
      });
    }
    return out;
  }

  // Fallback when setAudioTrack is a no-op: navigate to the watch URL with
  // the undocumented `audio_track` query param. This forces YouTube to
  // re-resolve playback with the requested track id; the shim re-bootstraps
  // on the new page. We preserve the seek offset via `t=<seconds>s`.
  function reloadWithAudioTrack(trackId) {
    var p = document.getElementById('movie_player');
    var v = document.querySelector('video');
    var data = null;
    try { data = p && p.getVideoData && p.getVideoData(); } catch (e) {}
    var videoId = data && data.video_id;
    if (!videoId) { log('reloadWithAudioTrack: no video_id'); return false; }
    var t = (v && isFinite(v.currentTime)) ? Math.max(0, Math.floor(v.currentTime)) : 0;
    var url = 'https://www.youtube.com/watch?v=' + encodeURIComponent(videoId)
            + '&t=' + t + 's'
            + '&audio_track=' + encodeURIComponent(trackId);
    log('reloadWithAudioTrack: navigating to', url);
    location.href = url;
    return true;
  }
  function captureAudioTracks() {
    var p = document.getElementById('movie_player');
    if (!p) { log('captureAudioTracks: no #movie_player'); return; }
    var list = [];
    if (p.getAvailableAudioTracks) {
      try { list = p.getAvailableAudioTracks() || []; }
      catch (e) { log('captureAudioTracks: getAvailable threw', e && e.message); }
    }
    // Fallback: tvOS WebKit's #movie_player.getAvailableAudioTracks() returns
    // [] even when the page response carries every language alternate. The
    // canonical list lives in getPlayerResponse().streamingData.adaptiveFormats
    // — synthesize the tracklist from there so the picker has entries and the
    // one-shot snap has a target to apply.
    if (list.length === 0) {
      var alt = tracksFromPlayerResponse();
      if (alt.length > 0) {
        log('captureAudioTracks: API empty; using playerResponse fallback (n=' + alt.length + ')');
        list = alt;
      }
    }
    if (list.length > _audioTracksCache.length) {
      _audioTracksCache = list;
      log('captureAudioTracks: cache grew to', list.length, list.map(trackBrief));
    }
    // One-shot: as soon as we have more than one audio track, snap playback to
    // the original (`audioIsDefault: true`) one if it isn't already current.
    // YouTube otherwise auto-applies a localized dub based on geo / UI locale.
    // Polling-loop "keep enforcing" was unreliable and racy with user picks;
    // this fires exactly once per navigation, then defers to the user via the
    // Audio picker.
    if (!_audioDefaultApplied && list.length >= 2 && p.setAudioTrack) {
      var cur = null;
      try { cur = p.getAudioTrack(); } catch (e) {}
      log('one-shot default check: cur=', trackBrief(cur));
      if (!cur || !cur.audioIsDefault) {
        for (var i = 0; i < list.length; i++) {
          if (list[i] && list[i].audioIsDefault) {
            log('one-shot default: applying', trackBrief(list[i]));
            try { p.setAudioTrack(list[i]); }
            catch (e) { log('one-shot default: setAudioTrack threw', e && e.message); }
            break;
          }
        }
      }
      _audioDefaultApplied = true;
    }
  }
  function startAudioPoll() {
    if (_audioPollTimer) clearInterval(_audioPollTimer);
    _audioTracksCache = [];
    _audioDefaultApplied = false;
    var attempts = 0;
    _audioPollTimer = setInterval(function () {
      captureAudioTracks();
      if (++attempts > 60) {
        clearInterval(_audioPollTimer);
        _audioPollTimer = null;
      }
    }, 500);
  }

  function audioState() {
    captureAudioTracks();
    var p = document.getElementById('movie_player');
    var state = { currentIndex: null, tracks: [] };
    if (!p) { log('audioState: no #movie_player'); return JSON.stringify(state); }
    var list = _audioTracksCache;
    state.tracks = list.map(function (t) {
      return {
        displayName: (t && (t.displayName || t.name || t.id)) || 'Unknown',
        audioIsDefault: !!(t && t.audioIsDefault),
      };
    });
    var cur = null;
    try { cur = p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
    if (cur) {
      var curId = cur.id || cur.displayName;
      for (var i = 0; i < list.length; i++) {
        var lid = list[i] && (list[i].id || list[i].displayName);
        if (lid && lid === curId) { state.currentIndex = i; break; }
      }
    }
    log('audioState ->', { cur: trackBrief(cur), cacheLen: list.length, currentIndex: state.currentIndex });
    return JSON.stringify(state);
  }

  function applyAudio(index) {
    var p = document.getElementById('movie_player');
    if (!p || index == null || index < 0) { log('applyAudio: bad arg', index); return; }
    var t = _audioTracksCache[index];
    if (!t) { log('applyAudio: cache miss', index, 'cacheLen=', _audioTracksCache.length); return; }
    var before = null;
    try { before = p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
    log('applyAudio: applying', trackBrief(t), 'before=', trackBrief(before));
    // Suppress the one-shot default-snap so a user pick made early in the
    // poll window doesn't get clobbered by the auto-default a moment later.
    _audioDefaultApplied = true;
    var threw = false;
    try { p.setAudioTrack(t._raw || t); }
    catch (e) { threw = true; log('applyAudio: setAudioTrack threw', e && e.message); }
    // Verify after a tick: if setAudioTrack didn't actually switch the active
    // track, fall back to a full reload with audio_track URL param. The tvOS
    // YouTube player exposes the API but doesn't actually know how to switch
    // tracks the alternate exists only in playerResponse.
    setTimeout(function () {
      var after = null;
      try { after = p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
      var afterId = after && (after.id || after.displayName);
      log('applyAudio: after setAudioTrack', trackBrief(after));
      if (threw || !afterId || afterId !== t.id) {
        log('applyAudio: setAudioTrack did not switch (afterId=' + afterId + ' want=' + t.id + ') — reloading with audio_track');
        reloadWithAudioTrack(t.id);
      }
    }, 400);
  }

  // Diagnostic dump of #movie_player and the underlying <video>. Wired to the
  // Audio button so we can inspect API surface on real device runs without
  // remote inspector access. Returns "ok"/"missing" for the caller.
  function probePlayer() {
    var p = document.getElementById('movie_player');
    if (!p) { log('probe: no #movie_player'); return 'missing'; }
    var keys = [];
    try {
      keys = Object.keys(p).filter(function (k) {
        return /audio|track|qual|caption|module|option/i.test(k);
      });
    } catch (e) {}
    var apiPresence = {};
    var apis = [
      'getAvailableAudioTracks', 'getAudioTrack', 'setAudioTrack',
      'getAvailableQualityLevels', 'getPlaybackQuality',
      'setPlaybackQualityRange', 'setPlaybackQuality',
      'loadModule', 'unloadModule', 'getOption', 'setOption',
      'getPlayerResponse', 'getVideoData',
    ];
    for (var i = 0; i < apis.length; i++) {
      apiPresence[apis[i]] = typeof p[apis[i]];
    }
    var v = document.querySelector('video');
    var videoInfo = null;
    if (v) {
      videoInfo = {
        readyState: v.readyState,
        currentTime: v.currentTime,
        duration: v.duration,
        audioTracksLen: v.audioTracks ? v.audioTracks.length : 'n/a',
        textTracksLen: v.textTracks ? v.textTracks.length : 'n/a',
      };
      if (v.audioTracks) {
        var ats = [];
        for (var j = 0; j < v.audioTracks.length; j++) {
          var t = v.audioTracks[j];
          ats.push({
            id: t.id, kind: t.kind, label: t.label,
            language: t.language, enabled: t.enabled,
          });
        }
        videoInfo.audioTracks = ats;
      }
    }
    var videoData = null;
    try { videoData = p.getVideoData && p.getVideoData(); } catch (e) {}
    var pr = null;
    try { pr = p.getPlayerResponse && p.getPlayerResponse(); } catch (e) {}
    var audioFormats = [];
    var captionTracks = [];
    if (pr) {
      var sd = pr.streamingData;
      if (sd && sd.adaptiveFormats) {
        for (var k = 0; k < sd.adaptiveFormats.length; k++) {
          var f = sd.adaptiveFormats[k];
          if (f && f.mimeType && f.mimeType.indexOf('audio/') === 0) {
            audioFormats.push({
              itag: f.itag,
              mime: f.mimeType.split(';')[0],
              language: f.language || null,
              audioTrack: f.audioTrack || null,
              audioQuality: f.audioQuality || null,
              isDrc: !!f.isDrc,
            });
          }
        }
      }
      var ct = pr.captions
        && pr.captions.playerCaptionsTracklistRenderer
        && pr.captions.playerCaptionsTracklistRenderer.captionTracks;
      if (Array.isArray(ct)) {
        captionTracks = ct.map(function (c) {
          return {
            languageCode: c.languageCode,
            kind: c.kind || null,
            name: c.name && c.name.simpleText,
          };
        });
      }
    }
    log('probe: html=', document.documentElement.className,
        'docTitle=', document.title);
    log('probe: keys=', keys);
    log('probe: apiPresence=', apiPresence);
    log('probe: videoInfo=', videoInfo);
    log('probe: videoData=', videoData);
    log('probe: audioFormats(n=' + audioFormats.length + ')=', audioFormats);
    log('probe: captionTracks(n=' + captionTracks.length + ')=', captionTracks);
    return 'ok';
  }

  // Manual escape hatch wired to the Audio root button in PlayerControlsOverlay.
  // The on-load auto-default in captureAudioTracks() races YouTube's own track
  // selection — sometimes our snap fires before alternates are exposed, or the
  // dub gets reapplied from server-side metadata. This always takes a fresh
  // read of the live tracklist (not the cache) and switches to the
  // `audioIsDefault: true` one if present. Returns "ok" / "noop" / "missing"
  // for diagnostics.
  function applyDefaultAudio() {
    var p = document.getElementById('movie_player');
    if (!p) { log('applyDefaultAudio: no #movie_player'); return 'missing'; }
    if (!p.setAudioTrack) {
      log('applyDefaultAudio: no setAudioTrack API');
      return 'missing';
    }
    var list = [];
    if (p.getAvailableAudioTracks) {
      try { list = p.getAvailableAudioTracks() || []; }
      catch (e) { log('applyDefaultAudio: getAvailable threw', e && e.message); }
    }
    var source = 'api';
    if (list.length === 0) {
      list = tracksFromPlayerResponse();
      source = 'playerResponse';
    }
    if (list.length > _audioTracksCache.length) _audioTracksCache = list;
    var cur = null;
    try { cur = p.getAudioTrack(); } catch (e) {}
    log('applyDefaultAudio: source=' + source + ' tracklist (n=' + list.length + ')',
        list.map(trackBrief), 'cur=', trackBrief(cur));
    for (var i = 0; i < list.length; i++) {
      if (list[i] && list[i].audioIsDefault) {
        var t = list[i];
        log('applyDefaultAudio: applying', trackBrief(t));
        _audioDefaultApplied = true;
        var threw = false;
        try { p.setAudioTrack(t._raw || t); }
        catch (e) { threw = true; log('applyDefaultAudio: setAudioTrack threw', e && e.message); }
        // Same verify-or-reload as applyAudio: if the API call was a no-op,
        // fall through to a navigation with audio_track URL param.
        setTimeout(function () {
          var after = null;
          try { after = p.getAudioTrack && p.getAudioTrack(); } catch (e) {}
          var afterId = after && (after.id || after.displayName);
          log('applyDefaultAudio: after setAudioTrack', trackBrief(after));
          if (threw || !afterId || afterId !== t.id) {
            log('applyDefaultAudio: setAudioTrack did not switch — reloading with audio_track');
            reloadWithAudioTrack(t.id);
          }
        }, 400);
        return 'ok';
      }
    }
    log('applyDefaultAudio: no track had audioIsDefault=true');
    return 'noop';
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
    var inMainFrame = (window.top === window);
    log('bootstrap: location=', location.href,
        'mainFrame=', inMainFrame,
        'language=', navigator.language,
        'languages=', navigator.languages);
    injectStyle();
    setTimeout(pickInitial, 600);
    if (inMainFrame) startAudioPoll();
    document.addEventListener('yt-navigate-finish', function () {
      log('yt-navigate-finish: location=', location.href);
      setTimeout(pickInitial, 600);
      if (inMainFrame) startAudioPoll();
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
    rescan: pickInitial,
    captionsState: captionsState,
    applyCaptions: applyCaptions,
    qualityState: qualityState,
    applyQuality: applyQuality,
    audioState: audioState,
    applyAudio: applyAudio,
    applyDefaultAudio: applyDefaultAudio,
    probePlayer: probePlayer,
  };
})();
