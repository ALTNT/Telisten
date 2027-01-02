import Foundation
import Combine
#if os(iOS)
import UIKit
#endif

enum SidebarSelection: Hashable {
    case globalSearch
    case favorites
    case downloads
    case bot(UUID)
    case chat(String)
}

private struct MusicChatIndexEntry: Codable {
    var hasMusic: Bool
    var checkedAt: Date
}

private enum QRLoginWakeReason: Sendable {
    case update
    case expired
}

@MainActor
final class AppModel: ObservableObject {
    private static let chatMusicPageSize: Int32 = 30
    private static let automaticPlaybackStartTimeout: Duration = .seconds(5)
    private static let cacheLimitDefaultsKey = "offlineCache.limitBytes"
    private static let lyricsServerDefaultsKey = "lyrics.serverURL"

    @Published var phase: ConnectionPhase = .signedOut
    @Published var qrCodeLoginState: QRCodeLoginState = .idle
    @Published var hasCredentials = false
    @Published var accounts: [TelegramAccount] = []
    @Published var activeAccountID: String?
    @Published var isAddingAccount = false
    @Published var isCancellingAccount = false
    @Published var chats: [MusicChat] = []
    @Published var selected: SidebarSelection?
    @Published var selectedChat: MusicChat?
    @Published var tracks: [Track] = []
    @Published var searchText = ""
    @Published var isGlobalSearch = false
    @Published var isLoading = false
    @Published var isLoadingMore = false
    @Published var hasMoreTracks = false
    @Published var loadMoreError: String?
    @Published var errorMessage: String?
    @Published private(set) var videoBufferClearError: String?
    @Published var playlists: [MusicChat] = []
    @Published private(set) var playlistFolderName = PlaylistFolderConfiguration.defaultName
    @Published var playlistTrack: Track?
    @Published var showPlaylistSheet = false
    @Published var isSavingToPlaylist = false
    @Published var lyricsState: LyricsLoadState = .idle
    @Published var lyricsCandidates: [TrackLyrics] = []
    @Published var commentsState: CommentsLoadState = .idle
    @Published var isSendingComment = false
    @Published var isIndexingChats = false
    @Published var voteStates: [String: VoteState] = [:]
    @Published private(set) var isDemo = false
    @Published var downloads: [String: DownloadStatus] = [:]
    @Published var cachedIDs: Set<String> = []
    @Published var favorites: Set<String> = []
    @Published var favoritesMessage: String?
    @Published var knownTracks: [String: Track] = [:]
    @Published var artworkData: [String: Data] = [:]
    @Published var chatAvatarData: [String: Data] = [:]
    @Published var accountAvatarData: [String: Data] = [:]
    @Published var queue: [Track] = []
    @Published var currentQueueIndex: Int?
    @Published var playbackMode: PlaybackMode = .order
    @Published var showNowPlaying = false
    @Published var showListenTogetherSheet = false
    @Published var listenTogetherState: ListenTogetherState = .idle
    @Published var cacheBytes: Int64 = 0
    @Published private(set) var cachedAudioItems: [CachedAudioItem] = []
    @Published var cacheLimitBytes: Int64
    @Published var lyricsServerURL: URL
    @Published var searchBots: [SearchBotConfig] = []
    @Published var savedChatIDs: Set<String> = []
    @Published var activeBotSearchConfig: SearchBotConfig?
    @Published var botSearchMessages: [BotSearchMessage] = []
    @Published var isBotSearching = false
    @Published var botSearchError: String?
    @Published var showBotSearch = false
    @Published var isDeletingPlaylist = false
    @Published var deletingPlaylistTrackIDs: Set<String> = []
    @Published var renamingPlaylistIDs: Set<String> = []
    @Published var downloadingPlaylistIDs: Set<String> = []
    @Published private(set) var importedPlaylists: [ImportedPlaylist] = []
    @Published private(set) var importedPlaylistErrors: [String: [String: String]] = [:]
    @Published private(set) var importedPlaylistSyncState = ImportedPlaylistSyncState()
    @Published private(set) var isSyncingImportedPlaylists = false
    @Published private(set) var importedPlaylistSyncError: String?
    @Published var importedPlaylistSyncEnabled = true {
        didSet {
            guard !isApplyingImportedSync else { return }
            UserDefaults.standard.set(importedPlaylistSyncEnabled, forKey: accountStorageKey("importedPlaylist.syncEnabled"))
            if !importedPlaylistSyncEnabled { importedSyncTask?.cancel(); importedSyncScheduleTask?.cancel() }
            scheduleImportedPlaylistSync()
        }
    }
    @Published private(set) var favoriteSyncError: String?
    var favoriteSyncLastSyncedAt: Date? { favoriteSyncState?.lastSyncedAt }
    var favoriteSyncUnresolvedCount: Int {
        guard let state = favoriteSyncState else { return 0 }
        return state.records.values.filter { $0.source != nil && state.tracks[$0.key] == nil }.count
    }
    @Published var favoriteSyncEnabled = false {
        didSet {
            guard !isApplyingImportedSync else { return }
            UserDefaults.standard.set(favoriteSyncEnabled, forKey: accountStorageKey("library.favoriteSyncEnabled"))
            if !favoriteSyncEnabled { importedSyncTask?.cancel(); importedSyncScheduleTask?.cancel() }
            scheduleImportedPlaylistSync()
        }
    }
    @Published private(set) var resolvingImportedEntryID: String?
    @Published private(set) var playingImportedPlaylistID: String?
    @Published private(set) var playingImportedEntryID: String?
    @Published var importedPlaylistBotID: UUID? {
        didSet {
            UserDefaults.standard.set(importedPlaylistBotID?.uuidString, forKey: accountStorageKey("importedPlaylist.botID"))
            if oldValue != importedPlaylistBotID { recordImportedBotSelection() }
        }
    }
    @Published var showChats = false {
        didSet { UserDefaults.standard.set(showChats, forKey: "library.showChats") }
    }

    var canOpenLibrary: Bool {
        guard !isAddingAccount else { return false }
        // iCloud Keychain can restore account profiles without a local Telegram session.
        return phase == .ready || canOpenOfflineLibrary
    }

    private var canOpenOfflineLibrary: Bool {
        !cachedIDs.isEmpty || !sharedDownloadedTracks.isEmpty || !playlists.isEmpty || !importedPlaylists.isEmpty
    }

    let player = AudioPlayer()
    let proxyController: TelegramProxyController

    private var cancellables: Set<AnyCancellable> = []

    private let keychain: KeychainStore
    private let cache: CacheStore
    private let localLibrary: LocalLibraryStore
    private let importedPlaylistStore = ImportedPlaylistStore()
    private var importedPlaybackTask: Task<Void, Never>?
    private var importedPlaybackSelection: Set<String>?
    private var importedPrefetchTask: Task<Void, Never>?
    private var importedNextEntryID: String?
    private var importedPreparation: (id: UUID, playlistID: String, entryID: String, task: Task<Track, Error>)?
    private var importedPlaybackOperationID: UUID?
    private var isStartingImportedTrack = false
    private var isApplyingImportedSync = false
    private var importedSyncTask: Task<Void, Never>?
    private var importedSyncScheduleTask: Task<Void, Never>?
    private var importedSyncOperationID: UUID?
    private var importedSyncNeedsAnotherPass = false
    private var importedSyncStorageIsValid = true
    @Published private var favoriteSyncState: FavoriteSyncState? = FavoriteSyncState()
    private let libraryPersistenceQueue = DispatchQueue(
        label: "Telisten.AppModel.library-persistence",
        qos: .utility
    )
    private let artworkStore: ArtworkStore
    private let chatAvatarStore: ChatAvatarStore
    private let telegram: TelegramService
    // Share the active account's existing connection with status indicators.
    var telegramConnectionService: TelegramService { telegram }
    private let lyrics: LyricsService
    private let listenTogetherBroadcaster = ListenTogetherBroadcaster()
    private var downloadTasks: [String: Task<URL, Error>] = [:]
    private var activeTransfers: [String: ProgressiveAudioTransfer] = [:]
    private var pendingDownloadResumeIDs: Set<String> = []
    private var resumingDownloadIDs: Set<String> = []
    private var artworkLoading: Set<String> = []
    private var artworkResolved: Set<String> = []
    private var artworkLRU: [String] = []
    #if os(iOS)
    private static let maxInMemoryArtworkEntries = 80
    #else
    private static let maxInMemoryArtworkEntries = 120
    #endif
    private var avatarLoading: Set<String> = []
    private var avatarResolved: Set<String> = []
    private var accountAvatarLoading: Set<String> = []
    private var accountAvatarResolved: Set<String> = []
    private var allChats: [MusicChat] = []
    private var musicChatIndex: [String: MusicChatIndexEntry] = [:]
    private var playlistOrders: [String: [String]] = [:]
    private var playlistTrackMirrors: [String: [Track]] = [:]
    private var unfiledPlaylistIDs: Set<String> = []
    private var pendingPlaylistCreationIDs: Set<String> = []
    private var sharedDownloadedTracks: [String: Track] = [:]
    private var trackSearchOffsetID: Int64 = 0
    private var remoteHasMoreTracks = false
    private var visibleTrackLimit = 30
    private var musicChatIndexTask: Task<Void, Never>?
    private var commentsTrackID: String?
    private var loginPhone = ""
    private var previousAccountID: String?
    private var playbackTask: Task<Void, Never>?
    private var automaticPlaybackStart: (id: UUID, trackID: String)?
    private var qrCodeLoginTask: Task<Void, Never>?
    private var qrCodeLoginOperationID: UUID?
    private var passwordRequestedByQRCode = false
    private var postLoginRefreshTask: Task<Void, Never>?
    private var foregroundReconnectTask: Task<Void, Never>?
    private var backgroundedAt: Date?
    private var listenTogetherTask: Task<Void, Never>?
    private var broadcastTrackID: String?
    private var broadcastStartedAt: Date?
    private var broadcastStartOffset: TimeInterval = 0
    private var broadcastWasPlaying = false
    private var lastCallTitleUpdate: Date?
    private var listenerMetadataTitle: String?
    private var listenerMetadataObservedAt: Date?
    private var listenTogetherInviteLinks: [String: URL] = [:]
    private var botSearchOperationID: UUID?
    private var botSearchConversationStartID: Int64?
    private var botSearchRefreshTask: Task<Void, Never>?

