import AVKit
import Combine
import SwiftUI

private let videoPlaybackRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

@MainActor
final class VideoLibraryModel: ObservableObject {
    @Published var folders: [VideoFolder] = []
    @Published var chats: [MusicChat] = []
    @Published var folderID = 0
    @Published var isLoading = false
    @Published var errorMessage: String?
    let service: TelegramService
    let accountID: String
    private var generation = UUID()
    private var folderKey: String { "video.folder.\(accountID)" }

    init(service: TelegramService, accountID: String) {
        self.service = service
        self.accountID = accountID
    }

    func load() async {
        isLoading = true
        errorMessage = nil
        do {
            folders = try await service.videoFolders()
            try Task.checkCancellation()
            let saved = UserDefaults.standard.object(forKey: folderKey) as? Int
            if let saved, saved == 0 || folders.contains(where: { $0.id == saved }) { folderID = saved }
            else { folderID = folders.first(where: { $0.title.contains("影视") || $0.title.contains("影視") })?.id ?? 0 }
            await selectFolder(folderID)
        } catch is CancellationError { isLoading = false }
        catch { errorMessage = UserFacingError.message(for: error); isLoading = false }
    }

    func selectFolder(_ id: Int) async {
        let requestID = UUID()
        generation = requestID
        folderID = id
        chats = []
        errorMessage = nil
        isLoading = true
        UserDefaults.standard.set(id, forKey: folderKey)
        do {
            let values = try await service.videoChats(folderID: id == 0 ? nil : id)
            try Task.checkCancellation()
            guard generation == requestID else { return }
            chats = values
        } catch is CancellationError { }
        catch { if generation == requestID { errorMessage = UserFacingError.message(for: error) } }
        if generation == requestID { isLoading = false }
    }
}

struct VideoLibraryView: View {
    @StateObject var library: VideoLibraryModel
    @ObservedObject var musicPlayer: AudioPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filteredChats: [MusicChat] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return keyword.isEmpty ? library.chats : library.chats.filter { $0.title.localizedStandardContains(keyword) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Telegram folder", selection: Binding(
                    get: { library.folderID },
                    set: { id in Task { await library.selectFolder(id) } }
                )) {
                    Text("All chats").tag(0)
                    ForEach(library.folders) { folder in Text(folder.title).tag(folder.id) }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
                .padding(.vertical, 4)
                VideoConnectionStatusView(service: library.service)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.bottom, 4)
                if library.isLoading { ProgressView().padding() }
                if let error = library.errorMessage {
                    Text(error).foregroundStyle(.red).padding()
                    Button("Retry") { Task { await library.load() } }
                }
                List(filteredChats) { chat in
                    NavigationLink {
                        VideoChannelView(service: library.service, accountID: library.accountID, chat: chat, musicPlayer: musicPlayer)
                    } label: {
                        Label(chat.title, systemImage: chat.symbolName)
                    }
                }
                if !library.isLoading, library.errorMessage == nil, filteredChats.isEmpty {
                    Text(library.chats.isEmpty ? "No chats in this folder." : "No matching channels.")
                        .foregroundStyle(.secondary).padding()
                }
            }
            .navigationTitle("Videos")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search channels")
            #else
            .searchable(text: $query, prompt: "Search channels")
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await library.load() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(library.isLoading)
                        .accessibilityLabel("Refresh")
                }
            }
        }
        .task { await library.load() }
        #if os(macOS)
        .frame(minWidth: 700, minHeight: 560)
        .background { VideoLibraryWindowConfiguration() }
        #endif
    }
}

enum TelegramConnectionStatus: String {
    case ready = "connectionStateReady"
    case waitingForNetwork = "connectionStateWaitingForNetwork"
    case connectingToProxy = "connectionStateConnectingToProxy"
    case updating = "connectionStateUpdating"
    case connecting

    var message: LocalizedStringKey {
        switch self {
        case .ready: return "Connected to Telegram"
        case .waitingForNetwork: return "Waiting for network…"
        case .connectingToProxy: return "Connecting to proxy…"
        case .updating: return "Updating Telegram…"
        case .connecting: return "Connecting to Telegram…"
        }
    }

    var symbol: String {
        switch self {
        case .ready: return "circle.fill"
        case .waitingForNetwork: return "exclamationmark.circle.fill"
        default: return "arrow.clockwise.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .ready: return .green
        case .waitingForNetwork: return .orange
        default: return .secondary
        }
    }
}

struct VideoConnectionStatusView: View {
    let service: TelegramService
    @State private var status = TelegramConnectionStatus.connecting

    var body: some View {
        HStack(spacing: 6) {
            if status == .ready {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(status.message).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .task {
            // TDLib pushes changes; no timer or additional network probes are needed.
            let updates = await service.connectionStateUpdates()
            for await value in updates {
                guard !Task.isCancelled else { return }
                status = TelegramConnectionStatus(rawValue: value) ?? .connecting
            }
        }
    }
}

#if os(macOS)
private struct VideoLibraryWindowConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowView() }

    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // This browsing sheet has no pending edits, so it should allow
            // normal application termination from the Dock or Command-Q.
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
}
#endif

private struct VideoChannelView: View {
    let service: TelegramService
    let accountID: String
    let chat: MusicChat
    @ObservedObject var musicPlayer: AudioPlayer
    @AppStorage("video.prefer1080p") private var prefer1080p = true
    @State private var choices: [String: VideoPlaybackChoice] = [:]
    @State private var failedLookups: Set<String> = []
    @State private var checkingVideoIDs: Set<String> = []
    @State private var commentLookupGeneration = UUID()
    @State private var items: [VideoItem] = []
    @State private var visibleIDs: Set<String> = []
    @State private var loadedQuery: String?
    @State private var pageGeneration = UUID()
    @State private var cursor = VideoChannelCursor()
    @State private var pageTask: Task<Void, Never>?
    @State private var query = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var selectedVideo: VideoItem?
    @State private var generation = UUID()

