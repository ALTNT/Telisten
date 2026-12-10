import SwiftUI
#if os(iOS)
import Intents
#endif

struct SettingsView: View {
    private struct VideoBufferLoadRequest: Equatable {
        var accountID: String
        var revision: Int
    }

    private enum VideoBufferStatus {
        case loading
        case loaded(VideoBufferInventory)
        case failed(String)
    }

    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @AppStorage("video.enabled") private var videoEnabled = false
    @AppStorage("video.prefer1080p") private var prefer1080p = true
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingProxySettings = false
    @State private var lyricsServerDraft = ""
    @State private var lyricsServerError: String?
    @State private var isApplyingLyricsServer = false
    @State private var editingSearchBot: SearchBotConfig?
    @State private var playlistFolderDraft = ""
    @State private var playlistFolderError: String?
    @State private var isRefreshingCache = true
    @State private var isConfirmingClearCache = false
    @State private var isClearingVideoBuffers = false
    @State private var lastVideoBufferClearAccountID: String?
    @State private var videoBufferStatus = VideoBufferStatus.loading
    @State private var videoBufferRevision = 0
    #if os(iOS)
    @State private var isExportingLogs = false
    @State private var isSharingLogs = false
    @State private var exportedLogsURL: URL?
    @State private var logExportError: String?
    #endif

