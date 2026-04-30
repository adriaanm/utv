#if os(macOS)
import Foundation

// Phase 2 of docs/mse-shim.md (capture only — no playback).
//
// YouTube's CSP `connect-src` blocks fetch() to a custom utv:// scheme, so
// the byte path goes through the existing utvMSE WKScriptMessageHandler:
// the JS observer base64-encodes each captured chunk and posts it to Swift,
// which decodes it here and writes to:
//
//   ~/Library/Caches/com.utv.app/mse-segments/<sessionId>/ms<msId>-sb<sbId>/<kind>-<seq>.bin
//
// Sampling lives on the JS side (CAPTURE_PER_SB in mse-observer.js) — the
// sink writes everything it receives. The encoding cost is the bottleneck,
// so we keep capture limited to early segments per SourceBuffer (init +
// first few media segments) — enough for ffprobe sanity-check.
final class MSECaptureSink {
    static let shared = MSECaptureSink()

    private let sessionId: String = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }()

    private let rootDir: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches
            .appendingPathComponent("com.utv.app")
            .appendingPathComponent("mse-segments")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    var captureRoot: URL { rootDir }

    private let queue = DispatchQueue(label: "utv.mse.capture", qos: .utility)

    private init() {}

    func write(payload: [String: Any], base64: String) {
        // Decode on the IPC thread is fine — JS already throttled to a few
        // segments per SB so we're not flooding. Disk write goes off-thread.
        guard let bytes = Data(base64Encoded: base64) else {
            NSLog("[MSE Capture] base64 decode failed (%d chars)", base64.count)
            return
        }
        let msId  = String(describing: payload["msId"]  ?? "x")
        let sbId  = String(describing: payload["sbId"]  ?? "x")
        let seq   = (payload["seq"] as? Int) ?? 0
        let kind  = (payload["appendKind"] as? String) ?? "append"

        queue.async { [sessionId, rootDir] in
            let dir = rootDir
                .appendingPathComponent(sessionId)
                .appendingPathComponent("ms\(msId)-sb\(sbId)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let outFile = dir.appendingPathComponent(String(format: "%@-%05d.bin", kind, seq))
            do {
                try bytes.write(to: outFile)
                NSLog("[MSE Capture] %@/%@ %d B",
                      dir.lastPathComponent, outFile.lastPathComponent, bytes.count)
            } catch {
                NSLog("[MSE Capture] write failed for %@: %@",
                      outFile.path, error.localizedDescription)
            }
        }
    }
}
#endif
