// utv tvOS: HLS master-playlist diagnostic shim.
//
// Background. On tvOS WebKit (no MSE), YouTube falls back to direct HLS:
// it sets `<video>.src` to a master m3u8 URL on manifest.googlevideo.com.
// That master encodes every audio language as its own #EXT-X-STREAM-INF
// at every video resolution — so 144p alone has 14 near-identical variants
// (one English-original + 13 auto-dubs), distinguished only by a vendor
// extension `YT-EXT-AUDIO-CONTENT-ID` that AVPlayer doesn't understand.
// AVPlayer therefore picks among them essentially at random — observed
// playback in Polish, then Hindi, on the same video across loads.
//
// Status (2026-04-28). The blob: rewrite path is broken on tvOS WebKit:
// v.play() rejects with NotSupportedError for both dropped===0 and
// dropped===54. So this shim is currently passthrough-only — it observes
// what WOULD be dropped but doesn't modify what AVPlayer sees. Audio
// language is currently whatever YouTube picks. Next step: replace blob:
// with a custom WKURLSchemeHandler so the Swift side serves the rewritten
// manifest under e.g. utv:// and AVPlayer never sees a blob: URL.
//
// Logging. Posts a {hlsRewrite: ...} message via webkit.messageHandlers.utvProbe
// for every observed master fetch. See docs/tvos-yt-api-probe.md.

(function () {
  if (window._utvHlsRewriter) return;
  window._utvHlsRewriter = true;

  var ORIGINAL_AUDIO_ID = 'en-US.4';

  function shouldRewrite(url) {
    return typeof url === 'string' &&
      url.indexOf('manifest.googlevideo.com') !== -1 &&
      url.indexOf('blob:') !== 0;
  }

  function rewriteMaster(text) {
    // m3u8 lines: a `#EXT-X-STREAM-INF:...` is followed by exactly one URL
    // line. Drop any STREAM-INF whose audio-content-id is a dub, plus its
    // following URL line. Also strip empty trailing lines so AVPlayer sees
    // a tidy master.
    var lines = text.split(/\r?\n/);
    var out = [];
    var dropNext = false;
    var stats = { kept: 0, dropped: 0 };
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (line.indexOf('#EXT-X-STREAM-INF') === 0) {
        var idMatch = /YT-EXT-AUDIO-CONTENT-ID="([^"]+)"/.exec(line);
        if (idMatch && idMatch[1] !== ORIGINAL_AUDIO_ID) {
          dropNext = true;
          stats.dropped++;
          continue;
        }
        dropNext = false;
        stats.kept++;
        out.push(line);
      } else if (dropNext) {
        // The URL line that belonged to the dropped STREAM-INF.
        dropNext = false;
        continue;
      } else {
        out.push(line);
      }
    }
    return { text: out.join('\n'), stats: stats };
  }

  function postProbe(payload) {
    try {
      window.webkit.messageHandlers.utvProbe.postMessage(JSON.stringify(payload));
    } catch (e) { /* probe handler not registered on macOS */ }
  }

  // The `src` IDL attribute is defined on HTMLMediaElement; it's reflected
  // both as a property and via the `src` content attribute. Patching the
  // accessor catches `v.src = ...`. We also override setAttribute('src',
  // ...) below so YouTube can't sidestep us through the attribute path.
  var proto = HTMLMediaElement.prototype;
  var desc = Object.getOwnPropertyDescriptor(proto, 'src');
  if (!desc || !desc.set || !desc.get) {
    postProbe({ hlsRewriteSetup: 'no src descriptor on HTMLMediaElement' });
    return;
  }
  var origSet = desc.set;
  var origGet = desc.get;

  // Diagnostic-only: fetch the master playlist out-of-band so we can log
  // how many auto-dub variants WOULD be stripped, without ever modifying
  // what AVPlayer sees. The blob: path is unplayable on tvOS WebKit
  // (observed 2026-04-28 for both dropped===0 and dropped===54: v.play()
  // rejects with NotSupportedError, dur stays null, currentTime stays 0).
  // Once we have a non-blob rewrite path, this can re-enter playback.
  function diagnose(originalUrl) {
    fetch(originalUrl, { credentials: 'include' })
      .then(function (r) { return r.ok ? r.text() : Promise.reject(new Error('master fetch ' + r.status)); })
      .then(function (text) {
        var res = rewriteMaster(text);
        postProbe({ hlsRewrite: {
          orig: originalUrl.slice(0, 200),
          passthrough: true,
          inBytes: text.length,
          kept: res.stats.kept,
          wouldDrop: res.stats.dropped,
        } });
      })
      .catch(function (e) {
        postProbe({ hlsRewriteErr: String(e && e.message || e) });
      });
  }

  Object.defineProperty(proto, 'src', {
    configurable: true,
    enumerable: desc.enumerable,
    get: function () { return origGet.call(this); },
    set: function (value) {
      if (shouldRewrite(value)) diagnose(value);
      return origSet.call(this, value);
    },
  });

  // Belt and suspenders: trap setAttribute('src', ...) too.
  var origSetAttr = Element.prototype.setAttribute;
  Element.prototype.setAttribute = function (name, value) {
    if (this instanceof HTMLMediaElement && /^src$/i.test(name) && shouldRewrite(value)) {
      diagnose(value);
    }
    return origSetAttr.apply(this, arguments);
  };

  postProbe({ hlsRewriteSetup: 'installed' });
})();
