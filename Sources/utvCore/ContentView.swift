import SwiftUI
import SwiftData

enum VideoFilter: String, CaseIterable {
    case unwatched = "Unwatched"
    case started = "Started"
    case watched = "Watched"
}

#if os(macOS)
struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @StoredQuery(sort: \Channel.displayName) private var channels: [Channel]

    @State private var consentManager = ConsentManager.shared
    @State private var selectedChannel: Channel?
    @State private var playingVideo: Video?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var handleInput = ""
    @State private var isAddingChannel = false
    @State private var isRefreshing = false
    @State private var errorMessage: String?
    @State private var isFullScreen = false
    @State private var showSyncSheet = false

    private var feedService: FeedService {
        FeedService(modelContext: modelContext)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detail
        }
        .task {
            await refreshAll()
            // Refresh every 30 minutes while running
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30 * 60))
                await refreshAll()
            }
        }
        .task {
            // Debug auto-play hook (utv.autoPlayOnLaunch) — pairs with utv.mseShim
            // for `just observe-mse` so the observer captures real YouTube MSE traffic
            // without manual clicks. Picks the most recent video from SwiftData.
            guard UserDefaults.standard.bool(forKey: "utv.autoPlayOnLaunch") else { return }
            for _ in 0..<25 {
                var descriptor = FetchDescriptor<Video>(
                    sortBy: [SortDescriptor(\.publishedAt, order: .reverse)]
                )
                descriptor.fetchLimit = 1
                if let video = (try? modelContext.fetch(descriptor))?.first {
                    NSLog("[Autoplay] launching %@ — %@", video.videoID, video.title)
                    playingVideo = video
                    columnVisibility = .detailOnly
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            NSLog("[Autoplay] no video available after 5s")
        }
        .onChange(of: selectedChannel) { _, newValue in
            if newValue != nil {
                if playingVideo != nil {
                    playingVideo = nil
                    columnVisibility = .automatic
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
        .toolbar(playingVideo != nil && isFullScreen ? .hidden : .automatic)
        .task {
            // Re-inject existing cookie into WKWebView store on launch
            if consentManager.socsCookieValue != nil {
                await consentManager.ensureConsent()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .utvSyncMenuRequested)) { _ in
            showSyncSheet = true
        }
        .sheet(isPresented: $showSyncSheet) {
            SyncSheet(isPresented: $showSyncSheet)
        }
        .sheet(item: $consentManager.consentRequest) { request in
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading) {
                        Text("YouTube Consent")
                            .font(.headline)
                        Text("Click on a video to trigger the cookie banner, then accept cookies. The dialog closes automatically.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if let warning = consentManager.dismissWarning {
                            Text(warning)
                                .font(.subheadline)
                                .foregroundStyle(.red)
                        }
                    }
                    Spacer()
                    Button("Done") {
                        Task { await consentManager.finishConsent() }
                    }
                    .keyboardShortcut(.defaultAction)
                }
                .padding()

                Divider()

                ConsentWebView(searchQuery: request.searchQuery)
            }
            .frame(minWidth: 600, idealWidth: 700, minHeight: 500, idealHeight: 600)
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $selectedChannel) {
            Section {
                HStack {
                    TextField("@handle", text: $handleInput)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addChannel() }
                    Button {
                        addChannel()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                    }
                    .disabled(handleInput.isEmpty || isAddingChannel)
                    .buttonStyle(.borderless)
                }
                if isAddingChannel {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Adding channel...").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    selectedChannel = nil
                } label: {
                    Label("Home", systemImage: "house")
                }
                .buttonStyle(.plain)
                .fontWeight(selectedChannel == nil ? .semibold : .regular)
            }

            Section("Channels") {
                ForEach(channels) { channel in
                    NavigationLink(value: channel) {
                        ChannelRow(channel: channel)
                    }
                    .contextMenu {
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(channel.displayName, forType: .string)
                        }
                        Button("Copy Link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("https://www.youtube.com/\(channel.handle)", forType: .string)
                        }
                        Divider()
                        Button("Mark All as Watched") {
                            markAllWatched(channel)
                        }
                        Divider()
                        Button("Remove Channel", role: .destructive) {
                            deleteChannel(channel)
                        }
                    }
                }
                .onDelete(perform: deleteChannels)
            }
        }
        .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        .toolbar {
            ToolbarItem {
                Button {
                    Task { await refreshAll() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(isRefreshing)
            }
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        if let playingVideo {
            PlayerView(video: playingVideo, isFullScreen: isFullScreen) {
                stopPlaying()
            }
        } else if let selectedChannel {
            // TODO: with dynamic predicates, VideoListView could own a @StoredQuery
            // filtered by channel, avoiding the eager sort on every re-render.
            let sorted = selectedChannel.videos.sorted { $0.publishedAt > $1.publishedAt }
            VideoListView(
                videos: sorted,
                allVideos: sorted,
                channel: selectedChannel,
                onPlay: { video in play(video) }
            )
            .navigationTitle(selectedChannel.displayName)
        } else {
            HomeView { video in
                play(video)
            }
        }
    }

    // MARK: - Actions

    private func addChannel() {
        guard !handleInput.isEmpty else { return }
        let handle = handleInput
        handleInput = ""
        errorMessage = nil
        isAddingChannel = true

        Task {
            // If we don't have a consent cookie yet, show the consent sheet
            // and let the user consent before attempting the network request.
            if consentManager.needsConsent {
                consentManager.consentRequest = ConsentRequest(searchQuery: handle)
                isAddingChannel = false
                return
            }

            do {
                let channel = try await feedService.addChannel(handle: handle)
                selectedChannel = channel
            } catch ChannelFeed.FeedError.consentRequired {
                consentManager.consentRequest = ConsentRequest(searchQuery: handle)
            } catch {
                errorMessage = error.localizedDescription
            }
            isAddingChannel = false
        }
    }

    private func deleteChannels(at offsets: IndexSet) {
        for index in offsets {
            deleteChannel(channels[index])
        }
    }

    private func deleteChannel(_ channel: Channel) {
        if selectedChannel == channel {
            selectedChannel = nil
        }
        modelContext.delete(channel)
    }

    private func markAllWatched(_ channel: Channel) {
        for video in channel.videos where video.watchPercentage < 100 {
            video.watchPercentage = 100
            video.watchedAt = .now
        }
    }

    private func play(_ video: Video) {
        playingVideo = video
        columnVisibility = .detailOnly
    }

    private func stopPlaying() {
        playingVideo = nil
        columnVisibility = .automatic
    }

    private func refreshAll() async {
        isRefreshing = true
        await feedService.refreshAll()
        isRefreshing = false
    }
}

// MARK: - Channel Row

struct ChannelRow: View {
    let channel: Channel

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(channel.handle)
                    .fontWeight(.medium)
                Text(channel.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if channel.unwatchedCount > 0 {
                Text("\(channel.unwatchedCount)")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.blue)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }
        }
    }
}