    var body: some View {
        List {
            ForEach(items) { video in
                let choice = prefer1080p ? choices[video.id] : nil
                let displayedVideo = choice?.selected ?? video
                Button {
                    musicPlayer.pause()
                    #if os(macOS)
                    VideoPlaybackWindow.shared.open(service: service, original: video, accountID: accountID, musicPlayer: musicPlayer, playlist: VideoPlaylist(items))
                    #else
                    selectedVideo = video
                    #endif
                } label: {
                    HStack(spacing: 12) {
                        thumbnail(displayedVideo)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(displayedVideo.title).lineLimit(2).foregroundStyle(.primary)
                            HStack(spacing: 0) {
                                // Use the channel post's date, even when its reply supplies the video.
                                if let date = video.date {
                                    Text(date, format: .dateTime.month().day())
                                    Text(" · ")
                                }
                                Text("\(DisplayFormat.duration(displayedVideo.duration)) · \(DisplayFormat.fileSize(displayedVideo.size))")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            videoSource(video, choice: choice)
                        }
                    }
                }
                .buttonStyle(.plain)
                .onAppear { visibleIDs.insert(video.id) }
                .onDisappear { visibleIDs.remove(video.id) }
            }
            if isLoading { ProgressView() }
            if let errorMessage, !isLoading, loadedQuery == query {
                Text(errorMessage).foregroundStyle(.red)
                Button("Retry") { pageTask = Task { await load(reset: false) } }
            }
            if !cursor.available.isEmpty, !isLoading, loadedQuery == query {
                Button("Load more") { pageTask = Task { await loadMore() } }
            }
            if items.isEmpty, cursor.pending.isEmpty, !isLoading, errorMessage == nil {
                Text("No videos found.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(chat.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { VideoConnectionStatusView(service: service) }
        }
        .searchable(text: $query)
        .onDisappear { pageTask?.cancel() }
        .task(id: query) {
            pageTask?.cancel()
            // Cancel old searches before replacing the channel's results.
            do { if !query.isEmpty { try await Task.sleep(for: .milliseconds(300)) } }
            catch { return }
            await load(reset: true)
        }
        .task(id: commentLookupKey) {
            guard !Task.isCancelled else { return }
            let requestID = UUID()
            commentLookupGeneration = requestID
            checkingVideoIDs = []
            defer { if commentLookupGeneration == requestID { checkingVideoIDs = [] } }
            guard prefer1080p, !isLoading, selectedVideo == nil, loadedQuery == query else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            let pending = items.filter { visibleIDs.contains($0.id) && !$0.is1080p && choices[$0.id] == nil && !failedLookups.contains($0.id) }
            let service = service
            // Limit speculative comment traffic to visible rows.
            await withTaskGroup(of: (String, VideoPlaybackChoice?).self) { group in
                var nextIndex = min(2, pending.count)
                for video in pending.prefix(nextIndex) {
                    checkingVideoIDs.insert(video.id)
                    group.addTask {
                        do { return (video.id, try await service.videoPlaybackChoice(for: video, prefer1080p: true)) }
                        catch { return (video.id, nil) }
                    }
                }
                while let (id, choice) = await group.next() {
                    // A replaced search must not publish results into its successor.
                    guard !Task.isCancelled, commentLookupGeneration == requestID else {
                        group.cancelAll()
                        return
                    }
                    checkingVideoIDs.remove(id)
                    if let choice { choices[id] = choice }
                    else { failedLookups.insert(id) }
                    if nextIndex < pending.count {
                        let video = pending[nextIndex]
                        nextIndex += 1
                        checkingVideoIDs.insert(video.id)
                        group.addTask {
                            do { return (video.id, try await service.videoPlaybackChoice(for: video, prefer1080p: true)) }
                            catch { return (video.id, nil) }
                        }
                    }
                }
            }
        }
        .refreshable { await load(reset: true) }
        #if os(iOS)
        // Present playback directly over the library instead of stacking sheets.
        .fullScreenCover(item: $selectedVideo) { video in
            VideoPlaybackView(service: service, original: video, accountID: accountID, musicPlayer: musicPlayer, playlist: VideoPlaylist(items))
        }
        #elseif !os(macOS)
        .sheet(item: $selectedVideo) { video in
            VideoPlaybackView(service: service, original: video, accountID: accountID, musicPlayer: musicPlayer, playlist: VideoPlaylist(items))
        }
        #endif
    }

    private var commentLookupKey: String {
        "\(pageGeneration):\(prefer1080p):\(isLoading):\(selectedVideo != nil):\(query):" + visibleIDs.sorted().joined(separator: ",")
    }

    @ViewBuilder private func videoSource(_ video: VideoItem, choice: VideoPlaybackChoice?) -> some View {
        Group {
            if let choice, choice.selected.id != choice.original.id {
                Text("1080P from comments").foregroundStyle(.green)
            } else if prefer1080p, !video.is1080p {
                if failedLookups.contains(video.id) || choice?.commentsUnavailable == true {
                    Text("Comments unavailable. Using channel original.").foregroundStyle(.secondary)
                } else if choice != nil {
                    Text("No matching 1080P found. Using channel original.").foregroundStyle(.secondary)
                } else if checkingVideoIDs.contains(video.id) {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.small)
                        Text("Checking comments for 1080P…").foregroundStyle(.secondary)
                    }
                } else {
                    Text("Waiting to check comments for 1080P…").foregroundStyle(.secondary)
                }
            } else { Text("Channel original").foregroundStyle(.secondary) }
        }
        .font(.caption)
    }

