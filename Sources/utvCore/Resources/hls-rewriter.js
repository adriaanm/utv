// utv tvOS: HLS master-playlist rewriter — strip auto-dub variants.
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
// Approach. Override the HTMLMediaElement `src` setter. When YouTube sets
// it to a googlevideo manifest URL, fetch the m3u8 ourselves (CORS allows
// the youtube.com origin), drop every #EXT-X-STREAM-INF that carries a
// YT-EXT-AUDIO-CONTENT-ID other than en-US.4, wrap the result in a Blob,
// and hand AVPlayer the blob URL. AVPlayer then sees one variant per
// resolution — no auto-dub renditions to pick from.
//
// Logging. Posts a {hlsRewrite: ...} message via webkit.messageHandlers.utvProbe
// on every swap so we can see (in `just probe-grep`) what got dropped.
// See docs/tvos-yt-api-probe.md for the broader investigation.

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

  function applyBlob(elem, originalUrl) {
    fetch(originalUrl, { credentials: 'include' })
      .then(function (r) {
        if (!r.ok) throw new Error('master fetch ' + r.status);
        return r.text();
      })
      .then(function (text) {
        var res = rewriteMaster(text);
        // If there's nothing to strip, hand AVPlayer the original URL.
        // Wrapping a no-op pass in a blob: causes WebKit on tvOS to reject
        // play() with NotSupportedError — observed 2026-04-28: every
        // attempt rejected, dur stayed null, t stayed 0. Only pay the
        // blob path's cost when we're actually dropping variants.
        if (res.stats.dropped === 0) {
          postProbe({ hlsRewrite: {
            orig: originalUrl.slice(0, 200),
            passthrough: true,
            inBytes: text.length,
            kept: res.stats.kept,
            dropped: 0,
          } });
          origSet.call(elem, originalUrl);
          return;
        }
        var blob = new Blob([res.text], { type: 'application/vnd.apple.mpegurl' });
        var blobUrl = URL.createObjectURL(blob);
        postProbe({ hlsRewrite: {
          orig: originalUrl.slice(0, 200),
          blob: blobUrl,
          inBytes: text.length,
          outBytes: res.text.length,
          kept: res.stats.kept,
          dropped: res.stats.dropped,
        } });
        origSet.call(elem, blobUrl);
      })
      .catch(function (e) {
        postProbe({ hlsRewriteErr: String(e && e.message || e) });
        // Fall back to the original URL — better dubbed audio than no
        // playback. Mark the elem so we don't re-enter on the original
        // URL repeatedly.
        elem.__utvRewriteFailed = true;
        origSet.call(elem, originalUrl);
      });
  }

  Object.defineProperty(proto, 'src', {
    configurable: true,
    enumerable: desc.enumerable,
    get: function () { return origGet.call(this); },
    set: function (value) {
      if (!shouldRewrite(value) || this.__utvRewriteFailed) {
        return origSet.call(this, value);
      }
      // Park the element on an empty src while we fetch + rewrite. AVPlayer
      // tears down its load when src is set to '', so by the time the blob
      // URL lands the element is in a clean state.
      origSet.call(this, '');
      applyBlob(this, value);
    },
  });

  // Belt and suspenders: trap setAttribute('src', ...) too.
  var origSetAttr = Element.prototype.setAttribute;
  Element.prototype.setAttribute = function (name, value) {
    if (this instanceof HTMLMediaElement && /^src$/i.test(name) && shouldRewrite(value) && !this.__utvRewriteFailed) {
      origSetAttr.call(this, 'src', '');
      applyBlob(this, value);
      return;
    }
    return origSetAttr.apply(this, arguments);
  };

  postProbe({ hlsRewriteSetup: 'installed' });
})();