// MARK: - Video List

struct VideoListView: View {
    @Environment(\.modelContext) private var modelContext
    let videos: [Video]
    let allVideos: [Video]  // superset for "Mark Older as Watched"
    var channel: Channel? = nil  // non-nil enables load-more
    var showChannel: Bool = false
    let onPlay: (Video) -> Void

    @State private var isLoadingMore = false
    @State private var searchText = ""

    private var feedService: FeedService {
        FeedService(modelContext: modelContext)
    }

    private var displayedVideos: [Video] {
        guard !searchText.isEmpty else { return videos }
        return videos.filter { $0.title.localizedCaseInsensitiveContains(searchText) }
    }

    var body: some View {
        List {
            ForEach(displayedVideos) { video in
                Button { onPlay(video) } label: {
                    VideoRow(video: video, showChannel: showChannel)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(video.title, forType: .string)
                    }
                    Button("Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString("https://www.youtube.com/watch?v=\(video.videoID)", forType: .string)
                    }
                    Divider()
                    Button("Open in Browser") {
                        let url = URL(string: "https://www.youtube.com/watch?v=\(video.videoID)")!
                        NSWorkspace.shared.open(url)
                    }
                    if video.lastPosition > 0 {
                        Button("Resume at \(formatTime(video.lastPosition))") {
                            onPlay(video)
                        }
                    }
                    Divider()
                    Button("Mark as Watched") {
                        video.watchPercentage = 100
                        video.watchedAt = .now
                    }
                    Button("Mark Older as Watched") {
                        for v in allVideos where v.publishedAt <= video.publishedAt && v.watchPercentage < 100 {
                            v.watchPercentage = 100
                            v.watchedAt = .now
                        }
                    }
                }
                .onAppear {
                    if channel != nil, video.videoID == displayedVideos.last?.videoID {
                        loadMore()
                    }
                }
            }

            if isLoadingMore {
                HStack {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text("Loading more videos...").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .searchable(text: $searchText, prompt: "Filter videos")
    }

    private func loadMore() {
        guard let channel, !isLoadingMore, channel.hasMoreVideos else { return }
        isLoadingMore = true
        Task {
            try? await feedService.loadMoreVideos(for: channel)
            isLoadingMore = false
        }
    }
}

struct VideoRow: View {
    let video: Video
    var showChannel: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            if let urlString = video.thumbnailURL, let url = URL(string: urlString) {
                AsyncImage(url: url) { image in
                    image.resizable().aspectRatio(16/9, contentMode: .fit)
                } placeholder: {
                    Rectangle().fill(.quaternary).aspectRatio(16/9, contentMode: .fit)
                }
                .frame(width: 160)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .fontWeight(video.watchPercentage > 0 ? .regular : .semibold)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if showChannel, let channel = video.channel {
                        Text(channel.handle)
                            .foregroundStyle(.blue)
                    }
                    Text(video.publishedAt, style: .relative)
                    if video.duration > 0 {
                        Text("·")
                        if video.lastPosition > 0 {
                            Text("\(formatTime(video.lastPosition)) / \(formatTime(video.duration))")
                        } else {
                            Text(formatTime(video.duration))
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if video.lastPosition > 0 && video.duration > 0 {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Rectangle().fill(.quaternary)
                            Rectangle()
                                .fill(.blue)
                                .frame(width: geo.size.width * min(video.lastPosition / video.duration, 1.0))
                        }
                    }
                    .frame(height: 3)
                    .clipShape(Capsule())
                }
            }

            Spacer()

            if video.watchPercentage == 0 {
                Circle()
                    .fill(.blue)
                    .frame(width: 8, height: 8)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Home View

struct HomeView: View {
    // TODO: fetches all videos into memory, then filters by watch status in Swift.
    // With dynamic predicate support in @StoredQuery, push the watch-status filter
    // into the query so SwiftData only materializes the matching subset.
    @StoredQuery(
        sort: \Video.publishedAt,
        order: .reverse
    ) private var allVideos: [Video]

    @State private var filter: VideoFilter = .unwatched
    let onPlay: (Video) -> Void

    private var filteredVideos: [Video] {
        switch filter {
        case .unwatched:
            allVideos.filter { $0.watchPercentage == 0 }
        case .started:
            allVideos.filter { $0.watchPercentage > 0 && $0.watchPercentage < 90 }
        case .watched:
            allVideos.filter { $0.watchPercentage >= 90 }
        }
    }

    var body: some View {
        Group {
            if filteredVideos.isEmpty {
                switch filter {
                case .unwatched:
                    ContentUnavailableView(
                        "No Unwatched Videos",
                        systemImage: "tv",
                        description: Text("Add a channel with @handle to get started")
                    )
                case .started:
                    ContentUnavailableView(
                        "No Videos In Progress",
                        systemImage: "play.circle",
                        description: Text("Videos you start watching will appear here")
                    )
                case .watched:
                    ContentUnavailableView(
                        "No Watched Videos",
                        systemImage: "checkmark.circle",
                        description: Text("Videos you finish will appear here")
                    )
                }
            } else {
                VideoListView(
                    videos: filteredVideos,
                    allVideos: allVideos,
                    showChannel: true,
                    onPlay: onPlay
                )
            }
        }
        .navigationTitle("Home")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Filter", selection: $filter) {
                    ForEach(VideoFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }
        }
    }
}

// MARK: - Player View

struct PlayerView: View {
    let video: Video
    var isFullScreen: Bool = false
    let onBack: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            WebPlayerView(
                videoID: video.videoID,
                maximized: true,
                startAt: video.lastPosition
            ) { position, duration in
                video.lastPosition = position
                video.duration = duration
                // Int() truncates toward zero, so early seconds of long videos stay at 0%
                video.watchPercentage = min(Int(position / duration * 100), 100)
                video.watchedAt = .now
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !isFullScreen {
                playerBar
            }
        }
    }

    private var playerBar: some View {
        HStack {
            Button {
                onBack()
            } label: {
                Label("Back", systemImage: "chevron.left")
            }
            .keyboardShortcut(.escape, modifiers: [])

            Text(video.title)
                .lineLimit(1)
                .font(.headline)

            Spacer()

            Button {
                let url = URL(string: "https://www.youtube.com/watch?v=\(video.videoID)")!
                NSWorkspace.shared.open(url)
            } label: {
                Label("Open in Browser", systemImage: "safari")
            }
            .buttonStyle(.borderless)

            Text(video.publishedAt, style: .date)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - Sync Sheet

struct SyncSheet: View {
    @Binding var isPresented: Bool
    @State private var phase: Phase = .running
    @State private var summary: String = ""

    enum Phase { case running, done, failed }

    var body: some View {
        VStack(spacing: 16) {
            Text("Sync with Apple TV")
                .font(.headline)

            switch phase {
            case .running:
                ProgressView()
                Text("Looking for utv on Apple TV…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.green)
                Text(summary)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.orange)
                Text(summary)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.red)
            }

            Button("Done") { isPresented = false }
                .keyboardShortcut(.defaultAction)
                .disabled(phase == .running)
        }
        .padding(24)
        .frame(minWidth: 360)
        .task {
            let stats = await SyncCoordinator.shared.runMacInitiatedSync()
            if let stats {
                phase = .done
                summary = "Pushed \(stats.channelsInserted + stats.channelsUpdated) channel changes, received \(stats.videosUpdated) watch updates."
            } else {
                phase = .failed
                if case let .failed(msg) = SyncCoordinator.shared.status {
                    summary = msg
                } else {
                    summary = "Sync failed."
                }
            }
        }
    }
}

// MARK: - Helpers

func formatTime(_ seconds: Double) -> String {
    let s = Int(seconds)
    let h = s / 3600
    let m = (s % 3600) / 60
    let sec = s % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, sec)
    }
    return String(format: "%d:%02d", m, sec)
}
#else
// tvOS: NavigationStack-driven UI. HomeView (channel list) is the root, deeper
// views push onto the stack so the Siri Remote menu button pops naturally.
//
// The Siri Remote can't navigate inside the WKWebView's DOM on its own (the
// tvOS focus engine doesn't walk DOM elements). UtvFocusHostView translates
// d-pad presses into JS focus moves; menu / touchpad presses bubble out to
// UIKit / NavigationStack so back-navigation Just Works.
//
// Channels and videos come from SwiftData, populated by Mac → TV sync (see
// docs/sync-design.md). The cookie also arrives that way — without it the
// WebPlayerView would hit YouTube's unclickable GDPR banner.
struct ContentView: View {
    private enum Phase {
        case preparing
        case ready
        case noConsent
    }
    @State private var phase: Phase = .preparing

    var body: some View {
        Group {
            switch phase {
            case .preparing:
                preparingView
            case .ready:
                NavigationStack { HomeView() }
            case .noConsent:
                noConsentView
            }
        }
        .task { await prepare() }
    }

    private var preparingView: some View {
        VStack(spacing: 24) {
            ProgressView()
            Text("Syncing with Mac…")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
    }

    private var noConsentView: some View {
        VStack(spacing: 24) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 80))
                .foregroundStyle(.orange)
            Text("YouTube consent cookie not available")
                .font(.title2)
            Text("Open utv on your Mac on the same network, accept the YouTube cookie banner there, then press Retry.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 800)
            Button("Retry") {
                Task { await prepare() }
            }
        }
        .padding(64)
    }

    private func prepare() async {
        let consent = ConsentManager.shared
        if consent.socsCookieValue != nil {
            // Cookie cached — proceed to the UI immediately, but kick off a
            // background pull so subscriptions / watch state catch up to the
            // Mac without making the user wait.
            await consent.ensureConsent()
            phase = .ready
            Task.detached { _ = await SyncCoordinator.shared.runTVStartupPull() }
            return
        }
        phase = .preparing
        _ = await SyncCoordinator.shared.runTVStartupPull()
        phase = consent.socsCookieValue != nil ? .ready : .noConsent
    }
}

// MARK: - Home
//
// Two flows live side by side here. The horizontal channel rail at the top
// drives the channel-first flow (pick channel → see its videos → play). The
// filter picker + video list below it drive the filter-first flow (Unwatched
// across all channels → play). Long-press on any tile / row opens a context
// menu with bulk actions. Closure-based NavigationLink throughout — value-
// based + .navigationDestination(for: PersistentModel) didn't reliably push
// through .buttonStyle(.card) on tvOS.

private struct HomeView: View {
    @StoredQuery(sort: \Channel.displayName) private var channels: [Channel]
    @StoredQuery(sort: \Video.publishedAt, order: .reverse) private var allVideos: [Video]

