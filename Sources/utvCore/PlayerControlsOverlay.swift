#if os(tvOS)
import SwiftUI
import WebKit

// Native SwiftUI overlay for the tvOS YouTube player. Replaces the in-DOM
// HTML overlay we used to draw inside the WKWebView — that approach forced
// us to reimplement focus rings, picker layout, and animation in JS, while
// still being unreachable by the tvOS focus engine. SwiftUI gets focus,
// blur backgrounds, and exit-command handling for free; we just drive the
// YouTube player API via evaluateJavaScript on the way out.
//
// Activation: focus-shim.js posts `utvOverlay` → WebPlayerView.Coordinator
// flips bridge.overlayVisible. Dismiss happens on Up press from any root
// button, on Menu, or after a successful pick.

@MainActor
final class PlayerControlsBridge: ObservableObject {
    @Published var overlayVisible = false
    weak var webView: WKWebView?

    func runJS(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    func runJSReturningString(_ script: String, completion: @escaping (String?) -> Void) {
        webView?.evaluateJavaScript(script) { result, _ in
            completion(result as? String)
        }
    }
}

// MARK: - State decoded from focus-shim

struct CaptionsState: Decodable {
    var on: Bool
    var currentIndex: Int?
    var tracks: [CaptionTrack]

    static let empty = CaptionsState(on: false, currentIndex: nil, tracks: [])
}

struct CaptionTrack: Decodable, Hashable {
    var displayName: String
    var languageCode: String
}

struct QualityState: Decodable {
    var current: String?
    var levels: [String]

    static let empty = QualityState(current: nil, levels: [])
}

struct AudioState: Decodable {
    var currentIndex: Int?
    var tracks: [AudioTrack]

    static let empty = AudioState(currentIndex: nil, tracks: [])
}

struct AudioTrack: Decodable, Hashable {
    var displayName: String
    var audioIsDefault: Bool
}

// MARK: - Overlay view

struct PlayerControlsOverlay: View {
    @ObservedObject var bridge: PlayerControlsBridge

    private enum Mode: Hashable { case root, captions, quality, audio }
    private enum Field: Hashable {
        case rootCC, rootQuality, rootAudio
        case option(Int)
    }

    @State private var mode: Mode = .root
    @State private var captions: CaptionsState = .empty
    @State private var quality: QualityState = .empty
    @State private var audio: AudioState = .empty
    @FocusState private var focused: Field?