    @ViewBuilder private func thumbnail(_ video: VideoItem) -> some View {
        Group {
            #if os(macOS)
            if let data = video.thumbnail, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFill()
            } else { Image(systemName: "play.rectangle.fill").resizable().scaledToFit().padding(12) }
            #else
            if let data = video.thumbnail, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else { Image(systemName: "play.rectangle.fill").resizable().scaledToFit().padding(12) }
            #endif
        }
        .frame(width: 100, height: 60).clipped().cornerRadius(6)
    }

    private func load(reset: Bool) async {
        await loadPage(reset: reset, advancing: false)
    }

    private func loadMore() async {
        await loadPage(reset: false, advancing: true)
    }

    private func loadPage(reset: Bool, advancing: Bool) async {
        guard !Task.isCancelled, reset || loadedQuery == query else { return }
        let requestedQuery = query
        if isLoading && loadedQuery == requestedQuery { return }
        let requestID = UUID()
        generation = requestID
        if loadedQuery != requestedQuery {
            items = []
            choices = [:]
            failedLookups = []
            loadedQuery = requestedQuery
        }
        if reset {
            cursor = VideoChannelCursor()
            pageGeneration = requestID
        }
        isLoading = true
        if !advancing { errorMessage = nil }
        defer { if generation == requestID { isLoading = false } }
        let chatID = chat.peerID
        let service = service
        let accountID = accountID
        PlaybackDiagnostics.log("video_channel_load_start request=\(requestID) chat=\(chatID) reset=\(reset)")
        if reset, requestedQuery.isEmpty, items.isEmpty {
            let cached = await service.cachedVideoList(in: chatID, expectedAccountID: accountID)
            guard !Task.isCancelled, generation == requestID, query == requestedQuery else { return }
            if !cached.isEmpty {
                items = cached
                PlaybackDiagnostics.log("video_channel_cache_hit chat=\(chatID) count=\(cached.count)")
            }
        }
        // Each filter owns its cursor and replaces only its own cached rows.
        // Publish as results arrive, including document-only channels.
        var documentTimedOut = false
        await withTaskGroup(of: (VideoListSource, Result<VideoPage, Error>).self) { group in
            let offsets = cursor.offsets
            for source in (advancing ? cursor.available : cursor.pending) {
                guard let offset = offsets[source] else { continue }
                group.addTask {
                    do {
                        let page = try await service.videoSearch(in: chatID, offsetID: offset, query: requestedQuery,
                                                                 source: source, expectedAccountID: accountID)
                        return (source, .success(page))
                    } catch { return (source, .failure(error)) }
                }
            }
            for await (source, result) in group {
                guard !Task.isCancelled, generation == requestID, query == requestedQuery else {
                    group.cancelAll()
                    return
                }
                switch result {
                case .success(let page):
                    if offsets[source] == 0 {
                        items.removeAll { $0.isVideoDocument == (source == .document) }
                        choices = choices.filter { id, _ in items.contains { $0.id == id } }
                        failedLookups.formIntersection(items.map(\.id))
                    }
                    items = VideoChannelCursor.combine(items, page.items)
                    cursor.accept(page, from: source)
                    PlaybackDiagnostics.log("video_channel_preview request=\(requestID) filter=\(source.rawValue) count=\(items.count)")
                case .failure(let error):
                    if source == .document { documentTimedOut = (error as? URLError)?.code == .timedOut }
                    cursor.failed.insert(source)
                    errorMessage = UserFacingError.message(for: error)
                    PlaybackDiagnostics.log("video_channel_load_failed request=\(requestID) filter=\(source.rawValue)", error: error)
                }
            }
        }
        guard !Task.isCancelled, generation == requestID, query == requestedQuery else { return }
        if cursor.failed == [.document], !items.isEmpty, documentTimedOut {
            errorMessage = localizedUI("Some videos loaded, but the document search timed out. Retry to load the remaining videos.")
        }
        PlaybackDiagnostics.log("video_channel_load_complete request=\(requestID) count=\(items.count)")
    }
}

#if os(iOS) || os(macOS)
private struct VideoTransferSpeed: View {
    @ObservedObject var playback: VideoPlaybackModel
    @State private var speed: Double = 0

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.down")
            Text(verbatim: speed >= 1_000_000 ? String(format: "%.1f MB/s", speed / 1_000_000)
                                              : String(format: "%.0f KB/s", speed / 1_000))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .fixedSize()
        .task(id: playback.session) {
            speed = 0
            guard let token = playback.session else { return }
            var previous = await playback.downloadedSize(for: token)
            var last = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                let current = await playback.downloadedSize(for: token)
                guard !Task.isCancelled, playback.session == token else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let current, let previous, now > last {
                    speed = Double(max(0, current - previous)) / (now - last)
                } else { speed = 0 }
                previous = current
                last = now
            }
        }
    }
}

#if os(macOS)
private struct VideoEpisodeControls: View {
    @ObservedObject var playback: VideoPlaybackModel
    let playlist: VideoPlaylist
    let select: (VideoItem) -> Void
    @State private var showingPlaylist = false
    @State private var volume: Float = 1
    @State private var muted = false
    @State private var pinned = false

    var body: some View {
        HStack(spacing: 0) {
            stepButton(-1, icon: "backward.end.fill", title: "Previous episode")
            stepButton(1, icon: "forward.end.fill", title: "Next episode")
            Button { showingPlaylist.toggle() } label: {
                Image(systemName: "list.bullet").frame(width: 40, height: 40)
            }
            .accessibilityLabel("Video playlist")
            .help("Video playlist")
            .popover(isPresented: $showingPlaylist) {
                VideoPlaylistPanel(playback: playback, playlist: playlist, showingPlaylist: $showingPlaylist, select: select)
            }
            Button {
                if volume == 0 { playback.player.volume = 1 }
                playback.player.isMuted = volume > 0 && !muted
            } label: {
                Image(systemName: muted || volume == 0 ? "speaker.slash.fill" : volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
                    .frame(width: 40, height: 40)
            }
            .accessibilityLabel(muted || volume == 0 ? Text("Unmute") : Text("Mute"))
            Slider(value: Binding(get: { muted ? 0 : volume }, set: { value in
                playback.player.volume = value
                playback.player.isMuted = false
            }), in: 0...1)
            .frame(minWidth: 64, idealWidth: 100, maxWidth: 120)
            .accessibilityLabel("Volume")
            Button {
                pinned.toggle()
                VideoPlaybackWindow.shared.setPinned(pinned)
            } label: {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.accentColor : Color.primary)
                    .frame(width: 40, height: 40)
            }
            .accessibilityLabel("Pin window on top")
            .help("Pin window on top")
            Button { VideoPlaybackWindow.shared.toggleFullScreen() } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 32, height: 40)
            }
            .accessibilityLabel("Full screen")
            .help("Full screen")
        }
        .buttonStyle(.plain)
        // Reflect volume changes from AVKit's own controls as well.
        .onReceive(playback.player.publisher(for: \.volume).receive(on: DispatchQueue.main)) { value in
            if volume != value { volume = value }
        }
        .onReceive(playback.player.publisher(for: \.isMuted).receive(on: DispatchQueue.main)) { value in
            if muted != value { muted = value }
        }
    }

    private func stepButton(_ step: Int, icon: String, title: LocalizedStringKey) -> some View {
        let target = playlist.neighbor(of: playback.original, by: step)
        return Button { if let target { select(target) } } label: {
            Image(systemName: icon).frame(width: 40, height: 40)
        }
        .disabled(target == nil)
        .opacity(target == nil ? 0.35 : 1)
        .accessibilityLabel(Text(title))
        .help(Text(title))
    }
}
#endif