    @State private var filter: VideoFilter = .unwatched

    private var filteredVideos: [Video] {
        switch filter {
        case .unwatched:
            allVideos.filter { $0.watchPercentage == 0 }
        case .started:
            allVideos.filter { $0.watchPercentage > 0 && $0.watchPercentage < 90 }
        case .watched:
            allVideos.filter { $0.watchPercentage >= 90 }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 48) {
                HStack(alignment: .lastTextBaseline) {
                    Text("utv")
                        .font(.system(size: 80, weight: .heavy))
                    Spacer()
                    NavigationLink {
                        SearchView()
                    } label: {
                        Label("Search", systemImage: "magnifyingglass")
                            .font(.title2)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 16)
                    }
                    .buttonStyle(.card)
                }

                channelRail

                filterSection

                Divider().padding(.vertical, 8)

                NavigationLink {
                    FullScreenPlayer(videoID: "dQw4w9WgXcQ", startAt: 0, video: nil)
                } label: {
                    Label("Play test video (Rick Astley)", systemImage: "play.rectangle.fill")
                        .font(.title3)
                        .padding()
                }
                .buttonStyle(.card)
            }
            .padding(80)
        }
    }

    @ViewBuilder
    private var channelRail: some View {
        if channels.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("No channels yet").font(.title2)
                Text("Add channels on the Mac, then sync. They'll show up here.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                Text("Channels").font(.title2)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 24) {
                        ForEach(channels) { channel in
                            NavigationLink {
                                ChannelVideosView(channel: channel)
                            } label: {
                                ChannelTile(channel: channel)
                            }
                            .buttonStyle(.card)
                            .contextMenu { ChannelMenu(channel: channel) }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
        }
    }

    @ViewBuilder
    private var filterSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Picker("Filter", selection: $filter) {
                ForEach(VideoFilter.allCases, id: \.self) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 720)

            if filteredVideos.isEmpty {
                emptyVideosView
            } else {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(filteredVideos) { video in
                        NavigationLink {
                            FullScreenPlayer(videoID: video.videoID, startAt: video.lastPosition, video: video)
                        } label: {
                            VideoRowTV(video: video, showChannel: true)
                        }
                        .buttonStyle(.card)
                        .contextMenu { VideoMenu(video: video, allVideos: allVideos) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyVideosView: some View {
        let (title, sub): (String, String) = {
            switch filter {
            case .unwatched: ("No unwatched videos", "Refresh on the Mac, then sync.")
            case .started: ("No videos in progress", "Videos you start watching show up here.")
            case .watched: ("No watched videos", "Videos you finish show up here.")
            }
        }()
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.title3)
            Text(sub).font(.body).foregroundStyle(.secondary)
        }
        .padding(.vertical, 24)
    }
}

// MARK: - Context menus

private struct ChannelMenu: View {
    @Environment(\.modelContext) private var modelContext
    let channel: Channel

    var body: some View {
        Button {
            for v in channel.videos where v.watchPercentage < 100 {
                v.watchPercentage = 100
                v.watchedAt = .now
            }
        } label: {
            Label("Mark All as Watched", systemImage: "checkmark.circle")
        }

        Button(role: .destructive) {
            modelContext.delete(channel)
        } label: {
            Label("Remove Channel", systemImage: "trash")
        }
    }
}

private struct VideoMenu: View {
    let video: Video
    let allVideos: [Video]

    var body: some View {
        if video.lastPosition > 0 && video.watchPercentage < 90 {
            // The NavigationLink wrapping the row already resumes from
            // lastPosition; this is a self-documenting affordance, not a
            // separate code path.
            Text("Resumes at \(formatTimeTV(video.lastPosition))")
        }
        Button {
            video.watchPercentage = 100
            video.watchedAt = .now
            video.lastPosition = 0
        } label: {
            Label("Mark as Watched", systemImage: "checkmark.circle")
        }

        Button {
            for v in allVideos where v.publishedAt <= video.publishedAt && v.watchPercentage < 100 {
                v.watchPercentage = 100
                v.watchedAt = .now
            }
        } label: {
            Label("Mark Older as Watched", systemImage: "checkmark.circle.badge.questionmark")
        }

        if video.watchPercentage > 0 {
            Button {
                video.watchPercentage = 0
                video.watchedAt = nil
                video.lastPosition = 0
            } label: {
                Label("Mark as Unwatched", systemImage: "arrow.uturn.backward.circle")
            }
        }
    }
}

// MARK: - Tiles & rows

private struct ChannelTile: View {
    let channel: Channel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(channel.displayName)
                .font(.title3)
                .lineLimit(1)
            HStack {
                Text(channel.handle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if channel.unwatchedCount > 0 {
                    Text("\(channel.unwatchedCount) new")
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(.tint, in: Capsule())
                }
            }
        }
        .padding(20)
        .frame(width: 420, alignment: .leading)
    }
}

