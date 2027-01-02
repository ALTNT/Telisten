import Foundation

private enum PlaybackDiagnostics {
    static func log(_ event: String, error: Error? = nil) {}
}

private enum SearchMessagesFilter { case searchMessagesFilterVideo, searchMessagesFilterDocument }
private struct TestLocalHistory { let messages: [TestVideoMessage]? }
private struct TestVideoMessages { let messages: [TestVideoMessage] }
private struct TestVideoMessage { let id: Int64 }
private enum TelegramMapping {
    static func video(from message: TestVideoMessage) -> VideoItem? {
        VideoItem(chatID: 1, messageID: message.id, fileID: 1, fileName: "test.mp4", mimeType: "video/mp4",
                  caption: "", duration: 600, size: 100, width: 1920, height: 1080, hasComments: false)
    }
}

private final class ForegroundTestClient: @unchecked Sendable {
    let id: Int32
    var closeCount = 0
    var refreshCount = 0
    var probeFailures = 0
    var searchFailures = 0
    var videoRequests = 0
    var documentTimeout = false
    var documentRequests = 0
    var waitForRefresh = false
    var pendingVideo: ((Result<TestVideoMessages, Error>) -> Void)?
    var historyRequests = 0
    func getChatHistory(chatId: Int64, fromMessageId: Int64, limit: Int, offset: Int, onlyLocal: Bool,
                        completion: @escaping (Result<TestLocalHistory, Error>) -> Void) throws {
        precondition(onlyLocal && fromMessageId == 0)
        historyRequests += 1
        completion(.success(TestLocalHistory(messages: [.init(id: 17)])))
    }
    func testNetwork(completion: @escaping (Result<Void, Error>) -> Void) throws {
        if probeFailures > 0 {
            probeFailures -= 1
            completion(.failure(URLError(.timedOut)))
        } else { completion(.success(())) }
    }
    func setNetworkType(type: String?, completion: @escaping (Result<Void, Error>) -> Void) throws {
        refreshCount += 1
        pendingVideo?(.success(TestVideoMessages(messages: [.init(id: 42)])))
        pendingVideo = nil
        completion(.success(()))
    }
    func searchChatMessages(chatId: Int64, filter: SearchMessagesFilter, fromMessageId: Int64,
                            limit: Int, offset: Int, query: String, senderId: Int?, topicId: Int?,
                            completion: @escaping (Result<TestVideoMessages, Error>) -> Void) throws {
        if filter == .searchMessagesFilterVideo {
            videoRequests += 1
            if waitForRefresh { pendingVideo = completion; return }
            if videoRequests <= searchFailures { completion(.failure(URLError(.timedOut))); return }
            completion(.success(TestVideoMessages(messages: [.init(id: 42)])))
        } else {
            documentRequests += 1
            if documentTimeout { completion(.failure(URLError(.timedOut))) }
            else { completion(.success(TestVideoMessages(messages: []))) }
        }
    }
    var onClose: (@Sendable () -> Void)?
    init(id: Int32) { self.id = id }
    func close(completion: @escaping (Result<Void, Error>) -> Void) throws {
        closeCount += 1
        completion(.success(()))
        onClose?()
    }
}

