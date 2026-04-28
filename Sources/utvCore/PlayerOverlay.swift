#if os(tvOS)
import SwiftUI

// Native chrome floating above the WebPlayerView. Hidden by default;
// summoned by long-press select on the Siri Remote (UtvFocusHostView
// fires onLongPress → FullScreenPlayer toggles `isVisible`). Auto-dismisses
// after 4s of inactivity.
//
// v0 surface: one Skip button. Polls adState() on appear; label flips to
// "Skip Ad" while an ad is playing, "Skip 30s" otherwise. The skip-ad
// path seeks past `remaining + 0.5s`; the skip-30s path is just +30.
//
// Future: scrubber, CC menu, audio menu — see project memory
// project_tvos_port_strategy.md.
struct PlayerOverlay: View {
    @ObservedObject var controller: WebPlayerController
    @Binding var isVisible: Bool

    @State private var isAd = false
    @State private var adRemaining: Double = 0
    @FocusState private var skipFocused: Bool

    private static let dismissDelay: TimeInterval = 4
    @State private var dismissWorkItem: DispatchWorkItem?

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 32) {
                Button(action: skip) {
                    Label(skipLabel, systemImage: "forward.fill")
                        .font(.title3.weight(.semibold))
                        .padding(.horizontal, 32)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.borderedProminent)
                .focused($skipFocused)
            }
            .padding(.bottom, 80)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(
            colors: [.clear, .black.opacity(0.5)],
            startPoint: .center,
            endPoint: .bottom
        ).allowsHitTesting(false))
        .onAppear {
            NSLog("[Overlay] appear")
            skipFocused = true
            Task { await refreshAdState() }
            scheduleDismiss()
        }
        .onDisappear {
            NSLog("[Overlay] dismiss")
            dismissWorkItem?.cancel()
        }
        .onChange(of: skipFocused) { _, focused in
            NSLog("[Overlay] skip focused=%@", focused ? "true" : "false")
        }
    }

    private var skipLabel: String {
        if isAd {
            let secs = Int(adRemaining.rounded(.up))
            return secs > 0 ? "Skip Ad (\(secs)s)" : "Skip Ad"
        }
        return "Skip 30s"
    }

    private func skip() {
        NSLog("[Overlay] skip pressed isAd=%@ rem=%.1f",
              isAd ? "true" : "false", adRemaining)
        if isAd {
            // +0.5s padding past the ad so the player has stable footing on
            // the main video before the next interaction.
            controller.seekBy(max(adRemaining, 1) + 0.5)
        } else {
            controller.seekBy(30)
        }
        scheduleDismiss(after: 1.5)
        Task { await refreshAdState() }
    }

    private func refreshAdState() async {
        let state = await controller.adState()
        isAd = state.isAd
        adRemaining = state.remaining
    }

    private func scheduleDismiss(after delay: TimeInterval = dismissDelay) {
        dismissWorkItem?.cancel()
        let item = DispatchWorkItem { isVisible = false }
        dismissWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }
}
#endif