    var body: some View {
        VStack {
            Spacer()
            content
                .padding(32)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28))
                .padding(.horizontal, 80)
                .padding(.bottom, 80)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            refreshAllState()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                focused = .rootCC
            }
        }
        .onExitCommand { dismiss() }
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .root:    rootRow
        case .captions: captionsList
        case .quality:  qualityList
        case .audio:    audioList
        }
    }

    // MARK: - Root row

    private var rootRow: some View {
        HStack(spacing: 32) {
            rootButton(label: ccLabel, field: .rootCC) {
                if captions.tracks.isEmpty {
                    refreshCaptions { enter(.captions) }
                } else {
                    enter(.captions)
                }
            }

            rootButton(label: qualityRootLabel, field: .rootQuality) {
                refreshQuality { enter(.quality) }
            }

            rootButton(label: audioRootLabel, field: .rootAudio) {
                // The on-load snap to original audio races YouTube's own track
                // selection, so make tapping the Audio button itself force the
                // switch to `audioIsDefault: true`. Then refresh and open the
                // picker so the user can still override.
                bridge.runJS("window._utvFocus.probePlayer()")
                bridge.runJSReturningString("window._utvFocus.applyDefaultAudio()") { result in
                    print("[overlay] applyDefaultAudio result: \(result ?? "(nil)")")
                }
                refreshAudio { enter(.audio) }
            }
        }
    }

    private func rootButton(label: String, field: Field, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.title2)
                .fontWeight(.semibold)
                .frame(minWidth: 220)
                .padding(.vertical, 18)
        }
        .buttonStyle(.card)
        .focused($focused, equals: field)
        .onMoveCommand { direction in
            if direction == .up { dismiss() }
        }
    }

    private var ccLabel: String {
        guard captions.on, let idx = captions.currentIndex,
              captions.tracks.indices.contains(idx)
        else { return "CC" }
        return "CC · " + captions.tracks[idx].displayName
    }

    private var qualityRootLabel: String {
        if let cur = quality.current { return qualityName(cur) }
        return "Quality"
    }

    private var audioRootLabel: String {
        guard let idx = audio.currentIndex, audio.tracks.indices.contains(idx)
        else { return "Audio" }
        return audio.tracks[idx].displayName
    }

    // MARK: - Captions list

    private var captionsList: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Subtitles")
                .font(.title3)
                .foregroundStyle(.secondary)

            optionButton(label: captions.on ? "Turn off" : "✓ Off", focusIndex: 0) {
                bridge.runJS("window._utvFocus.applyCaptions(-1)")
                captions.on = false
                captions.currentIndex = nil
                exitToRoot()
            }

            ForEach(Array(captions.tracks.enumerated()), id: \.offset) { offset, track in
                let isCurrent = captions.on && captions.currentIndex == offset
                optionButton(label: (isCurrent ? "✓ " : "") + track.displayName,
                             focusIndex: offset + 1) {
                    bridge.runJS("window._utvFocus.applyCaptions(\(offset))")
                    captions.on = true
                    captions.currentIndex = offset
                    exitToRoot()
                }
            }

            if captions.tracks.isEmpty {
                Text("No subtitles available for this video.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            }
        }
        .frame(minWidth: 520)
    }

    // MARK: - Quality list

    private var qualityList: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Quality")
                .font(.title3)
                .foregroundStyle(.secondary)

            if quality.levels.isEmpty {
                Text("Quality options aren't available yet — try again once playback has started.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(quality.levels.enumerated()), id: \.offset) { offset, level in
                    let isCurrent = quality.current == level
                    optionButton(label: (isCurrent ? "✓ " : "") + qualityName(level),
                                 focusIndex: offset) {
                        bridge.runJS("window._utvFocus.applyQuality('\(level)')")
                        quality.current = level
                        exitToRoot()
                    }
                }
            }
        }
        .frame(minWidth: 520)
    }

    // MARK: - Audio list

    private var audioList: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Audio Track")
                .font(.title3)
                .foregroundStyle(.secondary)

            if audio.tracks.isEmpty {
                Text("This video has only one audio track.")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                ForEach(Array(audio.tracks.enumerated()), id: \.offset) { offset, track in
                    let isCurrent = audio.currentIndex == offset
                    optionButton(label: (isCurrent ? "✓ " : "") + track.displayName,
                                 focusIndex: offset) {
                        bridge.runJS("window._utvFocus.applyAudio(\(offset))")
                        audio.currentIndex = offset
                        exitToRoot()
                    }
                }
            }
        }
        .frame(minWidth: 520)
    }

    // MARK: - Common option button

    private func optionButton(label: String, focusIndex: Int, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.title3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 14)
                .padding(.horizontal, 24)
        }
        .buttonStyle(.card)
        .focused($focused, equals: .option(focusIndex))
    }

    // MARK: - State refresh

    private func refreshAllState() {
        refreshCaptions()
        refreshQuality()
        refreshAudio()
    }

    private func refreshCaptions(then: (() -> Void)? = nil) {
        bridge.runJSReturningString("window._utvFocus.captionsState()") { json in
            print("[overlay] captionsState raw: \(json ?? "(nil)")")
            if let json, let decoded: CaptionsState = decode(json) {
                captions = decoded
            }
            then?()
        }
    }

    private func refreshQuality(then: (() -> Void)? = nil) {
        bridge.runJSReturningString("window._utvFocus.qualityState()") { json in
            print("[overlay] qualityState raw: \(json ?? "(nil)")")
            if let json, let decoded: QualityState = decode(json) {
                quality = decoded
            }
            then?()
        }
    }

    private func refreshAudio(then: (() -> Void)? = nil) {
        bridge.runJSReturningString("window._utvFocus.audioState()") { json in
            print("[overlay] audioState raw: \(json ?? "(nil)")")
            if let json, let decoded: AudioState = decode(json) {
                audio = decoded
            }
            then?()
        }
    }

    private func decode<T: Decodable>(_ json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    // MARK: - Mode transitions

    private func enter(_ next: Mode) {
        mode = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            focused = .option(0)
        }
    }

    private func exitToRoot() {
        mode = .root
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            focused = .rootCC
        }
    }

    private func dismiss() {
        if mode != .root {
            exitToRoot()
            return
        }
        bridge.overlayVisible = false
    }
}

// MARK: - Helpers

private func qualityName(_ level: String) -> String {
    switch level {
    case "hd2160": return "4K"
    case "hd1440": return "1440p"
    case "hd1080": return "1080p"
    case "hd720":  return "720p"
    case "large":  return "480p"
    case "medium": return "360p"
    case "small":  return "240p"
    case "tiny":   return "144p"
    case "auto":   return "Auto"
    default:       return level
    }
}
#endif
