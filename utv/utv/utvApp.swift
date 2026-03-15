import SwiftUI
import SwiftData

@main
struct utvApp: App {
    #if os(macOS)
    @StateObject private var streamServer = StreamServer()
    #endif

    var body: some Scene {
        WindowGroup {
            ContentView()
                #if os(macOS)
                .environmentObject(streamServer)
                .task {
                    streamServer.start()
                }
                #endif
                #if os(tvOS)
                .environmentObject(ServerDiscovery.shared)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(after: .appSettings) {
                #if canImport(WebKit)
                Button("Clear Cookies & Re-consent") {
                    Task { @MainActor in
                        await ConsentManager.shared.clearAllCookies()
                        ConsentManager.shared.consentRequest = ConsentRequest(searchQuery: nil)
                    }
                }
                #endif
            }
        }
        #elseif os(iOS)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button("Clear Cookies & Re-consent") {
                        Task { @MainActor in
                            await ConsentManager.shared.clearAllCookies()
                            ConsentManager.shared.consentRequest = ConsentRequest(searchQuery: nil)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        #endif
        .modelContainer(for: [Channel.self, Video.self])
    }
}
