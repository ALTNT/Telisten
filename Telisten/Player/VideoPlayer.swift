@preconcurrency import AVFoundation
import Combine
import Foundation
import VideoToolbox
#if os(iOS) || os(macOS)
import AV1Playback
#endif

@MainActor
final class VideoPlaybackModel: ObservableObject {
    let player = AVPlayer()
    @Published var isLoading = false
    @Published var isBuffering = false
    @Published var errorMessage: String?
    @Published var choice: VideoPlaybackChoice?
    @Published var usingOriginal = false
    @Published private(set) var videoInfo: [String] = []

    #if os(iOS) || os(macOS)
    @Published private(set) var softwareLayer: AVSampleBufferDisplayLayer?
    private var softwareVideo: SoftwareVideo?
    #endif
    private var waitingForVideo = false
    private let service: TelegramService
    private let accountID: String
    @Published private(set) var session: UUID?
    @Published private(set) var original: VideoItem
    // Comment copies and the channel original share the same episode progress.
    private var progressKey: String { "video.progress.\(accountID).\(original.id)" }
    private var resource: StreamingAudioResource?
    private let resourceQueue = DispatchQueue(label: "ad.neko.video.resource-loader")
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var timeObserver: Any?
    private var loadTask: Task<Void, Never>?
    private var playbackActivityTask: Task<Void, Never>?
    private var generation = UUID()
    private var hasRestoredProgress = false
    private var canSaveProgress = false
    private var wantsPlayback = false
    private var stallObservers = Set<AnyCancellable>()
    private var stalled = false
    private var playbackRate: Float = 1
    private var seekState = VideoSeekState()
    private var seekTask: Task<Void, Never>?