    var body: some View {
        NavigationStack {
            Form {
                Section("Appearance") {
                    Picker("Theme", selection: $appearance) {
                        Text("Follow system").tag(AppAppearance.system)
                        Text("Day mode").tag(AppAppearance.light)
                        Text("Night mode").tag(AppAppearance.dark)
                    }
                    Picker("Language", selection: $language) {
                        Text("Follow system").tag(AppLanguage.system)
                        ForEach(AppLanguage.allCases.filter { $0 != .system }, id: \.self) { option in
                            Text(verbatim: option.nativeName).tag(option)
                        }
                    }
                }
                Section("Library") {
                    Toggle("Show chats on homepage", isOn: $model.showChats)
                    NavigationLink("Playlist folder") { playlistFolderSettings }
                    NavigationLink("Bot search") { searchBotSettings }
                }
                Section("Playback") {
                    #if os(iOS)
                    Button("Siri Playback") {
                        if INPreferences.siriAuthorizationStatus() == .notDetermined {
                            INPreferences.requestSiriAuthorization { _ in }
                        } else if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    #endif
                    NavigationLink("Videos") { videoSettings }
                    NavigationLink {
                        offlineCacheSettings
                    } label: {
                        LabeledContent("Offline cache") { cacheSize }
                    }
                }
                Section {
                    NavigationLink("Advanced") { advancedSettings }
                    Link(destination: URL(string: "https://t.me/telisten")!) {
                        Label("Telisten on Telegram", systemImage: "paperplane")
                    }
                }
                Section {
                    Button("Sign out of this account", role: .destructive) {
                        Task {
                            await model.logOut()
                            dismiss()
                        }
                    }
                } header: {
                    Text("Account")
                } footer: {
                    Text("Signing out removes this account's Telegram session data. Other accounts stay signed in.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        #endif
        #if os(iOS)
        .sheet(isPresented: $isSharingLogs, onDismiss: {
            // Keep the snapshot available until the share sheet is dismissed.
            if let exportedLogsURL { try? FileManager.default.removeItem(at: exportedLogsURL) }
            exportedLogsURL = nil
        }) {
            if let exportedLogsURL { DiagnosticLogShareView(url: exportedLogsURL) }
        }
        #endif
    }

    private func settingsPage<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        Form(content: content)
            .formStyle(.grouped)
            .navigationTitle(title)
    }

    private var playlistFolderSettings: some View {
        settingsPage("Playlist folder") {
            Section {
                TextField("Playlist folder name", text: $playlistFolderDraft)
                    .autocorrectionDisabled()
                    #if os(iOS) || os(visionOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { applyPlaylistFolder() }
                Button("Apply folder") { applyPlaylistFolder() }
                    .disabled(model.isSavingToPlaylist)
                Button("Use _Playlist default") {
                    playlistFolderDraft = PlaylistFolderConfiguration.defaultName
                    applyPlaylistFolder()
                }
                .disabled(model.isSavingToPlaylist)
                if let playlistFolderError {
                    Text(localizedUI(playlistFolderError)).font(.caption).foregroundStyle(.red)
                }
            } footer: {
                Text("Use a Telegram folder with this exact name for this account. New playlists go here. Existing folders are not renamed. 1–12 characters.")
            }
        }
        .onAppear {
            playlistFolderDraft = model.playlistFolderName
            playlistFolderError = nil
        }
    }

    private var searchBotSettings: some View {
        settingsPage("Bot search") {
            Section {
                ForEach(model.searchBots) { config in
                    searchBotRow(config)
                }
                .onDelete { offsets in
                    let ids = offsets.compactMap { index in
                        model.searchBots.indices.contains(index) ? model.searchBots[index].id : nil
                    }
                    for id in ids { model.deleteSearchBot(id: id) }
                }
                .onMove(perform: model.moveSearchBots)

                Button {
                    editingSearchBot = SearchBotConfig(botName: "")
                } label: {
                    Label("Add search bot", systemImage: "plus")
                }
            } footer: {
                Text("Search bot configurations are stored in iCloud Keychain. No bot is included by default.")
            }
        }
        #if os(iOS) || os(visionOS)
        .toolbar {
            if model.searchBots.count > 1 {
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
        }
        #endif
        .sheet(item: $editingSearchBot) { config in
            SearchBotEditorView(model: model, config: config)
                .allowsApplicationTermination()
        }
    }

    private var videoSettings: some View {
        let request = VideoBufferLoadRequest(accountID: model.activeAccountID ?? "legacy", revision: videoBufferRevision)
        return settingsPage("Videos") {
            Section {
                Toggle("Enable video playback", isOn: $videoEnabled)
                if videoEnabled {
                    Toggle("Prefer 1080P from comments", isOn: $prefer1080p)
                    Text("Choose a Telegram folder in Videos. Matching 1080P replies are preferred; otherwise the original video is used.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                switch videoBufferStatus {
                case .loading:
                    ProgressView("Loading video buffers…")
                case let .loaded(inventory):
                    LabeledContent("Telegram video storage") {
                        Text(inventory.nativeVideoBytes, format: .byteCount(style: .file))
                    }
                    if inventory.documentBytes > 0 {
                        LabeledContent("Tracked video documents") {
                            Text(inventory.documentBytes, format: .byteCount(style: .file))
                        }
                        Text("These amounts may overlap.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if inventory.nativeVideoBytes == 0, inventory.documentBytes == 0 {
                        Text("No identified video buffers.").foregroundStyle(.secondary)
                    }
                    ForEach(inventory.items) { item in
                        cachedVideoBufferRow(item)
                    }
                    if inventory.unlistedBytes > 0 {
                        LabeledContent("Unlisted video buffers") {
                            Text(inventory.unlistedBytes, format: .byteCount(style: .file))
                        }
                    }
                case let .failed(error):
                    Label {
                        Text(verbatim: error)
                    } icon: {
                        Image(systemName: "exclamationmark.circle")
                    }
                    .foregroundStyle(.red)
                    Button("Retry") { videoBufferRevision += 1 }
                }
                Button("Clear video buffers") {
                    isClearingVideoBuffers = true
                    Task {
                        defer { isClearingVideoBuffers = false }
                        guard request.accountID == (model.activeAccountID ?? "legacy") else { return }
                        await model.clearVideoBuffers()
                        guard request.accountID == (model.activeAccountID ?? "legacy") else { return }
                        lastVideoBufferClearAccountID = request.accountID
                        videoBufferRevision += 1
                    }
                }
                .disabled(isClearingVideoBuffers)
                if isClearingVideoBuffers {
                    ProgressView("Clearing video buffers…")
                } else if lastVideoBufferClearAccountID == request.accountID {
                    if let error = model.videoBufferClearError {
                        Label {
                            Text(verbatim: error)
                        } icon: {
                            Image(systemName: "exclamationmark.circle")
                        }
                        .foregroundStyle(.red)
                    } else {
                        Label("Identified video buffers cleared", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Video buffers")
            } footer: {
                Text("This covers Telegram videos and video documents tracked by Telisten. Older video documents may remain.")
            }
        }
        .task(id: request) {
            videoBufferStatus = .loading
            do {
                let inventory = try await model.cachedVideoBuffers(expectedAccountID: request.accountID)
                try Task.checkCancellation()
                videoBufferStatus = .loaded(inventory)
            } catch {
                if !Task.isCancelled {
                    videoBufferStatus = .failed(model.videoBufferErrorText(error, fallback: "Could not load video buffers."))
                }
            }
        }
    }

    private func cachedVideoBufferRow(_ item: CachedVideoBuffer) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: item.title).lineLimit(2)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(item.byteCount, format: .byteCount(style: .file)).monospacedDigit()
                if let isPartial = item.isPartial {
                    Text(isPartial ? LocalizedStringKey("Partial") : LocalizedStringKey("Fully buffered"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var offlineCacheSettings: some View {
        settingsPage("Offline cache") {
            Section {
                LabeledContent("Used") { cacheSize }
                Picker("Maximum", selection: cacheLimit) {
                    ForEach(CacheLimits.options, id: \.self) { bytes in
                        Text(DisplayFormat.fileSize(bytes)).tag(bytes)
                    }
                }
            } footer: {
                Text("Partial streams resume from disk. Oldest cached music is removed when this limit is reached.")
            }
            Section {
                if isRefreshingCache {
                    ProgressView("Loading cached audio…")
                } else if model.cachedAudioItems.isEmpty {
                    Text("No cached audio.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.cachedAudioItems) { item in
                        cachedAudioRow(item)
                    }
                    Button("Clear all", systemImage: "trash", role: .destructive) {
                        isConfirmingClearCache = true
                    }
                    .disabled(model.isCacheManagementBusy)
                }
            }
        }
        .task {
            // Fetch the full cache inventory when its page is opened.
            isRefreshingCache = true
            await model.refreshCacheUsage()
            if !Task.isCancelled { isRefreshingCache = false }
        }
        .confirmationDialog(
            "Clear offline cache?",
            isPresented: $isConfirmingClearCache,
            titleVisibility: .visible
        ) {
            Button("Clear all cached audio", role: .destructive) {
                model.clearOfflineCache()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Cached audio for active playback or downloads will be kept.")
        }
    }

    private var advancedSettings: some View {
        settingsPage("Advanced") {
            Section("Network") {
                Button("Telegram proxy") { isShowingProxySettings = true }
            }
            .sheet(isPresented: $isShowingProxySettings) {
                TelegramProxySettingsView(controller: model.proxyController)
                    .allowsApplicationTermination()
            }
            Section {
                TextField("https://lrclib.net", text: $lyricsServerDraft)
                    .autocorrectionDisabled()
                    #if os(iOS) || os(visionOS)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .onSubmit { applyLyricsServer() }

                Button("Apply server") { applyLyricsServer() }
                    .disabled(isApplyingLyricsServer || lyricsServerDraft.isEmpty)

                Button("Use LRCLIB default") {
                    lyricsServerDraft = LyricsServerConfiguration.defaultAddress
                    applyLyricsServer()
                }
                .disabled(isApplyingLyricsServer || model.lyricsServerURL == LyricsServerConfiguration.defaultURL)

                if let lyricsServerError {
                    Label(localizedUI(lyricsServerError), systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Lyrics server")
            } footer: {
                Text("Use the base URL of an LRCLIB-compatible server. Telisten requests /api/get and /api/search; cached lyrics stay available offline.")
            }
            #if os(iOS)
            Section("Diagnostics") {
                Button {
                    isExportingLogs = true
                    logExportError = nil
                    Task {
                        defer { isExportingLogs = false }
                        do {
                            exportedLogsURL = try await PlaybackDiagnostics.exportLogs()
                            isSharingLogs = true
                        } catch { logExportError = UserFacingError.message(for: error) }
                    }
                } label: {
                    Label("Export logs", systemImage: "square.and.arrow.up")
                }
                .disabled(isExportingLogs)
                if isExportingLogs { ProgressView() }
                if let logExportError {
                    Text(logExportError).font(.caption).foregroundStyle(.red)
                }
            }
            #endif
        }
        .onAppear {
            lyricsServerDraft = model.lyricsServerURL.absoluteString
            lyricsServerError = nil
        }
    }

    private var cacheLimit: Binding<Int64> {
        Binding(
            get: { model.cacheLimitBytes },
            set: { model.setCacheLimit($0) }
        )
    }

    private var cacheSize: Text {
        Text(model.cacheBytes, format: .byteCount(style: .file, allowedUnits: [.kb, .mb, .gb], spellsOutZero: false))
    }

    private func cachedAudioRow(_ item: CachedAudioItem) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.track?.displayTitle ?? "Unknown cached track")
                    .lineLimit(1)
                Text(item.track?.displayArtist ?? "Track ID: \(item.trackID)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(DisplayFormat.fileSize(item.byteCount))
                    .monospacedDigit()
                if item.isPartial {
                    Text("Partial")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Button("Remove cached audio", systemImage: "trash", role: .destructive) {
                model.removeCachedAudio(item)
            }
            .labelStyle(.iconOnly)
            .disabled(!model.canRemoveCachedAudio(trackID: item.trackID))
            .accessibilityLabel("Remove cached \(item.track?.displayTitle ?? item.trackID)")
        }
    }

    private func applyPlaylistFolder() {
        guard model.setPlaylistFolderName(playlistFolderDraft) else {
            playlistFolderError = "Enter a folder name of 1–12 characters, without line breaks."
            return
        }
        playlistFolderDraft = model.playlistFolderName
        playlistFolderError = nil
    }

    private func applyLyricsServer() {
        guard let serverURL = LyricsServerConfiguration.normalizedURL(from: lyricsServerDraft) else {
            lyricsServerError = "Enter a valid HTTPS server URL."
            return
        }
        lyricsServerError = nil
        isApplyingLyricsServer = true
        Task {
            await model.setLyricsServerURL(serverURL)
            lyricsServerDraft = serverURL.absoluteString
            isApplyingLyricsServer = false
        }
    }

    @ViewBuilder
    private func searchBotRow(_ config: SearchBotConfig) -> some View {
        HStack(spacing: 10) {
            Button {
                editingSearchBot = config
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "message.badge.waveform")
                        .font(.body)
                        .foregroundStyle(.tint)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Search with \(config.displayBotName)")
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(config.commandPreview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                Button("Edit", systemImage: "pencil") {
                    editingSearchBot = config
                }
                if let index = model.searchBots.firstIndex(where: { $0.id == config.id }) {
                    Button("Move up", systemImage: "arrow.up") {
                        model.moveSearchBots(fromOffsets: IndexSet(integer: index), toOffset: index - 1)
                    }
                    .disabled(index == model.searchBots.startIndex)
                    Button("Move down", systemImage: "arrow.down") {
                        model.moveSearchBots(fromOffsets: IndexSet(integer: index), toOffset: index + 2)
                    }
                    .disabled(index == model.searchBots.index(before: model.searchBots.endIndex))
                }
                Divider()
                Button("Delete", systemImage: "trash", role: .destructive) {
                    model.deleteSearchBot(id: config.id)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .accessibilityLabel("Options for \(config.displayBotName)")
        }
    }
}

#if os(iOS)
private struct DiagnosticLogShareView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif

private struct SearchBotEditorView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private let id: UUID
    private let isNew: Bool
    @State private var botName: String
    @State private var searchPrefix: String
    @State private var searchSuffix: String
    @State private var validationError: String?

    init(model: AppModel, config: SearchBotConfig) {
        self.model = model
        id = config.id
        isNew = !model.searchBots.contains { $0.id == config.id }
        _botName = State(initialValue: config.botName)
        _searchPrefix = State(initialValue: config.searchPrefix)
        _searchSuffix = State(initialValue: config.searchSuffix)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("@your_search_bot", text: $botName)
                        .autocorrectionDisabled()
                        #if os(iOS) || os(visionOS)
                        .textInputAutocapitalization(.never)
                        .textContentType(.username)
                        #endif
                } header: {
                    Text("Bot name")
                } footer: {
                    Text("Enter the bot’s Telegram username. The leading @ is optional.")
                }

                Section("Search command") {
                    TextField("Prefix (optional)", text: $searchPrefix)
                        .autocorrectionDisabled()
                    TextField("Suffix (optional)", text: $searchSuffix)
                        .autocorrectionDisabled()
                }

                Section("Preview") {
                    LabeledContent("Message") {
                        Text(searchPrefix + "<query>" + searchSuffix)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                    Text("Search results open as a simple bot conversation, including the bot’s interactive buttons.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let validationError {
                    Section {
                        Label(localizedUI(validationError), systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(isNew ? "Add Search Bot" : "Edit Search Bot")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(botName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 360)
        #endif
    }

    private func save() {
        let config = SearchBotConfig(
            id: id,
            botName: botName,
            searchPrefix: searchPrefix,
            searchSuffix: searchSuffix
        )
        if let error = model.upsertSearchBot(config) {
            validationError = error
        } else {
            dismiss()
        }
    }
}
