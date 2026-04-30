import SwiftUI
import SwiftData

// Root scene shared by the macOS executable and the tvOS Xcode target.
// Both entry points are thin @main wrappers that instantiate AppRoot().
public struct AppRoot: Scene {
    // We construct the container manually (rather than letting `.modelContainer(for:)`
    // build one for us) so SyncCoordinator can be bootstrapped against the same instance.
    private let container: ModelContainer

    public init() {
        do {
            self.container = try ModelContainer(for: Channel.self, Video.self)
        } catch {
            fatalError("Failed to build ModelContainer: \(error)")
        }
        SyncCoordinator.shared.bootstrap(container: container)
    }

    public var body: some Scene {
        WindowGroup {
            // The tvOS startup pull is driven from ContentView (it gates WebPlayerView
            // on the consent cookie that the pull delivers — see docs/tvos-port.md).
            ContentView()
                #if os(macOS)
                .task {
                    if UserDefaults.standard.bool(forKey: "utv.mseAutoPlayCapture") {
                        MSEPlayer.playLatestCapture()
                    }
                }
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .appSettings) {
                Button("Clear Cookies & Re-consent") {
                    Task { @MainActor in
                        await ConsentManager.shared.clearAllCookies()
                        ConsentManager.shared.consentRequest = ConsentRequest(searchQuery: nil)
                    }
                }
            }
            CommandMenu("Device") {
                Button("Sync with Apple TV…") {
                    NotificationCenter.default.post(name: .utvSyncMenuRequested, object: nil)
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            }
            CommandMenu("Debug") {
                MSEShimToggle()
                MSEBridgePicker()
                Divider()
                Button("Play Latest MSE Capture") {
                    Task { @MainActor in MSEPlayer.playLatestCapture() }
                }
                Button("Replay MSE Capture (Live Pipeline)") {
                    Task { @MainActor in MSELivePlayer.replayFromDisk() }
                }
            }
        }
        #endif
        .modelContainer(container)
    }
}

#if os(macOS)
public extension Notification.Name {
    static let utvSyncMenuRequested = Notification.Name("utv.sync.menuRequested")
}

private struct MSEShimToggle: View {
    @AppStorage("utv.mseShim") private var enabled: Bool = false

    var body: some View {
        Toggle("MSE Observer (re-open player to apply)", isOn: $enabled)
    }
}

private struct MSEBridgePicker: View {
    @AppStorage("utv.mseBridge") private var raw: String = MSEBridgeMode.capture.rawValue
    @AppStorage("utv.mseShim") private var shimEnabled: Bool = false

    var body: some View {
        Picker("MSE Bridge", selection: $raw) {
            ForEach([MSEBridgeMode.capture, .live, .both]) { mode in
                Text(mode.displayName).tag(mode.rawValue)
            }
        }
        .disabled(!shimEnabled)
    }
}
#endif
