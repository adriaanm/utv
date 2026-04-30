#if os(macOS) || os(tvOS)
import Foundation
import AVFoundation

// Phase 3b of docs/mse-shim.md.
//
// Per-stream growable byte buffer that backs an AVAssetResourceLoaderDelegate.
// JS appendBuffer chunks land here via MSELiveRouter; AVPlayer pulls bytes
// through the resource loader. Reads that outrun what's been appended are
// parked until enough bytes arrive or the stream finishes.
//
// Concurrency model: NSLock guards `bytes`, `ended`, and `pending`. Append
// walks pending and satisfies what it can synchronously. AVAssetResourceLoader
// dispatches its callbacks on the loader's queue; we accept any thread for
// `append` and take the lock unconditionally — it's a short critical section.
public final class MSELiveStream {
    public enum Kind { case audio, video }

    public let kind: Kind
    public let mimeType: String     // "audio/mp4" / "video/mp4"
    public let url: URL             // utv-mse-live://... — opaque key for AVURLAsset

    private let lock = NSLock()
    private var bytes = Data()
    private var ended = false
    private var pending: [PendingRequest] = []

    private struct PendingRequest {
        let request: AVAssetResourceLoadingRequest
        let dataRequest: AVAssetResourceLoadingDataRequest
    }

    public init(kind: Kind, mimeType: String, url: URL) {
        self.kind = kind
        self.mimeType = mimeType
        self.url = url
    }

    public var currentLength: Int64 {
        lock.lock(); defer { lock.unlock() }
        return Int64(bytes.count)
    }

    public var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return ended
    }

    /// Returns a snapshot of the current byte buffer.
    public func snapshot() -> Data {
        lock.lock(); defer { lock.unlock() }
        return Data(bytes)
    }

    public func append(_ chunk: Data) {
        lock.lock()
        bytes.append(chunk)
        let snapshotBytes = bytes
        let snapshotEnded = ended
        let parked = pending
        pending.removeAll(keepingCapacity: true)
        lock.unlock()

        var unsatisfied: [PendingRequest] = []
        for p in parked {
            if !servePending(p, currentBytes: snapshotBytes, ended: snapshotEnded) {
                unsatisfied.append(p)
            }
        }
        if !unsatisfied.isEmpty {
            lock.lock()
            pending.append(contentsOf: unsatisfied)
            lock.unlock()
        }
    }

    public func finish() {
        lock.lock()
        ended = true
        let snapshotBytes = bytes
        let parked = pending
        pending.removeAll()
        lock.unlock()

        for p in parked {
            _ = servePending(p, currentBytes: snapshotBytes, ended: true)
        }
    }

    /// Park a data request. The resource loader calls this from its queue.
    public func park(request: AVAssetResourceLoadingRequest,
                     dataRequest: AVAssetResourceLoadingDataRequest) {
        lock.lock()
        let snapshotBytes = bytes
        let snapshotEnded = ended
        lock.unlock()

        let p = PendingRequest(request: request, dataRequest: dataRequest)
        if servePending(p, currentBytes: snapshotBytes, ended: snapshotEnded) {
            return
        }
        lock.lock()
        pending.append(p)
        lock.unlock()
    }

    public func cancel(_ request: AVAssetResourceLoadingRequest) {
        lock.lock()
        pending.removeAll { $0.request === request }
        lock.unlock()
    }

    /// Returns true if the request was satisfied (responded + finished or errored).
    private func servePending(_ p: PendingRequest, currentBytes: Data, ended: Bool) -> Bool {
        if p.request.isCancelled || p.request.isFinished { return true }

        let req = p.dataRequest
        let requestedOffset = Int(req.requestedOffset)
        let requestedLength = req.requestedLength
        let alreadyServed = Int(req.currentOffset) - requestedOffset
        let cursor = requestedOffset + alreadyServed
        let endNeeded = requestedOffset + requestedLength

        // If we have any new bytes the caller can consume, send them.
        if cursor < currentBytes.count {
            let upper = min(currentBytes.count, endNeeded)
            let chunk = currentBytes.subdata(in: cursor..<upper)
            req.respond(with: chunk)
            // Are we done with this data request?
            if upper >= endNeeded {
                p.request.finishLoading()
                return true
            }
        }

        // Stream ended before we could satisfy the full request — finish what
        // we have. AVPlayer treats EOS this way for HTTP-style "live" sources.
        if ended {
            p.request.finishLoading()
            return true
        }

        return false
    }
}
#endif