private struct VideoPlaylistPanel: View {
    @ObservedObject var playback: VideoPlaybackModel
    let playlist: VideoPlaylist
    @Binding var showingPlaylist: Bool
    let select: (VideoItem) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Video playlist").font(.headline)
                Spacer()
                Button("Done") { showingPlaylist = false }
            }.padding()
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(playlist.items) { video in
                            let active = video.id == playback.original.id
                            Button {
                                showingPlaylist = false
                                if !active { select(video) }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: active ? "play.fill" : "film")
                                        .frame(width: 18)
                                    Text(video.title).lineLimit(2).multilineTextAlignment(.leading)
                                    Spacer(minLength: 4)
                                    Text(DisplayFormat.duration(video.duration)).font(.caption.monospacedDigit())
                                }
                                .padding(10)
                                .background(active ? Color.accentColor.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(video.id)
                        }
                    }.padding(8)
                }
                .onAppear { proxy.scrollTo(playback.original.id, anchor: .center) }
            }
        }
        #if os(macOS)
        .frame(width: 380, height: 360)
        #endif
    }
}
#endif

private struct VideoPlaybackView: View {
    private let playlist: VideoPlaylist
    @StateObject private var playback: VideoPlaybackModel
    @ObservedObject private var musicPlayer: AudioPlayer
    @AppStorage("video.prefer1080p") private var prefer1080p = true
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    @Environment(\.isPresented) private var isPresented
    @StateObject private var controls = IOSVideoControls()
    #endif
    @State private var started = false
    @State private var showingVideoInfo = false

    init(service: TelegramService, original: VideoItem, accountID: String, musicPlayer: AudioPlayer, playlist: VideoPlaylist) {
        self.playlist = playlist
        self.musicPlayer = musicPlayer
        _playback = StateObject(wrappedValue: VideoPlaybackModel(service: service, original: original, accountID: accountID))
    }

    #if os(macOS)
    init(playback: VideoPlaybackModel, musicPlayer: AudioPlayer, playlist: VideoPlaylist) {
        self.playlist = playlist
        self.musicPlayer = musicPlayer
        _playback = StateObject(wrappedValue: playback)
    }
    #endif

