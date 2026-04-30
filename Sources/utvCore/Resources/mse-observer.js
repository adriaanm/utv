// MSE observer — phase 1 of docs/mse-shim.md.
//
// Wraps the real MediaSource / SourceBuffer (does NOT replace them) so we can
// see what YouTube's compiled player actually calls without changing behavior.
// Posts structured events to the utvMSE message handler so the Swift host can
// log them outside the JS console.
//
// Injected only when UserDefaults `utv.mseShim` is true (macOS Debug menu).
// Skipped on platforms with no native MediaSource (tvOS) — we'll only wrap a
// real implementation here; replacement comes in phase 2.

(function () {
    if (typeof MediaSource === 'undefined') return;
    if (window.__utvMseObserved) return;
    window.__utvMseObserved = true;

    const RealMS = window.MediaSource;
    const RealCreateObjectURL = URL.createObjectURL.bind(URL);

    const t0 = performance.now();
    const ts = function () { return Math.round(performance.now() - t0); };

    const post = function (payload) {
        try {
            window.webkit.messageHandlers.utvMSE.postMessage(JSON.stringify(payload));
        } catch (_) { /* host handler not present on this platform */ }
    };

    let msSeq = 0, sbSeq = 0, appendSeq = 0;

    // Phase 2: fork bytes to the Swift-side WKURLSchemeHandler so we can
    // dump segments to disk for sanity-check (`ffprobe`/QuickTime). Real
    // MediaSource still drives playback unaffected — this is a tee, not a
    // replacement. mode:'no-cors' keeps the response opaque (we don't read
    // it) so we don't need preflight; the handler still answers ACAO=* in
    // case WebKit wants it. The handler responds synchronously, so the
    // Promise is short-lived; we still don't await it from appendBuffer.
    // YouTube's CSP `connect-src` blocks fetch() to custom schemes, so we
    // can't ship bytes through a WKURLSchemeHandler from inside the page.
    // Instead, base64-encode the chunk and post it through the existing
    // `utvMSE` script-message channel (which is a WebKit primitive not
    // subject to CSP). It's slow — limit to the first N segments per
    // (msId, sbId) so we get init + early media for ffprobe sanity-check
    // without paying the encode cost on every steady-state append.
    const CAPTURE_PER_SB = 9999;
    const captureCounts = new Map(); // key: msId|sbId → count

    function bytesToBase64(u8) {
        let bin = '';
        const C = 0x8000;
        for (let i = 0; i < u8.length; i += C) {
            bin += String.fromCharCode.apply(null, u8.subarray(i, i + C));
        }
        return btoa(bin);
    }

    function captureBytes(kind, msId, sbId, seq, data) {
        try {
            const key = msId + '|' + sbId;
            const n = (captureCounts.get(key) || 0);
            if (n >= CAPTURE_PER_SB) return;
            captureCounts.set(key, n + 1);

            // Normalize ArrayBuffer / TypedArray → Uint8Array view (no copy).
            let u8;
            if (data instanceof ArrayBuffer) {
                u8 = new Uint8Array(data);
            } else if (data && data.buffer instanceof ArrayBuffer) {
                u8 = new Uint8Array(data.buffer, data.byteOffset || 0, data.byteLength);
            } else {
                return;
            }
            const b64 = bytesToBase64(u8);
            post({ kind: 'capture', t: ts(), msId, sbId, seq,
                   appendKind: kind, byteLength: u8.byteLength, b64 });
        } catch (e) {
            post({ kind: 'capture.err', t: ts(), msId, sbId, seq,
                   error: String(e && e.message || e) });
        }
    }

    // First-read snitching for hot properties — log once per (sb, prop) so the
    // player's per-frame reads of `buffered`/`updating` don't flood the host.
    function instrumentSourceBuffer(sb, sbId, msId) {
        const origAppend = sb.appendBuffer.bind(sb);
        const origRemove = sb.remove.bind(sb);
        const origAbort  = sb.abort.bind(sb);
        const origChangeType = sb.changeType ? sb.changeType.bind(sb) : null;

        sb.appendBuffer = function (data) {
            const seq = ++appendSeq;
            const len = data && data.byteLength != null
                ? data.byteLength
                : (data && data.length) || 0;
            post({ kind: 'sb.appendBuffer', t: ts(), msId, sbId, seq, byteLength: len });
            captureBytes('append', msId, sbId, seq, data);
            return origAppend(data);
        };
        sb.remove = function (start, end) {
            post({ kind: 'sb.remove', t: ts(), msId, sbId, start, end });
            return origRemove(start, end);
        };
        sb.abort = function () {
            post({ kind: 'sb.abort', t: ts(), msId, sbId });
            return origAbort();
        };
        if (origChangeType) {
            sb.changeType = function (type) {
                post({ kind: 'sb.changeType', t: ts(), msId, sbId, type });
                return origChangeType(type);
            };
        }

        // Snitch on the first read of each gettable property; the player's
        // reads tell us which properties our shim must implement faithfully.
        const seen = new Set();
        ['mode', 'updating', 'buffered', 'timestampOffset',
         'appendWindowStart', 'appendWindowEnd',
         'audioTracks', 'videoTracks', 'textTracks'].forEach(function (prop) {
            const desc = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(sb), prop);
            if (!desc || !desc.get) return;
            try {
                Object.defineProperty(sb, prop, {
                    get: function () {
                        if (!seen.has(prop)) {
                            seen.add(prop);
                            post({ kind: 'sb.read', t: ts(), msId, sbId, prop });
                        }
                        return desc.get.call(sb);
                    },
                    set: desc.set ? function (v) {
                        post({ kind: 'sb.write', t: ts(), msId, sbId, prop, value: v });
                        desc.set.call(sb, v);
                    } : undefined,
                    configurable: true,
                });
            } catch (_) { /* some props refuse override; ignore */ }
        });

        ['updatestart', 'update', 'updateend', 'error', 'abort'].forEach(function (name) {
            sb.addEventListener(name, function () {
                post({ kind: 'sb.event', t: ts(), msId, sbId, event: name });
            });
        });
    }

    class ObservedMediaSource extends RealMS {
        constructor() {
            super();
            this.__utvMsId = ++msSeq;
            const msId = this.__utvMsId;
            post({ kind: 'ms.construct', t: ts(), msId });

            const origAdd = this.addSourceBuffer.bind(this);
            this.addSourceBuffer = function (type) {
                const id = ++sbSeq;
                post({ kind: 'ms.addSourceBuffer', t: ts(), msId, sbId: id, type });
                const sb = origAdd(type);
                instrumentSourceBuffer(sb, id, msId);
                return sb;
            };

            const origRemove = this.removeSourceBuffer.bind(this);
            this.removeSourceBuffer = function (sb) {
                post({ kind: 'ms.removeSourceBuffer', t: ts(), msId });
                return origRemove(sb);
            };

            const origEOS = this.endOfStream.bind(this);
            this.endOfStream = function (reason) {
                post({ kind: 'ms.endOfStream', t: ts(), msId, reason: reason || null });
                return origEOS(reason);
            };

            ['sourceopen', 'sourceended', 'sourceclose'].forEach((name) => {
                this.addEventListener(name, () => {
                    post({ kind: 'ms.event', t: ts(), msId, event: name });
                });
            });
        }
    }

    // Preserve static methods (isTypeSupported especially — the player calls
    // it before constructing). Wrap to log codec queries.
    //
    // Codec lie: report only H.264 video + AAC audio in fMP4 as supported.
    // YouTube respects MediaSource.isTypeSupported when picking a stream — if
    // we deny vp09/av01/opus/vorbis, the player downshifts to itag 137 (1080p
    // H.264 fMP4) + itag 140 (AAC fMP4), which AVFoundation can ingest natively
    // without remuxing. See docs/mse-shim.md "Force H.264 + AAC + fMP4".
    const RealIsTypeSupported = RealMS.isTypeSupported.bind(RealMS);
    function codecAllowed(codec) {
        const c = codec.trim().toLowerCase();
        return c.startsWith('avc1.') || c.startsWith('avc3.')
            || c.startsWith('mp4a.') || c === 'mp4a';
    }
    function lieIsTypeSupported(type) {
        if (/^\s*(audio|video)\/webm/i.test(type)) return false;
        const m = /codecs\s*=\s*"?([^";]+)"?/i.exec(type);
        if (!m) return RealIsTypeSupported(type);
        const codecs = m[1].split(',').map(function (s) { return s.trim(); });
        for (let i = 0; i < codecs.length; i++) {
            if (!codecAllowed(codecs[i])) return false;
        }
        return RealIsTypeSupported(type);
    }
    ObservedMediaSource.isTypeSupported = function (type) {
        const supported = lieIsTypeSupported(type);
        post({ kind: 'ms.isTypeSupported', t: ts(), type, supported });
        return supported;
    };
    Object.getOwnPropertyNames(RealMS).forEach(function (prop) {
        if (prop in ObservedMediaSource) return;
        try { ObservedMediaSource[prop] = RealMS[prop]; } catch (_) {}
    });

    window.MediaSource = ObservedMediaSource;

    // Capture the blob: URL minted for our wrapped MediaSource — confirms the
    // player hands it to <video>.src and tells us the URL shape we need to
    // reproduce in phase 2.
    URL.createObjectURL = function (obj) {
        const url = RealCreateObjectURL(obj);
        if (obj instanceof ObservedMediaSource) {
            post({ kind: 'createObjectURL', t: ts(), msId: obj.__utvMsId, url });
        }
        return url;
    };

    post({ kind: 'observer.installed', t: ts() });
})();