private actor ForegroundConnectionHarness {
    enum ServiceError: Error { case noConnection }
    enum AuthorizationState { case authorizationStateReady }
    var replacingSession = false
    var reconnectingClient = false
    var closingClientID: Int32?
    var proxyClientReady = true
    var importedMusicIsForeground = true
    var isShuttingDown = false
    struct SystemNetworkType: Sendable { var tdlibType: String { "wifi" } }
    var proxyHealth = SOCKS5ConnectionHealth()
    var currentSystemNetworkType: SystemNetworkType?
    var transportHealth = TelegramTransportHealth()
    var connectionStateObservers: [UUID: AsyncStream<String>.Continuation] = [:]
    let videoSearches = VideoSharedRequests<VideoPage>()
    let networkProbes = VideoSharedRequests<Void>()
    var videoSessions: [UUID: Int] = [:]
    func startVideo() { videoSessions[UUID()] = 42 }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    func storageURL(for id: String) -> URL { directory.appendingPathComponent(id) }
    func dropMemoryCache() { recentVideoPages.removeAll() }
    var recentVideoPages: [(chatID: Int64, items: [VideoItem])] = []
    var cacheUsers: [Int32: Int] = [:]
    var activeVideoSessions: Set<UUID> = []
    var desiredProxy = "socks5"
    var appliedProxy = "socks5"
    let original = ForegroundTestClient(id: 1)
    var client: ForegroundTestClient?
    var accountID = "original"
    var authorizationState: AuthorizationState? = .authorizationStateReady
    var connectionState: String
    var reopenCount = 0
    var acceptedUpdates = 0
    // Recovery must preserve handles owned by a video that is still open.
    var mediaHandles = ["video": 42]

    init(state: String = "connectionStateConnecting") {
        client = original
        connectionState = state
    }

    func acknowledgeClose() {
        original.onClose = { [weak self] in
            Task { await self?.deliverClosed() }
        }
    }
    func deliverClosed() async {
        await receiveClientUpdate(Data(#"{"@type":"updateAuthorizationState","authorization_state":{"@type":"authorizationStateClosed"}}"#.utf8), from: 1)
    }
    func deliverUpdate(from id: Int32) async { await receiveClientUpdate(Data("{}".utf8), from: id) }
    func setState(_ state: String) { connectionState = state }
    func changeAccount() { accountID = "different" }
    func stopCacheMaintenance() {}
    func changeRoute() { proxyHealth.resetConnection() }
    func clearAuthorization() { authorizationState = nil }
    func readableLoginError(_ error: Error) -> Error { error }
    func receiveUpdate(_ data: Data) async { acceptedUpdates += 1 }
    func closeWebProxyCarriers(for clientID: Int32) async {}
    func requireReadyClient() async throws -> ForegroundTestClient {
        guard !reconnectingClient, closingClientID == nil else { throw ServiceError.noConnection }
        if let client { return client }
        let opened = ForegroundTestClient(id: 2)
        client = opened
        proxyClientReady = true
        reopenCount += 1
        return opened
    }
    func openAfterLateClose() async throws { _ = try await requireReadyClient() }
    func snapshot() -> (closed: Int, opened: Int, pendingClose: Int32?, updates: Int, media: Int?) {
        (original.closeCount, reopenCount, closingClientID, acceptedUpdates, mediaHandles["video"])
    }

    // VIDEO_LIST_METHOD
    // FOREGROUND_CONNECTION_METHODS
}

private typealias TelegramService = ForegroundServiceProbe

private actor ForegroundServiceProbe {
    nonisolated func closeWebProxyCarriersForShutdown() {}
    func setImportedMusicForeground(_ foreground: Bool) {}
    private var calls = 0
    func hasAuthorizedSession() -> Bool { true }
    func recoverConnectionAfterStandby() throws { calls += 1 }
    func count() -> Int { calls }
}

@MainActor
private final class ForegroundProxyProbe {
    func refresh() async {}
}

@MainActor
private final class ForegroundAppHarness {
    enum Phase { case ready, connecting }
    var phase: Phase
    var backgroundedAt: Date?
    var foregroundReconnectTask: Task<Void, Never>?
    var hasCredentials = true
    var isAddingAccount = false
    var activeAccountID: String? = "original"
    let proxyController = ForegroundProxyProbe()
    let telegram = ForegroundServiceProbe()
    var downloadTasks: [String: Task<URL, Error>] = [:]
    var pendingDownloadResumeIDs: Set<String> = []
    var cachedIDs: Set<String> = []
    var resumingDownloadIDs: Set<String> = []
    var knownTracks: [String: String] = [:]
    var scheduledPlaylistSyncs = 0
    init(phase: Phase, secondsInBackground: Double) {
        self.phase = phase
        backgroundedAt = Date().addingTimeInterval(-secondsInBackground)
    }
    func persistPendingDownloadResumeIDs() {}
    func clearPendingDownloadResumeID(_ id: String) {}
    func resumePendingDownload(_ track: String, retryAfterFailure: Bool) async {}
    func scheduleImportedPlaylistSync() { scheduledPlaylistSyncs += 1 }

    // FOREGROUND_APP_METHODS
}

@main
private enum ForegroundConnectionTests {
    @MainActor
    static func main() async throws {
        var health = SOCKS5ConnectionHealth()
        precondition(health.poll(state: "connectionStateReady", now: 0) == .skip)
        precondition(health.poll(state: "connectionStateReady", now: 120) == .skip)
        precondition(health.poll(state: "connectionStateConnectingToProxy", now: 30) == .skip)
        precondition(health.poll(state: "connectionStateConnecting", now: 45) == .skip)
        precondition(health.poll(state: "connectionStateConnecting", now: 55) == .probe)
        precondition(health.poll(state: "connectionStateConnecting", now: 70) == .skip)
        precondition(health.poll(state: "connectionStateConnecting", now: 90) == .recover)
        health.recordRecovery(now: 90)
        precondition(health.poll(state: "connectionStateConnecting", now: 105) == .skip)
        precondition(health.poll(state: "connectionStateConnecting", now: 130) == .probe)
        precondition(health.poll(state: "connectionStateConnecting", now: 165) == .probe)
        precondition(health.poll(state: "connectionStateConnecting", now: 210) == .recover)
        health.resetConnection()
        precondition(health.poll(state: "connectionStateConnecting", now: 225) == .skip)
        precondition(health.poll(state: "connectionStateWaitingForNetwork", now: 240) == .skip)
        print("PASS: SOCKS5 quiet ready state, delayed connecting probes, sustained stalls and restart cooldown")

        let connectingApp = ForegroundAppHarness(phase: .connecting, secondsInBackground: 60)
        await connectingApp.applicationDidBecomeActive()
        let recoveryCount = await connectingApp.telegram.count()
        precondition(recoveryCount == 1)
        let shortBackground = ForegroundAppHarness(phase: .ready, secondsInBackground: 5)
        await shortBackground.applicationDidBecomeActive()
        let shortCount = await shortBackground.telegram.count()
        precondition(shortCount == 0)
        precondition(shortBackground.scheduledPlaylistSyncs == 1)
        precondition(connectingApp.scheduledPlaylistSyncs == 0,
                     "Playlist sync must wait until the account's library is ready")
        let signingIn = ForegroundAppHarness(phase: .connecting, secondsInBackground: 60)
        signingIn.isAddingAccount = true
        await signingIn.applicationDidBecomeActive()
        let loginCount = await signingIn.telegram.count()
        precondition(loginCount == 0)
        print("PASS: foreground recovery also runs while the library is connecting, skips short absences and login")

        for state in ["connectionStateReady", "connectionStateUpdating", "connectionStateWaitingForNetwork"] {
            let healthy = ForegroundConnectionHarness(state: state)
            try await healthy.recoverConnectionAfterStandby()
            let snapshot = await healthy.snapshot()
            precondition(snapshot.closed == 0)
        }
        let login = ForegroundConnectionHarness()
        await login.clearAuthorization()
        try await login.recoverConnectionAfterStandby()
        let loginSnapshot = await login.snapshot()
        precondition(loginSnapshot.closed == 0)
        print("PASS: healthy, updating, offline and unauthenticated clients are not restarted")

        var throttle = TelegramTransportHealth()
        precondition(throttle.allowRefresh(now: 0))
        precondition(!throttle.allowRefresh(now: 19))
        precondition(throttle.allowRefresh(now: 77), "A second stalled channel must recover after 77 seconds")
        precondition(throttle.allowRefresh(now: 97))
        precondition(!throttle.allowRefresh(now: 117))
        precondition(throttle.allowRefresh(now: 120))
        var videoThrottle = TelegramTransportHealth()
        precondition(videoThrottle.allowRefresh(now: 0))
        precondition(!videoThrottle.allowRefresh(now: 14, forVideoDownload: true))
        for step in 1...6 {
            precondition(videoThrottle.allowRefresh(now: Double(step * 15), forVideoDownload: true),
                         "Video download refreshes must keep a 6-per-120s budget independent of list refreshes")
        }
        precondition(!videoThrottle.allowRefresh(now: 105, forVideoDownload: true))
        precondition(videoThrottle.allowRefresh(now: 135, forVideoDownload: true))
        var restart = SOCKS5ConnectionHealth()
        restart.recordRecovery(now: 0)
        precondition(!restart.canRestart(now: 77) && restart.canRestart(now: 120))
        print("PASS: 77-second recurrence, rolling burst limit and separate restart cooldown")

        let ready = ForegroundConnectionHarness(state: "connectionStateReady")
        let transport = ready.original
        transport.probeFailures = 1
        try await ready.recoverConnectionAfterStandby()
        precondition(transport.refreshCount == 0)
        transport.probeFailures = 2
        try await ready.recoverConnectionAfterStandby()
        precondition(transport.refreshCount == 1 && transport.closeCount == 0)
        transport.probeFailures = 2
        try await ready.recoverConnectionAfterStandby()
        precondition(transport.refreshCount == 1, "Do not reopen sockets during cooldown")

        let unhealthy = await ready.transportHealth
        precondition(unhealthy.displayState("connectionStateReady") == "connectionStateConnecting")
        precondition(unhealthy.displayState("connectionStateWaitingForNetwork") == "connectionStateWaitingForNetwork")
        try await ready.recoverConnectionAfterStandby()
        let restoredHealth = await ready.transportHealth
        precondition(restoredHealth.displayState("connectionStateReady") == "connectionStateReady")

        let stuckConnecting = ForegroundConnectionHarness(state: "connectionStateConnecting")
        await stuckConnecting.reconnectIfConnecting(reason: "socks_probe_connecting")
        precondition(stuckConnecting.original.refreshCount == 1 && stuckConnecting.original.closeCount == 0)
        await stuckConnecting.reconnectIfConnecting(reason: "proxy_selected")
        precondition(stuckConnecting.original.refreshCount == 1, "Connecting refresh must still respect cooldown")
        for state in ["connectionStateReady", "connectionStateUpdating", "connectionStateWaitingForNetwork"] {
            let idle = ForegroundConnectionHarness(state: state)
            await idle.reconnectIfConnecting(reason: "socks_probe_connecting")
            precondition(idle.original.refreshCount == 0)
        }
        print("PASS: connecting transport refresh kicks stalled sockets in place and skips non-connecting states")

        let cached = ForegroundConnectionHarness(state: "connectionStateReady")
        let wrongAccount = await cached.cachedVideoList(in: 1, expectedAccountID: "other")
        precondition(wrongAccount.isEmpty && cached.original.historyRequests == 0)
        let local = await cached.cachedVideoList(in: 1, expectedAccountID: "original")
        precondition(local.first?.messageID == 17 && cached.original.historyRequests == 1)
        let storage = await cached.storageURL(for: "original")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: storage.deletingLastPathComponent()) }
        _ = try await cached.videos(in: 1)
        let recent = await cached.cachedVideoList(in: 1, expectedAccountID: "original")
        precondition(recent.first?.messageID == 42 && cached.original.historyRequests == 1)
        await cached.dropMemoryCache()
        let snapshot = await cached.cachedVideoList(in: 1, expectedAccountID: "original")
        precondition(snapshot.first?.messageID == 42 && snapshot.first?.fileID == 0 && cached.original.historyRequests == 1)
        let otherChat = await cached.cachedVideoList(in: 2, expectedAccountID: "original")
        precondition(otherChat.isEmpty)
        print("PASS: failed probe display, recovery, local history and account/channel isolation")

        let list = ForegroundConnectionHarness(state: "connectionStateReady")
        let videoClient = list.original
        videoClient.searchFailures = 1
        videoClient.probeFailures = 1
        videoClient.documentTimeout = true
        let recoveredPage = try await list.videos(in: 1)
        precondition(videoClient.videoRequests == 2 && videoClient.refreshCount == 1)
        precondition(recoveredPage.items.first?.messageID == 42 && recoveredPage.nextOffset == 0)
        let slow = ForegroundConnectionHarness(state: "connectionStateReady")
        let slowClient = slow.original
        slowClient.waitForRefresh = true
        slowClient.probeFailures = 1
        slowClient.documentTimeout = true
        var previewIDs: [Int64] = []
        let partial = try await slow.videos(in: 1, offsetID: 0, query: "") { videos in
            precondition(slowClient.documentRequests == 0, "The first page must display before document search")
            previewIDs = videos.map(\.messageID)
        }
        precondition(previewIDs == [42] && partial.nextOffset == 0)
        precondition(slowClient.refreshCount == 1 && slowClient.videoRequests == 1 && slowClient.documentRequests == 1)
        let retained = await slow.cachedVideoList(in: 1, expectedAccountID: "original")
        precondition(retained.first?.messageID == 42 && slowClient.historyRequests == 0)
        print("PASS: early recovery keeps the original search, displays videos before document timeout and retains the partial page")
        let failed = ForegroundConnectionHarness(state: "connectionStateReady")
        let failedClient = failed.original
        failedClient.searchFailures = 3
        do { _ = try await failed.videos(in: 1); preconditionFailure("Timeout expected") }
        catch let error as URLError { precondition(error.code == .timedOut) }
        precondition(failedClient.videoRequests == 2 && failedClient.refreshCount == 0)
        print("PASS: Ready probes, in-place refresh, cooldown, one list retry and partial results")

        let playing = ForegroundConnectionHarness()
        await playing.startVideo()
        async let protect: Void = playing.recoverConnectionAfterStandby()
        let shared = ForegroundConnectionHarness(state: "connectionStateReady")
        let sharedClient = shared.original
        sharedClient.waitForRefresh = true
        sharedClient.probeFailures = 1
        async let one = shared.videoSearch(in: 1, offsetID: 0, query: "", source: .video, expectedAccountID: "original")
        async let two = shared.videoSearch(in: 1, offsetID: 0, query: "", source: .video, expectedAccountID: "original")
        let pages = try await (one, two)
        precondition(pages.0.items.count == 1 && pages.1.items.count == 1 && sharedClient.videoRequests == 1)
        try await protect
        let protected = await playing.snapshot()
        precondition(protected.closed == 0)
        print("PASS: shared searches, healthy probe avoids transport refresh, active video prevents client replacement")

        let recovering = ForegroundConnectionHarness()
        await recovering.acknowledgeClose()
        async let first: Void = recovering.recoverConnectionAfterStandby()
        async let duplicate: Void = recovering.recoverConnectionAfterStandby()
        _ = try await (first, duplicate)
        let restored = await recovering.snapshot()
        precondition(restored.closed == 1 && restored.opened == 1 && restored.media == 42)
        await recovering.deliverUpdate(from: 1)
        await recovering.deliverUpdate(from: 2)
        let updates = await recovering.snapshot()
        precondition(updates.updates == 1)
        print("PASS: one restart for duplicate triggers, same media handles retained, stale updates ignored")

        let naturallyRecovered = ForegroundConnectionHarness()
        let naturalTask = Task { try await naturallyRecovered.recoverConnectionAfterStandby() }
        try await Task.sleep(for: .milliseconds(50))
        await naturallyRecovered.setState("connectionStateReady")
        try await naturalTask.value
        let naturalSnapshot = await naturallyRecovered.snapshot()
        precondition(naturalSnapshot.closed == 0)
        print("PASS: automatic TDLib recovery during the grace period prevents a restart")

        let rerouted = ForegroundConnectionHarness()
        let rerouteTask = Task { try await rerouted.recoverConnectionAfterStandby() }
        try await Task.sleep(for: .milliseconds(50))
        await rerouted.changeRoute()
        try await rerouteTask.value
        let rerouteSnapshot = await rerouted.snapshot()
        precondition(rerouteSnapshot.closed == 0)

        let switched = ForegroundConnectionHarness()
        let switchTask = Task { try await switched.recoverConnectionAfterStandby() }
        try await Task.sleep(for: .milliseconds(50))
        await switched.changeAccount()
        try await switchTask.value
        let switchedSnapshot = await switched.snapshot()
        precondition(switchedSnapshot.closed == 0)
        print("PASS: changing accounts during the grace period cancels recovery of the old account")

        let cancelled = ForegroundConnectionHarness()
        let cancelledTask = Task { try await cancelled.recoverConnectionAfterStandby() }
        try await Task.sleep(for: .milliseconds(50))
        cancelledTask.cancel()
        do { try await cancelledTask.value; preconditionFailure("Cancellation must propagate") }
        catch is CancellationError {}
        let cancelledSnapshot = await cancelled.snapshot()
        precondition(cancelledSnapshot.closed == 0)
        print("PASS: returning to the background cancels a pending recovery")

        let slowClose = ForegroundConnectionHarness()
        do {
            try await slowClose.recoverConnectionAfterStandby()
            preconditionFailure("A close request result alone must not permit reopening")
        } catch is ForegroundConnectionHarness.ServiceError {}
        let blocked = await slowClose.snapshot()
        precondition(blocked.closed == 1 && blocked.opened == 0 && blocked.pendingClose == 1)
        await slowClose.deliverClosed()
        try await slowClose.openAfterLateClose()
        let late = await slowClose.snapshot()
        precondition(late.opened == 1 && late.pendingClose == nil)
        print("PASS: close timeout keeps initialization gated until the actual Closed update")
    }
}