    #if os(iOS) || os(macOS)
    private var videoInfoButton: some View {
        Button { showingVideoInfo.toggle() } label: {
            Image(systemName: showingVideoInfo ? "info.circle.fill" : "info.circle")
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .padding(6)
                .background(.black.opacity(0.55), in: Circle())
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Video information")
        .help("Video information")
    }

    @ViewBuilder private var videoInfoBadges: some View {
        if showingVideoInfo {
            let labels = playback.videoInfo.isEmpty ? [localizedUI("Video information unavailable")] : playback.videoInfo
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(labels, id: \.self) { label in
                        Text(verbatim: label)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(Color(white: 0.12).opacity(0.92), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    #endif

    #if os(macOS)
    private var episodeControls: some View {
        VideoEpisodeControls(playback: playback, playlist: playlist) { video in
            musicPlayer.pause()
            playback.select(video, prefer1080p: prefer1080p)
            VideoPlaybackWindow.shared.didSelect(video)
        }
    }
    #endif

    private func closePlayback() {
        #if os(iOS)
        controls.restoreOrientation()
        playback.stop()
        #endif
        dismiss()
    }

    var body: some View {
        playbackContent
        .task {
            guard !started, !Task.isCancelled else { return }
            started = true
            playback.start(prefer1080p: prefer1080p)
        }
        #if os(iOS)
        .onDisappear {
            controls.finishBoost()
            PlaybackDiagnostics.log("video_view_disappear presented=\(isPresented)")
            if !isPresented {
                controls.restoreOrientation()
                playback.stop()
            }
        }
        .onChange(of: isPresented) { presented in
            // Also clean up when the cover is dismissed by its presenting view.
            if !presented {
                controls.restoreOrientation()
                playback.stop()
            }
        }
        #elseif !os(macOS)
        .onDisappear { playback.stop() }
        #endif
        .onChange(of: musicPlayer.isPlaying) { playing in
            if playing { playback.pause() }
        }
        .onReceive(playback.player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
            // Pausing an already paused music player publishes another view
            // update and can repeatedly re-enter this KVO subscription.
            if status == .playing, musicPlayer.isPlaying || musicPlayer.isLoading { musicPlayer.pause() }
        }
        #if os(iOS)
        .onChange(of: scenePhase) { phase in
            // AVKit starts PiP before moving the app into the background.
            // Keep its resource loader playing while the floating video is active.
            if phase != .active { controls.finishBoost() }
            if phase == .background {
                controls.restoreBrightness()
                if !controls.pipActive { playback.pause() }
            }
        }
        #elseif !os(macOS)
        .onChange(of: scenePhase) { phase in
            if phase != .active { playback.pause() }
        }
        #endif
    }

    #if os(iOS)
    private func selectEpisode(_ video: VideoItem) {
        controls.showingPlaylist = false
        controls.show()
        guard video.id != playback.original.id else { return }
        controls.finishBoost()
        controls.scrubbing = nil
        musicPlayer.pause()
        playback.select(video, prefer1080p: prefer1080p)
    }

    private func control(_ symbol: String, _ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button {
            controls.interaction += 1
            action()
        } label: {
            Image(systemName: symbol).frame(width: 42, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
    }

    private var videoHeader: some View {
        HStack(spacing: 2) {
            control(controls.fullScreen ? "chevron.left" : "xmark", controls.fullScreen ? "Exit full screen" : "Done") {
                if controls.fullScreen { controls.toggleFullScreen() }
                else { closePlayback() }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(playback.original.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if let choice = playback.choice {
                    Group {
                        if choice.selected.id != choice.original.id { Text("Playing 1080P from comments") }
                        else if choice.commentsUnavailable { Text("Comments unavailable. Playing the original video.") }
                        else { Text("Playing the original video") }
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VideoTransferSpeed(playback: playback)
            if playback.softwareLayer == nil && (controls.pipPossible || controls.pipActive) {
                control(controls.pipActive ? "pip.exit" : "pip.enter", "Picture in Picture") { controls.togglePiP() }
            }
            Menu {
                Button("Play original video") { playback.start(prefer1080p: false, playOriginal: true) }
            } label: {
                Image(systemName: "ellipsis.circle").frame(width: 40, height: 44)
            }
            .accessibilityLabel("Play original video")
        }
        .padding(.horizontal, 6).padding(.top, 4).padding(.bottom, 18)
        .background(LinearGradient(colors: [.black.opacity(0.85), .clear], startPoint: .top, endPoint: .bottom))
    }

    private var videoTimeline: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let duration = playback.player.currentItem?.duration.seconds ?? 0
            let end = duration.isFinite && duration > 0 ? duration : 0
            let time = controls.scrubbing ?? playback.seekPosition
            let position = time.isFinite ? min(end, max(0, time)) : 0
            HStack(spacing: 10) {
                Text(DisplayFormat.duration(position))
                Slider(value: Binding(get: { position }, set: { controls.scrubbing = $0 }),
                       in: 0...max(1, end)) { editing in
                    controls.adjusting = editing
                    if !editing, let target = controls.scrubbing {
                        controls.seek(target)
                        controls.scrubbing = nil
                    }
                }
                .disabled(end == 0)
                .accessibilityLabel("Playback position")
                Text(DisplayFormat.duration(end))
            }
            .monospacedDigit().font(.caption)
        }
    }

    private var videoFooter: some View {
        VStack(spacing: 2) {
            videoInfoBadges
            videoTimeline
            HStack(spacing: 0) {
                videoInfoButton
                control(controls.muted || controls.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                        controls.muted || controls.volume == 0 ? "Unmute" : "Mute") {
                    if controls.volume == 0 { controls.setVolume(1) }
                    else { playback.player.isMuted.toggle() }
                }
                Slider(value: Binding(get: { controls.muted ? 0 : controls.volume }, set: { controls.setVolume($0) }),
                       in: 0...1) { controls.adjusting = $0 }
                    .frame(minWidth: 48, maxWidth: 120)
                    .accessibilityLabel("Volume")
                Spacer(minLength: 4)
                Menu {
                    ForEach(videoPlaybackRates, id: \.self) { rate in
                        Button {
                            controls.setSpeed(rate)
                        } label: {
                            if rate == controls.speed { Label("\(rate)×", systemImage: "checkmark") }
                            else { Text(verbatim: "\(rate)×") }
                        }
                    }
                } label: {
                    Text(verbatim: String(format: "%g×", controls.speed))
                        .font(.subheadline.bold()).frame(minWidth: 52, minHeight: 44)
                }
                .accessibilityLabel("Playback speed")
                control("list.bullet", "Video playlist") { controls.showingPlaylist = true }
                control(controls.fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                        controls.fullScreen ? "Exit full screen" : "Full screen") { controls.toggleFullScreen() }
            }
        }
        .padding(.horizontal, 12).padding(.top, 18)
        .background(LinearGradient(colors: [.clear, .black.opacity(0.9)], startPoint: .top, endPoint: .bottom))
    }

    private var transport: some View {
        let previous = playlist.neighbor(of: playback.original, by: -1)
        let next = playlist.neighbor(of: playback.original, by: 1)
        let active = controls.playing || playback.isBuffering
        return HStack(spacing: 18) {
            control("backward.end.fill", "Previous episode") { if let previous { selectEpisode(previous) } }
                .disabled(previous == nil).opacity(previous == nil ? 0.35 : 1)
            Button { controls.togglePlayback() } label: {
                ZStack {
                    Circle().fill(.black.opacity(0.5)).frame(width: 60, height: 60)
                    if playback.isBuffering { ProgressView().controlSize(.large) }
                    else { Image(systemName: active ? "pause.fill" : "play.fill").font(.title) }
                }
            }
            .accessibilityLabel(active ? Text("Pause") : Text("Play"))
            .disabled(playback.isLoading)
            control("forward.end.fill", "Next episode") { if let next { selectEpisode(next) } }
                .disabled(next == nil).opacity(next == nil ? 0.35 : 1)
        }
        .font(.title2)
        .shadow(radius: 3)
    }

    private var iosPlayback: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            IOSVideoSurfaceView(playback: playback, controls: controls, softwareLayer: playback.softwareLayer)
                .ignoresSafeArea(.container, edges: controls.fullScreen ? .all : .horizontal)
            if controls.visible && !controls.showingPlaylist {
                if !controls.locked {
                    VStack(spacing: 0) {
                        videoHeader
                        Spacer(minLength: 0)
                        videoFooter
                    }
                    if playback.errorMessage == nil && !playback.isLoading { transport }
                }
                HStack {
                    Spacer()
                    control(controls.locked ? "lock.fill" : "lock.open", controls.locked ? "Unlock" : "Lock controls") {
                        controls.locked.toggle()
                        controls.show()
                    }
                    .background(.black.opacity(0.5), in: Circle())
                }.padding(.trailing, 8)
            }
            if let error = playback.errorMessage {
                VStack(spacing: 10) {
                    Text(error).multilineTextAlignment(.center).lineLimit(3)
                    Button("Retry") { playback.start(prefer1080p: prefer1080p, playOriginal: playback.usingOriginal) }
                        .buttonStyle(.borderedProminent).tint(.red)
                }
                .padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 48)
            } else if playback.isLoading || (playback.isBuffering && (!controls.visible || controls.locked)) {
                ProgressView(playback.isLoading ? "Preparing video…" : "Buffering video…")
                    .padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .allowsHitTesting(false)
            }
            if let feedback = controls.feedback {
                Text(verbatim: feedback).monospacedDigit().padding(12)
                    .background(.black.opacity(0.8), in: Capsule()).allowsHitTesting(false)
            }
            if controls.showingPlaylist {
                Color.black.opacity(0.45).ignoresSafeArea().onTapGesture {
                    controls.showingPlaylist = false
                    controls.show()
                }
                GeometryReader { geometry in
                    VideoPlaylistPanel(playback: playback, playlist: playlist, showingPlaylist: $controls.showingPlaylist,
                                       select: { selectEpisode($0) })
                        .frame(width: min(360, geometry.size.width * 0.85), height: geometry.size.height)
                        .background(.ultraThinMaterial)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeOut(duration: 0.2), value: controls.showingPlaylist)
        .foregroundStyle(.white).tint(.white).buttonStyle(.plain)
        .preferredColorScheme(.dark).statusBarHidden()
        .persistentSystemOverlays(controls.fullScreen && !controls.visible ? .hidden : .automatic)
        .onChange(of: showingVideoInfo) { _ in controls.show() }
        .onChange(of: controls.showingPlaylist) { _ in controls.show() }
        .onChange(of: controls.adjusting) { _ in controls.show() }
        .onChange(of: playback.errorMessage) { error in
            if error != nil { controls.locked = false; controls.show() }
        }
        .task(id: controls.interaction) {
            guard controls.visible, !controls.showingPlaylist, !controls.adjusting,
                  !UIAccessibility.isVoiceOverRunning else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            if (controls.playing || controls.locked) && !controls.adjusting && !controls.showingPlaylist {
                controls.visible = false
            }
        }
    }
    #endif

    @ViewBuilder private var playbackContent: some View {
        #if os(iOS)
        iosPlayback
        #elseif os(macOS)
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if let layer = playback.softwareLayer {
                    SoftwareVideoSurface(layer: layer)
                }
                VideoSurfaceView(player: playback.player, audioOnly: playback.softwareLayer != nil)
                    .frame(height: playback.softwareLayer == nil ? nil : 48)
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
                .overlay {
                    // Playback feedback overlays the picture so buffering never resizes it.
                    Group {
                        if let error = playback.errorMessage {
                            VStack(spacing: 12) {
                                Text(error).multilineTextAlignment(.center)
                                Button("Retry") { playback.start(prefer1080p: prefer1080p, playOriginal: playback.usingOriginal) }
                                    .buttonStyle(.borderedProminent)
                            }
                            .padding(16)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                            .padding(16)
                        } else if playback.isLoading || playback.isBuffering {
                            ProgressView(playback.isLoading ? "Preparing video…" : "Buffering video…")
                                .padding(16)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                                .allowsHitTesting(false)
                        }
                    }
                    .environment(\.colorScheme, .dark)
                }
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 4) {
                        videoInfoBadges.padding(.leading, 6).allowsHitTesting(false)
                        videoInfoButton
                    }
                    .padding(6)
                }
            Divider()
            HStack(spacing: 12) {
                episodeControls
                if let choice = playback.choice {
                    Group {
                        if choice.selected.id != choice.original.id {
                            Text("1080P from comments")
                        } else if choice.commentsUnavailable {
                            Text("Comments unavailable. Playing the original video.")
                        } else {
                            Text("Channel original")
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                VideoTransferSpeed(playback: playback)
                Button("Play original video") { playback.start(prefer1080p: false, playOriginal: true) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(minHeight: 40)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        #else
        NavigationStack {
            VStack(spacing: 12) {
                VideoPlayer(player: playback.player).frame(minHeight: 220)
                if playback.isLoading { ProgressView("Preparing video…") }
                else if playback.isBuffering { ProgressView("Buffering video…") }
                if let choice = playback.choice {
                    if choice.selected.id != choice.original.id {
                        Text("Playing 1080P from comments").foregroundStyle(.secondary)
                    } else if choice.commentsUnavailable {
                        Text("Comments unavailable. Playing the original video.").foregroundStyle(.secondary)
                    } else { Text("Playing the original video").foregroundStyle(.secondary) }
                    Text(choice.selected.title).font(.callout).lineLimit(2)
                }
                if let error = playback.errorMessage {
                    Text(error).foregroundStyle(.red)
                    Button("Retry") { playback.start(prefer1080p: prefer1080p, playOriginal: playback.usingOriginal) }
                }
                HStack {
                    Button("Play original video") { playback.start(prefer1080p: false, playOriginal: true) }
                }
            }
            .padding()
            .navigationTitle("Video playback")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { closePlayback() } } }
        }
        .frame(minWidth: 760, minHeight: 540)
        #endif
    }
}

#if os(iOS)
@MainActor
private final class IOSVideoControls: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate {
    @Published var visible = true
    @Published var locked = false
    @Published var fullScreen = false
    @Published var showingPlaylist = false
    @Published var playing = false
    @Published var pipActive = false
    @Published var pipPossible = false
    @Published var feedback: String?
    @Published var volume: Float = 1
    @Published var muted = false
    @Published var speed: Float = 1
    @Published var scrubbing: Double?
    @Published var interaction = 0
    @Published var adjusting = false
    weak var surface: IOSVideoSurface?
    private var pip: AVPictureInPictureController?
    private var observations = Set<AnyCancellable>()
    private var feedbackTask: Task<Void, Never>?
    private weak var playbackScene: UIWindowScene?
    private var previousOrientation: UIInterfaceOrientationMask?
    private var originalBrightness: CGFloat?
    private weak var screen: UIScreen?
    private var boosting = false

    func attach(_ surface: IOSVideoSurface) {
        self.surface = surface
        let player = surface.playback.player
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)
            .sink { [weak self, weak surface] status in
                guard let self else { return }
                self.playing = status != .paused
                if self.playing { self.interaction += 1 }
                else if surface?.playback.isBuffering == false { self.show() }
            }.store(in: &observations)
        player.publisher(for: \.volume).receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.volume = $0 }.store(in: &observations)
        player.publisher(for: \.isMuted).receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.muted = $0 }.store(in: &observations)
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let controller = AVPictureInPictureController(playerLayer: surface.playerLayer) else { return }
        pip = controller
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.publisher(for: \.isPictureInPicturePossible).receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.pipPossible = $0 }.store(in: &observations)
    }

    func detach() {
        finishBoost()
        observations.removeAll()
        feedbackTask?.cancel()
        pip?.delegate = nil
        pip?.stopPictureInPicture()
        pip = nil
        restoreOrientation()
        restoreBrightness()
        surface = nil
    }

    func updatePiP(software: Bool) {
        // The native PiP source only sees the AVPlayer layer, not software frames.
        pip?.canStartPictureInPictureAutomaticallyFromInline = !software
        if software && pipActive { pip?.stopPictureInPicture() }
    }

    func togglePiP() {
        if pipActive { pip?.stopPictureInPicture() }
        else if pipPossible { pip?.startPictureInPicture() }
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        pipActive = true
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        pipActive = false
        if UIApplication.shared.applicationState == .background { surface?.playback.pause() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        pipActive = false
        PlaybackDiagnostics.log("video_pip_failed", error: error)
        if UIApplication.shared.applicationState == .background { surface?.playback.pause() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(surface?.window != nil)
    }

    func show() {
        visible = true
        interaction += 1
    }

    func toggleFullScreen() {
        guard let surface, let scene = surface.window?.windowScene else { return }
        fullScreen.toggle()
        if !fullScreen {
            restoreOrientation()
            surface.playerLayer.videoGravity = .resizeAspect
            surface.softwareLayer?.videoGravity = .resizeAspect
            return
        }
        let video = surface.playback.choice?.selected ?? surface.playback.original
        let size = surface.playback.player.currentItem?.presentationSize ?? .zero
        let wide = size == .zero ? video.width > video.height : size.width > size.height
        guard wide, scene.interfaceOrientation.isPortrait else { return }
        playbackScene = scene
        previousOrientation = scene.interfaceOrientation == .portraitUpsideDown ? .portraitUpsideDown : .portrait
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
            PlaybackDiagnostics.log("video_landscape_failed", error: error)
        }
    }

    func restoreOrientation() {
        guard let previousOrientation else { return }
        self.previousOrientation = nil
        playbackScene?.requestGeometryUpdate(.iOS(interfaceOrientations: previousOrientation)) { error in
            PlaybackDiagnostics.log("video_orientation_restore_failed", error: error)
        }
    }

    func restoreBrightness() {
        if let originalBrightness { screen?.brightness = originalBrightness }
        originalBrightness = nil
    }

    func setBrightness(_ value: CGFloat) {
        guard let screen = surface?.window?.screen else { return }
        if originalBrightness == nil {
            self.screen = screen
            originalBrightness = screen.brightness
        }
        screen.brightness = min(1, max(0, value))
        flash("☀  \(Int(screen.brightness * 100))%")
    }

    func setVolume(_ value: Float) {
        guard let player = surface?.playback.player else { return }
        player.volume = min(1, max(0, value))
        player.isMuted = false
    }

    func togglePlayback() {
        guard let playback = surface?.playback, playback.player.currentItem?.status == .readyToPlay else { return }
        if playing || playback.isBuffering { playback.pause() }
        else {
            if let item = playback.player.currentItem, item.currentTime() >= item.duration {
                playback.player.seek(to: .zero)
            }
            playback.resumeVideo()
        }
        show()
    }

    func setSpeed(_ rate: Float) {
        speed = rate
        surface?.playback.setVideoSpeed(rate)
        show()
    }

    func beginBoost() {
        guard !locked, playing else { return }
        boosting = true
        surface?.playback.setVideoSpeed(2)
        feedbackTask?.cancel()
        feedback = "2×"
    }

    func finishBoost() {
        guard boosting else { return }
        boosting = false
        surface?.playback.setVideoSpeed(speed)
        feedback = nil
    }

    func flash(_ text: String) {
        feedbackTask?.cancel()
        feedback = text
        feedbackTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(800)) } catch { return }
            self?.feedback = nil
        }
    }

    func seek(_ seconds: Double) {
        guard let playback = surface?.playback, let item = playback.player.currentItem,
              item.status == .readyToPlay, seconds.isFinite, item.duration.seconds.isFinite else { return }
        let target = min(item.duration.seconds, max(0, seconds))
        playback.seekVideo(to: target)
        flash(DisplayFormat.duration(target))
        interaction += 1
    }
}

// Keep one layer attached across rotation and PiP. Only the video surface
// receives these recognizers, so sliders and the drawer keep their own touches.
private final class IOSVideoSurface: UIView {
    // Keep software frames outside AVPlayerLayer's private video hierarchy.
    let playerLayer = AVPlayerLayer()
    let playback: VideoPlaybackModel
    let controls: IOSVideoControls
    private(set) var softwareLayer: AVSampleBufferDisplayLayer?

    func setSoftwareLayer(_ newLayer: AVSampleBufferDisplayLayer?) {
        guard newLayer !== softwareLayer else { return }
        softwareLayer?.removeFromSuperlayer()
        softwareLayer = newLayer
        controls.updatePiP(software: newLayer != nil)
        if let newLayer {
            newLayer.videoGravity = playerLayer.videoGravity
            layer.addSublayer(newLayer)
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        softwareLayer?.frame = bounds
        CATransaction.commit()
    }

    private enum Drag { case time(Double), brightness(CGFloat), volume(Float) }
    private var drag: Drag?

    init(playback: VideoPlaybackModel, controls: IOSVideoControls) {
        self.playback = playback
        self.controls = controls
        super.init(frame: .zero)
        layer.addSublayer(playerLayer)
        playerLayer.player = playback.player
        let single = UITapGestureRecognizer(target: self, action: #selector(tap))
        let double = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panVideo(_:)))
        pan.maximumNumberOfTouches = 1
        addGestureRecognizer(single)
        addGestureRecognizer(double)
        addGestureRecognizer(pan)
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(hold(_:))))
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:))))
        controls.attach(self)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func tap() {
        if controls.visible { controls.visible = false } else { controls.show() }
    }

    @objc private func doubleTap(_ gesture: UITapGestureRecognizer) {
        guard !controls.locked else { return }
        let fraction = gesture.location(in: self).x / max(1, bounds.width)
        let offset = VideoGestureTarget.doubleTapOffset(fraction: fraction)
        if offset == 0 { controls.togglePlayback() }
        else { controls.seek(playback.seekPosition + offset) }
    }

    @objc private func hold(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began { controls.beginBoost() }
        if [.ended, .failed, .cancelled].contains(gesture.state) { controls.finishBoost() }
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        guard !controls.locked, gesture.state == .ended else { return }
        playerLayer.videoGravity = gesture.scale > 1 ? .resizeAspectFill : .resizeAspect
        softwareLayer?.videoGravity = playerLayer.videoGravity
    }

    @objc private func panVideo(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: self)
        if gesture.state == .began {
            guard !controls.locked, let screen = window?.screen else { return }
            if abs(delta.x) > abs(delta.y) {
                guard playback.seekPosition.isFinite else { return }
                drag = .time(playback.seekPosition)
            } else if gesture.location(in: self).x < bounds.midX {
                drag = .brightness(screen.brightness)
            } else {
                drag = .volume(controls.muted ? 0 : controls.volume)
            }
        }
        guard let drag else { return }
        if gesture.state == .changed {
            let change = -delta.y / max(1, bounds.height)
            switch drag {
            case .time(let start):
                guard let duration = playback.player.currentItem?.duration.seconds,
                      let target = VideoGestureTarget.scrub(start: start, fraction: delta.x / max(1, bounds.width),
                                                            duration: duration) else { return }
                controls.scrubbing = target
                controls.flash(DisplayFormat.duration(target))
            case .brightness(let start): controls.setBrightness(start + change)
            case .volume(let start):
                let volume = min(1, max(0, start + Float(change)))
                controls.setVolume(volume)
                controls.flash(localizedUI("Volume") + "  \(Int(volume * 100))%")
            }
        }
        if [.ended, .cancelled, .failed].contains(gesture.state) {
            if case .time = drag, gesture.state == .ended, let target = controls.scrubbing { controls.seek(target) }
            controls.scrubbing = nil
            self.drag = nil
        }
    }
}

