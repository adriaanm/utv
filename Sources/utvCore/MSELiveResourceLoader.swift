#if os(macOS) || os(tvOS)
import Foundation
import AVFoundation
import UniformTypeIdentifiers

// Phase 3b of docs/mse-shim.md.
//
// AVAssetResourceLoaderDelegate that serves bytes from an MSELiveStream.
// Custom scheme `utv-mse-live` is required so AVURLAsset doesn't try to
// resolve via URLSession — the delegate is consulted for every read.
//
// NOTE: This delegate is currently unused by the live playback path, which
// uses growing temp files instead (see MSELivePlayer). The resource loader
// approach failed because AVAsset caches contentLength from the initial
// contentInformationRequest and won't request bytes past it — incompatible
// with live streaming. Kept for potential future use (e.g., tvOS where
// temp-file semantics may differ).
//
// Threading: AVPlayer/AVAsset dispatches loader callbacks on the queue we
// register via setDelegate(_:queue:). We use a private serial queue per
// loader so requests for one stream are never reordered.
public final class MSELiveResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    public let stream: MSELiveStream
    public let queue: DispatchQueue

    public init(stream: MSELiveStream) {
        self.stream = stream
        self.queue = DispatchQueue(label: "utv.mse.loader.\(stream.url.lastPathComponent)")
        super.init()
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               shouldWaitForLoadingOfRequestedResource req: AVAssetResourceLoadingRequest) -> Bool {
        if let info = req.contentInformationRequest {
            info.contentType = uti(forMime: stream.mimeType)
            info.isByteRangeAccessSupported = true
            // Must use currentLength, NOT Int64.max. AVAsset returns -12876
            // (kAudioFileInvalidFileError) when contentLength is Int64.max for
            // custom-scheme resources. However, currentLength means AVAsset
            // won't request bytes past it — which is why the temp-file approach
            // is used for live playback instead.
            info.contentLength = stream.currentLength
        }
        if let dataReq = req.dataRequest {
            stream.park(request: req, dataRequest: dataReq)
        } else {
            req.finishLoading()
        }
        return true
    }

    public func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                               didCancel req: AVAssetResourceLoadingRequest) {
        stream.cancel(req)
    }

    private func uti(forMime mime: String) -> String {
        let base = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? mime
        return UTType(mimeType: base)?.identifier ?? "public.mpeg-4"
    }
}
#endif
