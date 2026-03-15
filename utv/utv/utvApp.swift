import SwiftUI
import SwiftData

@main
struct utvApp: App {
    let container: ModelContainer

    #if os(macOS)
    @StateObject private var streamServer = StreamServer()
    #endif

    init() {
        do {
            container = try ModelContainer(for: Channel.self, Video.self)
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            rootView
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
        .modelContainer(container)
    }

    @ViewBuilder
    private var rootView: some View {
        #if os(tvOS)
        TVContentView()
            .environmentObject(ServerDiscovery.shared)
        #elseif os(macOS)
        ContentView()
            .environmentObject(streamServer)
            .task {
                streamServer.modelContainer = container
                streamServer.start()
            }
        #else
        ContentView()
        #endif
    }
}