    init(service: TelegramService, original: VideoItem, accountID: String) {
        self.service = service
        self.original = original
        self.accountID = accountID
        // Apple requires false when a custom resource loader supplies media
        // bytes: AVPlayer's network predictions do not apply to this transport.
        player.automaticallyWaitsToMinimizeStalling = false
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let status = self.player.timeControlStatus
                let reason = self.player.reasonForWaitingToPlay?.rawValue ?? "none"
                // Pauses while positioning do not change the user's play intent.
                guard self.seekState.target == nil else { return }
                if status == .playing {
                    if self.waitingForVideo {
                        self.wantsPlayback = true
                        self.player.pause()
                        return
                    }
                    self.stalled = false
                    self.wantsPlayback = true
                } else if status == .paused, !self.isLoading, !self.stalled, !self.waitingForVideo,
                          self.player.currentItem?.isPlaybackBufferEmpty == false {
                    // AVKit's own pause button bypasses pause() below.
                    self.wantsPlayback = false
                }
                let buffering = (self.waitingForVideo && self.wantsPlayback) || self.stalled || (self.player.currentItem?.status == .readyToPlay
                    && status == .waitingToPlayAtSpecifiedRate)
                if self.isBuffering != buffering { self.isBuffering = buffering }
                if self.stalled { self.resumeIfBuffered() }
                self.updatePlaybackActivity()
                PlaybackDiagnostics.log("video_state status=\(status.rawValue) reason=\(reason) time=\(self.player.currentTime().seconds)")
            }
        }
    }

    func downloadedSize(for token: UUID) async -> Int64? {
        await service.videoDownloadedSize(session: token)
    }

    func select(_ video: VideoItem, prefer1080p: Bool) {
        guard video.id != original.id else { return }
        // Save the old item's time before changing the progress key.
        stop()
        original = video
        loadVideo(prefer1080p: prefer1080p, playOriginal: false)
    }

    func start(prefer1080p: Bool, playOriginal: Bool = false) {
        stop()
        loadVideo(prefer1080p: prefer1080p, playOriginal: playOriginal)
    }

    private func loadVideo(prefer1080p: Bool, playOriginal: Bool) {
        let original = original
        let requestID = UUID()
        generation = requestID
        isLoading = true
        wantsPlayback = true
        errorMessage = nil
        choice = nil
        usingOriginal = playOriginal
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let selection = try await service.videoPlaybackChoice(for: original, prefer1080p: prefer1080p && !playOriginal)
                try Task.checkCancellation()
                guard generation == requestID else { return }
                choice = selection
                let video = selection.selected
                guard video.size > 0 else { throw URLError(.zeroByteResource) }
                let token = try await service.beginVideoPlayback(video, expectedAccountID: accountID)
                guard !Task.isCancelled, generation == requestID else {
                    await service.endVideoPlayback(token)
                    return
                }
                session = token
                let service = service
                let provider: AudioByteProvider = { offset, length in
                    try await service.videoBytes(video, session: token, offset: offset, length: length)
                }
                let resource = StreamingAudioResource(fileSize: video.size, mimeType: video.streamingMimeType, provider: provider)
                self.resource = resource
                let suffix = (video.fileName as NSString).pathExtension
                let url = URL(string: "telisten-video://file/\(video.fileID).\(suffix.isEmpty ? "mp4" : suffix)")!
                var asset = AVURLAsset(url: url)
                asset.resourceLoader.setDelegate(resource, queue: resourceQueue)
                PlaybackDiagnostics.log("video_asset fileID=\(video.fileID) extension=\(suffix) mime=\(video.streamingMimeType) size=\(video.size)")
                let playable = try await asset.load(.isPlayable)
                var selectedItem: AVPlayerItem?
                if !playable {
                    PlaybackDiagnostics.log("video_asset_unplayable fileID=\(video.fileID)")
                    await logTracks(asset, fileID: video.fileID)
                    try Task.checkCancellation()
                    guard video.streamingMimeType == "video/mp4",
                          let tracks = try? await asset.loadTracks(withMediaType: .video), tracks.count == 1,
                          let formats = try? await tracks[0].load(.formatDescriptions), formats.count == 1 else {
                        throw AVError(.fileFormatNotRecognized)
                    }
                    switch CMFormatDescriptionGetMediaSubType(formats[0]) {
                    #if os(iOS) || os(macOS)
                    case kCMVideoCodecType_AV1:
                        let software = try await SoftwareVideo.prepare(asset)
                        try Task.checkCancellation()
                        guard generation == requestID else { return }
                        configureSoftware(software, requestID: requestID)
                        selectedItem = software.item
                        PlaybackDiagnostics.log("video_engine fileID=\(video.fileID) engine=dav1d codec=av01")
                    #endif
                    case 0x68657631: // hev1
                        guard let patch = try await HEVCCompatibility.inspect(size: video.size, read: provider) else {
                            PlaybackDiagnostics.log("video_hevc_skipped fileID=\(video.fileID) reason=unsupported_layout_or_configuration")
                            throw AVError(.fileFormatNotRecognized)
                        }
                        try Task.checkCancellation()
                        guard generation == requestID else { return }
                        // A separate URL and loader keep AVFoundation's original probe
                        // and any outstanding reads isolated from the compatibility retry.
                        resource.cancelAll()
                        let fallback = StreamingAudioResource(fileSize: video.size, mimeType: video.streamingMimeType) { offset, length in
                            let data = try await provider(offset, length)
                            return patch.apply(to: data, at: offset)
                        }
                        self.resource = fallback
                        asset = AVURLAsset(url: url.deletingPathExtension().appendingPathExtension("hvc1.mp4"))
                        asset.resourceLoader.setDelegate(fallback, queue: resourceQueue)
                        PlaybackDiagnostics.log("video_hevc_retry fileID=\(video.fileID) offset=\(patch.typeOffset)")
                        let compatible = try await asset.load(.isPlayable)
                        PlaybackDiagnostics.log("video_hevc_result fileID=\(video.fileID) playable=\(compatible)")
                        guard compatible else { throw AVError(.fileFormatNotRecognized) }
                    default:
                        throw AVError(.fileFormatNotRecognized)
                    }
                }
                try Task.checkCancellation()
                guard generation == requestID else { return }
                let item = selectedItem ?? AVPlayerItem(asset: asset)
                if selectedItem == nil {
                    PlaybackDiagnostics.log("video_engine fileID=\(video.fileID) engine=AVPlayer")
                }
                // Give network fluctuations room to recover while TDLib keeps
                // a separate finite download window ahead of the decoder.
                // Limit audio-only read-ahead so it stays near dav1d's video reads
                // in the same TDLib download window.
                item.preferredForwardBufferDuration = selectedItem == nil ? 60 : 5
                statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    let status = item.status
                    let failed = item.error
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == requestID else { return }
                        if status == .failed {
                            self.fail(failed ?? AVError(.unknown))
                        } else if status == .readyToPlay {
                            self.restoreProgress(requestID: requestID)
                        }
                    }
                }
                player.replaceCurrentItem(with: item)
                observeStalls(item, requestID: requestID)
                timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.saveProgress() }
                }
                await logTracks(asset, fileID: video.fileID, requestID: requestID)
            } catch TelegramService.ServiceError.videoBufferClearInProgress {
                guard generation == requestID else { return }
                errorMessage = localizedUI(TelegramService.ServiceError.videoBufferClearInProgress.localizedDescription)
                isLoading = false
            } catch is CancellationError {
                if generation == requestID { stop() }
            }
            catch {
                guard generation == requestID else { return }
                fail(error)
            }
        }
    }

    #if os(iOS) || os(macOS)
    private func configureSoftware(_ software: SoftwareVideo, requestID: UUID) {
        softwareVideo = software
        softwareLayer = software.layer
        software.onFailure = { [weak self] error in
            guard let self, self.generation == requestID else { return }
            PlaybackDiagnostics.log("video_dav1d_failed", error: error)
            self.fail(AVError(.decodeFailed))
        }
        software.onWaiting = { [weak self] waiting in
            guard let self, self.generation == requestID else { return }
            PlaybackDiagnostics.log("video_dav1d_waiting active=\(waiting) time=\(self.player.currentTime().seconds)")
            self.waitingForVideo = waiting
            self.isBuffering = self.wantsPlayback && (waiting || self.stalled)
            if waiting {
                self.player.pause()
            } else if self.wantsPlayback && !self.stalled && self.seekState.target == nil {
                self.player.play()
            } else {
                self.resumeIfBuffered()
            }
            self.updatePlaybackActivity()
        }
        // Native controls, keyboard skips and the custom seek bar all jump
        // the same audio clock. Discard frames from the old position.
        NotificationCenter.default.publisher(for: AVPlayerItem.timeJumpedNotification, object: software.item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.generation == requestID, self.canSaveProgress else { return }
                self.softwareVideo?.synchronize()
            }.store(in: &stallObservers)
    }
    #endif

    private func logTracks(_ asset: AVURLAsset, fileID: Int, requestID: UUID? = nil) async {
        do {
            for track in try await asset.load(.tracks) where track.mediaType == .video || track.mediaType == .audio {
                try Task.checkCancellation()
                for format in try await track.load(.formatDescriptions) {
                    let code = CMFormatDescriptionGetMediaSubType(format).bigEndian
                    let codec = withUnsafeBytes(of: code) { String(decoding: $0, as: UTF8.self) }
                    PlaybackDiagnostics.log("video_track fileID=\(fileID) type=\(track.mediaType.rawValue) codec=\(codec)")
                    guard track.mediaType == .video, videoInfo.isEmpty, requestID == generation else { continue }
                    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                    let fps = try? await track.load(.nominalFrameRate)
                    let bitRate = try? await track.load(.estimatedDataRate)
                    // A previous episode's metadata can finish loading after a switch.
                    guard !Task.isCancelled, requestID == generation else { return }
                    var labels: [String] = []
                    // VideoToolbox reports codec capability, not AVPlayer's active decoder.
                    #if os(iOS) || os(macOS)
                    if softwareVideo != nil { labels.append("SW · dav1d") }
                    #endif
                    if labels.isEmpty && VTIsHardwareDecodeSupported(CMFormatDescriptionGetMediaSubType(format)) {
                        labels.append(localizedUI("Hardware decoding supported"))
                    }
                    let names = ["avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC", "hev1": "HEVC",
                                 "av01": "AV1", "vp09": "VP9", "dvhe": "Dolby Vision", "dvh1": "Dolby Vision"]
                    labels.append(names[codec] ?? codec.uppercased())
                    if dimensions.width > 0, dimensions.height > 0 {
                        labels.append("\(dimensions.width)×\(dimensions.height)")
                    }
                    if let fps, fps.isFinite, fps > 0 {
                        labels.append(String(format: fps == fps.rounded() ? "%.0f FPS" : "%.2f FPS", fps))
                    }
                    if let bitRate, bitRate.isFinite, bitRate > 0 {
                        labels.append(bitRate >= 1_000_000 ? String(format: "%.1f Mbps", bitRate / 1_000_000)
                                                          : String(format: "%.0f Kbps", bitRate / 1_000))
                    }
                    videoInfo = labels
                }
            }
        } catch {
            if !Task.isCancelled { PlaybackDiagnostics.log("video_tracks_failed fileID=\(fileID)", error: error) }
        }
    }

    private func fail(_ error: Error) {
        PlaybackDiagnostics.log("video_playback_failed", error: error)
        stop()
        if let avError = error as? AVError {
            switch avError.code {
            case .fileFormatNotRecognized, .decoderNotFound, .decodeFailed, .formatUnsupported:
                errorMessage = localizedUI("This video format is not supported on this device.")
            default:
                errorMessage = String(format: localizedUI("Unable to play %@."), original.title)
            }
        } else {
            errorMessage = UserFacingError.message(for: error)
        }
    }

    private func observeStalls(_ item: AVPlayerItem, requestID: UUID) {
        // Changing speed while already playing does not change timeControlStatus.
        player.publisher(for: \.rate)
            .filter { $0 > 0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rate in
                guard let self, self.generation == requestID else { return }
                self.playbackRate = rate
            }.store(in: &stallObservers)
        // A paused rate alone also occurs on user pauses, seeks and interruptions.
        NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.generation == requestID, self.wantsPlayback,
                      !self.isLoading, self.seekState.target == nil, self.player.timeControlStatus != .playing
                        || self.player.currentItem?.isPlaybackBufferEmpty == true else { return }
                self.stalled = true
                self.isBuffering = true
                self.updatePlaybackActivity()
                PlaybackDiagnostics.log("video_stalled time=\(self.player.currentTime().seconds)")
                self.resumeIfBuffered()
            }.store(in: &stallObservers)
        item.publisher(for: \.isPlaybackBufferEmpty)
            .combineLatest(item.publisher(for: \.isPlaybackLikelyToKeepUp), item.publisher(for: \.loadedTimeRanges))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.generation == requestID else { return }
                self.resumeIfBuffered()
            }.store(in: &stallObservers)
    }

    private func resumeIfBuffered() {
        guard stalled, wantsPlayback, seekState.target == nil, !waitingForVideo, player.timeControlStatus == .paused,
              let item = player.currentItem, item.status == .readyToPlay else { return }
        let time = item.currentTime()
        let end = item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(time) }?.end
        let buffered = (end?.seconds ?? time.seconds) - time.seconds
        guard VideoStallRecovery.canResume(empty: item.isPlaybackBufferEmpty, likelyToKeepUp: item.isPlaybackLikelyToKeepUp,
                                           buffered: buffered, remaining: item.duration.seconds - time.seconds, rate: playbackRate) else { return }
        stalled = false
        PlaybackDiagnostics.log("video_resume time=\(time.seconds) buffered=\(buffered) rate=\(playbackRate)")
        player.rate = playbackRate
    }

    private func restoreProgress(requestID: UUID) {
        guard !hasRestoredProgress else { return }
        hasRestoredProgress = true
        let seconds = UserDefaults.standard.double(forKey: progressKey)
        let duration = player.currentItem?.duration.seconds ?? 0
        let start = seconds.isFinite && seconds > 0 && (!duration.isFinite || seconds < duration - 5) ? seconds : 0
        player.seek(to: CMTime(seconds: start, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == requestID else { return }
                self.canSaveProgress = true
                self.isLoading = false
                #if os(iOS) || os(macOS)
                self.softwareVideo?.restart()
                #endif
                if self.wantsPlayback && !self.waitingForVideo { self.player.play() }
                self.updatePlaybackActivity()
            }
        }
    }

    private func updatePlaybackActivity() {
        guard !isLoading, let session else { return }
        // AVKit controls can pause or resume AVPlayer directly.
        let active = ((waitingForVideo || seekState.target != nil) && wantsPlayback) || stalled || player.timeControlStatus != .paused
        let service = service
        playbackActivityTask?.cancel()
        playbackActivityTask = Task { await service.setVideoPlaybackActive(active, session: session) }
    }

    private func saveProgress() {
        guard canSaveProgress else { return }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        let duration = player.currentItem?.duration.seconds ?? 0
        let completed = duration.isFinite && duration > 0 && seconds >= duration - 5
        UserDefaults.standard.set(completed ? 0 : seconds, forKey: progressKey)
    }

    #if os(iOS)
    var seekPosition: Double { seekState.target ?? player.currentTime().seconds }

    func resumeVideo() {
        wantsPlayback = true
        if seekState.target != nil {
            // A play tap during a paused seek belongs to the pending target.
            isBuffering = true
            updatePlaybackActivity()
        } else {
            player.play()
        }
    }

    func seekVideo(to target: Double) {
        guard !isLoading, let item = player.currentItem, item.status == .readyToPlay,
              target.isFinite, item.duration.seconds.isFinite else { return }
        let request = seekState.begin(target)
        seekTask?.cancel()
        item.cancelPendingSeeks()
        stalled = false
        isBuffering = wantsPlayback
        player.pause()
        updatePlaybackActivity()
        PlaybackDiagnostics.log("video_seek_start target=\(target) play=\(wantsPlayback)")
        // Let rapid taps settle before asking the resource loader to move
        // the download window. Never cancel unrelated AVPlayer reads here.
        seekTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, let current = self.player.currentItem else { return }
            let time = CMTime(seconds: target, preferredTimescale: 600)
            let finished = await self.player.seek(to: time)
            guard !Task.isCancelled, self.player.currentItem === current, self.seekState.finish(request) else { return }
            self.seekTask = nil
            let position = current.currentTime()
            let end = current.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(position) }?.end
            let buffered = max(0, (end?.seconds ?? position.seconds) - position.seconds)
            PlaybackDiagnostics.log("video_seek_complete target=\(target) finished=\(finished) time=\(position.seconds) buffered=\(buffered) empty=\(current.isPlaybackBufferEmpty) play=\(self.wantsPlayback)")
            self.isBuffering = false
            if finished, self.wantsPlayback, position < current.duration, current.status == .readyToPlay {
                // A seek from a stall inherits rate zero. Restart explicitly,
                // but honor a pause or background transition during the seek.
                if self.waitingForVideo {
                    self.isBuffering = true
                } else {
                    // Request frames even when the seek finished on an empty
                    // buffer. KVO can resume a stall without a second notification.
                    self.stalled = current.isPlaybackBufferEmpty
                    self.isBuffering = self.stalled
                    self.player.playImmediately(atRate: self.playbackRate)
                }
            }
            self.updatePlaybackActivity()
        }
    }

    func setVideoSpeed(_ rate: Float) {
        // Keep the chosen speed across pauses, buffering and episode switches.
        playbackRate = rate
        player.defaultRate = rate
        if player.rate > 0 { player.rate = rate }
    }
    #endif

    func pause() {
        PlaybackDiagnostics.log("video_pause time=\(player.currentTime().seconds)")
        stalled = false
        isBuffering = false
        wantsPlayback = false
        saveProgress()
        player.pause()
        updatePlaybackActivity()
    }

    func stop() {
        seekTask?.cancel()
        seekTask = nil
        if seekState.target != nil {
            seekState = VideoSeekState()
            player.currentItem?.cancelPendingSeeks()
        }
        PlaybackDiagnostics.log("video_stop time=\(player.currentTime().seconds)")
        stalled = false
        isBuffering = false
        wantsPlayback = false
        saveProgress()
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
        playbackActivityTask?.cancel()
        playbackActivityTask = nil
        player.pause()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        stallObservers.removeAll()
        #if os(iOS) || os(macOS)
        softwareVideo?.stop()
        softwareVideo = nil
        softwareLayer = nil
        #endif
        waitingForVideo = false
        statusObservation = nil
        videoInfo = []
        player.replaceCurrentItem(with: nil)
        resource?.cancelAll()
        resource = nil
        if let session {
            let service = service
            Task { await service.endVideoPlayback(session) }
        }
        session = nil
        hasRestoredProgress = false
        canSaveProgress = false
        isLoading = false
    }
}
