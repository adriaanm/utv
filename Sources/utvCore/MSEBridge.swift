import Foundation

// MSE bridge routing mode. Read from UserDefaults `utv.mseBridge`.
//
// - `.off`     — observer not installed (default). Native MSE drives the
//                on-page <video> as if the shim didn't exist.
// - `.capture` — observer installed, appendBuffer chunks tee'd to disk via
//                MSECaptureSink for ffprobe sanity-check (Phase 2).
// - `.live`    — observer installed, appendBuffer chunks routed into
//                MSELiveRouter → MSELivePlayer for AVPlayer playback (Phase 3b).
// - `.both`    — observer installed, bytes go to both sinks. Useful during
//                Phase 3b dev when you want forensics alongside live playback.
//
// Master gate is `utv.mseShim` (Bool). When that's off, bridge is forced to
// `.off` regardless of `utv.mseBridge` — the toggle exists so the observer can
// be flipped on/off without touching the routing mode.
public enum MSEBridgeMode: String, CaseIterable, Identifiable {
    case off
    case capture
    case live
    case both

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off:     return "Off"
        case .capture: return "Capture (disk)"
        case .live:    return "Live (AVPlayer)"
        case .both:    return "Both"
        }
    }

    public static var current: MSEBridgeMode {
        #if os(tvOS)
        // tvOS has no native MediaSource — the shim is the only playback path,
        // always route to AVPlayer.
        return .live
        #else
        guard UserDefaults.standard.bool(forKey: "utv.mseShim") else { return .off }
        let raw = UserDefaults.standard.string(forKey: "utv.mseBridge") ?? "capture"
        return MSEBridgeMode(rawValue: raw) ?? .capture
        #endif
    }
}