    init() {
        let defaults = UserDefaults.standard
        let storedCacheLimit = defaults.object(forKey: Self.cacheLimitDefaultsKey) == nil
            ? CacheLimits.defaultValue
            : Int64(defaults.integer(forKey: Self.cacheLimitDefaultsKey))
        let cacheLimit = min(max(storedCacheLimit, CacheLimits.minimum), CacheLimits.maximum)
        let lyricsServerURL = defaults.string(forKey: Self.lyricsServerDefaultsKey)
            .flatMap(LyricsServerConfiguration.normalizedURL(from:))
            ?? LyricsServerConfiguration.defaultURL
        let keychain = KeychainStore()
        let cache = CacheStore(limit: cacheLimit)
        let localLibrary = LocalLibraryStore()
        cacheLimitBytes = cacheLimit
        self.lyricsServerURL = lyricsServerURL
        self.keychain = keychain
        self.cache = cache
        self.localLibrary = localLibrary
        artworkStore = ArtworkStore()
        chatAvatarStore = ChatAvatarStore()
        let telegram = TelegramService(keychain: keychain)
        self.telegram = telegram
        proxyController = TelegramProxyController(telegram: telegram, keychain: keychain)
        lyrics = LyricsService(provider: LRCLIBProvider(serverURL: lyricsServerURL))
        hasCredentials = (try? TelegramCredentials.appCredentials()) != nil
        cachedIDs = cache.initialCachedTrackIDs
        cacheBytes = cache.initialByteCount
        sharedDownloadedTracks = localLibrary.downloadedTracks
        sharedDownloadedTracks.merge(cache.initialDownloadedTracks, uniquingKeysWith: { _, recovered in recovered })
        restoreSearchBots()
        restoreAccounts()
        restoreLibrary()
        if !accounts.isEmpty { phase = .connecting }
        // Forward only discrete player state changes to AppModel so 0.5s playback
        // time ticks never rebuild the entire library, sidebar, or blurred backdrops.
        Publishers.Merge4(
            player.$track.map(\.?.id).removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$isPlaying.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$isLoading.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher(),
            player.$volume.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
        )
        .sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.objectWillChange.send()
            }
        }
        .store(in: &cancellables)
        player.$isPlaying.removeDuplicates()
            .sink { [weak self] isPlaying in
                guard isPlaying else { return }
                Task { @MainActor [weak self] in self?.prefetchImportedNextTrack() }
            }
            .store(in: &cancellables)
        player.onFinished = { [weak self] in self?.trackFinished() }
        player.onNext = { [weak self] in self?.next() }
        player.onPrevious = { [weak self] in self?.previous() }
        player.onPlayRequested = { [weak self] in self?.resumeRestoredTrack() }
        player.onError = { [weak self] message in
            guard let self else { return }
            if let start = self.automaticPlaybackStart, self.player.track?.id == start.trackID { return }
            if let track = self.player.track,
               self.player.canRecoverFromCachedFile(track) {
                self.cacheDuringPlayback(track, fallbackError: message)
            } else {
                self.errorMessage = message
            }
        }
    }

    func start() async {
        await proxyController.start()
        await refreshCacheUsage()
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--offline") {
            phase = canOpenLibrary ? .ready : .signedOut
            if ProcessInfo.processInfo.arguments.contains("--offline-downloads") {
                await select(.downloads)
                if ProcessInfo.processInfo.arguments.contains("--offline-play-first"), let first = tracks.first {
                    play(first, from: tracks)
                }
            }
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            await loadDemo()
            return
        }
        #endif
        do {
            let credentials = try TelegramCredentials.appCredentials()
            try await telegram.configure(credentials)
            hasCredentials = true
        } catch {
            hasCredentials = false
            phase = canOpenLibrary ? .ready : .signedOut
            if !canOpenLibrary {
                errorMessage = UserFacingError.message(for: error)
            }
            return
        }
        let initiallySelectedAccountID = activeAccountID
        for candidateID in sessionRestoreCandidateIDs() {
            await telegram.useAccount(candidateID)
            guard await telegram.hasAuthorizedSession() else { continue }

            if activeAccountID != candidateID {
                activeAccountID = candidateID
                restoreLibrary()
            }

            do {
                phase = .connecting
                let restoredChats = try await telegram.restoreSession()
                guard await telegram.hasAuthorizedSession() else { continue }
                allChats = mergedChats(restoredChats, with: playlists)
                await refreshActiveAccountProfile()
                applyMusicChatIndex()
                await refreshPlaylists()
                phase = .ready
                beginMusicChatIndexing()
                scheduleImportedPlaylistSync()
                errorMessage = nil
                return
            } catch {
                if UserFacingError.isExpiredTelegramSession(error) {
                    // A stale registry entry must not hide another account with
                    // a valid synchronized session. Remove only the explicitly
                    // rejected session, then continue through the registry.
                    await telegram.discardSession()
                    continue
                }

                // Connectivity failures are common during launch and do not
                // invalidate this or any other stored account. Keep the chosen
                // account and its offline library available for a later retry.
                phase = canOpenLibrary ? .ready : .signedOut
                if !canOpenLibrary {
                    errorMessage = UserFacingError.message(for: error)
                }
                return
            }
        }

        // Keep login scoped to the user's preferred registry entry even though
        // TelegramService tried additional candidates while looking for a saved
        // session. This prevents a failed default-account probe from deciding
        // where the next authorization is stored.
        activeAccountID = initiallySelectedAccountID
        await telegram.useAccount(initiallySelectedAccountID ?? "legacy")
        restoreLibrary()
        phase = canOpenOfflineLibrary ? .ready : .signedOut
    }

    func requestCode(phone: String) async {
        stopQRCodeLogin()
        passwordRequestedByQRCode = false
        // A synced profile may belong to a different user. Match it only after authorization.
        if !isAddingAccount, activeAccount != nil { await addAccount() }
        loginPhone = phone
        await performLoginWork {
            let result = try await telegram.sendCode(to: phone)
            try await apply(result)
        }
    }

    func startQRCodeLogin() async {
        guard qrCodeLoginState == .idle else { return }
        await prepareQRCodeLogin()
    }

    func refreshQRCodeLogin() async {
        stopQRCodeLogin()
        await telegram.restartPendingQRCodeLoginTransport()
        await prepareQRCodeLogin()
    }

    private func prepareQRCodeLogin() async {
        let operationID = UUID()
        qrCodeLoginOperationID = operationID
        qrCodeLoginState = .loading
        errorMessage = nil

        if !isAddingAccount {
            previousAccountID = activeAccountID
            isAddingAccount = true
            activeAccountID = "account-\(UUID().uuidString.lowercased())"
            resetForAccountTransition()
            restoreLibrary()
            if let activeAccountID {
                await telegram.useAccount(activeAccountID, clearExisting: true)
            }
        }

        guard qrCodeLoginOperationID == operationID, !Task.isCancelled else { return }
        phase = .signedOut
        let locallyAuthorizedIDs = Set(keychain.availableSessionAccountIDs())
        let exceptUserIDs = accounts.compactMap { account -> Int64? in
            guard locallyAuthorizedIDs.contains(account.id), account.userID > 0 else { return nil }
            return account.userID
        }
        qrCodeLoginTask = Task { [weak self] in
            await self?.runQRCodeLogin(exceptUserIDs: exceptUserIDs, operationID: operationID)
        }
    }

    func usePhoneNumberLogin() async {
        stopQRCodeLogin()
        await telegram.restartPendingQRCodeLoginTransport()
        passwordRequestedByQRCode = false
        phase = .signedOut
        errorMessage = nil
    }

    private func stopQRCodeLogin() {
        qrCodeLoginOperationID = nil
        qrCodeLoginTask?.cancel()
        qrCodeLoginTask = nil
        qrCodeLoginState = .idle
    }

    private func runQRCodeLogin(exceptUserIDs: [Int64], operationID: UUID) async {
        var currentCode: TelegramService.QRLoginCode?
        var consecutiveFailures = 0

        while !Task.isCancelled {
            do {
                let updateRevision = await telegram.currentLoginTokenUpdateRevision()
                let result = try await telegram.exportQRCodeLogin(exceptUserIDs: exceptUserIDs)
                guard !Task.isCancelled, qrCodeLoginOperationID == operationID else { return }
                consecutiveFailures = 0
                switch result {
                case let .code(code):
                    currentCode = code
                    qrCodeLoginState = .waiting(url: code.url, expiresAt: code.expiresAt)
                    let wake = await waitForQRCodeLoginWake(
                        after: updateRevision,
                        expiresAt: code.expiresAt
                    )
                    guard !Task.isCancelled, qrCodeLoginOperationID == operationID else { return }
                    if case .expired = wake {
                        // Keep the last code visible while Telegram issues its
                        // replacement. The auth key is deliberately retained: an
                        // approval can race this local refresh boundary.
                        qrCodeLoginState = .waiting(
                            url: code.url,
                            expiresAt: code.expiresAt,
                            status: "Refreshing code…"
                        )
                    } else {
                        qrCodeLoginState = .loading
                    }

                case let .password(hint):
                    passwordRequestedByQRCode = true
                    qrCodeLoginState = .idle
                    phase = .password(hint: hint)
                    qrCodeLoginTask = nil
                    qrCodeLoginOperationID = nil
                    return

                case let .ready(profile):
                    qrCodeLoginState = .idle
                    qrCodeLoginTask = nil
                    qrCodeLoginOperationID = nil
                    isLoading = true
                    do {
                        try await completeLogin(profile: profile)
                    } catch {}
                    isLoading = false
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, qrCodeLoginOperationID == operationID else { return }
                consecutiveFailures += 1
                let message = UserFacingError.message(for: error)
                if consecutiveFailures >= 4 {
                    qrCodeLoginState = .failed(message)
                    qrCodeLoginTask = nil
                    qrCodeLoginOperationID = nil
                    return
                }
                if let currentCode {
                    qrCodeLoginState = .waiting(
                        url: currentCode.url,
                        expiresAt: currentCode.expiresAt,
                        status: "Connection interrupted — retrying"
                    )
                } else {
                    qrCodeLoginState = .loading
                }
                try? await Task.sleep(for: .seconds(Double(consecutiveFailures * 2)))
            }
        }
    }

    private func waitForQRCodeLoginWake(
        after revision: UInt64,
        expiresAt: Date
    ) async -> QRLoginWakeReason {
        let telegram = telegram
        return await withTaskGroup(of: QRLoginWakeReason.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    if await telegram.currentLoginTokenUpdateRevision() != revision {
                        return .update
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(150))
                    } catch {
                        return .expired
                    }
                }
                return .expired
            }
            group.addTask {
                // Refresh just before the token boundary so the current code
                // remains on screen while the next request begins.
                let remaining = max(0.25, expiresAt.timeIntervalSinceNow - 2)
                try? await Task.sleep(for: .seconds(remaining))
                return .expired
            }
            let first = await group.next() ?? .expired
            group.cancelAll()
            return first
        }
    }

    func submitLoginEmail(_ email: String) async {
        await performLoginWork {
            let hint = try await telegram.sendLoginEmailCode(to: email)
            phase = .emailVerification(email: email, hint: String(format: localizedUI("Verification code sent to %@"), hint))
        }
    }

    func submitEmailVerification(_ code: String) async {
        await performLoginWork {
            let result = try await telegram.verifyLoginEmail(code: code)
            try await apply(result)
        }
    }

    func submitCode(_ code: String) async {
        await performLoginWork {
            switch try await telegram.signIn(code: code) {
            case let .ready(profile):
                try await completeLogin(profile: profile)
            case let .password(hint):
                passwordRequestedByQRCode = false
                phase = .password(hint: hint)
            }
        }
    }

    func submitPassword(_ password: String) async {
        await performLoginWork {
            let profile = try await telegram.checkPassword(password)
            try await completeLogin(profile: profile)
            passwordRequestedByQRCode = false
        }
    }

    func restartLogin() async {
        let shouldDiscardPendingQRCodeSession = passwordRequestedByQRCode
        stopQRCodeLogin()
        passwordRequestedByQRCode = false
        if shouldDiscardPendingQRCodeSession {
            isLoading = true
            await telegram.discardPendingQRCodeLoginSession()
            isLoading = false
        }
        phase = .signedOut
        errorMessage = nil
    }

    var activeAccount: TelegramAccount? {
        guard let activeAccountID else { return nil }
        return accounts.first { $0.id == activeAccountID }
    }

    func addAccount() async {
        guard !isAddingAccount else { return }
        stopQRCodeLogin()
        await stopListenTogether(endHostedCall: true)
        persistLibrary()
        previousAccountID = activeAccountID
        isAddingAccount = true
        activeAccountID = "account-\(UUID().uuidString.lowercased())"
        resetForAccountTransition()
        restoreLibrary()
        if let activeAccountID {
            await telegram.useAccount(activeAccountID, clearExisting: true)
        }
        phase = .signedOut
    }

    func cancelAddingAccount() async {
        guard isAddingAccount, !isCancellingAccount, !isLoading else { return }
        isCancellingAccount = true
        let accountToRestore = previousAccountID
        stopQRCodeLogin()
        await telegram.discardSession()
        isAddingAccount = false
        activeAccountID = accountToRestore
        previousAccountID = nil
        isCancellingAccount = false
        if let activeAccountID {
            await activateAccount(activeAccountID)
        } else {
            resetForAccountTransition()
            phase = .signedOut
        }
    }

    func switchAccount(to account: TelegramAccount) async {
        guard account.id != activeAccountID, !isAddingAccount else { return }
        stopQRCodeLogin()
        await stopListenTogether(endHostedCall: true)
        persistLibrary()
        activeAccountID = account.id
        persistAccounts()
        await activateAccount(account.id)
    }

    func logOut() async {
        stopQRCodeLogin()
        await stopListenTogether(endHostedCall: true)
        musicChatIndexTask?.cancel()
        let removedAccountID = activeAccountID
        persistLibrary()
        await telegram.logOut()
        if let removedAccountID {
            accounts.removeAll { $0.id == removedAccountID }
        }
        isAddingAccount = false
        previousAccountID = nil
        if let next = accounts.first {
            activeAccountID = next.id
            persistAccounts()
            await activateAccount(next.id)
        } else {
            activeAccountID = "legacy"
            persistAccounts()
            await telegram.useAccount("legacy", clearExisting: true)
            resetForAccountTransition()
            restoreLibrary()
            phase = .signedOut
        }
    }

    func select(_ selection: SidebarSelection?) async {
        selected = selection
        searchText = ""
        hasMoreTracks = false
        loadMoreError = nil
        switch selection {
        case .globalSearch:
            isGlobalSearch = true
            selectedChat = nil
            tracks = []
        case let .chat(id):
            isGlobalSearch = false
            selectedChat = allChats.first(where: { $0.id == id })
            await loadTracks()
        case let .bot(id):
            isGlobalSearch = false
            selectedChat = nil
            tracks = []
            guard let config = searchBots.first(where: { $0.id == id }) else { return }
            isLoading = true
            defer { isLoading = false }
            do {
                let bot = try await telegram.searchBotChat(config)
                guard selected == .bot(id) else { return }
                selectedChat = bot
                await loadTracks()
            } catch {
                guard selected == .bot(id) else { return }
                errorMessage = UserFacingError.message(for: error)
            }
        case .favorites:
            isGlobalSearch = false
            selectedChat = nil
            let favoriteTracks = favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
            install(favoriteTracks)
            tracks = favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
        case .downloads:
            isGlobalSearch = false
            selectedChat = nil
            tracks = downloadedTracks(from: cachedIDs)
        case nil:
            isGlobalSearch = false
            selectedChat = nil
            tracks = []
        }
    }

    func toggleSavedChat(_ chat: MusicChat) {
        guard !playlists.contains(where: { $0.id == chat.id }) else { return }
        if savedChatIDs.contains(chat.id) {
            savedChatIDs.remove(chat.id)
        } else {
            savedChatIDs.insert(chat.id)
        }
        persistSavedChats()
    }

    func loadTracks() async {
        guard let chat = selectedChat else { return }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        loadMoreError = nil
        trackSearchOffsetID = 0
        remoteHasMoreTracks = true
        visibleTrackLimit = Int(Self.chatMusicPageSize)

        let allLocalTracks = cachedTracks(in: chat)
        install(allLocalTracks)
        let localTracks = allLocalTracks.filter { matchesSearch($0, query: query) }
        tracks = Array(localTracks.prefix(visibleTrackLimit))
        hasMoreTracks = localTracks.count > tracks.count

        isLoading = tracks.isEmpty
        defer { isLoading = false }
        do {
            let rawValues = try await telegram.searchMusic(
                in: chat,
                query: query,
                limit: Self.chatMusicPageSize
            )
            guard selectedChat?.id == chat.id,
                  searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            let values = deduplicated(rawValues)
            install(values)
            if query.isEmpty { mergePlaylistTracks(values, in: chat, appending: false) }
            trackSearchOffsetID = rawValues.last?.messageID ?? 0
            remoteHasMoreTracks = rawValues.count == Int(Self.chatMusicPageSize)
            if query.isEmpty {
                let cached = cachedTracks(in: chat)
                tracks = Array(cached.prefix(visibleTrackLimit))
                hasMoreTracks = cached.count > tracks.count || remoteHasMoreTracks
            } else {
                tracks = arranged(values, in: chat)
                hasMoreTracks = remoteHasMoreTracks
            }
            if !values.isEmpty { rememberMusic(in: chat) }
            errorMessage = nil
        } catch {
            guard selectedChat?.id == chat.id,
                  searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            remoteHasMoreTracks = false
            hasMoreTracks = localTracks.count > tracks.count
            errorMessage = tracks.isEmpty ? UserFacingError.message(for: error) : nil
        }
    }

    private func matchesSearch(_ track: Track, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let text = [track.displayTitle, track.artist, track.fileName].joined(separator: " ")
            .replacingOccurrences(of: "_", with: " ")
        return query.replacingOccurrences(of: "_", with: " ").split(whereSeparator: \.isWhitespace)
            .allSatisfy { text.localizedStandardContains(String($0)) }
    }

    func search() async {
        if selected == .favorites || selected == .downloads {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            let values = selected == .favorites
                ? favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
                : downloadedTracks(from: cachedIDs)
            tracks = values.filter { matchesSearch($0, query: query) }
            hasMoreTracks = false
            loadMoreError = nil
            errorMessage = nil
            return
        }
        if isGlobalSearch {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                tracks = []
                return
            }
            #if DEBUG
            if isDemo {
                tracks = knownTracks.values
                    .filter {
                        $0.title.localizedCaseInsensitiveContains(query)
                            || $0.artist.localizedCaseInsensitiveContains(query)
                            || $0.fileName.localizedCaseInsensitiveContains(query)
                    }
                    .sorted { $0.date > $1.date }
                hasMoreTracks = false
                errorMessage = nil
                return
            }
            #endif
            tracks = deduplicated(knownTracks.values.filter { matchesSearch($0, query: query) })
                .sorted { $0.date > $1.date }
            hasMoreTracks = false
            isLoading = tracks.isEmpty
            defer { isLoading = false }
            do {
                let values = deduplicated(try await telegram.searchAllMusic(query: query))
                guard isGlobalSearch,
                      searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                install(values)
                tracks = deduplicated(values + tracks)
                hasMoreTracks = false
                errorMessage = nil
            } catch {
                guard isGlobalSearch,
                      searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                errorMessage = tracks.isEmpty ? UserFacingError.message(for: error) : nil
            }
        } else {
            await loadTracks()
        }
    }

    func beginBotSearch(using config: SearchBotConfig) async {
        guard !isBotSearching else { return }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            botSearchError = "Enter a song, artist, or album first."
            return
        }

        activeBotSearchConfig = config
        botSearchMessages = []
        botSearchConversationStartID = nil
        botSearchError = nil
        showBotSearch = true
        let command = config.command(for: query)
        #if DEBUG
        if isDemo {
            await loadDemoBotSearch(config: config, query: query, command: command)
            return
        }
        #endif
        await performBotSearch(startingWith: command) {
            try await telegram.sendBotSearchCommand(config: config, query: query)
        }
    }

    func openBotSearch(using config: SearchBotConfig) async {
        botSearchRefreshTask?.cancel()
        botSearchOperationID = nil
        botSearchConversationStartID = nil
        activeBotSearchConfig = config
        botSearchMessages = []
        botSearchError = nil
        isBotSearching = true
        showBotSearch = true

        #if DEBUG
        if isDemo {
            isBotSearching = false
            return
        }
        #endif

        do {
            let history = try await telegram.botSearchHistory(config: config)
            guard activeBotSearchConfig?.id == config.id else { return }
            botSearchMessages = Array(history.suffix(40))
            install(botSearchMessages.compactMap(\.track))
        } catch {
            guard activeBotSearchConfig?.id == config.id else { return }
            botSearchError = UserFacingError.message(for: error)
        }
        if activeBotSearchConfig?.id == config.id {
            isBotSearching = false
        }
    }

    func sendBotSearchMessage(_ text: String) async {
        guard !isBotSearching else { return }
        guard let config = activeBotSearchConfig else { return }
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        #if DEBUG
        if isDemo {
            await sendDemoBotSearchMessage(message)
            return
        }
        #endif
        await performBotSearch {
            try await telegram.sendBotMessage(message, to: config)
        }
    }

    func activateBotSearchButton(_ button: BotSearchButton) async {
        guard !isBotSearching else { return }
        guard let config = activeBotSearchConfig else { return }
        guard button.action != .unsupported else {
            botSearchError = "This Telegram button is not supported in Telisten."
            return
        }
        #if DEBUG
        if isDemo {
            await activateDemoBotSearchButton(button)
            return
        }
        #endif
        await performBotSearch {
            try await telegram.pressBotButton(button, for: config)
        }
    }

    func playBotSearchTrack(_ track: Track) {
        let botTracks = botSearchMessages.compactMap(\.track)
        install(botTracks)
        play(track, from: botTracks.isEmpty ? [track] : botTracks)
    }

    @discardableResult
    func saveImportedPlaylist(_ playlist: ImportedPlaylist) -> Bool {
        var values = importedPlaylists
        let previous = values.first { $0.id == playlist.id }
        let updated = playlist.preservingSources(from: previous)
        if let index = values.firstIndex(where: { $0.id == playlist.id }) {
            values[index] = updated
        } else {
            values.append(updated)
        }
        do {
            try saveImportedPlaylistState(values, change: .playlist(updated))
            if playingImportedPlaylistID == playlist.id { cancelImportedPlayback() }
            importedPlaylists = values
            importedPlaylistErrors[playlist.id] = nil
            return true
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return false
        }
    }

    func deleteImportedPlaylist(_ id: String) {
        let values = importedPlaylists.filter { $0.id != id }
        do {
            try saveImportedPlaylistState(values, change: .delete(id))
            if playingImportedPlaylistID == id { cancelImportedPlayback() }
            importedPlaylists = values
            importedPlaylistErrors[id] = nil
        } catch { errorMessage = UserFacingError.message(for: error) }
    }

    func clearImportedSource(playlistID: String, entryID: String) {
        setImportedSource(nil, playlistID: playlistID, entryID: entryID)
    }

    func setImportedSource(_ track: Track?, playlistID: String, entryID: String) {
        do { try saveImportedSource(track, playlistID: playlistID, entryID: entryID) }
        catch is CancellationError { return }
        catch { errorMessage = UserFacingError.message(for: error) }
    }

    private func saveImportedSource(_ track: Track?, playlistID: String, entryID: String) throws {
        guard let index = importedPlaylists.firstIndex(where: { $0.id == playlistID }),
              let entryIndex = importedPlaylists[index].entries.firstIndex(where: { $0.id == entryID }) else {
            throw CancellationError()
        }
        var values = importedPlaylists
        values[index].entries[entryIndex].track = track
        try saveImportedPlaylistState(values, change: .source(playlistID: playlistID,
            songID: values[index].entries[entryIndex].songID, source: track.map(ImportedAudioSource.init)))
        importedPlaylists = values
        importedPlaylistErrors[playlistID]?[entryID] = nil
        if let track { install([track]) }
    }

    func importedAudioCandidates() async throws -> [Track] {
        guard let config = searchBots.first(where: { $0.id == importedPlaylistBotID }) else { return [] }
        return try await telegram.botSearchHistory(config: config, limit: 100).compactMap(\.track)
    }

    func cancelImportedPlayback() {
        if let preparation = importedPreparation,
           preparation.playlistID == playingImportedPlaylistID,
           preparation.entryID == resolvingImportedEntryID {
            preparation.task.cancel()
        }
        importedPlaybackTask?.cancel()
        importedPlaybackTask = nil
        importedPlaybackOperationID = nil
        resolvingImportedEntryID = nil
        playingImportedPlaylistID = nil
        playingImportedEntryID = nil
        importedPlaybackSelection = nil
        importedNextEntryID = nil
        importedPrefetchTask?.cancel()
        importedPrefetchTask = nil
    }

    func playImportedEntry(_ entryID: String, in playlistID: String) {
        startImportedEntry(entryID, in: playlistID, selection: nil, automatically: false)
    }

    func playImportedEntries(_ entryIDs: Set<String>, in playlistID: String) {
        guard let playlist = importedPlaylists.first(where: { $0.id == playlistID }) else { return }
        let entries = playlist.entries.filter { entryIDs.contains($0.id) }
        let first = switch playbackMode {
        case .reverseOrder: entries.last
        case .shuffle: entries.randomElement()
        case .order, .repeatOne: entries.first
        }
        guard let first else { return }
        startImportedEntry(first.id, in: playlistID, selection: entryIDs, automatically: false)
    }

    private func startImportedEntry(_ entryID: String, in playlistID: String,
                                    selection: Set<String>?, automatically: Bool) {
        guard resolvingImportedEntryID == nil,
              let entry = importedPlaylists.first(where: { $0.id == playlistID })?.entries.first(where: { $0.id == entryID })
        else { return }
        if entry.track == nil, importedPlaylistSyncState.source(playlistID: playlistID, songID: entry.songID) == nil {
            guard !isBotSearching else {
                errorMessage = "Wait for the current bot search to finish before requesting a playlist song."
                return
            }
            guard searchBots.contains(where: { $0.id == importedPlaylistBotID }) else {
                errorMessage = "Choose a MusicBot in Imported playlists before playing an unresolved song."
                return
            }
        }
        cancelImportedPlayback()
        importedPlaylistErrors[playlistID]?[entryID] = nil
        let operationID = UUID()
        let accountID = activeAccountID
        importedPlaybackOperationID = operationID
        resolvingImportedEntryID = entryID
        playingImportedPlaylistID = playlistID
        playingImportedEntryID = entryID
        importedPlaybackSelection = selection
        // Stop an earlier transfer from loading its player after this request.
        playbackTask?.cancel()
        player.reset()
        queue = []
        currentQueueIndex = nil
        importedPlaybackTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if importedPlaybackOperationID == operationID {
                    importedPlaybackTask = nil
                    resolvingImportedEntryID = nil
                }
            }
            if automatically {
                PlaybackDiagnostics.log("imported_music_automatic_advance")
                await withAutomaticPlaybackTime {
                    await self.finishImportedEntryStart(entryID, in: playlistID, accountID: accountID,
                                                        operationID: operationID, waitForPlayback: true)
                }
            } else {
                await finishImportedEntryStart(entryID, in: playlistID, accountID: accountID,
                                               operationID: operationID, waitForPlayback: false)
            }
        }
    }

    private func finishImportedEntryStart(_ entryID: String, in playlistID: String, accountID: String?,
                                          operationID: UUID, waitForPlayback: Bool) async {
        guard !Task.isCancelled, activeAccountID == accountID,
              importedPlaybackOperationID == operationID else { return }
        do {
            let track = try await prepareImportedTrack(entryID, in: playlistID)
            guard !Task.isCancelled, activeAccountID == accountID,
                  importedPlaybackOperationID == operationID else { return }
            isStartingImportedTrack = true
            play(track, from: [track])
            isStartingImportedTrack = false
            if waitForPlayback {
                await waitForPlaybackStart(of: track, until: .now.advanced(by: Self.automaticPlaybackStartTimeout))
            }
        } catch is CancellationError {
            return
        } catch let error as ImportedMusicError {
            guard !Task.isCancelled, activeAccountID == accountID, importedPlaybackOperationID == operationID else { return }
            importedPlaylistErrors[playlistID, default: [:]][entryID] = error.localizedDescription
            playingImportedPlaylistID = nil
            playingImportedEntryID = nil
        } catch {
            guard !Task.isCancelled, activeAccountID == accountID, importedPlaybackOperationID == operationID else { return }
            playingImportedPlaylistID = nil
            playingImportedEntryID = nil
            errorMessage = UserFacingError.message(for: error)
        }
    }

    func prepareImportedTrack(_ entryID: String, in playlistID: String) async throws -> Track {
        let accountID = activeAccountID
        // Share an in-flight match across prefetch, playback and batch actions.
        // Serializing different songs also avoids overlapping commands to the bot.
        while true {
            try Task.checkCancellation()
            guard activeAccountID == accountID,
                  let entry = importedPlaylists.first(where: { $0.id == playlistID })?.entries.first(where: { $0.id == entryID })
            else { throw CancellationError() }
            if let track = entry.track { return track }
            if let current = importedPreparation {
                if current.playlistID == playlistID, current.entryID == entryID {
                    return try await current.task.value
                }
                _ = await current.task.result
                continue
            }
            let syncedSource = importedPlaylistSyncState.source(playlistID: playlistID, songID: entry.songID)
            let preparationID = UUID()
            let task = Task<Track, Error> { [weak self] in
                guard let self else { throw CancellationError() }
                defer {
                    if importedPreparation?.id == preparationID { importedPreparation = nil }
                }
                try Task.checkCancellation()
                guard activeAccountID == accountID else { throw CancellationError() }
                let restored: Track?
                if let syncedSource, let accountID {
                    restored = try await telegram.restoreImportedAudioSource(syncedSource, expectedAccountID: accountID)
                } else { restored = nil }
                let track: Track
                if let restored {
                    track = restored
                } else {
                    try Task.checkCancellation()
                    guard activeAccountID == accountID else { throw CancellationError() }
                    guard !isBotSearching else {
                        throw ImportedMusicError.unavailable("Wait for the current bot search to finish before requesting a playlist song.")
                    }
                    guard let config = searchBots.first(where: { $0.id == importedPlaylistBotID }) else {
                        throw ImportedMusicError.unavailable("Choose a MusicBot in Imported playlists before playing an unresolved song.")
                    }
                    track = try await telegram.resolveImportedMusic(entry, using: config)
                }
                try Task.checkCancellation()
                guard activeAccountID == accountID,
                      let latest = importedPlaylists.first(where: { $0.id == playlistID })?.entries.first(where: { $0.id == entryID }),
                      latest.songURL == entry.songURL else { throw CancellationError() }
                if let replacement = latest.track { return replacement }
                guard importedPlaylistSyncState.source(playlistID: playlistID, songID: entry.songID) == syncedSource else {
                    throw CancellationError()
                }
                try saveImportedSource(track, playlistID: playlistID, entryID: entryID)
                return track
            }
            importedPreparation = (preparationID, playlistID, entryID, task)
            return try await task.value
        }
    }

    private func nextImportedEntry(in playlist: ImportedPlaylist, backwards: Bool) -> ImportedPlaylistEntry? {
        let entries = playlist.entries.filter { importedPlaybackSelection?.contains($0.id) ?? true }
        guard let current = entries.firstIndex(where: { $0.id == playingImportedEntryID }) else { return nil }
        let index: Int
        switch playbackMode {
        case .shuffle:
            if !backwards, let prepared = entries.first(where: { $0.id == importedNextEntryID }) { return prepared }
            index = entries.indices.filter { $0 != current }.randomElement() ?? current
        case .order, .repeatOne:
            index = current + (backwards ? -1 : 1)
        case .reverseOrder:
            index = current + (backwards ? 1 : -1)
        }
        return entries.indices.contains(index) ? entries[index] : nil
    }

    private func advanceImportedTrack(backwards: Bool, automatically: Bool = false) {
        guard resolvingImportedEntryID == nil,
              let playlist = importedPlaylists.first(where: { $0.id == playingImportedPlaylistID }),
              let next = nextImportedEntry(in: playlist, backwards: backwards) else { return }
        startImportedEntry(next.id, in: playlist.id, selection: importedPlaybackSelection, automatically: automatically)
    }

    private func prefetchImportedNextTrack() {
        guard importedPrefetchTask == nil, player.isPlaying, playbackMode != .repeatOne,
              let playlist = importedPlaylists.first(where: { $0.id == playingImportedPlaylistID }),
              let current = playlist.entries.first(where: { $0.id == playingImportedEntryID }),
              let currentTrack = current.track, currentTrack.id == player.track?.id,
              let next = nextImportedEntry(in: playlist, backwards: false), next.id != current.id else { return }
        let operationID = importedPlaybackOperationID
        let accountID = activeAccountID
        importedNextEntryID = next.id
        importedPrefetchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled, importedPlaybackOperationID == operationID { importedPrefetchTask = nil }
            }
            do {
                try Task.checkCancellation()
                guard activeAccountID == accountID, importedPlaybackOperationID == operationID else { return }
                PlaybackDiagnostics.log("imported_music_prefetch_start")
                let track = try await prepareImportedTrack(next.id, in: playlist.id)
                guard !Task.isCancelled, importedPlaybackOperationID == operationID else { return }
                _ = try await cachedFile(for: track)
                if !Task.isCancelled { PlaybackDiagnostics.log("imported_music_prefetch_cached") }
            } catch is CancellationError {
                return
            } catch {
                // Playback will surface a preparation error if the song is requested again.
                if !Task.isCancelled { PlaybackDiagnostics.log("imported_music_prefetch_failed") }
            }
        }
    }

    func loadMoreTracks() async {
        guard !isGlobalSearch,
              hasMoreTracks,
              !isLoading,
              !isLoadingMore,
              let chat = selectedChat else { return }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoadingMore = true
        loadMoreError = nil
        defer { isLoadingMore = false }

        if query.isEmpty || !remoteHasMoreTracks {
            let cached = cachedTracks(in: chat).filter { matchesSearch($0, query: query) }
            if cached.count > tracks.count {
                visibleTrackLimit = min(
                    cached.count,
                    max(visibleTrackLimit, tracks.count) + Int(Self.chatMusicPageSize)
                )
                tracks = Array(cached.prefix(visibleTrackLimit))
                hasMoreTracks = cached.count > tracks.count || remoteHasMoreTracks
                return
            }
        }

        do {
            if remoteHasMoreTracks {
                let previousOffset = trackSearchOffsetID
                let values = try await telegram.searchMusic(
                    in: chat,
                    query: query,
                    offsetID: previousOffset,
                    limit: Self.chatMusicPageSize
                )
                guard selectedChat?.id == chat.id,
                      searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
                let deduplicatedValues = deduplicated(values)
                install(deduplicatedValues)
                if query.isEmpty { mergePlaylistTracks(deduplicatedValues, in: chat, appending: true) }
                let nextOffset = values.last?.messageID ?? previousOffset
                trackSearchOffsetID = nextOffset
                remoteHasMoreTracks = values.count == Int(Self.chatMusicPageSize)
                    && nextOffset != previousOffset

                if query.isEmpty {
                    let cached = cachedTracks(in: chat)
                    visibleTrackLimit = min(
                        cached.count,
                        visibleTrackLimit + Int(Self.chatMusicPageSize)
                    )
                    tracks = Array(cached.prefix(visibleTrackLimit))
                    hasMoreTracks = cached.count > tracks.count || remoteHasMoreTracks
                } else {
                    let existing = Set(tracks.map(\.id))
                    let additions = deduplicated(values).filter { !existing.contains($0.id) }
                    tracks = arranged(tracks + additions, in: chat)
                    hasMoreTracks = remoteHasMoreTracks
                }
            } else if query.isEmpty {
                let cached = cachedTracks(in: chat)
                hasMoreTracks = cached.count > tracks.count
            } else {
                hasMoreTracks = false
            }
            errorMessage = nil
        } catch {
            guard selectedChat?.id == chat.id,
                  searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query else { return }
            // Preserve the cursor so a temporary connection failure cannot
            // silently turn a partial channel into a completed music library.
            hasMoreTracks = true
            loadMoreError = UserFacingError.message(for: error)
        }
    }

    func play(_ track: Track, from list: [Track]? = nil) {
        if !isStartingImportedTrack { cancelImportedPlayback() }
        if player.track?.id == track.id {
            if let list {
                queue = list
                currentQueueIndex = list.firstIndex(where: { $0.id == track.id })
                persistLibrary()
            }
            syncPlayerArtwork(for: track)
            if !player.isPlaying && !player.isLoading { player.play() }
            return
        }
        let source = list ?? tracks
        queue = source
        currentQueueIndex = source.firstIndex(where: { $0.id == track.id })
        knownTracks[track.id] = track
        resetTrackDetails(ifChangingTo: track)
        player.beginLoading(track)
        syncPlayerArtwork(for: track)
        persistLibrary()
        schedulePlayback(of: track)
    }

    func playSong(named name: String) async throws -> Track? {
        guard let track = try await findSong(named: name) else { return nil }
        await playResolvedSong(track)
        return track
    }

    func findSong(named name: String, artist: String? = nil) async throws -> Track? {
        func normalized(_ text: String) -> String {
            text.replacingOccurrences(of: "_", with: " ")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        }

        let query = normalized(name)
        guard !query.isEmpty, !isAddingAccount else { return nil }
        let artistQuery = normalized(artist ?? "")
        func matches(_ track: Track) -> Bool {
            normalized(track.displayTitle).contains(query)
                && (artistQuery.isEmpty || normalized(track.artist).contains(artistQuery))
        }

        let accountID = activeAccountID
        let local = knownTracks.values.filter { matches($0) }
        var candidates = local
        if !local.contains(where: {
            normalized($0.displayTitle) == query && (artistQuery.isEmpty || normalized($0.artist) == artistQuery)
        }),
           phase == .ready, !isDemo, hasCredentials, await telegram.hasAuthorizedSession() {
            do {
                candidates += try await telegram.searchAllMusic(query: name)
                    .filter { matches($0) }
            } catch {
                // A partial local match remains usable if Telegram is unavailable.
                if error is CancellationError || local.isEmpty { throw error }
            }
        }
        try Task.checkCancellation()
        guard accountID == activeAccountID, !isAddingAccount else { throw CancellationError() }

        return candidates.min { lhs, rhs in
            let lhsExact = normalized(lhs.displayTitle) == query
            let rhsExact = normalized(rhs.displayTitle) == query
            if lhsExact != rhsExact { return lhsExact }
            if !artistQuery.isEmpty {
                let lhsExactArtist = normalized(lhs.artist) == artistQuery
                let rhsExactArtist = normalized(rhs.artist) == artistQuery
                if lhsExactArtist != rhsExactArtist { return lhsExactArtist }
            }
            let lhsCached = cachedIDs.contains(lhs.id)
            let rhsCached = cachedIDs.contains(rhs.id)
            if lhsCached != rhsCached { return lhsCached }
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id < rhs.id
        }
    }

    func playResolvedSong(_ track: Track) async {
        play(track, from: [track])
        await waitForPlaybackStart(of: track, until: .now.advanced(by: Self.automaticPlaybackStartTimeout))
    }

    private func resumeRestoredTrack() {
        guard let track = player.track, !player.isLoading else { return }
        if let index = queue.firstIndex(where: { $0.id == track.id }) {
            currentQueueIndex = index
        } else {
            queue.append(track)
            currentQueueIndex = queue.count - 1
        }
        knownTracks[track.id] = track
        resetTrackDetails(ifChangingTo: track)
        player.beginLoading(track)
        syncPlayerArtwork(for: track)
        persistLibrary()
        schedulePlayback(of: track)
    }

    var listenTogetherChats: [MusicChat] {
        allChats
            .filter { $0.kind != .user && $0.isAdmin == true }
            .sorted {
                if $0.isPinned != $1.isPinned { return $0.isPinned == true }
                return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
    }

    func listenTogetherInviteLink(for chat: MusicChat) async throws -> URL {
        let key = "\(activeAccountID ?? "local"):\(chat.id)"
        if let cached = listenTogetherInviteLinks[key] { return cached }
        let link = try await telegram.listenTogetherInviteLink(for: chat)
        listenTogetherInviteLinks[key] = link
        return link
    }

    func listenTogetherContacts() async throws -> [MusicChat] {
        #if DEBUG
        if isDemo {
            return [
                MusicChat(
                    id: "u:3101", peerID: 3101, accessHash: 1, kind: .user,
                    title: "Aiko", username: "aiko"
                ),
                MusicChat(
                    id: "u:3102", peerID: 3102, accessHash: 1, kind: .user,
                    title: "Mika", username: "mika_music"
                ),
                MusicChat(
                    id: "u:3103", peerID: 3103, accessHash: 1, kind: .user,
                    title: "Ren", username: nil
                )
            ]
        }
        #endif
        return try await telegram.telegramContacts()
    }

    func inviteContacts(_ contacts: [MusicChat], to session: ListenTogetherSession) async throws -> Int {
        #if DEBUG
        if isDemo { return contacts.count }
        #endif
        return try await telegram.inviteContacts(contacts, to: session.chat, call: session.call)
    }

    func startListenTogether(in chat: MusicChat) async {
        guard let track = player.track else {
            errorMessage = "Play a track before starting Listen Together."
            return
        }
        await stopListenTogether(endHostedCall: true)
        listenTogetherState = .preparing
        var createdCall: GroupCallReference?
        do {
            let fileURL = try await cachedFile(for: track)
            let presence = ListenTogetherPresence(
                track: track,
                elapsed: player.currentTime,
                isPlaying: player.isPlaying
            )
            let endpoint = try await telegram.startListenTogether(in: chat, presence: presence)
            createdCall = endpoint.call
            try await listenTogetherBroadcaster.connect(to: endpoint)
            if player.isPlaying {
                await listenTogetherBroadcaster.play(fileURL, from: player.currentTime)
            }
            broadcastTrackID = track.id
            broadcastStartOffset = player.currentTime
            broadcastStartedAt = .now
            broadcastWasPlaying = player.isPlaying
            lastCallTitleUpdate = .now
            listenTogetherState = .live(
                ListenTogetherSession(chat: chat, call: endpoint.call, role: .host, presence: presence)
            )
            startListenTogetherCoordinator()
        } catch {
            if let createdCall { try? await telegram.endListenTogether(createdCall) }
            await listenTogetherBroadcaster.disconnect()
            let message = UserFacingError.message(for: error)
            listenTogetherState = .failed(message)
            errorMessage = message
        }
    }

    func joinListenTogether(in chat: MusicChat) async {
        await stopListenTogether(endHostedCall: true)
        listenTogetherState = .preparing
        do {
            guard let call = try await telegram.activeListenTogether(in: chat) else {
                throw TelegramService.ServiceError.groupCallUnavailable
            }
            let presence = ListenTogetherPresence(telegramTitle: call.title)
            let session = ListenTogetherSession(
                chat: chat,
                call: call,
                role: .listener,
                presence: presence
            )
            listenTogetherState = .live(session)
            listenerMetadataTitle = call.title
            listenerMetadataObservedAt = .now
            if let presence { try await synchronizeListener(to: presence) }
            startListenTogetherCoordinator()
        } catch {
            let message = UserFacingError.message(for: error)
            listenTogetherState = .failed(message)
            errorMessage = message
        }
    }

    func stopListenTogether(endHostedCall: Bool = true) async {
        listenTogetherTask?.cancel()
        listenTogetherTask = nil
        if endHostedCall,
           case let .live(session) = listenTogetherState,
           session.role == .host {
            try? await telegram.endListenTogether(session.call)
        }
        await listenTogetherBroadcaster.disconnect()
        listenTogetherState = .idle
        resetListenTogetherRuntime()
    }

    func voteState(for track: Track) -> VoteState {
        voteStates[track.id] ?? VoteState(count: track.upvoteCount ?? 0, chosen: track.didUpvote ?? false)
    }

    func isPlaylistTrack(_ track: Track) -> Bool {
        playlists.contains { $0.id == track.chatID }
    }

    func isPlaylist(_ chat: MusicChat) -> Bool {
        playlists.contains { $0.id == chat.id }
    }

    func moveTracks(from source: IndexSet, to destination: Int) {
        guard let chat = selectedChat, isPlaylist(chat), !source.isEmpty else { return }
        let sourceIndices = source.sorted()
        let moving = sourceIndices.map { tracks[$0] }
        var remaining = tracks
        for index in sourceIndices.reversed() {
            remaining.remove(at: index)
        }
        let removedBeforeDestination = sourceIndices.filter { $0 < destination }.count
        let insertionIndex = min(max(destination - removedBeforeDestination, 0), remaining.count)
        remaining.insert(contentsOf: moving, at: insertionIndex)
        tracks = remaining
        let visibleIDs = Set(remaining.map(\.id))
        let hiddenTracks = (playlistTrackMirrors[chat.id] ?? []).filter {
            !visibleIDs.contains($0.id)
        }
        let completeMirror = remaining + hiddenTracks
        playlistTrackMirrors[chat.id] = completeMirror
        playlistOrders[chat.id] = completeMirror.map(\.id)
        persistLibrary()
    }

    func upvote(_ track: Track) {
        var current = voteState(for: track)
        guard !current.chosen, !current.isSending else { return }
        let previous = current
        current.count += 1
        current.chosen = true
        current.isSending = true
        voteStates[track.id] = current

        Task {
            #if DEBUG
            if isDemo {
                voteStates[track.id]?.isSending = false
                return
            }
            #endif
            guard let chat = await musicSource(for: track) else {
                voteStates[track.id] = previous
                errorMessage = "The music source is no longer available."
                return
            }
            do {
                try await telegram.upvote(track, in: chat)
                voteStates[track.id]?.isSending = false
            } catch {
                voteStates[track.id] = previous
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }

    func openPlaylistPicker(for track: Track) {
        playlistTrack = track
        showPlaylistSheet = true
    }

    func save(_ track: Track, to playlist: MusicChat) async -> Bool {
        guard !isSavingToPlaylist else { return false }
        isSavingToPlaylist = true
        defer { isSavingToPlaylist = false }
        errorMessage = await saveTrack(track, to: playlist)
        return errorMessage == nil
    }

    func saveTracks(_ tracks: [Track], to playlist: MusicChat, onSaved: (String) -> Void) async -> String? {
        guard !isSavingToPlaylist else { return "Could not add this song to the playlist." }
        isSavingToPlaylist = true
        defer { isSavingToPlaylist = false }
        let accountID = activeAccountID
        var failure: String?
        for track in tracks {
            guard activeAccountID == accountID else { return "The music source is no longer available." }
            if let error = await saveTrack(track, to: playlist) {
                failure = error
            } else {
                guard activeAccountID == accountID else { return nil }
                onSaved(track.id)
            }
        }
        return failure
    }

    private func saveTrack(_ track: Track, to playlist: MusicChat) async -> String? {
        #if DEBUG
        if isDemo { return nil }
        #endif
        guard let source = await musicSource(for: track) else {
            return "The music source is no longer available."
        }
        do {
            try await telegram.save(track, from: source, to: playlist)
            pendingPlaylistCreationIDs.remove(playlist.id)
            mirrorSavedTrack(track, in: playlist)
            return nil
        } catch {
            return UserFacingError.message(for: error)
        }
    }

    func createPlaylist(named name: String, saving track: Track) async -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = playlistFolderName
        guard !trimmed.isEmpty, !isSavingToPlaylist else { return false }
        isSavingToPlaylist = true
        defer { isSavingToPlaylist = false }
        #if DEBUG
        if isDemo {
            let playlist = MusicChat(
                id: "c:\(3_000 + playlists.count)",
                peerID: Int64(3_000 + playlists.count),
                accessHash: 1,
                kind: .channel,
                title: trimmed,
                username: nil
            )
            playlists.append(playlist)
            allChats.append(playlist)
            chats.append(playlist)
            mirrorSavedTrack(track, in: playlist)
            return true
        }
        #endif
        guard let source = await musicSource(for: track) else {
            errorMessage = "The music source is no longer available."
            return false
        }
        do {
            let playlist = try await preparePlaylist(named: trimmed, folderName: folderName)
            try await telegram.save(track, from: source, to: playlist)
            pendingPlaylistCreationIDs.remove(playlist.id)
            mirrorSavedTrack(track, in: playlist)
            rememberMusic(in: playlist)
            errorMessage = nil
            return true
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return false
        }
    }

    func createPlaylist(named name: String) async -> MusicChat? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSavingToPlaylist else { return nil }
        isSavingToPlaylist = true
        defer { isSavingToPlaylist = false }
        do {
            #if DEBUG
            if isDemo {
                let playlist = MusicChat(
                    id: "c:\(3_000 + playlists.count)", peerID: Int64(3_000 + playlists.count),
                    accessHash: 1, kind: .channel, title: trimmed, username: nil
                )
                playlists.append(playlist)
                allChats.append(playlist)
                chats.append(playlist)
                return playlist
            }
            #endif
            let playlist = try await preparePlaylist(named: trimmed, folderName: playlistFolderName)
            errorMessage = nil
            return playlist
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return nil
        }
    }

    private func preparePlaylist(named trimmed: String, folderName: String) async throws -> MusicChat {
        let playlist: MusicChat
        if let pending = playlists.first(where: {
            pendingPlaylistCreationIDs.contains($0.id) && $0.title == trimmed
        }) {
            playlist = pending
        } else {
            playlist = try await telegram.createPlaylist(named: trimmed)
            playlists.append(playlist)
            allChats.append(playlist)
            unfiledPlaylistIDs.insert(playlist.id)
            pendingPlaylistCreationIDs.insert(playlist.id)
            // Persist the channel before folder work or forwarding can fail.
            persistLibrary()
        }
        if unfiledPlaylistIDs.contains(playlist.id) {
            do {
                try await telegram.addToPlaylistFolder(playlist, folderName: folderName)
                unfiledPlaylistIDs.remove(playlist.id)
                persistLibrary()
            } catch {
                // A full folder must not prevent saving to the created playlist.
            }
        }
        return playlist
    }

    func deletePlaylist(_ playlist: MusicChat) async -> Bool {
        guard isPlaylist(playlist) else { return false }
        isDeletingPlaylist = true
        defer { isDeletingPlaylist = false }
        #if DEBUG
        if !isDemo {
            do {
                try await telegram.deletePlaylist(playlist)
            } catch {
                errorMessage = UserFacingError.message(for: error)
                return false
            }
        }
        #else
        do {
            try await telegram.deletePlaylist(playlist)
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return false
        }
        #endif

        playlists.removeAll { $0.id == playlist.id }
        allChats.removeAll { $0.id == playlist.id }
        chats.removeAll { $0.id == playlist.id }
        musicChatIndex.removeValue(forKey: playlist.id)
        chatAvatarData.removeValue(forKey: playlist.id)
        playlistOrders.removeValue(forKey: playlist.id)
        playlistTrackMirrors.removeValue(forKey: playlist.id)
        unfiledPlaylistIDs.remove(playlist.id)
        pendingPlaylistCreationIDs.remove(playlist.id)
        if selectedChat?.id == playlist.id {
            selected = nil
            selectedChat = nil
            tracks = []
        }
        persistMusicChatIndex()
        persistLibrary()
        errorMessage = nil
        return true
    }

    func delete(_ track: Track, from playlist: MusicChat) async {
        guard isPlaylist(playlist), !deletingPlaylistTrackIDs.contains(track.id) else { return }
        deletingPlaylistTrackIDs.insert(track.id)
        defer { deletingPlaylistTrackIDs.remove(track.id) }

        #if DEBUG
        if !isDemo {
            do {
                try await telegram.delete(track, from: playlist)
            } catch {
                errorMessage = UserFacingError.message(for: error)
                return
            }
        }
        #else
        do {
            try await telegram.delete(track, from: playlist)
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return
        }
        #endif

        tracks.removeAll { $0.id == track.id }
        if var mirroredTracks = playlistTrackMirrors[playlist.id] {
            mirroredTracks.removeAll { $0.id == track.id }
            playlistTrackMirrors[playlist.id] = mirroredTracks
        } else {
            playlistTrackMirrors[playlist.id] = tracks
        }
        if var order = playlistOrders[playlist.id] {
            order.removeAll { $0 == track.id }
            playlistOrders[playlist.id] = order
        } else {
            playlistOrders[playlist.id] = playlistTrackMirrors[playlist.id]?.map(\.id) ?? []
        }
        persistLibrary()
        errorMessage = nil
    }

    func renamePlaylist(_ playlist: MusicChat, to rawTitle: String) async -> Bool {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isPlaylist(playlist),
              !title.isEmpty,
              title != playlist.title,
              !renamingPlaylistIDs.contains(playlist.id) else { return false }
        renamingPlaylistIDs.insert(playlist.id)
        defer { renamingPlaylistIDs.remove(playlist.id) }

        #if DEBUG
        if !isDemo {
            do {
                try await telegram.rename(playlist, to: title)
            } catch {
                errorMessage = UserFacingError.message(for: error)
                return false
            }
        }
        #else
        do {
            try await telegram.rename(playlist, to: title)
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return false
        }
        #endif

        func updateTitle(in values: inout [MusicChat]) {
            guard let index = values.firstIndex(where: { $0.id == playlist.id }) else { return }
            values[index].title = title
        }
        updateTitle(in: &playlists)
        updateTitle(in: &allChats)
        updateTitle(in: &chats)
        if selectedChat?.id == playlist.id {
            selectedChat?.title = title
        }
        playlists.sort {
            $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
        }
        persistLibrary()
        errorMessage = nil
        return true
    }

    func loadLyrics(for track: Track) async {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo-no-lyrics") {
            lyricsCandidates = []
            lyricsState = .unavailable
            return
        }
        if isDemo {
            let value = TrackLyrics(
                trackID: track.id,
                source: "Demo",
                lines: [
                    LyricLine(sequence: 0, time: 0, text: "Lanterns drift across the avenue"),
                    LyricLine(sequence: 1, time: 24, text: "A quiet rhythm finds its way"),
                    LyricLine(sequence: 2, time: 44, text: "The city folds into the blue"),
                    LyricLine(sequence: 3, time: 65, text: "We carry daylight into night"),
                    LyricLine(sequence: 4, time: 85, text: "And let the distant lights align")
                ],
                isSynced: true,
                matchedTitle: track.displayTitle,
                matchedArtist: track.displayArtist,
                matchedDuration: track.duration
            )
            lyricsCandidates = [value]
            lyricsState = .loaded(value)
            return
        }
        #endif
        if let url = await cache.localURL(for: track),
           await useEmbeddedLyrics(for: track, at: url) { return }
        if case let .loaded(value) = lyricsState, value.trackID == track.id { return }
        if let saved = await lyrics.cachedLyrics(for: track) {
            guard !Task.isCancelled, player.track?.id == track.id else { return }
            lyricsCandidates = saved.matches
            lyricsState = .loaded(saved.selected)
            return
        }
        guard !Task.isCancelled, player.track?.id == track.id else { return }
        lyricsState = .loading
        do {
            let sourceChat = allChats.first(where: { $0.id == track.chatID })
            let attachedLRC: [AttachedLRC]
            #if DEBUG
            if isDemo {
                attachedLRC = []
            } else {
                attachedLRC = (try? await telegram.attachedLyrics(for: track, in: sourceChat)) ?? []
            }
            #else
            attachedLRC = (try? await telegram.attachedLyrics(for: track, in: sourceChat)) ?? []
            #endif
            let result = try await lyrics.lyrics(for: track, attachedLRC: attachedLRC)
            guard !Task.isCancelled, player.track?.id == track.id else { return }
            lyricsCandidates = result?.matches ?? []
            lyricsState = result.map { .loaded($0.selected) } ?? .unavailable
        } catch {
            guard !Task.isCancelled, player.track?.id == track.id else { return }
            lyricsCandidates = []
            lyricsState = .failed(UserFacingError.message(for: error))
        }
    }

    func selectLyrics(_ value: TrackLyrics) {
        guard player.track?.id == value.trackID,
              lyricsCandidates.contains(where: { $0.matchKey == value.matchKey }) else { return }
        lyricsState = .loaded(value)
        Task { await lyrics.select(value) }
    }

    @discardableResult
    private func useEmbeddedLyrics(for track: Track, at url: URL) async -> Bool {
        guard let result = await lyrics.embeddedLyrics(for: track, fileURL: url) else { return false }
        guard !Task.isCancelled, player.track?.id == track.id else { return true }
        lyricsCandidates = result.matches
        lyricsState = .loaded(result.selected)
        return true
    }

    func loadComments(for track: Track) async {
        if commentsTrackID == track.id, case .loaded = commentsState { return }
        commentsTrackID = track.id
        commentsState = .loading
        #if DEBUG
        if isDemo {
            commentsState = .loaded([])
            return
        }
        #endif
        guard let chat = await musicSource(for: track) else {
            commentsState = .failed("The music source is no longer available.")
            return
        }
        do {
            let comments = try await telegram.comments(for: track, in: chat)
            guard !Task.isCancelled, player.track?.id == track.id else { return }
            commentsState = .loaded(comments)
        } catch {
            guard !Task.isCancelled, player.track?.id == track.id else { return }
            commentsState = .failed(UserFacingError.message(for: error))
        }
    }

    func addComment(_ rawText: String, to track: Track) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSendingComment else { return false }
        isSendingComment = true
        defer { isSendingComment = false }

        #if DEBUG
        if isDemo {
            let author = accounts.first(where: { $0.id == activeAccountID })?.displayName ?? "You"
            let comment = TrackComment(
                id: "demo:\(UUID().uuidString)",
                author: author,
                text: text,
                date: .now
            )
            if case let .loaded(values) = commentsState {
                commentsState = .loaded(values + [comment])
            } else {
                commentsState = .loaded([comment])
            }
            return true
        }
        #endif

        guard let chat = await musicSource(for: track) else {
            errorMessage = "The music source is no longer available."
            return false
        }
        do {
            try await telegram.addComment(text, to: track, in: chat)
            commentsTrackID = nil
            await loadComments(for: track)
            return true
        } catch {
            errorMessage = UserFacingError.message(for: error)
            return false
        }
    }

    func loadArtwork(for track: Track) async {
        guard !artworkResolved.contains(track.id),
              artworkLoading.insert(track.id).inserted else { return }
        var resolved = false
        defer {
            artworkLoading.remove(track.id)
            if resolved {
                artworkResolved.insert(track.id)
            }
        }

        if let cached = await artworkStore.data(for: track), !cached.isEmpty {
            applyArtwork(cached, for: track)
            resolved = true
            return
        }
        if let preview = track.artworkPreview, !preview.isEmpty {
            applyArtwork(preview, for: track)
        }
        if let localURL = await cache.localURL(for: track),
           let embedded = await EmbeddedArtworkReader.artwork(from: localURL),
           !embedded.isEmpty {
            let normalized = await artworkStore.save(embedded, for: track)
            applyArtwork(normalized, for: track)
            resolved = true
            return
        }

        #if DEBUG
        if isDemo {
            resolved = true
            return
        }
        #endif
        let canFetchFromTelegram = track.artworkThumbSize != nil
            || (track.messageID > 0 && TelegramMapping.chatID(from: track.chatID) != nil)
        guard canFetchFromTelegram else {
            resolved = true
            return
        }
        guard phase == .ready else { return }
        do {
            if let data = try await telegram.artwork(for: track), !data.isEmpty {
                let normalized = await artworkStore.save(data, for: track)
                applyArtwork(normalized, for: track)
            }
            resolved = true
        } catch {
            // Keep unresolved on transient network/TDLib errors so artwork can be retried.
        }
    }

    private func syncPlayerArtwork(for track: Track) {
        if let artwork = artworkData[track.id], !artwork.isEmpty {
            player.setArtwork(artwork, for: track.id)
        } else {
            player.setArtwork(nil, for: track.id)
            Task { [weak self] in
                await self?.loadArtwork(for: track)
            }
        }
    }

    private func useEmbeddedArtwork(for track: Track, at url: URL) async {
        guard let embedded = await EmbeddedArtworkReader.artwork(from: url), !embedded.isEmpty else { return }
        // Normalize off the main actor before comparing so 3000×3000 FLAC covers never enter RAM raw.
        let normalized = await artworkStore.save(embedded, for: track)
        if let existing = artworkData[track.id], existing.count >= normalized.count { return }
        applyArtwork(normalized, for: track)
        artworkResolved.insert(track.id)
    }

    private func applyArtwork(_ data: Data, for track: Track) {
        artworkData[track.id] = data
        if let existingIndex = artworkLRU.firstIndex(of: track.id) {
            artworkLRU.remove(at: existingIndex)
        }
        artworkLRU.append(track.id)
        if artworkData.count > Self.maxInMemoryArtworkEntries {
            let protectedID = player.track?.id
            var index = 0
            while artworkData.count > Self.maxInMemoryArtworkEntries, index < artworkLRU.count {
                let candidate = artworkLRU[index]
                if candidate == protectedID || candidate == track.id {
                    index += 1
                    continue
                }
                artworkLRU.remove(at: index)
                artworkData.removeValue(forKey: candidate)
                artworkResolved.remove(candidate)
            }
        }
        if player.track?.id == track.id {
            player.setArtwork(data, for: track.id)
        }
    }

    func loadAvatar(for chat: MusicChat) async {
        guard chat.avatarPhotoID != nil,
              chat.avatarDCID != nil,
              !avatarResolved.contains(chat.id),
              avatarLoading.insert(chat.id).inserted else { return }
        defer {
            avatarLoading.remove(chat.id)
            avatarResolved.insert(chat.id)
        }

        if let cached = await chatAvatarStore.data(for: chat) {
            chatAvatarData[chat.id] = cached
            return
        }
        #if DEBUG
        if isDemo { return }
        #endif
        if let data = try? await telegram.avatar(for: chat), !data.isEmpty {
            chatAvatarData[chat.id] = data
            await chatAvatarStore.save(data, for: chat)
        }
    }

    func loadAvatar(for account: TelegramAccount) async {
        guard account.avatarPhotoID != nil, account.avatarDCID != nil else { return }
        let cacheKey = "\(account.id):\(account.avatarPhotoID ?? 0)"
        guard !accountAvatarResolved.contains(cacheKey),
              accountAvatarLoading.insert(cacheKey).inserted else { return }
        defer {
            accountAvatarLoading.remove(cacheKey)
            accountAvatarResolved.insert(cacheKey)
        }

        let peer = accountAvatarPeer(for: account)
        if let cached = await chatAvatarStore.data(for: peer) {
            accountAvatarData[account.id] = cached
            return
        }
        #if DEBUG
        if isDemo { return }
        #endif
        if let data = try? await telegram.avatar(for: account), !data.isEmpty {
            accountAvatarData[account.id] = data
            await chatAvatarStore.save(data, for: peer)
        }
    }

    func toggleFavorite(_ track: Track) {
        knownTracks[track.id] = track
        let matchingIDs = favoriteIDs(matching: track)
        if !matchingIDs.isEmpty {
            guard recordFavoriteChanges(removing: [track]) else { return }
            favorites.subtract(matchingIDs)
        } else {
            guard recordFavoriteChanges(adding: [track]) else { return }
            favorites.insert(track.id)
        }
        persistLibrary()
        if selected == .favorites { tracks = favorites.compactMap { knownTracks[$0] } }
    }

    func addFavorites(_ tracks: [Track]) {
        var added: [Track] = []
        for track in tracks {
            knownTracks[track.id] = track
            if !isFavorite(track) {
                favorites.insert(track.id)
                added.append(track)
            }
        }
        guard recordFavoriteChanges(adding: added) else {
            favorites.subtract(added.map(\.id))
            return
        }
        persistLibrary()
        if selected == .favorites { self.tracks = favorites.compactMap { knownTracks[$0] } }
        favoritesMessage = added.isEmpty
            ? localizedUI("All selected songs are already in Favorites.")
            : String(format: localizedUI("Added %lld songs to Favorites."), Int64(added.count))
    }

    func removeFavorites(_ tracks: [Track]) {
        guard recordFavoriteChanges(removing: tracks) else { return }
        for track in tracks {
            favorites.subtract(favoriteIDs(matching: track))
        }
        persistLibrary()
        if selected == .favorites { self.tracks.removeAll { !favorites.contains($0.id) } }
    }

    func isFavorite(_ track: Track) -> Bool {
        !favoriteIDs(matching: track).isEmpty
    }

    private func favoriteIDs(matching track: Track) -> Set<String> {
        Set(favorites.filter { id in
            id == track.id || knownTracks[id].map { sameDownloadedTrack($0, track) } == true
        })
    }

    private func normalizeFavorites() {
        var uniqueIDs = favorites
        let values = favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
        for track in values where uniqueIDs.contains(track.id) {
            var matchingIDs: Set<String> = [track.id]
            var pending = [track]
            while let candidate = pending.popLast() {
                let additionalIDs = favoriteIDs(matching: candidate).subtracting(matchingIDs)
                matchingIDs.formUnion(additionalIDs)
                pending.append(contentsOf: additionalIDs.compactMap { knownTracks[$0] })
            }
            uniqueIDs.subtract(matchingIDs.subtracting([track.id]))
        }
        guard uniqueIDs != favorites else { return }
        favorites = uniqueIDs
        if selected == .favorites {
            tracks = favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
        }
    }

    func cacheTracks(_ tracks: [Track]) {
        let accountID = activeAccountID
        Task {
            var failedCount = 0
            for track in tracks {
                guard activeAccountID == accountID else { return }
                do { _ = try await cachedFile(for: track) }
                catch { failedCount += 1 }
            }
            guard activeAccountID == accountID, failedCount > 0 else { return }
            errorMessage = failedCount == 1
                ? "One track could not be downloaded."
                : String(format: localizedUI("%lld tracks could not be downloaded."), Int64(failedCount))
        }
    }

    func cacheTrack(_ track: Track) {
        Task {
            do { _ = try await cachedFile(for: track) }
            catch { errorMessage = UserFacingError.message(for: error) }
        }
    }

    func applicationDidEnterBackground() {
        backgroundedAt = Date()
        Task { await telegram.setImportedMusicForeground(false) }
        foregroundReconnectTask?.cancel()
        PlaybackDiagnostics.log("application_background")
        pendingDownloadResumeIDs.formUnion(downloadTasks.keys)
        persistPendingDownloadResumeIDs()
    }

    #if os(macOS)
    func prepareToTerminate() -> TelegramService {
        foregroundReconnectTask?.cancel()
        telegram.closeWebProxyCarriersForShutdown()
        return telegram
    }
    #endif

    func applicationDidBecomeActive() async {
        await telegram.setImportedMusicForeground(true)
        let backgroundDuration = backgroundedAt.map { Date().timeIntervalSince($0) }
        backgroundedAt = nil
        if let backgroundDuration {
            PlaybackDiagnostics.log("application_foreground backgroundSeconds=\(backgroundDuration)")
        }
        await proxyController.refresh()
        guard hasCredentials,
              await telegram.hasAuthorizedSession() else { return }

        if let backgroundDuration, backgroundDuration >= 30, !isAddingAccount {
            let expectedAccountID = activeAccountID
            foregroundReconnectTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try Task.checkCancellation()
                    try await self.telegram.recoverConnectionAfterStandby()
                } catch is CancellationError {
                    PlaybackDiagnostics.log("telegram_foreground_reconnect_cancelled")
                } catch {
                    PlaybackDiagnostics.log("telegram_foreground_reconnect_failed", error: error)
                }
            }
            await foregroundReconnectTask?.value
            guard backgroundedAt == nil, activeAccountID == expectedAccountID else { return }
        }
        guard phase == .ready else { return }
        scheduleImportedPlaylistSync()
        for trackID in pendingDownloadResumeIDs.sorted() {
            if cachedIDs.contains(trackID) {
                clearPendingDownloadResumeID(trackID)
                continue
            }
            guard let track = knownTracks[trackID],
                  resumingDownloadIDs.insert(trackID).inserted else { continue }
            let retryAfterFailure = downloadTasks[trackID] != nil
            Task { [weak self] in
                await self?.resumePendingDownload(track, retryAfterFailure: retryAfterFailure)
            }
        }
    }

    private func resumePendingDownload(_ track: Track, retryAfterFailure: Bool) async {
        defer { resumingDownloadIDs.remove(track.id) }
        do {
            _ = try await cachedFile(for: track)
        } catch is CancellationError {
            return
        } catch {
            guard pendingDownloadResumeIDs.contains(track.id), !cachedIDs.contains(track.id), retryAfterFailure else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            do {
                _ = try await cachedFile(for: track)
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    func isDownloadingAll(in playlist: MusicChat) -> Bool {
        downloadingPlaylistIDs.contains(playlist.id)
    }

    func downloadAll(in playlist: MusicChat) {
        guard isPlaylist(playlist), !isDownloadingAll(in: playlist) else { return }
        let playlistID = playlist.id
        downloadingPlaylistIDs.insert(playlistID)
        Task { [weak self] in
            guard let self else { return }
            defer { downloadingPlaylistIDs.remove(playlistID) }

            // Playlists are paged, so resolve the remainder before starting the
            // batch. The existing cached mirror makes this instant offline.
            if selectedChat?.id == playlistID {
                while hasMoreTracks, selectedChat?.id == playlistID {
                    let previousCount = tracks.count
                    let previousOffset = trackSearchOffsetID
                    await loadMoreTracks()
                    if tracks.count == previousCount,
                       trackSearchOffsetID == previousOffset {
                        break
                    }
                }
            }

            let values = arranged(cachedTracks(in: playlist), in: playlist)
            guard !values.isEmpty else { return }
            var failedCount = 0
            for track in values where !cachedIDs.contains(track.id) {
                do {
                    _ = try await cachedFile(for: track)
                } catch is CancellationError {
                    return
                } catch {
                    failedCount += 1
                }
            }
            if failedCount > 0 {
                errorMessage = failedCount == 1
                    ? "One track could not be downloaded."
                    : String(format: localizedUI("%lld tracks could not be downloaded."), Int64(failedCount))
            }
        }
    }

    func refreshCacheUsage() async {
        await reconcileCachedTracks(tracks.filter { !cachedIDs.contains($0.id) })
        let actualCachedIDs = await cache.cachedTrackIDs()
        let cacheItems = await cache.cachedAudioItems()
        cachedAudioItems = cacheItems.map { item in
            var resolved = item
            if resolved.track == nil {
                resolved.track = knownTracks[item.trackID]
                    ?? sharedDownloadedTracks[item.trackID]
                    ?? queue.first(where: { $0.id == item.trackID })
                    ?? tracks.first(where: { $0.id == item.trackID })
            }
            return resolved
        }
        cachedIDs = actualCachedIDs
        cacheBytes = await cache.totalBytes()
        reconcileSharedDownloads(with: actualCachedIDs)
        if selected == .downloads {
            tracks = downloadedTracks(from: actualCachedIDs)
        }
    }

    func setCacheLimit(_ bytes: Int64) {
        let value = min(max(bytes, CacheLimits.minimum), CacheLimits.maximum)
        guard cacheLimitBytes != value else { return }
        cacheLimitBytes = value
        UserDefaults.standard.set(value, forKey: Self.cacheLimitDefaultsKey)
        let activeTrackIDs = Set(activeTransfers.keys)
        Task {
            await cache.setLimit(value, preserving: activeTrackIDs)
            await refreshCacheUsage()
        }
    }

    func setLyricsServerURL(_ serverURL: URL) async {
        lyricsServerURL = serverURL
        UserDefaults.standard.set(serverURL.absoluteString, forKey: Self.lyricsServerDefaultsKey)
        await lyrics.setServerURL(serverURL)
        lyricsState = .idle
        lyricsCandidates = []
        if let track = player.track {
            Task { await loadLyrics(for: track) }
        }
    }

    /// Adds a new bot configuration or replaces the configuration with the same ID.
    /// Returns a user-facing validation/persistence error, or `nil` on success.
    @discardableResult
    func upsertSearchBot(_ config: SearchBotConfig) -> String? {
        guard let normalized = normalizedSearchBot(config) else {
            return "Enter a valid Telegram bot username ending in “bot”."
        }
        guard !normalized.searchPrefix.contains(where: \.isNewline),
              !normalized.searchSuffix.contains(where: \.isNewline) else {
            return "Search prefix and suffix must each be a single line."
        }
        guard normalized.searchPrefix.count <= 256, normalized.searchSuffix.count <= 256 else {
            return "Search prefix and suffix must each be 256 characters or fewer."
        }
        let duplicate = searchBots.contains {
            $0.id != normalized.id
                && $0.normalizedBotName.caseInsensitiveCompare(normalized.normalizedBotName) == .orderedSame
                && $0.searchPrefix == normalized.searchPrefix
                && $0.searchSuffix == normalized.searchSuffix
        }
        guard !duplicate else { return "This bot search is already configured." }

        let previous = searchBots
        if let index = searchBots.firstIndex(where: { $0.id == normalized.id }) {
            searchBots[index] = normalized
        } else {
            searchBots.append(normalized)
        }
        guard keychain.saveSearchBotConfigs(searchBots) else {
            searchBots = previous
            return "Telisten couldn’t save this bot search to Keychain."
        }
        if importedPlaylistBotID == normalized.id { recordImportedBotSelection() }
        return nil
    }

    func deleteSearchBot(id: UUID) {
        let previous = searchBots
        searchBots.removeAll { $0.id == id }
        guard keychain.saveSearchBotConfigs(searchBots) else {
            searchBots = previous
            errorMessage = "Telisten couldn’t update bot searches in Keychain."
            return
        }
        if importedPlaylistBotID == id { importedPlaylistBotID = nil }
    }

    func moveSearchBots(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let source = offsets.sorted()
        guard !source.isEmpty, source.allSatisfy(searchBots.indices.contains) else { return }
        let previous = searchBots
        let moving = source.map { searchBots[$0] }
        for index in source.reversed() { searchBots.remove(at: index) }
        let removedBeforeDestination = source.lazy.filter { $0 < destination }.count
        let insertionIndex = max(0, min(searchBots.count, destination - removedBeforeDestination))
        searchBots.insert(contentsOf: moving, at: insertionIndex)
        guard keychain.saveSearchBotConfigs(searchBots) else {
            searchBots = previous
            errorMessage = "Telisten couldn’t update bot searches in Keychain."
            return
        }
    }

    func removeDownload(_ track: Track) {
        Task {
            do {
                try await cache.remove(track)
                clearPendingDownloadResumeID(track.id)
                cachedIDs.remove(track.id)
                downloads[track.id] = DownloadStatus.none
                await refreshCacheUsage()
                if selected == .downloads { tracks.removeAll { $0.id == track.id } }
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }

    func removeDownloads(_ tracks: [Track]) {
        let accountID = activeAccountID
        Task {
            var failure: Error?
            for track in tracks {
                guard activeAccountID == accountID else { return }
                do {
                    try await cache.remove(track)
                    guard activeAccountID == accountID else { return }
                    clearPendingDownloadResumeID(track.id)
                    downloads[track.id] = DownloadStatus.none
                } catch { failure = error }
            }
            guard activeAccountID == accountID else { return }
            await refreshCacheUsage()
            if let failure { errorMessage = UserFacingError.message(for: failure) }
        }
    }

    var isCacheManagementBusy: Bool {
        downloads.values.contains(where: \.isDownloading)
    }

    func canRemoveCachedAudio(trackID: String) -> Bool {
        guard downloads[trackID]?.isDownloading != true else { return false }
        return player.track?.id != trackID || (!player.hasCurrentItem && !player.isLoading)
    }

    func removeCachedAudio(_ item: CachedAudioItem) {
        guard canRemoveCachedAudio(trackID: item.trackID) else { return }
        Task {
            do {
                try await cache.removeCachedAudio(trackID: item.trackID)
                clearPendingDownloadResumeID(item.trackID)
                downloads[item.trackID] = DownloadStatus.none
                await refreshCacheUsage()
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }

    func clearOfflineCache() {
        guard !isCacheManagementBusy else { return }
        Task {
            var preservedIDs = Set(activeTransfers.keys)
            if (player.hasCurrentItem || player.isLoading), let trackID = player.track?.id {
                preservedIDs.insert(trackID)
            }
            do {
                try await cache.clearCachedAudio(except: preservedIDs)
                for trackID in Array(pendingDownloadResumeIDs) where !preservedIDs.contains(trackID) {
                    clearPendingDownloadResumeID(trackID)
                }
                for item in cachedAudioItems where !preservedIDs.contains(item.trackID) {
                    downloads[item.trackID] = DownloadStatus.none
                }
                await refreshCacheUsage()
            } catch {
                errorMessage = UserFacingError.message(for: error)
            }
        }
    }

    func next() {
        advanceQueue(automatically: false)
    }

    private func advanceQueue(automatically: Bool) {
        if playingImportedPlaylistID != nil {
            advanceImportedTrack(backwards: false, automatically: automatically)
            return
        }
        guard !queue.isEmpty else { return }
        let index: Int
        switch playbackMode {
        case .shuffle:
            let candidates = queue.indices.filter { $0 != currentQueueIndex }
            index = candidates.randomElement() ?? 0
        case .order, .repeatOne:
            guard let currentQueueIndex, currentQueueIndex + 1 < queue.count else { return }
            index = currentQueueIndex + 1
        case .reverseOrder:
            guard let currentQueueIndex, currentQueueIndex > 0 else { return }
            index = currentQueueIndex - 1
        }
        playQueueTrack(at: index, automaticallyAdvancingFrom: automatically ? player.track?.id : nil)
    }

    func previous() {
        if player.currentTime > 5 {
            player.seek(to: 0)
            return
        }
        if playingImportedPlaylistID != nil {
            advanceImportedTrack(backwards: true)
            return
        }
        guard !queue.isEmpty else { return }
        let current = currentQueueIndex ?? 0
        let index: Int
        switch playbackMode {
        case .shuffle:
            let candidates = queue.indices.filter { $0 != currentQueueIndex }
            index = candidates.randomElement() ?? current
        case .order, .repeatOne:
            index = max(current - 1, 0)
        case .reverseOrder:
            index = min(current + 1, queue.count - 1)
        }
        playQueueTrack(at: index)
    }

    func cyclePlaybackMode() {
        setPlaybackMode(playbackMode.next)
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        let changed = playbackMode != mode
        playbackMode = mode
        persistLibrary()
        if changed, playingImportedPlaylistID != nil {
            importedNextEntryID = nil
            importedPrefetchTask?.cancel()
            importedPrefetchTask = nil
            prefetchImportedNextTrack()
        }
    }

    private func playQueueTrack(at index: Int, automaticallyAdvancingFrom previousTrackID: String? = nil) {
        guard let track = beginQueueTrack(at: index) else { return }
        schedulePlayback(of: track, automaticallyAdvancingFrom: previousTrackID)
    }

    private func beginQueueTrack(at index: Int) -> Track? {
        guard queue.indices.contains(index) else { return nil }
        currentQueueIndex = index
        let track = queue[index]
        knownTracks[track.id] = track
        resetTrackDetails(ifChangingTo: track)
        player.beginLoading(track)
        syncPlayerArtwork(for: track)
        persistLibrary()
        return track
    }

    private func schedulePlayback(of track: Track, automaticallyAdvancingFrom previousTrackID: String? = nil) {
        playbackTask?.cancel()
        automaticPlaybackStart = nil
        playbackTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let startedTrack: Track?
            if let previousTrackID {
                startedTrack = await self.prepareAutomaticPlayback(track, previousTrackID: previousTrackID)
            } else {
                startedTrack = await self.prepareAndPlay(track)
            }
            guard let startedTrack, !Task.isCancelled, self.player.track?.id == startedTrack.id else { return }
            await self.loadLyrics(for: startedTrack)
        }
    }

    private func prepareAutomaticPlayback(_ track: Track, previousTrackID: String) async -> Track? {
        await withAutomaticPlaybackTime {
            await prepareAndPlay(track, automaticallyAdvancingFrom: previousTrackID)
        }
    }

    private func withAutomaticPlaybackTime<Result>(_ operation: @MainActor () async -> Result) async -> Result {
        #if os(iOS)
        // The old item has ended, so keep the app running during the gap before the next item starts.
        var backgroundTask = UIBackgroundTaskIdentifier.invalid
        func endBackgroundTask() {
            guard backgroundTask != .invalid else { return }
            let identifier = backgroundTask
            backgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(identifier)
        }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Automatic audio playback") {
            endBackgroundTask()
        }
        defer { endBackgroundTask() }
        #endif
        return await operation()
    }

    private func prepareAndPlay(_ track: Track, automaticallyAdvancingFrom previousTrackID: String? = nil) async -> Track? {
        PlaybackDiagnostics.log("playback_start track=\(track.id) size=\(track.size) mime=\(track.mimeType)")
        if let url = await cache.localURL(for: track) {
            guard !Task.isCancelled, player.track?.id == track.id else { return nil }
            playCachedTrack(track, from: url)
            if previousTrackID != nil {
                await waitForPlaybackStart(of: track, until: .now.advanced(by: Self.automaticPlaybackStartTimeout))
            }
            return track
        }

        PlaybackDiagnostics.log("playback_cache_miss track=\(track.id)")
        guard !Task.isCancelled, player.track?.id == track.id else { return nil }
        if cachedIDs.remove(track.id) != nil {
            if downloads[track.id]?.isCached == true {
                downloads[track.id] = DownloadStatus.none
            }
            if selected == .downloads { tracks.removeAll { $0.id == track.id } }
            Task { [weak self] in await self?.refreshCacheUsage() }
        }

        let deadline = ContinuousClock.now.advanced(by: Self.automaticPlaybackStartTimeout)
        if let previousTrackID, await telegram.videoConnectionState() == "connectionStateWaitingForNetwork" {
            return await playCachedFallback(after: track, excluding: previousTrackID, error: .notConnectedToInternet)
        }
        guard !Task.isCancelled, player.track?.id == track.id, player.isPlaybackRequested else { return nil }
        let transfer = await progressiveTransfer(for: track)
        guard !Task.isCancelled, player.track?.id == track.id, player.isPlaybackRequested else { return nil }
        let startID = UUID()
        if previousTrackID != nil { automaticPlaybackStart = (startID, track.id) }
        defer {
            if automaticPlaybackStart?.id == startID { automaticPlaybackStart = nil }
        }
        player.loadStreaming(track) { offset, length in
            try await transfer.bytes(at: offset, length: length)
        }
        // Start caching even before the decoder requests bytes. Automatic
        // playback handles startup failures itself while the shared download can continue.
        cacheDuringPlayback(track, reportsPlaybackFailure: previousTrackID == nil)
        if let previousTrackID {
            await waitForPlaybackStart(of: track, until: deadline)
            if !player.isPlaying {
                let error: URLError.Code = player.isLoading ? .timedOut : .cannotLoadFromNetwork
                return await playCachedFallback(after: track, excluding: previousTrackID, error: error)
            }
        }
        return track
    }

    private func waitForPlaybackStart(of track: Track, until deadline: ContinuousClock.Instant) async {
        // A connected TDLib client can still stall. Wait for AVPlayer to actually start playing.
        while !Task.isCancelled, player.track?.id == track.id, player.isLoading, !player.isPlaying,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func playCachedFallback(after track: Track, excluding previousTrackID: String, error: URLError.Code) async -> Track? {
        guard let index = currentQueueIndex, queue.indices.contains(index), queue[index].id == track.id else { return nil }
        let candidates: [Int]
        switch playbackMode {
        case .order:
            candidates = Array((index + 1)..<queue.count)
        case .reverseOrder:
            candidates = Array((0..<index).reversed())
        case .shuffle:
            candidates = queue.indices.filter { $0 != index && queue[$0].id != previousTrackID }.shuffled()
        case .repeatOne:
            candidates = []
        }
        for candidate in candidates {
            guard !Task.isCancelled, player.track?.id == track.id, player.isPlaybackRequested else { return nil }
            if player.isPlaying { return track }
            guard queue.indices.contains(candidate) else { continue }
            let next = queue[candidate]
            guard next.id != track.id, let url = await cache.localURL(for: next) else { continue }
            guard !Task.isCancelled, player.track?.id == track.id, player.isPlaybackRequested else { return nil }
            if player.isPlaying { return track }
            guard queue.indices.contains(candidate), queue[candidate].id == next.id,
                  beginQueueTrack(at: candidate) != nil else { continue }
            PlaybackDiagnostics.log("playback_cached_fallback skipped=\(track.id) track=\(next.id) error=\(error.rawValue)")
            playCachedTrack(next, from: url)
            await waitForPlaybackStart(of: next, until: .now.advanced(by: Self.automaticPlaybackStartTimeout))
            return next
        }
        guard !Task.isCancelled, player.track?.id == track.id, player.isPlaybackRequested else { return nil }
        if player.isPlaying { return track }
        PlaybackDiagnostics.log("playback_cached_fallback_unavailable track=\(track.id) error=\(error.rawValue)")
        player.beginLoading(track)
        syncPlayerArtwork(for: track)
        player.pause()
        errorMessage = UserFacingError.message(for: URLError(error))
        return nil
    }

    private func playCachedTrack(_ track: Track, from url: URL) {
        PlaybackDiagnostics.log("playback_cache_hit track=\(track.id)")
        cachedIDs.insert(track.id)
        downloads[track.id] = DownloadStatus(progress: 1, isCached: true)
        knownTracks[track.id] = track
        persistLibrary()
        player.load(track, from: url, autoplay: player.isPlaybackRequested)
        Task { [weak self] in
            await self?.useEmbeddedArtwork(for: track, at: url)
            await self?.prefetchNextPlaylistTrack(after: track)
        }
    }

    private func cacheDuringPlayback(_ track: Track, fallbackError: String? = nil, reportsPlaybackFailure: Bool = true) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.cachedFile(for: track)
                guard self.player.track?.id == track.id else { return }
                self.player.useCachedFileIfNeeded(track, from: url)
                if self.isPlaylistTrack(track) {
                    await self.prefetchNextPlaylistTrack(after: track)
                }
            } catch is CancellationError {
                return
            } catch {
                PlaybackDiagnostics.log("playback_download_failed track=\(track.id) previousPlayerError=\(fallbackError ?? "none")", error: error)
                if reportsPlaybackFailure, self.player.track?.id == track.id,
                   fallbackError != nil || self.player.isLoading {
                    self.player.failLoading()
                    self.errorMessage = UserFacingError.message(for: error)
                }
                return
            }
        }
    }

    private func prefetchNextPlaylistTrack(after track: Track) async {
        let connection = await telegram.videoConnectionState()
        guard connection == "connectionStateReady" || connection == "connectionStateUpdating",
              player.track?.id == track.id, player.isPlaybackRequested,
              let index = currentQueueIndex,
              queue.indices.contains(index),
              queue[index].id == track.id else { return }

        let nextIndex: Int?
        switch playbackMode {
        case .order:
            nextIndex = queue.indices.contains(index + 1) ? index + 1 : nil
        case .reverseOrder:
            nextIndex = queue.indices.contains(index - 1) ? index - 1 : nil
        case .repeatOne, .shuffle:
            nextIndex = nil
        }
        guard let nextIndex else { return }

        let nextTrack = queue[nextIndex]
        do {
            _ = try await cachedFile(for: nextTrack)
        } catch {
            // Prefetch is opportunistic. Normal playback will retry if it is still needed.
        }
    }

    private func cachedFile(for track: Track) async throws -> URL {
        if let url = await cache.localURL(for: track) {
            clearPendingDownloadResumeID(track.id)
            cachedIDs.insert(track.id)
            downloads[track.id] = DownloadStatus(progress: 1, isCached: true)
            knownTracks[track.id] = track
            persistLibrary()
            return url
        }
        if let existing = downloadTasks[track.id] {
            let url = try await existing.value
            clearPendingDownloadResumeID(track.id)
            return url
        }
        knownTracks[track.id] = track
        downloads[track.id] = DownloadStatus(
            progress: downloads[track.id]?.progress ?? 0,
            isCached: false,
            isDownloading: true
        )
        persistLibrary()
        let cache = cache
        PlaybackDiagnostics.log("download_start track=\(track.id) size=\(track.size) mime=\(track.mimeType)")
        let task = Task<URL, Error> {
            // Register the task before suspending to resolve its Telegram source.
            // Playback and Download All must share one transfer/commit per file.
            let transfer = await progressiveTransfer(for: track)
            let temporary = await cache.partialLocation(for: track).dataURL
            try await transfer.downloadAll { [weak self] value in
                let bytes = await cache.totalBytes()
                await MainActor.run {
                    self?.downloads[track.id] = DownloadStatus(
                        progress: value,
                        isCached: false,
                        isDownloading: true
                    )
                    self?.cacheBytes = bytes
                }
            }
            let destination = try await cache.commit(temporary, track: track)
            await transfer.didCommit(to: destination)
            // Resume a waiting stream before cache refresh or lyric extraction.
            player.useCachedFileIfNeeded(track, from: destination)
            return destination
        }
        downloadTasks[track.id] = task
        pendingDownloadResumeIDs.insert(track.id)
        persistPendingDownloadResumeIDs()
        defer {
            downloadTasks.removeValue(forKey: track.id)
            activeTransfers.removeValue(forKey: track.id)
        }
        do {
            let url = try await task.value
            PlaybackDiagnostics.log("download_complete track=\(track.id) size=\(track.size)")
            cachedIDs.insert(track.id)
            clearPendingDownloadResumeID(track.id)
            downloads[track.id] = DownloadStatus(progress: 1, isCached: true)
            knownTracks[track.id] = track
            await refreshCacheUsage()
            persistLibrary()
            // Persist embedded lyrics for Download All, and replace provisional
            // server lyrics immediately when the currently streaming file finishes.
            await useEmbeddedLyrics(for: track, at: url)
            await useEmbeddedArtwork(for: track, at: url)
            return url
        } catch {
            PlaybackDiagnostics.log("download_failed track=\(track.id) progress=\(downloads[track.id]?.progress ?? 0) size=\(track.size)", error: error)
            cacheBytes = await cache.totalBytes()
            downloads[track.id] = DownloadStatus(
                progress: downloads[track.id]?.progress ?? 0,
                isCached: false,
                isDownloading: false
            )
            throw error
        }
    }

    private func progressiveTransfer(for track: Track) async -> ProgressiveAudioTransfer {
        if let transfer = activeTransfers[track.id] { return transfer }
        let location = await cache.partialLocation(for: track)
        let telegram = telegram
        // Another caller may have created the transfer while resolving the
        // cache location was suspended. Two actors must never write to the same partial file.
        if let transfer = activeTransfers[track.id] { return transfer }
        let transfer = ProgressiveAudioTransfer(
            trackID: track.id,
            fileSize: track.size,
            location: location,
            provider: { offset, length, priority in
                switch priority {
                case .playback:
                    try await telegram.stream(
                        track,
                        offset: offset,
                        length: length
                    )
                case .background:
                    try await telegram.streamForDownload(
                        track,
                        offset: offset,
                        length: length
                    )
                }
            }
        )
        activeTransfers[track.id] = transfer
        return transfer
    }

    private func musicSource(for track: Track) async -> MusicChat? {
        if let chat = allChats.first(where: { $0.id == track.chatID }) { return chat }
        if let selectedChat, selectedChat.id == track.chatID { return selectedChat }
        if let bot = await telegram.cachedSearchBot(chatID: track.chatID) { return bot }

        for config in searchBots {
            guard let bot = try? await telegram.searchBotChat(config) else { continue }
            if bot.id == track.chatID { return bot }
        }
        return nil
    }

    private func startListenTogetherCoordinator() {
        listenTogetherTask?.cancel()
        listenTogetherTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                switch self.listenTogetherState {
                case let .live(session) where session.role == .host:
                    await self.synchronizeHost(session)
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                case let .live(session) where session.role == .listener:
                    await self.refreshListener(session)
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                default:
                    return
                }
            }
        }
    }

    private func synchronizeHost(_ existingSession: ListenTogetherSession) async {
        guard let track = player.track else { return }
        var session = existingSession
        var forceTitleUpdate = false

        if let streamError = await listenTogetherBroadcaster.consumeError() {
            errorMessage = streamError
        }

        do {
            if broadcastTrackID != track.id {
                let fileURL = try await cachedFile(for: track)
                if player.isPlaying {
                    await listenTogetherBroadcaster.play(fileURL, from: player.currentTime)
                } else {
                    await listenTogetherBroadcaster.pause()
                }
                broadcastTrackID = track.id
                broadcastStartOffset = player.currentTime
                broadcastStartedAt = .now
                broadcastWasPlaying = player.isPlaying
                forceTitleUpdate = true
            } else if broadcastWasPlaying != player.isPlaying {
                if player.isPlaying, let fileURL = await cache.localURL(for: track) {
                    await listenTogetherBroadcaster.play(fileURL, from: player.currentTime)
                    broadcastStartOffset = player.currentTime
                    broadcastStartedAt = .now
                } else {
                    await listenTogetherBroadcaster.pause()
                }
                broadcastWasPlaying = player.isPlaying
                forceTitleUpdate = true
            } else if player.isPlaying, let startedAt = broadcastStartedAt {
                let expected = broadcastStartOffset + Date.now.timeIntervalSince(startedAt)
                if abs(expected - player.currentTime) > 2.5,
                   let fileURL = await cache.localURL(for: track) {
                    await listenTogetherBroadcaster.play(fileURL, from: player.currentTime)
                    broadcastStartOffset = player.currentTime
                    broadcastStartedAt = .now
                    forceTitleUpdate = true
                }
            }

            let presence = ListenTogetherPresence(
                track: track,
                elapsed: player.currentTime,
                isPlaying: player.isPlaying
            )
            let shouldUpdateTitle = forceTitleUpdate
                || lastCallTitleUpdate == nil
                || Date.now.timeIntervalSince(lastCallTitleUpdate ?? .distantPast) >= 12
            if shouldUpdateTitle {
                try await telegram.updateListenTogetherTitle(
                    session.call,
                    title: presence.telegramTitle
                )
                session.call.title = presence.telegramTitle
                lastCallTitleUpdate = .now
            }
            session.presence = presence
            listenTogetherState = .live(session)
        } catch {
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func refreshListener(_ existingSession: ListenTogetherSession) async {
        do {
            guard let call = try await telegram.refreshListenTogether(existingSession.call) else {
                listenTogetherState = .failed("This Listen Together session has ended.")
                listenTogetherTask?.cancel()
                return
            }
            if listenerMetadataTitle != call.title {
                listenerMetadataTitle = call.title
                listenerMetadataObservedAt = .now
            }
            guard var presence = ListenTogetherPresence(telegramTitle: call.title) else {
                throw TelegramService.ServiceError.groupCallUnavailable
            }
            if presence.isPlaying, let observedAt = listenerMetadataObservedAt {
                presence.elapsed = min(
                    presence.duration,
                    presence.elapsed + Date.now.timeIntervalSince(observedAt)
                )
            }
            try await synchronizeListener(to: presence)
            listenTogetherState = .live(
                ListenTogetherSession(
                    chat: existingSession.chat,
                    call: call,
                    role: .listener,
                    presence: presence
                )
            )
        } catch {
            let message = UserFacingError.message(for: error)
            listenTogetherState = .failed(message)
            errorMessage = message
            listenTogetherTask?.cancel()
        }
    }

    private func synchronizeListener(to presence: ListenTogetherPresence) async throws {
        let track: Track
        if let current = player.track, listenTogetherMatchScore(current, presence: presence) < 20 {
            track = current
        } else {
            var candidates = Array(knownTracks.values) + tracks + queue
            #if DEBUG
            if !isDemo {
                let query = presence.title.replacingOccurrences(of: "_", with: " ")
                candidates += try await telegram.searchAllMusic(query: query)
            }
            #else
            let query = presence.title.replacingOccurrences(of: "_", with: " ")
            candidates += try await telegram.searchAllMusic(query: query)
            #endif
            let unique = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            guard let match = unique.values.min(by: {
                listenTogetherMatchScore($0, presence: presence)
                    < listenTogetherMatchScore($1, presence: presence)
            }), listenTogetherMatchScore(match, presence: presence) < 70 else {
                throw TelegramService.ServiceError.groupCallUnavailable
            }
            track = match
        }

        if player.track?.id != track.id {
            play(track, from: [track])
            for _ in 0..<80 {
                guard player.track?.id == track.id, player.isLoading else { break }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        guard player.track?.id == track.id else { return }
        if abs(player.currentTime - presence.elapsed) > 2.5 {
            player.seek(to: presence.elapsed)
        }
        if presence.isPlaying {
            if !player.isPlaying, !player.isLoading { player.play() }
        } else if player.isPlaying || player.isLoading {
            player.pause()
        }
    }

    private func listenTogetherMatchScore(_ track: Track, presence: ListenTogetherPresence) -> Double {
        let targetTitle = normalizedListenTogetherText(presence.title)
        let candidateTitle = normalizedListenTogetherText(track.displayTitle)
        let titlePenalty: Double
        if targetTitle == candidateTitle {
            titlePenalty = 0
        } else if targetTitle.contains(candidateTitle) || candidateTitle.contains(targetTitle) {
            titlePenalty = 12
        } else {
            let targetWords = Set(targetTitle.split(separator: " "))
            let candidateWords = Set(candidateTitle.split(separator: " "))
            let overlap = targetWords.intersection(candidateWords).count
            titlePenalty = overlap > 0 ? 38 : 100
        }
        let durationPenalty = min(abs(track.duration - presence.duration), 30)
        let artistPenalty = normalizedListenTogetherText(track.displayArtist)
            == normalizedListenTogetherText(presence.artist) ? 0.0 : 3.0
        return titlePenalty + durationPenalty + artistPenalty
    }

    private func normalizedListenTogetherText(_ value: String) -> String {
        let expanded = value.replacingOccurrences(of: "_", with: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        return expanded.unicodeScalars
            .map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private func resetListenTogetherRuntime() {
        broadcastTrackID = nil
        broadcastStartedAt = nil
        broadcastStartOffset = 0
        broadcastWasPlaying = false
        lastCallTitleUpdate = nil
        listenerMetadataTitle = nil
        listenerMetadataObservedAt = nil
    }

    private func completeLogin(profile: TelegramAccount) async throws {
        do {
            try await finishLogin(profile: profile)
        } catch {
            await recoverFromFailedFreshSessionCommit(error)
            throw error
        }
    }

    private func finishLogin(profile initialProfile: TelegramAccount) async throws {
        phase = .connecting
        if activeAccountID == nil {
            activeAccountID = "legacy"
        }
        var profile = initialProfile
        if let replacement = accounts.first(where: {
            $0.userID == profile.userID && $0.id != profile.id
        }) {
            try await telegram.replaceCurrentSession(withAccountID: replacement.id)
            activeAccountID = replacement.id
            profile.id = replacement.id
            // The temporary authorization slot intentionally starts empty. Once
            // it replaces an existing account, restore that account's local
            // queues, favorites, playlist mirrors and known tracks before any
            // network refresh can persist over them.
            restoreLibrary()
            accounts.removeAll { $0.id != replacement.id && $0.userID == profile.userID }
        }
        if let index = accounts.firstIndex(where: { $0.id == profile.id }) {
            accounts[index] = profile
        } else {
            accounts.append(profile)
        }
        isAddingAccount = false
        previousAccountID = nil
        persistAccounts()
        phase = .ready
        errorMessage = nil
        let committedAccountID = profile.id
        postLoginRefreshTask?.cancel()
        postLoginRefreshTask = Task { [weak self] in
            await self?.refreshAfterLogin(profile: profile, accountID: committedAccountID)
        }
    }

    private func refreshAfterLogin(profile: TelegramAccount, accountID: String) async {
        await loadAvatar(for: profile)
        guard !Task.isCancelled, activeAccountID == accountID else { return }
        do {
            let loadedChats = try await telegram.loadChats()
            guard !Task.isCancelled, activeAccountID == accountID else { return }
            allChats = mergedChats(loadedChats, with: playlists)
            applyMusicChatIndex()
            await refreshPlaylists(expectedAccountID: accountID)
            guard !Task.isCancelled, activeAccountID == accountID else { return }
            beginMusicChatIndexing()
            scheduleImportedPlaylistSync()
        } catch is CancellationError {
            return
        } catch {
            // Authorization and local account commit already succeeded. Keep
            // the offline library open and retry Telegram content later.
            guard activeAccountID == accountID else { return }
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func recoverFromFailedFreshSessionCommit(_ error: Error) async {
        let accountToRestore = previousAccountID
        await telegram.discardSession()
        passwordRequestedByQRCode = false
        isAddingAccount = false
        activeAccountID = accountToRestore
        previousAccountID = nil
        if let accountToRestore {
            await activateAccount(accountToRestore)
        } else {
            resetForAccountTransition()
            phase = .signedOut
        }
        errorMessage = UserFacingError.message(for: error)
    }

    private func activateAccount(_ id: String) async {
        resetForAccountTransition()
        activeAccountID = id
        restoreLibrary()
        phase = .connecting
        await telegram.useAccount(id)
        guard await telegram.hasAuthorizedSession() else {
            phase = .signedOut
            return
        }
        do {
            let restoredChats = try await telegram.restoreSession()
            guard await telegram.hasAuthorizedSession() else {
                phase = .signedOut
                return
            }
            allChats = mergedChats(restoredChats, with: playlists)
            await refreshActiveAccountProfile()
            applyMusicChatIndex()
            await refreshPlaylists()
            phase = .ready
            if let track = player.track {
                syncPlayerArtwork(for: track)
            }
            beginMusicChatIndexing()
            scheduleImportedPlaylistSync()
            errorMessage = nil
        } catch {
            if UserFacingError.isExpiredTelegramSession(error) {
                phase = .signedOut
                errorMessage = UserFacingError.message(for: error)
            } else {
                phase = canOpenLibrary ? .ready : .signedOut
                if !canOpenLibrary {
                    errorMessage = UserFacingError.message(for: error)
                }
            }
        }
    }

    private func resetForAccountTransition() {
        importedSyncTask?.cancel()
        importedSyncTask = nil
        importedSyncScheduleTask?.cancel()
        importedSyncScheduleTask = nil
        importedSyncOperationID = nil
        isSyncingImportedPlaylists = false
        importedPlaylistSyncError = nil
        importedPlaylistSyncState = ImportedPlaylistSyncState()
        favoriteSyncError = nil
        favoriteSyncState = FavoriteSyncState()
        importedSyncNeedsAnotherPass = false
        cancelImportedPlayback()
        importedPreparation?.task.cancel()
        importedPreparation = nil
        importedPlaylists = []
        importedPlaylistErrors = [:]
        playbackTask?.cancel()
        playbackTask = nil
        postLoginRefreshTask?.cancel()
        postLoginRefreshTask = nil
        foregroundReconnectTask?.cancel()
        foregroundReconnectTask = nil
        musicChatIndexTask?.cancel()
        listenTogetherTask?.cancel()
        listenTogetherTask = nil
        Task { await listenTogetherBroadcaster.disconnect() }
        listenTogetherState = .idle
        showListenTogetherSheet = false
        resetListenTogetherRuntime()
        player.reset()
        allChats = []
        chats = []
        savedChatIDs = []
        tracks = []
        selected = nil
        selectedChat = nil
        playlists = []
        playlistTrack = nil
        playlistTrackMirrors = [:]
        showPlaylistSheet = false
        showNowPlaying = false
        lyricsState = .idle
        lyricsCandidates = []
        commentsState = .idle
        commentsTrackID = nil
        voteStates = [:]
        artworkData = [:]
        artworkLoading = []
        artworkResolved = []
        artworkLRU = []
        chatAvatarData = [:]
        avatarLoading = []
        avatarResolved = []
        accountAvatarData = [:]
        accountAvatarLoading = []
        accountAvatarResolved = []
        listenTogetherInviteLinks = [:]
        botSearchOperationID = nil
        botSearchRefreshTask?.cancel()
        botSearchRefreshTask = nil
        botSearchConversationStartID = nil
        activeBotSearchConfig = nil
        botSearchMessages = []
        botSearchError = nil
        isBotSearching = false
        showBotSearch = false
        currentQueueIndex = nil
    }

    private func performBotSearch(
        startingWith initialCommand: String? = nil,
        operation: () async throws -> [BotSearchMessage]
    ) async {
        let operationID = UUID()
        botSearchRefreshTask?.cancel()
        botSearchOperationID = operationID
        isBotSearching = true
        botSearchError = nil
        var waitForRefresh = false
        if initialCommand != nil {
            botSearchConversationStartID = nil
        }
        defer {
            if botSearchOperationID == operationID, !waitForRefresh {
                isBotSearching = false
            }
        }

        do {
            let values = try await operation()
            guard botSearchOperationID == operationID else { return }
            if let initialCommand {
                let sentCommand = values.last(where: {
                    $0.isOutgoing
                        && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == initialCommand
                })
                if let sentCommand {
                    botSearchConversationStartID = sentCommand.id
                } else if botSearchConversationStartID == nil,
                          let firstIncomingID = values.filter({ !$0.isOutgoing }).map(\.id).min() {
                    botSearchConversationStartID = firstIncomingID
                }
            }
            _ = applyBotSearchSnapshot(
                values,
                initialCommand: initialCommand,
                operationID: operationID
            )
            waitForRefresh = !values.contains(where: { !$0.isOutgoing })
            startBotSearchRefresh(
                operationID: operationID,
                initialCommand: initialCommand
            )
        } catch is CancellationError {
            // A newer bot action or account switch superseded this request.
        } catch {
            guard botSearchOperationID == operationID else { return }
            botSearchError = UserFacingError.message(for: error)
        }
    }

    private func startBotSearchRefresh(
        operationID: UUID,
        initialCommand: String?
    ) {
        guard let config = activeBotSearchConfig else { return }
        botSearchRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if botSearchOperationID == operationID {
                    isBotSearching = false
                }
            }
            var sawIncomingResponse = false
            var stableReadsAfterResponse = 0

            // Bot replies are frequently created and then edited in place. Keep
            // refreshing long enough to render those streamed edits, while using
            // a slower tail so an unusually slow bot does not hammer Telegram.
            for attempt in 0..<75 {
                if Task.isCancelled || botSearchOperationID != operationID { return }
                let delay: Duration = attempt < 20 ? .milliseconds(750) : .seconds(2)
                try? await Task.sleep(for: delay)
                if Task.isCancelled || botSearchOperationID != operationID { return }

                do {
                    let values = try await telegram.botSearchHistory(config: config)
                    let changed = applyBotSearchSnapshot(
                        values,
                        initialCommand: initialCommand,
                        operationID: operationID
                    )
                    let hasIncoming = botSearchMessages.contains { !$0.isOutgoing }
                    sawIncomingResponse = sawIncomingResponse || hasIncoming
                    if sawIncomingResponse {
                        stableReadsAfterResponse = changed ? 0 : stableReadsAfterResponse + 1
                        if stableReadsAfterResponse >= 10 { return }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    // The foreground operation reports actionable failures. A
                    // transient refresh failure should not erase a reply already
                    // on screen; the next bounded poll can recover the stream.
                    continue
                }
            }
        }
    }

    @discardableResult
    private func applyBotSearchSnapshot(
        _ values: [BotSearchMessage],
        initialCommand: String?,
        operationID: UUID
    ) -> Bool {
        guard botSearchOperationID == operationID else { return false }
        if botSearchConversationStartID == nil,
           let initialCommand,
           let sent = values.last(where: {
               $0.isOutgoing
                   && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == initialCommand
           }) {
            botSearchConversationStartID = sent.id
        }

        let scoped: [BotSearchMessage]
        if let startID = botSearchConversationStartID {
            scoped = values.filter { $0.id >= startID }
        } else if initialCommand != nil {
            // Do not flash an older conversation while Telegram is committing
            // the newly sent command to history.
            scoped = []
        } else {
            scoped = Array(values.suffix(40))
        }

        var messagesByID = Dictionary(uniqueKeysWithValues: botSearchMessages.map { ($0.id, $0) })
        for message in scoped {
            if let existing = messagesByID[message.id],
               existing.date > message.date || existing == message {
                continue
            }
            messagesByID[message.id] = message
        }
        let merged = Array(messagesByID.values.sorted {
            if $0.date == $1.date { return $0.id < $1.id }
            return $0.date < $1.date
        }.suffix(40))
        guard merged != botSearchMessages else { return false }
        botSearchMessages = merged
        if merged.contains(where: { !$0.isOutgoing }) {
            botSearchError = nil
        }
        install(merged.compactMap(\.track))
        return true
    }

    private func refreshActiveAccountProfile() async {
        guard let profile = try? await telegram.currentAccount() else { return }
        let previousID = activeAccountID
        activeAccountID = profile.id
        if let index = accounts.firstIndex(where: { $0.id == profile.id }) {
            accounts[index] = profile
        } else {
            accounts.append(profile)
        }
        persistAccounts()
        if previousID != profile.id { persistLibrary() }
        await loadAvatar(for: profile)
    }

    private func apply(_ result: TelegramService.RequestCodeResult) async throws {
        switch result {
        case let .code(hint, isEmail):
            phase = .code(phone: loginPhone, hint: hint, isEmail: isEmail)
        case .emailSetup:
            phase = .emailAddress
        case let .password(hint):
            phase = .password(hint: hint)
        case let .ready(profile):
            try await completeLogin(profile: profile)
        }
    }

    private func performLoginWork(_ operation: () async throws -> Void) async {
        isLoading = true
        defer { isLoading = false }
        do {
            try await operation()
            errorMessage = nil
        } catch {
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func install(_ values: [Track]) {
        var cacheCandidates: [Track] = []
        for track in values {
            if let remoteUniqueID = track.remoteUniqueID, !remoteUniqueID.isEmpty {
                let legacyIDs = knownTracks.compactMap { entry -> String? in
                    let (id, existing) = entry
                    guard id != track.id,
                          existing.chatID == track.chatID,
                          existing.messageID == track.messageID,
                          existing.remoteUniqueID == nil else { return nil }
                    return id
                }
                for id in legacyIDs {
                    guard var existing = knownTracks[id] else { continue }
                    existing.remoteUniqueID = remoteUniqueID
                    knownTracks[id] = existing
                }
            }
            knownTracks[track.id] = track
            if !cachedIDs.contains(track.id) {
                cacheCandidates.append(track)
            }
            voteStates[track.id] = VoteState(
                count: track.upvoteCount ?? 0,
                chosen: track.didUpvote ?? false
            )
        }
        persistLibrary()
        guard !cacheCandidates.isEmpty else { return }
        Task { [weak self] in
            await self?.reconcileCachedTracks(cacheCandidates)
        }
    }

    private func reconcileCachedTracks(_ tracks: [Track]) async {
        var recovered: [Track] = []
        for track in tracks {
            if await cache.localURL(for: track) != nil {
                recovered.append(track)
            }
        }
        guard !recovered.isEmpty else { return }
        cachedIDs = await cache.cachedTrackIDs()
        cacheBytes = await cache.totalBytes()
        for track in recovered {
            downloads[track.id] = DownloadStatus(progress: 1, isCached: true)
            knownTracks[track.id] = track
            sharedDownloadedTracks[track.id] = track
        }
        reconcileSharedDownloads(with: cachedIDs)
        if selected == .downloads { self.tracks = downloadedTracks(from: cachedIDs) }
        persistLibrary()
    }

    private func mergePlaylistTracks(_ values: [Track], in chat: MusicChat, appending: Bool) {
        guard isPlaylist(chat), !values.isEmpty else { return }
        let existing = playlistTrackMirrors[chat.id] ?? []
        let incomingIDs = Set(values.map(\.id))
        let retained = existing.filter { !incomingIDs.contains($0.id) }
        playlistTrackMirrors[chat.id] = appending ? retained + values : values + retained
        persistLibrary()
    }

    private func mirrorSavedTrack(_ track: Track, in playlist: MusicChat) {
        var mirrored = track
        mirrored.chatID = playlist.id
        mirrored.messageID = 0
        var values = playlistTrackMirrors[playlist.id] ?? []
        values.removeAll { $0.id == mirrored.id }
        values.insert(mirrored, at: 0)
        playlistTrackMirrors[playlist.id] = values
        if var order = playlistOrders[playlist.id], !order.isEmpty {
            order.removeAll { $0 == mirrored.id }
            order.insert(mirrored.id, at: 0)
            playlistOrders[playlist.id] = order
        }
        persistLibrary()
    }

    private func mergedChats(
        _ primary: [MusicChat],
        with supplemental: [MusicChat],
        replacingExisting: Bool = false
    ) -> [MusicChat] {
        var result = primary
        var indices = Dictionary(uniqueKeysWithValues: primary.enumerated().map { ($0.element.id, $0.offset) })
        for chat in supplemental {
            if let index = indices[chat.id] {
                if replacingExisting { result[index] = chat }
            } else {
                indices[chat.id] = result.count
                result.append(chat)
            }
        }
        return result
    }

    private func deduplicated(_ values: [Track]) -> [Track] {
        var seen: Set<String> = []
        return values.filter { track in
            let remoteUniqueID = track.remoteUniqueID ?? knownTracks[track.id]?.remoteUniqueID
            let key = remoteUniqueID.map { "remote:\($0)" } ?? track.id
            return seen.insert(key).inserted
        }
    }

    private func downloadedTracks(from trackIDs: Set<String>) -> [Track] {
        let values = trackIDs.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
        var result: [Track] = []
        for track in values where !result.contains(where: { sameDownloadedTrack($0, track) }) {
            result.append(track)
        }
        return result
    }

    private func sameDownloadedTrack(_ lhs: Track, _ rhs: Track) -> Bool {
        if let lhsID = lhs.remoteUniqueID, !lhsID.isEmpty,
           let rhsID = rhs.remoteUniqueID, !rhsID.isEmpty,
           lhsID == rhsID {
            return true
        }
        guard !lhs.artist.isEmpty, !rhs.artist.isEmpty,
              lhs.duration > 0, rhs.duration > 0,
              abs(lhs.duration - rhs.duration) <= 2 else { return false }
        return normalizedListenTogetherText(lhs.displayTitle) == normalizedListenTogetherText(rhs.displayTitle)
            && normalizedListenTogetherText(lhs.artist) == normalizedListenTogetherText(rhs.artist)
    }

    private func cachedTracks(in chat: MusicChat) -> [Track] {
        let values: [Track]
        if isPlaylist(chat), let mirrored = playlistTrackMirrors[chat.id] {
            values = mirrored
        } else {
            values = knownTracks.values
                .filter { $0.chatID == chat.id }
                .sorted { lhs, rhs in
                    if lhs.date == rhs.date { return lhs.messageID > rhs.messageID }
                    return lhs.date > rhs.date
                }
        }
        return arranged(deduplicated(values), in: chat)
    }

    private func accountAvatarPeer(for account: TelegramAccount) -> MusicChat {
        MusicChat(
            id: "account:\(account.id)",
            peerID: account.userID,
            accessHash: nil,
            kind: .user,
            title: account.displayName,
            username: account.username,
            avatarPhotoID: account.avatarPhotoID,
            avatarDCID: account.avatarDCID
        )
    }

    private func arranged(_ values: [Track], in chat: MusicChat) -> [Track] {
        guard isPlaylist(chat), let order = playlistOrders[chat.id], !order.isEmpty else {
            return values
        }
        var remaining = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        var result = order.compactMap { remaining.removeValue(forKey: $0) }
        result.append(contentsOf: values.filter { remaining.removeValue(forKey: $0.id) != nil })
        return result
    }

    func setPlaylistFolderName(_ rawName: String) -> Bool {
        guard !isSavingToPlaylist, let name = PlaylistFolderConfiguration.normalizedName(rawName) else { return false }
        guard name != playlistFolderName else { return true }
        playlistFolderName = name
        UserDefaults.standard.set(name, forKey: accountStorageKey("playlist.folderName"))
        let accountID = activeAccountID
        Task { await refreshPlaylists(expectedAccountID: accountID) }
        return true
    }

    private func refreshPlaylists(expectedAccountID: String? = nil) async {
        let name = playlistFolderName
        let accountID = activeAccountID
        if let values = try? await telegram.loadPlaylistChats(from: allChats, folderName: name) {
            guard playlistFolderName == name, activeAccountID == accountID else { return }
            if let expectedAccountID, activeAccountID != expectedAccountID { return }
            let mirror = LocalPlaylistMirror(playlists: playlists, unfiledPlaylistIDs: unfiledPlaylistIDs)
            playlists = mirror.mergingFolderPlaylists(values)
            unfiledPlaylistIDs.subtract(values.map(\.id))
            allChats = mergedChats(allChats, with: values, replacingExisting: true)
            persistLibrary()
        }
    }

    func cachedVideoBuffers(expectedAccountID: String) async throws -> VideoBufferInventory {
        try await telegram.cachedVideoBuffers(expectedAccountID: expectedAccountID)
    }

    func clearVideoBuffers() async {
        let expectedAccountID = activeAccountID ?? "legacy"
        videoBufferClearError = nil
        do { try await telegram.clearVideoBuffers(expectedAccountID: expectedAccountID) }
        catch { videoBufferClearError = videoBufferErrorText(error, fallback: "Could not clear video buffers.") }
    }

    func videoBufferErrorText(_ error: Error, fallback: String) -> String {
        if let serviceError = error as? TelegramService.ServiceError, let message = serviceError.errorDescription {
            return localizedUI(message)
        }
        PlaybackDiagnostics.log("video_buffer_operation_failed", error: error)
        return localizedUI(fallback)
    }

    func makeVideoLibrary() -> VideoLibraryModel {
        VideoLibraryModel(service: telegram, accountID: activeAccountID ?? "legacy")
    }

    private func beginMusicChatIndexing() {
        musicChatIndexTask?.cancel()
        musicChatIndexTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.refreshMusicChatIndex()
        }
    }

    private func refreshMusicChatIndex() async {
        let now = Date()
        let playlistIDs = Set(playlists.map(\.id))
        let candidates = allChats.filter { chat in
            guard !playlistIDs.contains(chat.id) else { return false }
            guard let entry = musicChatIndex[chat.id] else { return true }
            let maximumAge: TimeInterval = entry.hasMusic ? 7 * 24 * 60 * 60 : 24 * 60 * 60
            return now.timeIntervalSince(entry.checkedAt) >= maximumAge
        }
        guard !candidates.isEmpty else {
            isIndexingChats = false
            return
        }

        isIndexingChats = true
        defer { isIndexingChats = false }
        for chat in candidates {
            guard !Task.isCancelled else { return }
            do {
                let hasMusic = try await telegram.hasMusic(in: chat)
                musicChatIndex[chat.id] = MusicChatIndexEntry(
                    hasMusic: hasMusic,
                    checkedAt: .now
                )
                persistMusicChatIndex()
                applyMusicChatIndex()
            } catch {
                // Keep stale cache entries when a chat cannot be queried temporarily.
                if isTelegramRateLimit(error) {
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func isTelegramRateLimit(_ error: Error) -> Bool {
        let message = String(describing: error)
        return message.localizedCaseInsensitiveContains("FLOOD_WAIT")
            || message.localizedCaseInsensitiveContains("too many attempts")
            || message.localizedCaseInsensitiveContains("asked you to wait")
            || message.localizedCaseInsensitiveContains("temporarily limited")
    }

    private func rememberMusic(in chat: MusicChat) {
        musicChatIndex[chat.id] = MusicChatIndexEntry(
            hasMusic: true,
            checkedAt: .now
        )
        persistMusicChatIndex()
        applyMusicChatIndex()
    }

    private func applyMusicChatIndex() {
        let validIDs = Set(allChats.map(\.id))
        musicChatIndex = musicChatIndex.filter { validIDs.contains($0.key) }
        chats = allChats.filter { musicChatIndex[$0.id]?.hasMusic == true }
    }

    private func resetTrackDetails(ifChangingTo track: Track) {
        guard player.track?.id != track.id else { return }
        lyricsState = .idle
        lyricsCandidates = []
        commentsState = .idle
        commentsTrackID = nil
    }

    #if DEBUG
    private func loadDemoBotSearch(
        config: SearchBotConfig,
        query: String,
        command: String
    ) async {
        isBotSearching = true
        botSearchError = nil
        try? await Task.sleep(nanoseconds: 220_000_000)

        let sentAt = Date.now.addingTimeInterval(-0.4)
        let resultButtons = (1...8).map { number in
            BotSearchButton(
                id: "demo-result-\(number)",
                title: String(number),
                action: .sendText(String(number))
            )
        }
        func textButton(_ title: String) -> BotSearchButton {
            BotSearchButton(
                id: "demo-action-\(title)",
                title: title,
                action: .sendText(title)
            )
        }

        botSearchConversationStartID = 70_001
        botSearchMessages = [
            BotSearchMessage(
                id: 70_001,
                isOutgoing: true,
                text: command,
                date: sentAt,
                buttonRows: [],
                track: nil
            ),
            BotSearchMessage(
                id: 70_002,
                isOutgoing: false,
                text: """
                🎵 NetEase Cloud Music search results
                Tap a number below to pick a track

                Keyword: \(query)
                Page 1/6

                1. 花鳥風月 — SEKAI NO OWARI
                2. Stella — SEKAI NO OWARI
                3. Never Ending World — SEKAI NO OWARI
                4. スターライトパレード — SEKAI NO OWARI
                5. 深海魚 — SEKAI NO OWARI
                6. Dragon Night — SEKAI NO OWARI
                7. 夜桜 — SEKAI NO OWARI
                8. Stella — SEKAI NO OWARI
                """,
                date: .now,
                buttonRows: [
                    resultButtons,
                    [textButton("Close"), textButton("Next")],
                    [textButton("Apple"), textButton("Bilibili"), textButton("KuGou")],
                    [textButton("KuWo"), textButton("NetEase"), textButton("QQ Music")],
                    [textButton("Soda"), textButton("Spotify"), textButton("YouTube")]
                ],
                track: nil
            )
        ]
        isBotSearching = false
    }

    private func sendDemoBotSearchMessage(_ text: String) async {
        isBotSearching = true
        botSearchError = nil
        let nextID = (botSearchMessages.map(\.id).max() ?? 70_000) + 1
        botSearchMessages.append(
            BotSearchMessage(
                id: nextID,
                isOutgoing: true,
                text: text,
                date: .now,
                buttonRows: [],
                track: nil
            )
        )
        try? await Task.sleep(nanoseconds: 180_000_000)
        botSearchMessages.append(
            BotSearchMessage(
                id: nextID + 1,
                isOutgoing: false,
                text: "Choose one of the search-result buttons above.",
                date: .now,
                buttonRows: [],
                track: nil
            )
        )
        isBotSearching = false
    }

    private func activateDemoBotSearchButton(_ button: BotSearchButton) async {
        let text: String
        switch button.action {
        case let .sendText(value): text = value
        case .callback: text = button.title
        case .openURL, .unsupported: return
        }

        isBotSearching = true
        botSearchError = nil
        let nextID = (botSearchMessages.map(\.id).max() ?? 70_000) + 1
        botSearchMessages.append(
            BotSearchMessage(
                id: nextID,
                isOutgoing: true,
                text: text,
                date: .now,
                buttonRows: [],
                track: nil
            )
        )
        try? await Task.sleep(nanoseconds: 220_000_000)

        if Int(text) != nil {
            let result = Track(
                documentID: 88_001,
                accessHash: 1,
                fileReference: Data(),
                dcID: 2,
                messageID: nextID + 1,
                chatID: "u:DemoMusicBot",
                title: "花鳥風月",
                artist: "SEKAI NO OWARI",
                fileName: "花鳥風月 - SEKAI NO OWARI.flac",
                mimeType: "audio/flac",
                duration: 277,
                size: 31_190_000,
                date: .now
            )
            botSearchMessages.append(
                BotSearchMessage(
                    id: nextID + 1,
                    isOutgoing: false,
                    text: "31.19 MB  ·  Lossless FLAC\nvia @DemoMusicBot",
                    date: .now,
                    buttonRows: [],
                    track: result
                )
            )
            install([result])
        } else {
            botSearchMessages.append(
                BotSearchMessage(
                    id: nextID + 1,
                    isOutgoing: false,
                    text: text == "Next" ? "Page 2/6" : "Search source: \(text)",
                    date: .now,
                    buttonRows: [],
                    track: nil
                )
            )
        }
        isBotSearching = false
    }

    private func loadDemo() async {
        isDemo = true
        hasCredentials = true
        let demoAccount = TelegramAccount(
            id: "demo",
            userID: 1,
            displayName: "Neko",
            username: "neko"
        )
        accounts = [demoAccount]
        activeAccountID = demoAccount.id
        let source = MusicChat(
            id: "c:1001",
            peerID: 1001,
            accessHash: 1,
            kind: .channel,
            title: "Late Night Records",
            username: "latenightrecords",
            isPinned: true,
            isAdmin: true,
            canInviteUsers: true,
            canManageCalls: true
        )
        let discoveries = MusicChat(
            id: "g:1002",
            peerID: 1002,
            accessHash: nil,
            kind: .group,
            title: "Music Discoveries",
            username: nil,
            isAdmin: true,
            canInviteUsers: true,
            canManageCalls: true
        )
        let playlist = MusicChat(
            id: "c:2001",
            peerID: 2001,
            accessHash: 1,
            kind: .channel,
            title: "Sunday Drive",
            username: nil,
            isAdmin: true,
            canInviteUsers: true,
            canManageCalls: true
        )
        chats = [source, discoveries, playlist]
        allChats = chats
        playlists = [playlist]
        savedChatIDs = [source.id]
        let arguments = ProcessInfo.processInfo.arguments
        let demoTrackChatID = arguments.contains("--demo-playlist") ? playlist.id : source.id
        let samples = [
            ("Glass Horizon", "Kitta Studio", 271.0, 18),
            ("Night Transit", "Kitta Studio", 244.0, 12),
            ("Amber Window", "Kitta Studio", 271.0, 9),
            ("Northern Light", "Kitta Studio", 320.0, 24),
            ("Slow Current", "Kitta Studio", 229.0, 7)
        ]
        let sampleTracks = samples.enumerated().map { index, item in
            Track(
                documentID: Int64(10_000 + index),
                accessHash: 1,
                fileReference: Data(),
                dcID: 2,
                messageID: Int64(500 - index),
                chatID: demoTrackChatID,
                title: item.0,
                artist: item.1,
                fileName: "\(item.0).m4a",
                mimeType: "audio/mp4",
                duration: item.2,
                size: Int64(7_000_000 + index * 800_000),
                date: .now.addingTimeInterval(TimeInterval(-index * 3_600)),
                upvoteCount: Int32(item.3),
                didUpvote: index == 3
            )
        }
        install(sampleTracks)
        queue = sampleTracks
        currentQueueIndex = 0
        player.preview(sampleTracks[0], at: 48)

        if arguments.contains("--demo-partial-cache") {
            await seedDemoPartialCache(for: sampleTracks[0])
        }
        if arguments.contains("--demo-chat") {
            selected = .chat(source.id)
            selectedChat = source
            tracks = sampleTracks
        } else if arguments.contains("--demo-playlist") {
            selected = .chat(playlist.id)
            selectedChat = playlist
            tracks = sampleTracks
        } else {
            selected = nil
            selectedChat = nil
            tracks = []
        }

        phase = .ready
        if arguments.contains("--demo-listen-together-live") {
            listenTogetherState = .live(
                ListenTogetherSession(
                    chat: source,
                    call: GroupCallReference(
                        id: 5001,
                        accessHash: 1,
                        title: "♫ Glass Horizon — Kitta Studio · 0:48/4:31",
                        participantCount: 4
                    ),
                    role: .host,
                    presence: ListenTogetherPresence(
                        track: sampleTracks[0],
                        elapsed: 48,
                        isPlaying: true
                    )
                )
            )
            showListenTogetherSheet = true
        } else if arguments.contains("--demo-listen-together") {
            showListenTogetherSheet = true
        }
        if arguments.contains("--demo-now-playing") {
            showNowPlaying = true
        }
        await loadLyrics(for: sampleTracks[0])
    }

    private func seedDemoPartialCache(for track: Track) async {
        let location = await cache.partialLocation(for: track)
        let transfer = ProgressiveAudioTransfer(
            trackID: track.id,
            fileSize: track.size,
            location: location
        ) { _, length, _ in
            Data(repeating: 0x54, count: Int(length))
        }
        _ = try? await transfer.bytes(at: 0, length: 512 * 1_024)
        await refreshCacheUsage()
    }
    #endif

    private func trackFinished() {
        if playbackMode == .repeatOne {
            player.seek(to: 0)
            player.play()
        } else {
            advanceQueue(automatically: true)
        }
    }

    private func restoreSearchBots() {
        let defaults = UserDefaults.standard
        let migrationKey = "searchBots.removedBuiltInDefault"
        var stored = keychain.loadSearchBotConfigs() ?? []

        // Older builds seeded Music163DownBot and synchronized it as if
        // the user had configured it. Remove that one legacy seed exactly once;
        // all bot configurations are now explicit user additions.
        if !defaults.bool(forKey: migrationKey) {
            let original = stored
            stored.removeAll {
                $0.normalizedBotName.caseInsensitiveCompare("Music163DownBot") == .orderedSame
                    && $0.searchPrefix.isEmpty
                    && $0.searchSuffix.isEmpty
            }
            defaults.set(true, forKey: migrationKey)
            if stored != original {
                _ = keychain.saveSearchBotConfigs(stored)
            }
        }

        var seen: Set<String> = []
        searchBots = stored.compactMap { config in
            guard let normalized = normalizedSearchBot(config),
                  !normalized.searchPrefix.contains(where: \.isNewline),
                  !normalized.searchSuffix.contains(where: \.isNewline) else { return nil }
            let identity = [
                normalized.normalizedBotName.lowercased(),
                normalized.searchPrefix,
                normalized.searchSuffix
            ].joined(separator: "\u{1F}")
            return seen.insert(identity).inserted ? normalized : nil
        }
        if searchBots != stored {
            _ = keychain.saveSearchBotConfigs(searchBots)
        }
    }

    private func normalizedSearchBot(_ config: SearchBotConfig) -> SearchBotConfig? {
        var username = config.botName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = username.range(of: "https://t.me/", options: [.anchored, .caseInsensitive]) {
            username.removeSubrange(range)
        } else if let range = username.range(of: "t.me/", options: [.anchored, .caseInsensitive]) {
            username.removeSubrange(range)
        }
        while username.hasPrefix("@") { username.removeFirst() }
        username = String(username.prefix { $0 != "/" && !$0.isWhitespace })

        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        guard (5...32).contains(username.count),
              username.lowercased().hasSuffix("bot"),
              username.unicodeScalars.allSatisfy(allowed.contains) else { return nil }

        return SearchBotConfig(
            id: config.id,
            botName: username,
            searchPrefix: config.searchPrefix,
            searchSuffix: config.searchSuffix
        )
    }

    private func restoreAccounts() {
        let defaults = UserDefaults.standard
        let localAccounts = defaults.data(forKey: "telegram.accounts")
            .flatMap { try? JSONDecoder().decode([TelegramAccount].self, from: $0) }
            ?? []
        let localActiveID = defaults.string(forKey: "telegram.activeAccountID")
        let registry = keychain.loadAccountRegistry()
        let hasMigratedRegistry = defaults.bool(forKey: "telegram.accounts.keychainMigrated")
        let storedSessionAccountIDs = keychain.availableSessionAccountIDs()

        if let registry, hasMigratedRegistry {
            accounts = registry.accounts
        } else if let registry {
            var merged = localAccounts
            var knownIDs = Set(merged.map(\.id))
            for account in registry.accounts where knownIDs.insert(account.id).inserted {
                merged.append(account)
            }
            accounts = merged
        } else {
            accounts = localAccounts
        }

        for accountID in storedSessionAccountIDs where !accounts.contains(where: { $0.id == accountID }) {
            accounts.append(TelegramAccount(
                id: accountID,
                userID: 0,
                displayName: "Telegram Account",
                username: nil
            ))
        }
        if !accounts.contains(where: { $0.id == "legacy" }),
           accounts.isEmpty && defaults.bool(forKey: "telegram.authorized") {
            accounts.append(TelegramAccount(
                id: "legacy",
                userID: 0,
                displayName: "Telegram Account",
                username: nil
            ))
        }
        let preferredIDs = hasMigratedRegistry
            ? [registry?.activeAccountID, localActiveID]
            : [localActiveID, registry?.activeAccountID]
        activeAccountID = preferredIDs
            .compactMap { $0 }
            .first { candidate in accounts.contains { $0.id == candidate } }
            ?? accounts.first?.id
        persistAccounts()
    }

    private func sessionRestoreCandidateIDs() -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for value in [activeAccountID].compactMap({ $0 }) + accounts.map(\.id) + ["legacy"]
            where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }

    private func persistAccounts() {
        let defaults = UserDefaults.standard
        defaults.set(try? JSONEncoder().encode(accounts), forKey: "telegram.accounts")
        if let activeAccountID {
            defaults.set(activeAccountID, forKey: "telegram.activeAccountID")
        } else {
            defaults.removeObject(forKey: "telegram.activeAccountID")
        }
        if keychain.saveAccountRegistry(accounts: accounts, activeAccountID: activeAccountID) {
            defaults.set(true, forKey: "telegram.accounts.keychainMigrated")
        }
    }

    private func accountStorageKey(_ base: String) -> String {
        guard let activeAccountID, activeAccountID != "legacy" else { return base }
        return "\(base).\(activeAccountID)"
    }

    private func restoreLibrary() {
        let defaults = UserDefaults.standard
        restoreImportedPlaylistSync()
        pendingDownloadResumeIDs = Set(
            defaults.stringArray(forKey: accountStorageKey("downloads.pendingResume")) ?? []
        )
        playlistFolderName = defaults.string(forKey: accountStorageKey("playlist.folderName"))
            .flatMap(PlaylistFolderConfiguration.normalizedName) ?? PlaylistFolderConfiguration.defaultName
        favorites = []
        favoritesMessage = nil
        knownTracks = [:]
        queue = []
        musicChatIndex = [:]
        playlistOrders = [:]
        playlistTrackMirrors = [:]
        playlists = []
        savedChatIDs = Set(
            defaults.stringArray(forKey: accountStorageKey("library.savedChats")) ?? []
        )
        favorites = Set(defaults.stringArray(forKey: accountStorageKey("library.favorites")) ?? [])
        if let rawMode = defaults.string(forKey: "player.playbackMode"),
           let savedMode = PlaybackMode(rawValue: rawMode) {
            playbackMode = savedMode
        } else if defaults.bool(forKey: "player.shuffle") {
            playbackMode = .shuffle
        } else if defaults.string(forKey: "player.repeat") == "one" {
            playbackMode = .repeatOne
        } else {
            playbackMode = .order
        }
        if defaults.object(forKey: "library.showChats") != nil {
            showChats = defaults.bool(forKey: "library.showChats")
        }
        if let data = defaults.data(forKey: accountStorageKey("library.tracks")),
           let values = try? JSONDecoder().decode([Track].self, from: data) {
            knownTracks = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) })
        }
        if let data = defaults.data(forKey: accountStorageKey("player.queue")),
           let values = try? JSONDecoder().decode([Track].self, from: data) {
            queue = values
        }
        if let savedIndex = defaults.object(forKey: accountStorageKey("player.queueIndex")) as? Int,
           queue.indices.contains(savedIndex) {
            currentQueueIndex = savedIndex
        } else {
            currentQueueIndex = nil
        }
        if !player.hasCurrentItem, !player.isLoading {
            if let data = defaults.data(forKey: accountStorageKey("player.lastTrack")),
               let lastTrack = try? JSONDecoder().decode(Track.self, from: data) {
                if !queue.contains(where: { $0.id == lastTrack.id }) {
                    queue.append(lastTrack)
                }
                currentQueueIndex = queue.firstIndex(where: { $0.id == lastTrack.id })
                knownTracks[lastTrack.id] = lastTrack
                player.restore(lastTrack)
                syncPlayerArtwork(for: lastTrack)
            } else {
                player.restore(nil)
            }
        }
        if let data = defaults.data(forKey: accountStorageKey("music.chatIndex")),
           let values = try? JSONDecoder().decode([String: MusicChatIndexEntry].self, from: data) {
            musicChatIndex = values
        }
        if let data = defaults.data(forKey: accountStorageKey("playlist.trackOrders")),
           let values = try? JSONDecoder().decode([String: [String]].self, from: data) {
            playlistOrders = values
        }

        let mirror = localLibrary.playlistMirror(for: localMirrorAccountID)
        playlists = mirror.playlists
        unfiledPlaylistIDs = mirror.unfiledPlaylistIDs ?? []
        pendingPlaylistCreationIDs = mirror.pendingCreationIDs ?? []
        playlistTrackMirrors = mirror.tracksByPlaylist
        for (playlistID, order) in mirror.trackOrders where playlistOrders[playlistID] == nil {
            playlistOrders[playlistID] = order
        }
        for track in mirror.tracksByPlaylist.values.joined() where knownTracks[track.id] == nil {
            knownTracks[track.id] = track
        }
        allChats = mergedChats(allChats, with: playlists)
        if let favoriteSyncState { applySyncedFavorites(favoriteSyncState) }
        normalizeFavorites()
        reconcileSharedDownloads(with: cachedIDs)
    }

    private func persistLibrary() {
        normalizeFavorites()
        let favoriteIDs = Array(favorites)
        let tracks = Array(knownTracks.values)
        let queuedTracks = queue
        let queueIndex = currentQueueIndex
        let lastTrack = player.track
        let orders = playlistOrders
        let favoritesKey = accountStorageKey("library.favorites")
        let tracksKey = accountStorageKey("library.tracks")
        let queueKey = accountStorageKey("player.queue")
        let queueIndexKey = accountStorageKey("player.queueIndex")
        let lastTrackKey = accountStorageKey("player.lastTrack")
        let ordersKey = accountStorageKey("playlist.trackOrders")
        let playbackModeValue = playbackMode.rawValue
        persistSavedChats()
        libraryPersistenceQueue.async {
            let defaults = UserDefaults.standard
            let encoder = JSONEncoder()
            defaults.set(favoriteIDs, forKey: favoritesKey)
            defaults.set(playbackModeValue, forKey: "player.playbackMode")
            defaults.removeObject(forKey: "player.repeat")
            defaults.removeObject(forKey: "player.shuffle")
            defaults.set(try? encoder.encode(tracks), forKey: tracksKey)
            defaults.set(try? encoder.encode(queuedTracks), forKey: queueKey)
            if let queueIndex {
                defaults.set(queueIndex, forKey: queueIndexKey)
            } else {
                defaults.removeObject(forKey: queueIndexKey)
            }
            if let lastTrack {
                defaults.set(try? encoder.encode(lastTrack), forKey: lastTrackKey)
            }
            defaults.set(try? encoder.encode(orders), forKey: ordersKey)
        }
        reconcileSharedDownloads(with: cachedIDs)
        localLibrary.savePlaylistMirror(
            LocalPlaylistMirror(
                playlists: playlists,
                tracksByPlaylist: playlistTrackMirrors,
                trackOrders: playlistOrders,
                unfiledPlaylistIDs: unfiledPlaylistIDs,
                pendingCreationIDs: pendingPlaylistCreationIDs
            ),
            for: localMirrorAccountID
        )
    }

    private func persistSavedChats() {
        UserDefaults.standard.set(
            Array(savedChatIDs),
            forKey: accountStorageKey("library.savedChats")
        )
    }

    private func persistPendingDownloadResumeIDs() {
        UserDefaults.standard.set(
            pendingDownloadResumeIDs.sorted(),
            forKey: accountStorageKey("downloads.pendingResume")
        )
    }

    private func clearPendingDownloadResumeID(_ trackID: String) {
        guard pendingDownloadResumeIDs.remove(trackID) != nil else { return }
        persistPendingDownloadResumeIDs()
    }

    private var localMirrorAccountID: String {
        activeAccountID ?? "local"
    }

    private func reconcileSharedDownloads(with actualCachedIDs: Set<String>) {
        for trackID in actualCachedIDs {
            if let track = knownTracks[trackID] {
                sharedDownloadedTracks[trackID] = track
            }
        }
        // A temporarily unavailable file/index must not erase the only copy of
        // its title and Telegram reference. Only cachedIDs determines whether
        // a track appears in Downloads; retain metadata for recovery/re-download.
        for (trackID, track) in sharedDownloadedTracks where knownTracks[trackID] == nil {
            knownTracks[trackID] = track
        }
        localLibrary.saveDownloadedTracks(sharedDownloadedTracks)
    }

    private func persistMusicChatIndex() {
        UserDefaults.standard.set(
            try? JSONEncoder().encode(musicChatIndex),
            forKey: accountStorageKey("music.chatIndex")
        )
    }
}

extension AppModel {
    func syncImportedPlaylists() async {
        guard canSyncLibrary, !isDemo, !isAddingAccount, phase == .ready,
              let accountID = activeAccountID else { return }
        if let existing = importedSyncTask { await existing.value; return }
        let operationID = UUID()
        importedSyncOperationID = operationID
        importedSyncNeedsAnotherPass = false
        isSyncingImportedPlaylists = true
        if importedSyncStorageIsValid { importedPlaylistSyncError = nil }
        if favoriteSyncState != nil { favoriteSyncError = nil }
        importedSyncTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if importedSyncOperationID == operationID {
                    importedSyncTask = nil
                    isSyncingImportedPlaylists = false
                    let again = importedSyncNeedsAnotherPass && canSyncLibrary
                    importedSyncNeedsAnotherPass = false
                    if again { scheduleImportedPlaylistSync() }
                }
            }
            do {
                let location = try await telegram.prepareImportedPlaylistSync(expectedAccountID: accountID,
                    expectedOwnerID: importedPlaylistSyncState.ownerUserID ?? favoriteSyncState?.ownerUserID,
                    createIfMissing: (importedPlaylistSyncEnabled && importedSyncStorageIsValid
                        && !importedPlaylistSyncState.pendingUploadRecords.isEmpty) || favoritesNeedSyncChannel)
                try checkImportedPlaylistSync(accountID, operationID: operationID)
                if importedPlaylistSyncEnabled && importedSyncStorageIsValid {
                    do { try await syncImportedPlaylistRecords(at: location, accountID: accountID, operationID: operationID) }
                    catch {
                        try checkImportedPlaylistSync(accountID, operationID: operationID)
                        importedPlaylistSyncError = UserFacingError.message(for: error)
                    }
                }
                if favoriteSyncEnabled && favoriteSyncState != nil {
                    do { try await syncFavoriteRecords(at: location, accountID: accountID, operationID: operationID) }
                    catch {
                        try checkImportedPlaylistSync(accountID, operationID: operationID)
                        let failure = error as NSError
                        PlaybackDiagnostics.log("favorite_sync_failed domain=\(failure.domain) code=\(failure.code)")
                        favoriteSyncError = UserFacingError.message(for: error)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard activeAccountID == accountID, importedSyncOperationID == operationID else { return }
                if importedPlaylistSyncEnabled && importedSyncStorageIsValid { importedPlaylistSyncError = UserFacingError.message(for: error) }
                if favoriteSyncEnabled && favoriteSyncState != nil { favoriteSyncError = UserFacingError.message(for: error) }
            }
        }
        await importedSyncTask?.value
    }

    private var canSyncLibrary: Bool {
        (importedPlaylistSyncEnabled && importedSyncStorageIsValid) || (favoriteSyncEnabled && favoriteSyncState != nil)
    }

    private func syncImportedPlaylistRecords(at location: ImportedPlaylistSyncLocation, accountID: String,
                                             operationID: UUID) async throws {
        for chatID in location.chatIDs {
            let cursor = importedPlaylistSyncState.cursors[String(chatID)] ?? 0
            let pull = try await telegram.pullImportedPlaylistSync(chatID: chatID, after: cursor,
                ownerID: location.ownerUserID, expectedAccountID: accountID)
            try checkImportedPlaylistSync(accountID, operationID: operationID)
            // Local edits can happen during awaits. Always merge into the
            // current state, never a snapshot captured before networking.
            var next = importedPlaylistSyncState
            next.ownerUserID = location.ownerUserID
            try next.merge(pull.records)
            next.cursors[String(chatID)] = pull.lastMessageID
            try applyImportedPlaylistSyncState(next)
        }
        let pending = importedPlaylistSyncState.pendingUploadRecords
        if location.uploadChatID == 0 && !pending.isEmpty {
            // The first local import may have arrived while an empty
            // remote account was being checked. Set up its channel next.
            importedSyncNeedsAnotherPass = true
            return
        }
        for envelope in try ImportedPlaylistSyncEnvelope.batches(pending, ownerUserID: location.ownerUserID) {
            try checkImportedPlaylistSync(accountID, operationID: operationID)
            try await telegram.pushImportedPlaylistSync(envelope, chatID: location.uploadChatID, expectedAccountID: accountID)
            try checkImportedPlaylistSync(accountID, operationID: operationID)
            var next = importedPlaylistSyncState
            next.acknowledge(Set(envelope.records.map(\.id)))
            // Do not advance the pull cursor to our upload receipt: that
            // would skip another device's intervening upload.
            try importedPlaylistStore.saveSynchronized(importedPlaylists, state: next, for: localMirrorAccountID)
            importedPlaylistSyncState = next
        }
        var next = importedPlaylistSyncState
        next.lastSyncedAt = Date()
        try importedPlaylistStore.saveSynchronized(importedPlaylists, state: next, for: localMirrorAccountID)
        importedPlaylistSyncState = next
    }

    func resolveImportedPlaylistSyncConflict(_ key: String, keepingLocal: Bool) {
        guard importedSyncStorageIsValid, importedPlaylistSyncState.conflicts[key] != nil else { return }
        var next = importedPlaylistSyncState
        next.resolve(key, keepingLocal: keepingLocal)
        do {
            try applyImportedPlaylistSyncState(next)
            scheduleImportedPlaylistSync()
        } catch { importedPlaylistSyncError = UserFacingError.message(for: error) }
    }

    private func restoreImportedPlaylistSync() {
        isApplyingImportedSync = true
        defer { isApplyingImportedSync = false }
        let defaults = UserDefaults.standard
        importedPlaylists = importedPlaylistStore.load(for: localMirrorAccountID)
        importedPlaylistBotID = defaults.string(forKey: accountStorageKey("importedPlaylist.botID")).flatMap(UUID.init(uuidString:))
        let enabledKey = accountStorageKey("importedPlaylist.syncEnabled")
        importedPlaylistSyncEnabled = defaults.object(forKey: enabledKey) == nil || defaults.bool(forKey: enabledKey)
        favoriteSyncEnabled = defaults.bool(forKey: accountStorageKey("library.favoriteSyncEnabled"))
        restoreFavoriteSync()
        importedSyncStorageIsValid = true
        importedPlaylistSyncState = ImportedPlaylistSyncState()
        do {
            var next = try importedPlaylistStore.loadSyncState(for: localMirrorAccountID)
            let previous = next
            next.bootstrap(importedPlaylists, bot: searchBots.first(where: { $0.id == importedPlaylistBotID }).map(ImportedSyncBot.init))
            if next != previous {
                try importedPlaylistStore.saveSynchronized(importedPlaylists, state: next, for: localMirrorAccountID)
            }
            importedPlaylistSyncState = next
        } catch {
            importedSyncStorageIsValid = false
            importedPlaylistSyncError = UserFacingError.message(for: error)
        }
    }

    private func restoreFavoriteSync() {
        favoriteSyncError = nil
        do {
            favoriteSyncState = try importedPlaylistStore.loadFavoriteSyncState(for: localMirrorAccountID)
        } catch {
            favoriteSyncState = nil
            favoriteSyncError = UserFacingError.message(for: error)
        }
    }

    private func recordFavoriteChanges(adding added: [Track] = [], removing removed: [Track] = []) -> Bool {
        guard !isDemo, !isAddingAccount, activeAccountID != nil, !added.isEmpty || !removed.isEmpty else { return true }
        guard var next = favoriteSyncState else { return !favoriteSyncEnabled }
        guard favoriteSyncEnabled || next.didMigrate || !next.records.isEmpty else { return true }
        for track in added { next.set(track, favorite: true) }
        if !removed.isEmpty {
            // Include equivalent copies hidden by the existing favorites deduplication.
            let candidates = favorites.compactMap { knownTracks[$0] } + Array(next.tracks.values)
            for track in candidates where removed.contains(where: { $0.id == track.id || sameDownloadedTrack($0, track) }) {
                next.set(track, favorite: false)
            }
        }
        do {
            try saveFavoriteSyncState(next)
            if favoriteSyncEnabled { scheduleImportedPlaylistSync() }
            return true
        } catch {
            favoriteSyncError = UserFacingError.message(for: error)
            return false
        }
    }

    private func saveFavoriteSyncState(_ next: FavoriteSyncState) throws {
        guard next != favoriteSyncState else { return }
        try importedPlaylistStore.saveFavoriteSyncState(next, for: localMirrorAccountID)
        favoriteSyncState = next
    }

    private func applySyncedFavorites(_ state: FavoriteSyncState) {
        favorites = favorites.filter { id in
            guard let track = knownTracks[id] else { return true }
            let keys = state.knownKeys(for: ImportedAudioSource(track))
            return keys.isEmpty || keys.contains { state.records[$0]?.source != nil }
        }
        for track in state.tracks.values {
            knownTracks[track.id] = track
            favorites.insert(track.id)
        }
    }

    private func refreshSyncedFavorites(_ state: FavoriteSyncState) {
        let previous = favorites
        applySyncedFavorites(state)
        guard previous != favorites else { return }
        persistLibrary()
        if selected == .favorites {
            let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            tracks = favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date }
                .filter { matchesSearch($0, query: query) }
        }
    }

    private var favoritesNeedSyncChannel: Bool {
        guard favoriteSyncEnabled, let state = favoriteSyncState else { return false }
        if !state.pending.isEmpty { return true }
        if state.didPublishTextRecords != true && !state.records.isEmpty { return true }
        return favorites.contains { id in
            guard let track = knownTracks[id] else { return false }
            let source = ImportedAudioSource(track)
            return source.favoriteKey != nil && state.knownKeys(for: source).isEmpty
        }
    }

    private func syncFavoriteRecords(at location: ImportedPlaylistSyncLocation, accountID: String,
                                     operationID: UUID) async throws {
        guard let state = favoriteSyncState,
              state.ownerUserID == nil || state.ownerUserID == location.ownerUserID else {
            throw ImportedPlaylistSyncError.accountChanged
        }
        PlaybackDiagnostics.log("favorite_sync_start channels=\(location.chatIDs.count) local=\(favorites.count) pending=\(state.pending.count)")
        for chatID in location.chatIDs {
            let cursor = favoriteSyncState?.messageCursors?[String(chatID)] ?? 0
            PlaybackDiagnostics.log("favorite_sync_pull_start fromBeginning=\(cursor == 0)")
            let pull = try await telegram.pullFavoriteSync(chatID: chatID, after: cursor,
                ownerID: location.ownerUserID, expectedAccountID: accountID)
            try checkImportedPlaylistSync(accountID, operationID: operationID)
            guard var next = favoriteSyncState else { return }
            next.ownerUserID = location.ownerUserID
            try next.merge(pull.records)
            var messageCursors = next.messageCursors ?? [:]
            messageCursors[String(chatID)] = pull.lastMessageID
            next.messageCursors = messageCursors
            try saveFavoriteSyncState(next)
            refreshSyncedFavorites(next)
            PlaybackDiagnostics.log("favorite_sync_pull_complete records=\(pull.records.count)")
        }
        guard var next = favoriteSyncState else { return }
        next.migrate(favorites.compactMap { knownTracks[$0] }.sorted { $0.date > $1.date })
        if next.didPublishTextRecords != true {
            // Old clients may have acknowledged an attachment which another
            // device cannot find. Re-send the current winners with their original revisions.
            next.pending = next.records
        }
        try saveFavoriteSyncState(next)
        let pending = next.pending.values.sorted { $0.key < $1.key }
        if location.uploadChatID == 0 && !pending.isEmpty {
            importedSyncNeedsAnotherPass = true
            return
        }
        for envelope in try FavoriteSyncEnvelope.textBatches(pending, ownerUserID: location.ownerUserID) {
            try checkImportedPlaylistSync(accountID, operationID: operationID)
            PlaybackDiagnostics.log("favorite_sync_upload_start records=\(envelope.records.count)")
            try await telegram.pushFavoriteSync(envelope, chatID: location.uploadChatID, expectedAccountID: accountID)
            try checkImportedPlaylistSync(accountID, operationID: operationID)
            guard var current = favoriteSyncState else { return }
            current.acknowledge(Set(envelope.records.map(\.id)))
            try saveFavoriteSyncState(current)
            PlaybackDiagnostics.log("favorite_sync_upload_complete records=\(envelope.records.count)")
        }
        if var current = favoriteSyncState, current.pending.isEmpty {
            current.didPublishTextRecords = true
            try saveFavoriteSyncState(current)
        }
        try await resolveSyncedFavorites(accountID: accountID, operationID: operationID)
        try checkImportedPlaylistSync(accountID, operationID: operationID)
        if var current = favoriteSyncState {
            current.lastSyncedAt = Date()
            try saveFavoriteSyncState(current)
            let unresolved = current.records.values.filter { $0.source != nil && current.tracks[$0.key] == nil }.count
            PlaybackDiagnostics.log("favorite_sync_complete visible=\(favorites.count) pending=\(current.pending.count) unresolved=\(unresolved)")
        }
    }

    private func resolveSyncedFavorites(accountID: String, operationID: UUID) async throws {
        guard let state = favoriteSyncState else { return }
        let unresolved = state.records.values.filter { $0.source != nil && state.tracks[$0.key] == nil }
        guard !unresolved.isEmpty else { return }
        let localTracks = Dictionary(knownTracks.values.flatMap { track in
            let source = ImportedAudioSource(track)
            return [source.favoriteKey, source.favoriteMessageKey].compactMap { $0 }.map { ($0, track) }
        }, uniquingKeysWith: { first, second in first.date >= second.date ? first : second })
        var resolved: [String: Track] = [:]
        for record in unresolved {
            guard let source = record.source else { continue }
            if let local = localTracks[record.key] {
                resolved[record.key] = local
            } else {
                // An inaccessible original can be retried on the next sync.
                resolved[record.key] = try? await telegram.restoreImportedAudioSource(source, expectedAccountID: accountID)
                try checkImportedPlaylistSync(accountID, operationID: operationID)
            }
        }
        guard var next = favoriteSyncState else { return }
        for (key, track) in resolved where next.records[key]?.source != nil && next.tracks[key] == nil
            && ImportedAudioSource(track).matchesFavoriteKey(key) {
            next.tracks[key] = track
        }
        try saveFavoriteSyncState(next)
        refreshSyncedFavorites(next)
    }

    // Keep the visible library and its outbox in one atomic file. An offline
    // deletion must survive termination just as reliably as the playlist itself.
    private func saveImportedPlaylistState(_ values: [ImportedPlaylist], change: ImportedPlaylistSyncChange) throws {
        guard importedSyncStorageIsValid else { throw ImportedPlaylistSyncError.invalidData }
        var next = importedPlaylistSyncState
        next.record(change)
        if case let .playlist(playlist) = change {
            for entry in playlist.entries {
                if let track = entry.track {
                    next.record(.source(playlistID: playlist.id, songID: entry.songID, source: ImportedAudioSource(track)))
                }
            }
        }
        try importedPlaylistStore.saveSynchronized(values, state: next, for: localMirrorAccountID)
        importedPlaylistSyncState = next
        scheduleImportedPlaylistSync()
    }

    private func recordImportedBotSelection() {
        guard !isApplyingImportedSync else { return }
        let bot = searchBots.first { $0.id == importedPlaylistBotID }.map(ImportedSyncBot.init)
        do { try saveImportedPlaylistState(importedPlaylists, change: .bot(bot)) }
        catch { importedPlaylistSyncError = UserFacingError.message(for: error) }
    }

    private func scheduleImportedPlaylistSync() {
        guard canSyncLibrary, !isDemo, !isAddingAccount, phase == .ready else { return }
        if importedSyncTask != nil { importedSyncNeedsAnotherPass = true; return }
        importedSyncScheduleTask?.cancel()
        importedSyncScheduleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            await self.syncImportedPlaylists()
        }
    }

    private func checkImportedPlaylistSync(_ accountID: String, operationID: UUID) throws {
        try Task.checkCancellation()
        guard activeAccountID == accountID, importedSyncOperationID == operationID,
              canSyncLibrary else { throw CancellationError() }
    }

    private func applyImportedPlaylistSyncState(_ next: ImportedPlaylistSyncState) throws {
        let values = next.playlists(preservingLocalTracks: importedPlaylists)
        try importedPlaylistStore.saveSynchronized(values, state: next, for: localMirrorAccountID)
        if let playlistID = playingImportedPlaylistID {
            let oldEntry = importedPlaylists.first { $0.id == playlistID }?.entries.first { $0.id == playingImportedEntryID }
            let newPlaylist = values.first { $0.id == playlistID }
            let newEntry = newPlaylist?.entries.first { $0.id == playingImportedEntryID }
                ?? newPlaylist?.entries.first { $0.songID == oldEntry?.songID }
            if let newEntry {
                if resolvingImportedEntryID != nil,
                   newEntry.id != resolvingImportedEntryID
                    || importedPlaylistSyncState.source(playlistID: playlistID, songID: newEntry.songID)
                        != next.source(playlistID: playlistID, songID: newEntry.songID) { cancelImportedPlayback() }
                else { playingImportedEntryID = newEntry.id }
            } else { cancelImportedPlayback() }
        }
        importedPlaylists = values
        importedPlaylistSyncState = next
        isApplyingImportedSync = true
        defer { isApplyingImportedSync = false }
        if let record = next.records["bot"] {
            if let bot = record.bot {
                if let config = searchBots.first(where: { ImportedSyncBot($0) == bot }) {
                    importedPlaylistBotID = config.id
                } else {
                    let config = bot.config
                    if let error = upsertSearchBot(config) { throw ImportedMusicError.unavailable(error) }
                    importedPlaylistBotID = config.id
                }
            } else { importedPlaylistBotID = nil }
        }
    }
}
