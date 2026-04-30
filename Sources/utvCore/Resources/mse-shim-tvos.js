// MSE shim for tvOS — Phase 3c of docs/mse-shim.md.
//
// On tvOS, typeof MediaSource === 'undefined' (the IDL bindings are not
// compiled in). This file implements a fake MediaSource that pretends to be
// the real thing, captures appendBuffer chunks, and forwards them to Swift
// via the utvMSE message channel. AVPlayerViewController presents the video.
//
// Key differences from mse-observer.js (macOS):
// - No real MediaSource to wrap — this extends EventTarget directly
// - Must implement full MediaSource interface (not just proxy)
// - Posts bytes via utvMSE for the Swift-side MSELiveRouter/MSELivePlayer

(function () {
    // Exit early if MediaSource exists (macOS) — we only want this on tvOS
    if (typeof MediaSource !== 'undefined') return;
    if (window.__utvMseShimTvos) return;
    window.__utvMseShimTvos = true;

    const t0 = performance.now();
    const ts = function () { return Math.round(performance.now() - t0); };

    const post = function (payload) {
        try {
            window.webkit.messageHandlers.utvMSE.postMessage(JSON.stringify(payload));
        } catch (_) { /* host handler not present */ }
    };

    let msSeq = 0, sbSeq = 0, appendSeq = 0;

    // Base64 encoding for postMessage transport
    function bytesToBase64(u8) {
        let bin = '';
        const C = 0x8000;
        for (let i = 0; i < u8.length; i += C) {
            bin += String.fromCharCode.apply(null, u8.subarray(i, i + C));
        }
        return btoa(bin);
    }

    // Convert ArrayBuffer/TypedArray to base64 without copying
    function captureBytes(msId, sbId, seq, data) {
        let u8;
        if (data instanceof ArrayBuffer) {
            u8 = new Uint8Array(data);
        } else if (data && data.buffer instanceof ArrayBuffer) {
            u8 = new Uint8Array(data.buffer, data.byteOffset || 0, data.byteLength);
        } else {
            return null;
        }
        const b64 = bytesToBase64(u8);
        post({ kind: 'capture', t: ts(), msId, sbId, seq, byteLength: u8.byteLength, b64 });
        return b64;
    }

    // Shim SourceBuffer implementation
    class ShimSourceBuffer extends EventTarget {
        constructor(ms, mime) {
            super();
            this._ms = ms;
            this._mime = mime;
            this.mode = 'segments';
            this.updating = false;
            this.timestampOffset = 0;
            this.appendWindowStart = 0;
            this.appendWindowEnd = Infinity;
            this.buffered = { length: 0, start: function() { return 0; }, end: function() { return 0; } };
            this._ready = Promise.resolve();
        }

        appendBuffer(data) {
            if (this.updating) {
                throw new Error('InvalidStateError');
            }
            this.updating = true;
            const seq = ++appendSeq;
            const msId = this._ms._msId;
            const sbId = this._ms._sbMap.get(this);

            // Fire updatestart
            this.dispatchEvent(new Event('updatestart'));

            // Capture bytes for Swift
            const b64 = captureBytes(msId, sbId, seq, data);

            // Simulate async completion
            queueMicrotask(() => {
                this.updating = false;
                this.dispatchEvent(new Event('update'));
                this.dispatchEvent(new Event('updateend'));
            });
        }

        abort() {
            if (this.updating) {
                this.updating = false;
                this.dispatchEvent(new Event('abort'));
                this.dispatchEvent(new Event('updateend'));
            }
        }

        remove(start, end) {
            // No-op for shim
        }
    }

    // Shim MediaSource implementation
    class ShimMediaSource extends EventTarget {
        constructor() {
            super();
            this._msId = ++msSeq;
            this._sbMap = new Map(); // ShimSourceBuffer -> sbId
            this._sbIdCounter = 0;
            this.readyState = 'closed';
            this.sourceBuffers = [];
            this.activeSourceBuffers = [];

            post({ kind: 'ms.construct', t: ts(), msId: this._msId });
        }

        addSourceBuffer(type) {
            const sbId = ++sbSeq;
            const sb = new ShimSourceBuffer(this, type);
            this._sbMap.set(sb, sbId);
            this.sourceBuffers.push(sb);
            post({ kind: 'ms.addSourceBuffer', t: ts(), msId: this._msId, sbId, type });
            return sb;
        }

        removeSourceBuffer(sb) {
            const idx = this.sourceBuffers.indexOf(sb);
            if (idx >= 0) {
                this.sourceBuffers.splice(idx, 1);
            }
            this._sbMap.delete(sb);
            post({ kind: 'ms.removeSourceBuffer', t: ts(), msId: this._msId });
        }

        endOfStream(reason) {
            this.readyState = 'ended';
            post({ kind: 'ms.endOfStream', t: ts(), msId: this._msId, reason: reason || null });
            this.dispatchEvent(new Event('sourceended'));
        }

        set liveSeekableRange() {}
        get liveSeekableRange() { return {}; }
        set duration() {}
        get duration() { return NaN; }

        // Event listener setup for sourceopen/sourceended/etc.
        addEventListener(type, listener, options) {
            super.addEventListener(type, listener, options);
        }
    }

    // Static isTypeSupported — lie to force H.264 + AAC fMP4
    // Same logic as mse-observer.js lieIsTypeSupported
    function codecAllowed(codec) {
        const c = codec.trim().toLowerCase();
        return c.startsWith('avc1.') || c.startsWith('avc3.')
            || c.startsWith('mp4a.') || c === 'mp4a';
    }
    function lieIsTypeSupported(type) {
        if (/^\s*(audio|video)\/webm/i.test(type)) return false;
        const m = /codecs\s*=\s*"?([^";]+)"?/i.exec(type);
        if (!m) return false; // Be conservative without real MSE
        const codecs = m[1].split(',').map(function (s) { return s.trim(); });
        for (let i = 0; i < codecs.length; i++) {
            if (!codecAllowed(codecs[i])) return false;
        }
        return true;
    }

    ShimMediaSource.isTypeSupported = function (type) {
        const supported = lieIsTypeSupported(type);
        post({ kind: 'ms.isTypeSupported', t: ts(), type, supported });
        return supported;
    };

    // Install the shim
    window.MediaSource = ShimMediaSource;

    const RealCreateObjectURL = URL.createObjectURL.bind(URL);

    // Track blob URLs we issue — the on-page <video> will have src set to one
    const issuedBlobs = new WeakMap();

    URL.createObjectURL = function (obj) {
        if (obj instanceof ShimMediaSource) {
            const handle = 'utv-shim-' + obj._msId + '-' + Math.random().toString(36).slice(2);
            const fakeUrl = 'blob:utv-shim/' + handle;
            issuedBlobs.set(obj, fakeUrl);
            post({ kind: 'createObjectURL', t: ts(), msId: obj._msId, url: fakeUrl });
            // Fire sourceopen asynchronously — matches real MSE behaviour where
            // sourceopen fires after <video>.src assignment settles.
            setTimeout(function () {
                obj.readyState = 'open';
                obj.dispatchEvent(new Event('sourceopen'));
            }, 0);
            window.dispatchEvent(new CustomEvent('utvMSEShimReady', { detail: { msId: obj._msId } }));
            return fakeUrl;
        }
        return RealCreateObjectURL(obj);
    };

    // Intercept HTMLVideoElement.src to prevent a media error on the fake
    // blob URL. WebKit would fail to fetch blob:utv-shim/... and fire an
    // error event that could trigger YouTube's fallback path out of MSE.
    const shimSrcMap = new WeakMap(); // element -> intercepted fake src
    const mediaSrcDesc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
    if (mediaSrcDesc && mediaSrcDesc.set) {
        Object.defineProperty(HTMLVideoElement.prototype, 'src', {
            set: function (val) {
                if (typeof val === 'string' && val.startsWith('blob:utv-shim/')) {
                    shimSrcMap.set(this, val);
                    post({ kind: 'video.src.intercepted', t: ts(), val });
                    return;
                }
                mediaSrcDesc.set.call(this, val);
            },
            get: function () {
                return shimSrcMap.get(this) || mediaSrcDesc.get.call(this);
            },
            configurable: true,
        });
    }

    // Hide the on-page video element so there's no visual flash before
    // AVPlayerViewController takes over. Belt-and-suspenders alongside
    // webView.isHidden on the Swift side.
    function injectHideStyle() {
        const s = document.createElement('style');
        s.textContent = 'video { opacity: 0 !important; visibility: hidden !important; }';
        (document.head || document.documentElement || document.body).appendChild(s);
    }
    if (document.head) {
        injectHideStyle();
    } else {
        document.addEventListener('DOMContentLoaded', injectHideStyle, { once: true });
    }

    post({ kind: 'observer.installed', t: ts() });
})();