private struct IOSVideoSurfaceView: UIViewRepresentable {
    let playback: VideoPlaybackModel
    let controls: IOSVideoControls
    let softwareLayer: AVSampleBufferDisplayLayer?

    func makeUIView(context: Context) -> IOSVideoSurface { IOSVideoSurface(playback: playback, controls: controls) }
    func updateUIView(_ view: IOSVideoSurface, context: Context) {
        view.setSoftwareLayer(softwareLayer)
    }
    static func dismantleUIView(_ view: IOSVideoSurface, coordinator: ()) {
        view.controls.detach()
        view.playerLayer.player = nil
    }
}
#endif

#if os(macOS)
@MainActor
final class VideoPlaybackWindow: NSObject, NSWindowDelegate {
    static let shared = VideoPlaybackWindow()
    private var window: NSWindow?
    private var playback: VideoPlaybackModel?
    private var keyMonitor: Any?
    private var pendingSeek: TimeInterval?
    private var seekGeneration = UUID()

    func open(service: TelegramService, original: VideoItem, accountID: String, musicPlayer: AudioPlayer) {
        open(service: service, original: original, accountID: accountID, musicPlayer: musicPlayer, playlist: VideoPlaylist([original]))
    }

    func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    func setPinned(_ pinned: Bool) {
        window?.level = pinned ? .floating : .normal
    }

