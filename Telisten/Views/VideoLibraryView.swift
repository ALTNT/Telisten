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
    @State private var query = ""
    @State private var nextOffset: Int64?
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
            }
            if isLoading { ProgressView() }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
                Button("Retry") { Task { await load(reset: items.isEmpty && nextOffset == nil) } }
            }
            if nextOffset != nil, !isLoading {
                Button("Load more") { Task { await load(reset: false) } }
            }
            if items.isEmpty, nextOffset == nil, !isLoading, errorMessage == nil {
                Text("No videos found.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(chat.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { VideoConnectionStatusView(service: service) }
        }
        .searchable(text: $query)
        .task(id: query) {
            // Cancel old searches before replacing the channel's results.
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            await load(reset: true)
        }
        .task(id: commentLookupKey) {
            guard !Task.isCancelled else { return }
            let requestID = UUID()
            commentLookupGeneration = requestID
            checkingVideoIDs = []
            defer { if commentLookupGeneration == requestID { checkingVideoIDs = [] } }
            guard prefer1080p else { return }
            let pending = items.filter { !$0.is1080p && choices[$0.id] == nil && !failedLookups.contains($0.id) }
            let service = service
            // Keep four metadata lookups in flight. A slow post must not block
            // every following episode, or start requests for the whole channel.
            await withTaskGroup(of: (String, VideoPlaybackChoice?).self) { group in
                var nextIndex = min(4, pending.count)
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
        "\(prefer1080p):" + items.map(\.id).joined(separator: ",")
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
        if !reset, isLoading { return }
        let requestID = UUID()
        generation = requestID
        if reset {
            items = []
            choices = [:]
            failedLookups = []
            nextOffset = nil
        }
        isLoading = true
        errorMessage = nil
        PlaybackDiagnostics.log("video_channel_load_start request=\(requestID) chat=\(chat.peerID) reset=\(reset)")
        do {
            let requestedOffset = reset ? 0 : nextOffset ?? 0
            let page = try await service.videos(in: chat.peerID, offsetID: requestedOffset, query: query)
            try Task.checkCancellation()
            guard generation == requestID else { return }
            var seen = Set(items.map(\.id))
            // Video documents can have no duration. Keep them and use the raw page cursor.
            items.append(contentsOf: page.items.filter { video in
                (video.duration <= 0 || video.duration >= 5 * 60) && seen.insert(video.id).inserted
            })
            nextOffset = page.nextOffset
            if page.nextOffset == requestedOffset {
                errorMessage = localizedUI("Some videos loaded, but the document search timed out. Retry to load the remaining videos.")
            }
            PlaybackDiagnostics.log("video_channel_load_complete request=\(requestID) count=\(items.count)")
        } catch is CancellationError {
            PlaybackDiagnostics.log("video_channel_load_cancelled request=\(requestID)")
        }
        catch {
            PlaybackDiagnostics.log("video_channel_load_failed request=\(requestID)", error: error)
            if generation == requestID { errorMessage = UserFacingError.message(for: error) }
        }
        if generation == requestID { isLoading = false }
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

private struct VideoEpisodeControls: View {
    @ObservedObject var playback: VideoPlaybackModel
    let playlist: VideoPlaylist
    let select: (VideoItem) -> Void
    @State private var showingPlaylist = false
    @State private var volume: Float = 1
    @State private var muted = false
    #if os(macOS)
    @State private var pinned = false
    #endif

    var body: some View {
        HStack(spacing: 0) {
            stepButton(-1, icon: "backward.end.fill", title: "Previous episode")
            stepButton(1, icon: "forward.end.fill", title: "Next episode")
            Button { showingPlaylist.toggle() } label: {
                Image(systemName: "list.bullet").frame(width: 40, height: 40)
            }
            .accessibilityLabel("Video playlist")
            .help("Video playlist")
            .popover(isPresented: $showingPlaylist) { playlistView }
            #if os(iOS)
            Spacer(minLength: 0)
            #endif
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
            #if os(macOS)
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
            #endif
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

    private var playlistView: some View {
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
        #else
        .presentationDetents([.medium, .large])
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
    @State private var isPictureInPictureActive = false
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

    private var episodeControls: some View {
        VideoEpisodeControls(playback: playback, playlist: playlist) { video in
            musicPlayer.pause()
            playback.select(video, prefer1080p: prefer1080p)
            #if os(macOS)
            VideoPlaybackWindow.shared.didSelect(video)
            #endif
        }
    }
    #endif

    private func closePlayback() {
        #if os(iOS)
        // End the session on an explicit close, before dismissing the cover.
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
            // AVKit full-screen presentation also hides this view. Keep its
            // item and resource loader alive while the playback cover is open.
            PlaybackDiagnostics.log("video_view_disappear presented=\(isPresented)")
            if !isPresented { playback.stop() }
        }
        .onChange(of: isPresented) { presented in
            // Also clean up when the cover is dismissed by its presenting view.
            if !presented { playback.stop() }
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
            if phase == .background, !isPictureInPictureActive { playback.pause() }
        }
        #elseif !os(macOS)
        .onChange(of: scenePhase) { phase in
            if phase != .active { playback.pause() }
        }
        #endif
    }

    @ViewBuilder private var playbackContent: some View {
        #if os(iOS)
        ZStack {
            Color.black.ignoresSafeArea()
            // One native player owns the controls in both portrait and landscape.
            IOSVideoSurfaceView(player: playback.player, buffering: playback.$isBuffering, isPictureInPictureActive: $isPictureInPictureActive)
                .ignoresSafeArea(.container, edges: .horizontal)
            if let error = playback.errorMessage {
                VStack(spacing: 12) {
                    Text(error).multilineTextAlignment(.center)
                    Button("Retry") { playback.start(prefer1080p: prefer1080p, playOriginal: playback.usingOriginal) }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .foregroundStyle(.white)
                }
                .padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding()
            } else if playback.isLoading || playback.isBuffering {
                ProgressView(playback.isLoading ? "Preparing video…" : "Buffering video…")
                    .padding().background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .allowsHitTesting(false)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                videoInfoBadges.padding(.horizontal, 8)
                HStack(spacing: 0) {
                    videoInfoButton
                    episodeControls
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 2).background(.black)
        }
        // Keep the header clear of AVKit's volume and full-screen controls.
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 12) {
                Button { closePlayback() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Done")
                if let choice = playback.choice {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(choice.selected.title).font(.subheadline).lineLimit(1)
                        if choice.selected.id != choice.original.id {
                            Text("Playing 1080P from comments").font(.caption).foregroundStyle(.secondary)
                        } else if choice.commentsUnavailable {
                            Text("Comments unavailable. Playing the original video.").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        } else {
                            Text("Playing the original video").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
                VideoTransferSpeed(playback: playback)
                Menu {
                    Button("Play original video") { playback.start(prefer1080p: false, playOriginal: true) }
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Play original video")
            }
            .padding(.horizontal, 8)
            .background(.black)
        }
        .foregroundStyle(.white)
        .tint(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        #elseif os(macOS)
        VStack(spacing: 0) {
            VideoSurfaceView(player: playback.player)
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
private struct IOSVideoSurfaceView: UIViewControllerRepresentable {
    let player: AVPlayer
    let buffering: Published<Bool>.Publisher
    @Binding var isPictureInPictureActive: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(isPictureInPictureActive: $isPictureInPictureActive)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.videoGravity = .resizeAspect
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.speeds = videoPlaybackRates.map { AVPlaybackSpeed(rate: $0, localizedName: "\($0)×") }
        controller.delegate = context.coordinator
        context.coordinator.observeBuffering(buffering, in: controller)
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.restoreOrientation()
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency AVPlayerViewControllerDelegate {
        private weak var scene: UIWindowScene?
        private var previousOrientation: UIInterfaceOrientationMask?
        private var bufferingObserver: AnyCancellable?
        private let spinner = UIActivityIndicatorView(style: .large)
        private var fullScreen = false
        private var buffering = false

        // The SwiftUI overlay stays behind when AVKit presents its own controller.
        func observeBuffering(_ publisher: Published<Bool>.Publisher, in controller: AVPlayerViewController) {
            guard let overlay = controller.contentOverlayView else { return }
            spinner.color = .white
            spinner.isUserInteractionEnabled = false
            spinner.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: overlay.centerYAnchor)
            ])
            bufferingObserver = publisher.sink { [weak self] value in
                self?.buffering = value
                self?.updateSpinner()
            }
        }

        private func updateSpinner() {
            if fullScreen && buffering { spinner.startAnimating() }
            else { spinner.stopAnimating() }
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            scene = playerViewController.view.window?.windowScene
            let orientation = scene?.interfaceOrientation
            coordinator.animate(alongsideTransition: nil) { [weak self, weak playerViewController] transition in
                guard let self, !transition.isCancelled else { return }
                self.fullScreen = true
                self.updateSpinner()
                guard let size = playerViewController?.player?.currentItem?.presentationSize,
                      size.width > size.height, orientation?.isPortrait == true, let scene = self.scene else { return }
                self.previousOrientation = orientation == .portraitUpsideDown ? .portraitUpsideDown : .portrait
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
                    PlaybackDiagnostics.log("video_landscape_failed", error: error)
                }
            }
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            coordinator.animate(alongsideTransition: nil) { [weak self] transition in
                guard !transition.isCancelled else { return }
                self?.restoreOrientation()
            }
        }

        func restoreOrientation() {
            fullScreen = false
            updateSpinner()
            guard let previousOrientation else { return }
            self.previousOrientation = nil
            scene?.requestGeometryUpdate(.iOS(interfaceOrientations: previousOrientation)) { error in
                PlaybackDiagnostics.log("video_orientation_restore_failed", error: error)
            }
        }

        private var isPictureInPictureActive: Binding<Bool>

        init(isPictureInPictureActive: Binding<Bool>) {
            self.isPictureInPictureActive = isPictureInPictureActive
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            isPictureInPictureActive.wrappedValue = true
        }

        func playerViewController(_ playerViewController: AVPlayerViewController, failedToStartPictureInPictureWithError error: Error) {
            isPictureInPictureActive.wrappedValue = false
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            isPictureInPictureActive.wrappedValue = false
        }

        func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool {
            // Dismissing the cover would stop the model and its byte requests.
            false
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            // The playback cover remains presented for the lifetime of PiP.
            completionHandler(true)
        }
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

private struct VideoSurfaceView: NSViewRepresentable {
    let player: AVPlayer

    func makeCoordinator() -> Coordinator { Coordinator(player: player) }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.videoGravity = .resizeAspect
        view.controlsStyle = .floating
        // Full-screen the entire window so the episode controls stay accessible.
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = true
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