// MARK: - Channel videos

private struct ChannelVideosView: View {
    let channel: Channel

    private var videos: [Video] {
        channel.videos.sorted { $0.publishedAt > $1.publishedAt }
    }

    var body: some View {
        ScrollView {
            if videos.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text("No videos for \(channel.displayName)")
                        .font(.title2)
                    Text("Refresh on the Mac, then sync.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .padding(64)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                LazyVStack(alignment: .leading, spacing: 16) {
                    ForEach(videos) { video in
                        NavigationLink {
                            FullScreenPlayer(videoID: video.videoID, startAt: video.lastPosition, video: video)
                        } label: {
                            VideoRowTV(video: video, showChannel: false)
                        }
                        .buttonStyle(.card)
                        .contextMenu { VideoMenu(video: video, allVideos: videos) }
                    }
                }
                .padding(64)
            }
        }
        .navigationTitle(channel.displayName)
    }
}

private struct VideoRowTV: View {
    let video: Video
    var showChannel: Bool = false

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            if let thumbURL = video.thumbnailURL.flatMap(URL.init(string:)) {
                AsyncImage(url: thumbURL) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    Color.gray.opacity(0.2)
                }
                .frame(width: 320, height: 180)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(video.title)
                    .font(.title3)
                    .lineLimit(2)
                HStack(spacing: 16) {
                    if showChannel, let handle = video.channel?.handle {
                        Text(handle).foregroundStyle(.tint)
                    }
                    Text(video.publishedAt, style: .relative)
                    if video.duration > 0 {
                        if video.lastPosition > 0 && video.watchPercentage < 90 {
                            Text("\(formatTimeTV(video.lastPosition)) / \(formatTimeTV(video.duration))")
                        } else {
                            Text(formatTimeTV(video.duration))
                        }
                    }
                    if video.watchPercentage >= 90 {
                        Label("Watched", systemImage: "checkmark.circle.fill")
                    } else if video.watchPercentage > 0 {
                        Label("\(video.watchPercentage)%", systemImage: "play.circle")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private func formatTimeTV(_ seconds: Double) -> String {
    let s = Int(seconds)
    let h = s / 3600
    let m = (s % 3600) / 60
    let sec = s % 60
    return h > 0
        ? String(format: "%d:%02d:%02d", h, m, sec)
        : String(format: "%d:%02d", m, sec)
}

// MARK: - Search
//
// tvOS doesn't let apps bind to the Siri Remote's side mic button (system
// reserves it for Siri). What it does give us: a focused TextField with the
// on-screen keyboard up accepts mic-button dictation directly. So this view
// auto-focuses the field on appear; pressing select opens the keyboard and
// the side mic button dictates straight into it.

private struct SearchView: View {
    @StoredQuery(sort: \Video.publishedAt, order: .reverse) private var allVideos: [Video]
    @State private var searchText: String = ""
    @FocusState private var fieldFocused: Bool

    private var filtered: [Video] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return [] }
        return allVideos.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                TextField("Search videos", text: $searchText)
                    .focused($fieldFocused)
                    .font(.title2)
                    .padding(.vertical, 8)

                if searchText.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Filter by title")
                            .font(.title3)
                        Text("Press select to open the keyboard, then hold the mic button on the Siri Remote to dictate.")
                            .font(.body)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 16)
                } else if filtered.isEmpty {
                    Text("No videos match \u{201C}\(searchText)\u{201D}.")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .padding(.top, 16)
                } else {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(filtered) { video in
                            NavigationLink {
                                FullScreenPlayer(videoID: video.videoID, startAt: video.lastPosition, video: video)
                            } label: {
                                VideoRowTV(video: video, showChannel: true)
                            }
                            .buttonStyle(.card)
                            .contextMenu { VideoMenu(video: video, allVideos: allVideos) }
                        }
                    }
                }
            }
            .padding(64)
        }
        .navigationTitle("Search")
        .onAppear { fieldFocused = true }
    }
}

// MARK: - Player

private struct FullScreenPlayer: View {
    let videoID: String
    let startAt: Double
    // When non-nil, JS position reports persist back to SwiftData like macOS.
    // Test-video link passes nil and stays read-only.
    let video: Video?

    var body: some View {
        WebPlayerView(
            videoID: videoID,
            maximized: true,
            startAt: startAt,
            onPositionUpdate: video.map { v in
                { position, duration in
                    v.lastPosition = position
                    v.duration = duration
                    v.watchPercentage = min(Int(position / duration * 100), 100)
                    v.watchedAt = .now
                }
            }
        )
        .ignoresSafeArea()
        .toolbar(.hidden, for: .navigationBar)
    }
}
#endif