    func didSelect(_ video: VideoItem) {
        window?.title = video.title
        pendingSeek = nil
        seekGeneration = UUID()
    }

    func open(service: TelegramService, original: VideoItem, accountID: String, musicPlayer: AudioPlayer, playlist: VideoPlaylist) {
        // One independent player keeps music/video coordination and progress
        // ownership unchanged when a different episode is selected.
        close()
        let playback = VideoPlaybackModel(service: service, original: original, accountID: accountID)
        let content = VideoPlaybackView(playback: playback, musicPlayer: musicPlayer, playlist: playlist)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 581),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.title = original.title
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 760, height: 470)
        window.contentViewController = NSHostingController(rootView: content)
        window.delegate = self
        window.setFrameAutosaveName("TelistenVideoPlayback")
        if !window.setFrameUsingName("TelistenVideoPlayback") { window.center() }
        self.playback = playback
        self.window = window
        // A sheet would keep the player attached to the library. A regular
        // top-level window can move and resize independently of that sheet.
        window.makeKeyAndOrderFront(nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // AppKit delivers local event monitors on the main thread, before
            // focused controls and application menu shortcuts handle the key.
            // Return only a Sendable flag from assumeIsolated; NSEvent stays
            // in the synchronous event monitor callback.
            let handled = MainActor.assumeIsolated {
                guard let self else { return false }
                return self.handleKeyEvent(event) == nil
            }
            return handled ? nil : event
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        guard let playback, let eventWindow = event.window else { return event }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty, !(eventWindow.firstResponder is NSTextView) else { return event }
        // AVKit may move its surface into a separate full-screen window. Only
        // handle that window if it contains this specific player's surface.
        guard eventWindow === window || containsPlayer(in: eventWindow.contentView, player: playback.player) else { return event }
        switch event.keyCode {
        case 123: seek(by: -10, player: playback.player)
        case 124: seek(by: 10, player: playback.player)
        case 49:
            if !event.isARepeat {
                if playback.player.timeControlStatus == .paused { playback.player.play() }
                else { playback.pause() }
            }
        default: return event
        }
        return nil
    }

    private func containsPlayer(in view: NSView?, player: AVPlayer) -> Bool {
        guard let view else { return false }
        if let surface = view as? AVPlayerView, surface.player === player { return true }
        return view.subviews.contains { containsPlayer(in: $0, player: player) }
    }

    private func seek(by seconds: TimeInterval, player: AVPlayer) {
        guard let item = player.currentItem, item.status == .readyToPlay else { return }
        let current = pendingSeek ?? player.currentTime().seconds
        let duration = item.duration.seconds
        guard current.isFinite, duration.isFinite, duration > 0 else { return }
        let target = min(duration, max(0, current + seconds))
        pendingSeek = target
        let generation = UUID()
        seekGeneration = generation
        // Do not pause/play around a seek: AVPlayer preserves the current rate.
        // Accumulate rapid arrow presses while an earlier seek is still pending.
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekGeneration == generation else { return }
                self.pendingSeek = nil
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        pendingSeek = nil
        seekGeneration = UUID()
    }

    func close() {
        removeKeyMonitor()
        let closingWindow = window
        playback?.stop()
        playback = nil
        window = nil
        closingWindow?.delegate = nil
        closingWindow?.close()
        closingWindow?.contentViewController = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard let closingWindow = notification.object as? NSWindow, closingWindow === window else { return }
        // The red close button must save progress and cancel byte requests too.
        removeKeyMonitor()
        playback?.stop()
        playback = nil
        window = nil
        closingWindow.delegate = nil
        closingWindow.contentViewController = nil
    }
}

