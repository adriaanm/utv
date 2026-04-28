// Ad-state observer — polls #movie_player + <video> on a 1s tick, posts
// via the utvAdObserve message handler on every state transition plus a
// 30s heartbeat. Native side NSLogs as [AdObserve] so we can correlate
// against [Overlay] / [Player] timestamps.
//
// Watches:
//   - mp.getAdState()             — 1 while YT ad is playing
//   - mp.getAdDurationRemaining() — seconds until ad ends (best effort)
//   - mp.classList.ad-showing     — DOM-level fallback for ad detection
//   - <video>.currentTime         — playhead
//   - <video>.duration            — main video duration
//   - <video>.src                 — last 32 chars (cheap diff)
//
// State machine: 'video' | 'ad' | 'unknown'. Transition logged as
// AD_START / AD_END / RESUME. Each post is one stringified JSON line so
// the native NSLog stays single-line.
(function() {
  if (window._utvAdObserver) return;
  window._utvAdObserver = true;

  function snapshot() {
    var mp = document.getElementById('movie_player');
    var v = document.querySelector('video');
    var s = {
      ts: Date.now(),
      adApi: null,
      adRem: 0,
      adClass: false,
      t: 0,
      dur: 0,
      srcTail: '',
      paused: null
    };
    try { if (mp && typeof mp.getAdState === 'function') s.adApi = mp.getAdState(); } catch(_) {}
    try { if (mp && typeof mp.getAdDurationRemaining === 'function') s.adRem = mp.getAdDurationRemaining(); } catch(_) {}
    try { s.adClass = !!(mp && mp.classList && mp.classList.contains('ad-showing')); } catch(_) {}
    try { if (v) { s.t = v.currentTime; s.dur = v.duration; s.paused = v.paused; s.srcTail = (v.src || v.currentSrc || '').slice(-32); } } catch(_) {}
    return s;
  }

  function classify(s) {
    if (s.adApi === 1 || s.adClass) return 'ad';
    if (s.adApi === null && !s.adClass) return 'unknown';
    return 'video';
  }

  function post(tag, s) {
    try {
      var payload = { tag: tag, snap: s };
      window.webkit.messageHandlers.utvAdObserve.postMessage(JSON.stringify(payload));
    } catch(_) {}
  }

  var lastState = null;
  var lastSrcTail = '';
  var lastHeartbeat = 0;
  var HEARTBEAT_MS = 30000;

  function tick() {
    var s = snapshot();
    var state = classify(s);
    var now = s.ts;
    var srcChanged = (s.srcTail !== lastSrcTail);
    var stateChanged = (state !== lastState);

    if (stateChanged) {
      var tag = (state === 'ad') ? 'AD_START'
              : (lastState === 'ad') ? 'AD_END'
              : 'STATE';
      post(tag, s);
    } else if (srcChanged && lastSrcTail !== '') {
      post('SRC_CHANGE', s);
    } else if (now - lastHeartbeat >= HEARTBEAT_MS) {
      post('HEARTBEAT', s);
      lastHeartbeat = now;
    }

    lastState = state;
    lastSrcTail = s.srcTail;
    if (lastHeartbeat === 0) lastHeartbeat = now;
  }

  setInterval(tick, 1000);
  // Initial snapshot on load so we have a baseline even before any change.
  setTimeout(function() { post('INIT', snapshot()); lastHeartbeat = Date.now(); }, 1500);
})();
