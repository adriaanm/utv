// utv tvOS YouTube player API probe.
//
// Walks the player + page surface and posts a structured JSON snapshot to
// the native side via webkit.messageHandlers.utvProbe. Read alongside
// docs/tvos-yt-api-probe.md — the doc explains *why*, this file is *how*.
//
// Non-destructive: only calls observed-safe getters (getOption, getOptions,
// getAvailableQualityLevels, getPlaybackQuality, getAvailableAudioTracks,
// getAudioTrack). Wraps every call in try/catch so a single broken accessor
// can't abort the rest of the snapshot.
//
// Two trigger paths:
//   1. Auto: on every yt-navigate-finish, plus +2s and +8s after it, so we
//      catch the player as it hydrates.
//   2. Manual: window._utvProbe.run() from the focus shim long-press, or
//      from devtools.

(function () {
  if (window._utvProbe) return;

  // -- helpers ----------------------------------------------------------

  function safe(fn) {
    try { return { ok: true, value: fn() }; }
    catch (e) { return { ok: false, err: String(e && e.message ? e.message : e) }; }
  }

  function trim(v, max) {
    // Probe payloads may flow through NSLog; cap large strings/arrays so
    // we don't blow the Mach buffer or accidentally exfiltrate huge state.
    max = max || 4000;
    if (typeof v === 'string') return v.length > max ? v.slice(0, max) + '…[+' + (v.length - max) + ']' : v;
    return v;
  }

  function methodNames(obj, includePrototype) {
    var seen = Object.create(null);
    function add(o) {
      if (!o || o === Object.prototype) return;
      var ks;
      try { ks = Object.getOwnPropertyNames(o); } catch (e) { return; }
      for (var i = 0; i < ks.length; i++) {
        var k = ks[i];
        if (k in seen) continue;
        try {
          if (typeof o[k] === 'function') seen[k] = true;
        } catch (e) { /* getter throws */ }
      }
    }
    add(obj);
    if (includePrototype) {
      var p = obj;
      for (var d = 0; d < 8 && (p = Object.getPrototypeOf(p)); d++) add(p);
    }
    return Object.keys(seen).sort();
  }

  function ownEnumerable(obj) {
    try { return Object.keys(obj).sort(); } catch (e) { return []; }
  }

  // -- pieces of the snapshot ------------------------------------------

  function probeViewport() {
    return {
      w: window.innerWidth, h: window.innerHeight,
      dpr: window.devicePixelRatio,
    };
  }

  function probeCapabilities() {
    // Sniff MIME support — both via <video>.canPlayType (which doesn't
    // require MSE) and via MediaSource.isTypeSupported (which does). The
    // delta tells us whether MSE is genuinely off vs. just gated by codec.
    var v = document.createElement('video');
    var canPlay = function (t) { try { return v.canPlayType(t) || ''; } catch (e) { return ''; } };
    var mseTypeSupported = function (t) {
      try { return !!(window.MediaSource && MediaSource.isTypeSupported(t)); }
      catch (e) { return false; }
    };
    var mmsTypeSupported = function (t) {
      try { return !!(window.ManagedMediaSource && window.ManagedMediaSource.isTypeSupported(t)); }
      catch (e) { return false; }
    };
    return {
      ua: navigator.userAgent,
      vendor: navigator.vendor,
      maxTouchPoints: navigator.maxTouchPoints,
      mediaSource: typeof MediaSource !== 'undefined',
      managedMediaSource: typeof window.ManagedMediaSource !== 'undefined',
      webkitMediaSource: typeof window.WebKitMediaSource !== 'undefined',
      sourceBuffer: typeof window.SourceBuffer !== 'undefined',
      mseTypeSupport: {
        h264:    mseTypeSupported('video/mp4; codecs="avc1.640028"'),
        h264Hi:  mseTypeSupported('video/mp4; codecs="avc1.640033"'),
        vp9:     mseTypeSupported('video/webm; codecs="vp09.00.50.08"'),
        opus:    mseTypeSupported('audio/webm; codecs="opus"'),
        aac:     mseTypeSupported('audio/mp4; codecs="mp4a.40.2"'),
      },
      mmsTypeSupport: {
        h264:    mmsTypeSupported('video/mp4; codecs="avc1.640028"'),
        opus:    mmsTypeSupported('audio/webm; codecs="opus"'),
      },
      canPlayType: {
        h264:  canPlay('video/mp4; codecs="avc1.640028"'),
        vp9:   canPlay('video/webm; codecs="vp09.00.50.08"'),
        opus:  canPlay('audio/webm; codecs="opus"'),
        aac:   canPlay('audio/mp4; codecs="mp4a.40.2"'),
      },
      ytcfgClient: safe(function () {
        return window.ytcfg && ytcfg.get && ytcfg.get('INNERTUBE_CONTEXT_CLIENT_NAME');
      }),
      ytcfgClientVersion: safe(function () {
        return window.ytcfg && ytcfg.get && ytcfg.get('INNERTUBE_CONTEXT_CLIENT_VERSION');
      }),
    };
  }

  function probeVideoElement() {
    var v = document.querySelector('video');
    if (!v) return { exists: false };
    var aTracks = [];
    try {
      if (v.audioTracks) {
        for (var i = 0; i < v.audioTracks.length; i++) {
          var a = v.audioTracks[i];
          aTracks.push({
            id: a.id, label: a.label, language: a.language,
            kind: a.kind, enabled: a.enabled,
          });
        }
      }
    } catch (e) {}
    var tTracks = [];
    try {
      if (v.textTracks) {
        for (var j = 0; j < v.textTracks.length; j++) {
          var t = v.textTracks[j];
          tTracks.push({
            id: t.id, label: t.label, language: t.language,
            kind: t.kind, mode: t.mode,
          });
        }
      }
    } catch (e) {}
    return {
      exists: true,
      duration: v.duration, currentTime: v.currentTime,
      videoWidth: v.videoWidth, videoHeight: v.videoHeight,
      src: v.src || '',
      currentSrc: v.currentSrc || '',
      audioTracksLen: (v.audioTracks && v.audioTracks.length) || 0,
      audioTracks: aTracks,
      textTracksLen: (v.textTracks && v.textTracks.length) || 0,
      textTracks: tTracks,
    };
  }

  function probeMoviePlayer() {
    var p = document.getElementById('movie_player');
    if (!p) return { exists: false };
    return {
      exists: true,
      ownProps: ownEnumerable(p),
      protoMethods: methodNames(p, true),
    };
  }

  // Keys we know YouTube has historically exposed under getOption(module, key).
  // Intentionally over-broad — we want to see which throw and which return
  // useful data. New candidates can be appended as we discover them.
  var OPTION_KEYS = [
    'track', 'tracklist', 'translationLanguages', 'displaySettings',
    'reload', 'audioTrack', 'audioTracks', 'audiotrack', 'audiotracks',
    'languages', 'tracks', 'options',
  ];

  function probeOptions() {
    var p = document.getElementById('movie_player');
    if (!p || typeof p.getOptions !== 'function' || typeof p.getOption !== 'function') {
      return { unavailable: 'getOptions/getOption missing' };
    }
    var modules = safe(function () { return p.getOptions(); });
    var out = { modules: modules };
    var list = (modules.ok && Array.isArray(modules.value)) ? modules.value : [];
    // Always probe these even if not listed by getOptions(), in case the
    // module is hidden but accessible.
    var alwaysTry = ['captions', 'audio', 'audiotrack', 'subtitles'];
    for (var i = 0; i < alwaysTry.length; i++) {
      if (list.indexOf(alwaysTry[i]) === -1) list.push(alwaysTry[i]);
    }
    var byModule = {};
    for (var m = 0; m < list.length; m++) {
      var mod = list[m];
      var keys = {};
      // First: enumerate keys without args (some modules support this).
      keys['*'] = safe(function () { return p.getOption(mod); });
      for (var k = 0; k < OPTION_KEYS.length; k++) {
        var key = OPTION_KEYS[k];
        keys[key] = safe(function () { return p.getOption(mod, key); });
      }
      byModule[mod] = keys;
    }
    out.byModule = byModule;
    return out;
  }

  function probePlayerResponse() {
    var pr = window.ytInitialPlayerResponse;
    if (!pr) {
      // Some pages stash it on the player itself.
      pr = safe(function () {
        var p = document.getElementById('movie_player');
        return p && p.getPlayerResponse && p.getPlayerResponse();
      });
      pr = pr.ok ? pr.value : null;
    }
    if (!pr) return { unavailable: 'no ytInitialPlayerResponse' };
    var capt = (pr.captions && pr.captions.playerCaptionsTracklistRenderer) || {};
    var captionTracks = (capt.captionTracks || []).map(function (t) {
      return {
        languageCode: t.languageCode, name: (t.name && (t.name.simpleText || (t.name.runs && t.name.runs.map(function(r){return r.text;}).join('')))),
        vssId: t.vssId, kind: t.kind, isTranslatable: t.isTranslatable,
      };
    });
    var translationLangs = (capt.translationLanguages || []).map(function (t) {
      return { languageCode: t.languageCode, languageName: t.languageName && (t.languageName.simpleText || '') };
    });
    var audioTracks = (capt.audioTracks || []).map(function (t) {
      return {
        audioTrackId: t.audioTrackId,
        captionTrackIndices: t.captionTrackIndices,
        defaultCaptionTrackIndex: t.defaultCaptionTrackIndex,
        visibility: t.visibility,
        hasDefaultTrack: t.hasDefaultTrack,
        captionsInitialState: t.captionsInitialState,
      };
    });
    var defaultAudioTrackIndex = capt.defaultAudioTrackIndex;
    var sd = pr.streamingData || {};
    var formats = (sd.adaptiveFormats || []);
    var audioFormats = formats.filter(function (f) {
      return f.mimeType && f.mimeType.indexOf('audio/') === 0;
    }).slice(0, 12).map(function (f) {
      return {
        itag: f.itag, mimeType: f.mimeType, bitrate: f.bitrate,
        audioTrack: f.audioTrack,    // <- the gold: { id, displayName, audioIsDefault }
      };
    });
    var qualityLabels = {};
    for (var i = 0; i < formats.length; i++) {
      var f = formats[i];
      if (f.qualityLabel) qualityLabels[f.qualityLabel] = true;
    }
    return {
      captionTracks: captionTracks,
      translationLanguages: translationLangs,
      audioTracksFromCaptionsRoot: audioTracks,
      defaultAudioTrackIndex: defaultAudioTrackIndex,
      adaptiveFormatsAudio: audioFormats,
      qualityLabels: Object.keys(qualityLabels).sort(),
    };
  }

  function probeQualityApi() {
    var p = document.getElementById('movie_player');
    if (!p) return { unavailable: 'no #movie_player' };
    return {
      available:        safe(function () { return p.getAvailableQualityLevels(); }),
      availableData:    safe(function () { return p.getAvailableQualityData && p.getAvailableQualityData(); }),
      availableLabels:  safe(function () { return p.getAvailableQualityLabels && p.getAvailableQualityLabels(); }),
      current:          safe(function () { return p.getPlaybackQuality(); }),
      currentLabel:     safe(function () { return p.getPlaybackQualityLabel && p.getPlaybackQualityLabel(); }),
      max:              safe(function () { return p.getMaxPlaybackQuality && p.getMaxPlaybackQuality(); }),
      preferred:        safe(function () { return p.getPreferredQuality && p.getPreferredQuality(); }),
      userPref:         safe(function () { return p.getUserPlaybackQualityPreference && p.getUserPlaybackQualityPreference(); }),
    };
  }

  function probeAudioApi() {
    // The reverted custom chrome assumed these existed. Probe verifies — and,
    // for multi-audio videos, captures the actual track-list shape so the
    // chrome implementation knows what to switch on (id? itag? name?).
    var p = document.getElementById('movie_player');
    if (!p) return { unavailable: 'no #movie_player' };
    return {
      hasGetAvailableAudioTracks: typeof p.getAvailableAudioTracks === 'function',
      hasGetAudioTrack:           typeof p.getAudioTrack === 'function',
      hasSetAudioTrack:           typeof p.setAudioTrack === 'function',
      available:        safe(function () { return p.getAvailableAudioTracks(); }),
      current:          safe(function () { return p.getAudioTrack(); }),
      state:            safe(function () { return p.getAudioTrackState && p.getAudioTrackState(); }),
      hasDrc:           safe(function () { return p.hasDrcAudioTrack && p.hasDrcAudioTrack(); }),
      hasHqa:           safe(function () { return p.hasHqaAudioTrack && p.hasHqaAudioTrack(); }),
      gapless:          safe(function () { return p.supportsGaplessAudio && p.supportsGaplessAudio(); }),
      qualitySetting:   safe(function () { return p.getAudioQualitySettingState && p.getAudioQualitySettingState(); }),
      userQualityPref:  safe(function () { return p.getUserAudioQualitySetting && p.getUserAudioQualitySetting(); }),
    };
  }

  function probeCaptionsApi() {
    // Captions are the chrome surface most likely to ship first (works
    // without MSE). Capture the actual settings shape so updateSubtitlesUserSettings
    // can be driven correctly.
    var p = document.getElementById('movie_player');
    if (!p) return { unavailable: 'no #movie_player' };
    return {
      hasToggleSubtitles:           typeof p.toggleSubtitles === 'function',
      hasIsSubtitlesOn:             typeof p.isSubtitlesOn === 'function',
      hasGetSubtitlesUserSettings:  typeof p.getSubtitlesUserSettings === 'function',
      hasUpdateSubtitlesUserSettings: typeof p.updateSubtitlesUserSettings === 'function',
      isOn:           safe(function () { return p.isSubtitlesOn && p.isSubtitlesOn(); }),
      userSettings:   safe(function () { return p.getSubtitlesUserSettings && p.getSubtitlesUserSettings(); }),
      windowId:       safe(function () { return p.getCaptionWindowContainerId && p.getCaptionWindowContainerId(); }),
    };
  }

  // Capture every signal that could plausibly drive YouTube's auto-dub
  // default-track selection: cookies (especially the PREF cookie's
  // pipe-separated subfields, which historically hold language / audio
  // language preferences), local + session storage filtered to language
  // or audio keywords, navigator language list, and the ytcfg HL/GL/
  // client values. The 2026-04-27 finding ruled out runtime audio
  // switching on tvOS HLS-via-AVPlayer, so the only remaining lever is
  // pre-load preference signaling — this probe is how we find it.
  var PREF_REGEX = /(lang|hl|audio|dub|track|translation|original|locale|country|gl)/i;

  function parseCookies() {
    var out = {};
    var raw = '';
    try { raw = document.cookie || ''; } catch (e) {}
    var parts = raw.split(/;\s*/);
    for (var i = 0; i < parts.length; i++) {
      var idx = parts[i].indexOf('=');
      if (idx < 0) continue;
      var k = parts[i].slice(0, idx);
      var v = parts[i].slice(idx + 1);
      out[k] = v;
    }
    return out;
  }

  function parsePref(prefValue) {
    // PREF cookie is "k1=v1&k2=v2&..." — break it into a sub-map.
    if (typeof prefValue !== 'string' || !prefValue.length) return null;
    var out = {};
    var parts = prefValue.split('&');
    for (var i = 0; i < parts.length; i++) {
      var idx = parts[i].indexOf('=');
      if (idx < 0) { out[parts[i]] = ''; continue; }
      out[parts[i].slice(0, idx)] = parts[i].slice(idx + 1);
    }
    return out;
  }

  function dumpStorage(store) {
    var out = {};
    try {
      for (var i = 0; i < store.length; i++) {
        var k = store.key(i);
        if (!k) continue;
        if (!PREF_REGEX.test(k)) {
          var v = store.getItem(k);
          if (typeof v === 'string' && PREF_REGEX.test(v.slice(0, 200))) {
            // Key didn't match but value mentions a language / audio
            // term — keep it (YouTube sometimes nests prefs in opaque
            // JSON blobs whose key is a hash).
            out[k] = trim(v, 600);
          }
          continue;
        }
        out[k] = trim(store.getItem(k) || '', 600);
      }
    } catch (e) { out.__error = String(e && e.message || e); }
    return out;
  }

  function probePreferences() {
    var cookies = parseCookies();
    var prefParsed = parsePref(cookies.PREF || cookies['__Secure-3PSIDPREF'] || '');
    var ytcfg = window.ytcfg;
    var ytcfgKeys = ['HL', 'GL', 'INNERTUBE_CONTEXT', 'INNERTUBE_CLIENT_NAME',
                     'INNERTUBE_CLIENT_VERSION', 'INNERTUBE_CONTEXT_HL',
                     'INNERTUBE_CONTEXT_GL'];
    var ytcfgDump = {};
    if (ytcfg && typeof ytcfg.get === 'function') {
      for (var i = 0; i < ytcfgKeys.length; i++) {
        ytcfgDump[ytcfgKeys[i]] = safe(function () { return ytcfg.get(ytcfgKeys[i]); });
      }
    }
    var clientHl = null, clientGl = null;
    var ctx = ytcfgDump.INNERTUBE_CONTEXT;
    if (ctx && ctx.ok && ctx.value && ctx.value.client) {
      clientHl = ctx.value.client.hl;
      clientGl = ctx.value.client.gl;
    }
    return {
      cookies: cookies,
      prefParsed: prefParsed,
      navigator: {
        language: navigator.language,
        languages: (navigator.languages || []).slice(0, 8),
      },
      documentLang: document.documentElement.lang || '',
      ytcfg: ytcfgDump,
      clientHl: clientHl,
      clientGl: clientGl,
      localStorage: dumpStorage(window.localStorage),
      sessionStorage: dumpStorage(window.sessionStorage),
    };
  }

  function probeSettingsMenu(opts) {
    // Optional probe — only run when caller passes { openMenu: true } and
    // is OK with a brief flash of YouTube's settings UI on screen.
    var open = !!(opts && opts.openMenu);
    var btn = document.querySelector('.ytp-settings-button');
    if (!btn) return { unavailable: 'no .ytp-settings-button' };
    var menu = document.querySelector('.ytp-popup.ytp-settings-menu');
    var openedHere = false;
    if (open && (!menu || menu.style.display === 'none' || !menu.offsetParent)) {
      try { btn.click(); openedHere = true; } catch (e) {}
    }
    var live = document.querySelector('.ytp-popup.ytp-settings-menu');
    var items = [];
    if (live) {
      var nodes = live.querySelectorAll('.ytp-menuitem');
      nodes.forEach(function (node) {
        var label = (node.querySelector('.ytp-menuitem-label') || {}).textContent || '';
        var content = (node.querySelector('.ytp-menuitem-content') || {}).textContent || '';
        items.push({
          label: trim(label.trim(), 200),
          value: trim(content.trim(), 200),
          ariaLabel: node.getAttribute('aria-label') || null,
          ariaHasPopup: node.getAttribute('aria-haspopup') || null,
          role: node.getAttribute('role') || null,
        });
      });
    }
    if (openedHere) {
      try { btn.click(); } catch (e) {}     // close again
    }
    return {
      openable: !!live,
      itemCount: items.length,
      items: items,
    };
  }

  // -- assembly + post --------------------------------------------------

  function snapshot(opts) {
    var url = location.href;
    var m = url.match(/[?&]v=([^&]+)/);
    return {
      ts: Date.now(),
      url: url,
      videoID: m ? m[1] : null,
      mode: (opts && opts.mode) || 'auto',
      viewport: probeViewport(),
      capabilities: probeCapabilities(),
      videoElement: probeVideoElement(),
      moviePlayer: probeMoviePlayer(),
      options: probeOptions(),
      playerResponse: probePlayerResponse(),
      qualityApi: probeQualityApi(),
      audioApi: probeAudioApi(),
      captionsApi: probeCaptionsApi(),
      preferences: probePreferences(),
      settingsMenu: probeSettingsMenu(opts),
    };
  }

  function post(payload) {
    try {
      var json = JSON.stringify(payload);
      // Native side splits on \n. Single-shot post; native chunks for NSLog.
      window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.utvProbe &&
        window.webkit.messageHandlers.utvProbe.postMessage(json);
    } catch (e) {
      try {
        window.webkit.messageHandlers.utvProbe.postMessage(
          JSON.stringify({ probeError: String(e && e.message || e) })
        );
      } catch (e2) {}
    }
  }

  function run(opts) {
    post(snapshot(opts || {}));
  }

  // -- triggers ---------------------------------------------------------

  function onArrive() {
    // The player needs a beat to hydrate. Three samples gives us a story
    // (early / mid / late) without flooding the log.
    setTimeout(function () { run({ mode: 'arrive+0' }); }, 500);
    setTimeout(function () { run({ mode: 'arrive+2s' }); }, 2000);
    setTimeout(function () { run({ mode: 'arrive+8s' }); }, 8000);
    // Extra samples after audio is likely rolling, to catch the post-load
    // dub-switch the user observed (started original, swapped to Polish).
    setTimeout(function () { run({ mode: 'arrive+15s' }); }, 15000);
    setTimeout(function () { run({ mode: 'arrive+30s' }); }, 30000);
    setTimeout(function () { run({ mode: 'arrive+60s' }); }, 60000);
    armAudioSwitchWatcher();
    armAudioPin();
  }

  // Experimental intervention: try to pin audio to the original-language
  // track as soon as <video>.audioTracks populates, and slap down any
  // dub-switch addtrack events. The HLS master YouTube serves on tvOS has
  // 14 same-resolution variants per video resolution that differ only by
  // YT-EXT-AUDIO-CONTENT-ID (a vendor extension AVPlayer ignores), so
  // AVPlayer's variant choice is essentially random — we've seen original,
  // Polish, and Hindi on the same video across loads. This shim:
  //   (a) tries setAudioTrack('en-US.4') as soon as the YT player exposes
  //       it (probably inert on HLS, but cheap to try);
  //   (b) on every audioTracks 'addtrack', disables anything but the
  //       first track that was ever seen and re-enables it.
  // Effects of each step are logged via _utvProbe.run() so we can see
  // post-hoc whether AVPlayer honored audioTracks[].enabled under HLS.
  function armAudioPin() {
    if (window._utvAudioPin) return;
    window._utvAudioPin = true;

    var ORIGINAL_ID = 'en-US.4';
    var pinLog = [];
    function log(tag, data) {
      pinLog.push({ t: Date.now(), tag: tag, data: data });
      try {
        window.webkit && window.webkit.messageHandlers &&
          window.webkit.messageHandlers.utvProbe.postMessage(
            JSON.stringify({ pinLog: { tag: tag, data: data, t: Date.now() } })
          );
      } catch (e) {}
    }

    // Try setAudioTrack via the YT player as soon as it appears.
    var tries = 0;
    var tryYtSet = setInterval(function () {
      tries++;
      var p = document.getElementById('movie_player');
      if (p && typeof p.setAudioTrack === 'function') {
        clearInterval(tryYtSet);
        try {
          var ok = p.setAudioTrack({ id: ORIGINAL_ID });
          log('setAudioTrack-id', { ok: ok, after: safe(function () { return p.getAudioTrack(); }) });
        } catch (e) { log('setAudioTrack-err', String(e && e.message || e)); }
      } else if (tries > 40) {
        clearInterval(tryYtSet);
        log('setAudioTrack-timeout', null);
      }
    }, 250);

    // Watch <video>.audioTracks and pin to the first-seen track.
    var firstSeenId = null;
    var pollAt = setInterval(function () {
      var v = document.querySelector('video');
      if (!v || !v.audioTracks) return;
      clearInterval(pollAt);
      log('arm-audioTracks', { len: v.audioTracks.length, ids: snapshotIds(v.audioTracks) });

      function snapshotIds(at) {
        var out = [];
        for (var i = 0; i < at.length; i++) {
          out.push({ i: i, id: at[i].id, lang: at[i].language, en: at[i].enabled });
        }
        return out;
      }

      function pin() {
        var at = v.audioTracks;
        if (!at || at.length === 0) return;
        if (firstSeenId == null) firstSeenId = at[0].id;
        var changed = false;
        for (var i = 0; i < at.length; i++) {
          var t = at[i];
          var want = (t.id === firstSeenId) || (i === 0 && firstSeenId == null);
          if (t.enabled !== want) {
            try { t.enabled = want; changed = true; } catch (e) {}
          }
        }
        if (changed) log('pin-applied', { firstSeenId: firstSeenId, after: snapshotIds(at) });
      }

      pin();
      try {
        v.audioTracks.addEventListener('addtrack', function (e) {
          log('addtrack', { id: e.track && e.track.id, lang: e.track && e.track.language, all: snapshotIds(v.audioTracks) });
          pin();
        });
        v.audioTracks.addEventListener('removetrack', function (e) {
          log('removetrack', { id: e.track && e.track.id, all: snapshotIds(v.audioTracks) });
          // If the original was removed, reset firstSeenId so the next
          // addtrack becomes the new "pin" target — gives us a chance to
          // see what AVPlayer pivots to without us fighting it forever.
          if (e.track && e.track.id === firstSeenId) firstSeenId = null;
        });
        v.audioTracks.addEventListener('change', function () {
          log('change', { all: snapshotIds(v.audioTracks) });
          pin();
        });
      } catch (e) { log('listener-err', String(e && e.message || e)); }
    }, 200);

    window._utvAudioPin = { log: pinLog };
  }

  // Fires a probe whenever the AVPlayer-backed <video> changes its src,
  // adds/removes an audioTrack, or flips the enabled flag on a track. This
  // is the only way to catch the runtime auto-dub switch the JS API hides
  // (getAudioTrack() keeps reporting Default/und even after AVPlayer pivots
  // to a different HLS rendition).
  function armAudioSwitchWatcher() {
    if (window._utvAudioWatcher) return;
    window._utvAudioWatcher = true;
    var v = document.querySelector('video');
    if (!v) {
      setTimeout(function () { window._utvAudioWatcher = false; armAudioSwitchWatcher(); }, 1000);
      return;
    }
    var lastSrc = v.src;
    var seenChange = false;
    function fire(reason) {
      if (seenChange) return;
      seenChange = true;
      run({ mode: 'audio-switch:' + reason });
    }
    try {
      v.addEventListener('loadstart', function () {
        if (v.src !== lastSrc) { lastSrc = v.src; fire('src-changed'); }
      });
      v.addEventListener('emptied', function () {
        if (v.src !== lastSrc) { lastSrc = v.src; fire('emptied-src-changed'); }
      });
      if (v.audioTracks) {
        v.audioTracks.addEventListener('addtrack', function () { fire('addtrack'); });
        v.audioTracks.addEventListener('removetrack', function () { fire('removetrack'); });
        v.audioTracks.addEventListener('change', function () { fire('audiotracks-change'); });
      }
    } catch (e) {}
    var pollCount = 0;
    var poll = setInterval(function () {
      pollCount++;
      if (pollCount > 60 || seenChange) { clearInterval(poll); return; }
      if (v.src !== lastSrc) { lastSrc = v.src; fire('poll-src-changed'); clearInterval(poll); }
    }, 1000);
  }

  if (document.readyState === 'complete' || document.readyState === 'interactive') {
    onArrive();
  } else {
    document.addEventListener('DOMContentLoaded', onArrive);
  }
  document.addEventListener('yt-navigate-finish', onArrive);

  window._utvProbe = {
    run: run,
    snapshot: snapshot,           // synchronous return for devtools use
  };
})();