private struct SoftwareVideoSurface: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if view.layer !== layer { view.layer = layer }
    }
}

private struct VideoSurfaceView: NSViewRepresentable {
    let player: AVPlayer
    let audioOnly: Bool

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.videoGravity = .resizeAspect
        view.controlsStyle = audioOnly ? .inline : .floating
        // Full-screen the entire window so the episode controls stay accessible.
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = !audioOnly
        view.speeds = videoPlaybackRates.map { AVPlaybackSpeed(rate: $0, localizedName: "\($0)×") }
        // The floating controls on older macOS versions also expose speed
        // through the action menu, next to the PiP button.
        let menu = NSMenu()
        for rate in videoPlaybackRates {
            let item = NSMenuItem(title: "\(rate)×", action: #selector(Coordinator.selectSpeed(_:)), keyEquivalent: "")
            item.representedObject = rate
            item.target = context.coordinator
            menu.addItem(item)
        }
        view.actionPopUpButtonMenu = menu
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        // Buffering UI updates must not reattach the same player to its view.
        if view.player !== player { view.player = player }
        let style: AVPlayerViewControlsStyle = audioOnly ? .inline : .floating
        if view.controlsStyle != style {
            view.controlsStyle = style
            view.allowsPictureInPicturePlayback = !audioOnly
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.actionPopUpButtonMenu = nil
        view.player = nil
    }

    final class Coordinator: NSObject, NSMenuItemValidation {
        private let player: AVPlayer

        init(player: AVPlayer) { self.player = player }

        @objc func selectSpeed(_ sender: NSMenuItem) {
            guard let rate = sender.representedObject as? Float else { return }
            // defaultRate preserves the selection across pause/resume; setting
            // rate only while playing avoids resuming a paused video.
            player.defaultRate = rate
            if player.rate != 0 { player.rate = rate }
        }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            menuItem.state = (menuItem.representedObject as? Float) == player.defaultRate ? .on : .off
            return player.currentItem?.status == .readyToPlay
        }
    }
}
#endif
