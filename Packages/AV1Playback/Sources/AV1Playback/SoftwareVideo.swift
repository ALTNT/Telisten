@preconcurrency import AVFoundation

// Each image leaves the decoder once, with no further writes to its pixels.
private struct DecodedFrame: @unchecked Sendable {
    let sample: CMSampleBuffer
}

/// Software video uses the same media clock as the native audio player.
/// No local movie copy or listening socket is needed for the second reader.
@MainActor
public final class SoftwareVideo {
    public let item: AVPlayerItem
    public let layer = AVSampleBufferDisplayLayer()
    public var onWaiting: ((Bool) -> Void)?
    public var onFailure: ((Error) -> Void)?
    private let asset: AVURLAsset
    private let track: AVAssetTrack
    private var decodeTask: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var lastFrame: Double?
    private var clockPosition: Double?
    private var clockTime = 0.0
    private var waiting = false
    private var finished = false

    public static func prepare(_ asset: AVURLAsset) async throws -> SoftwareVideo {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1,
              let format = try await tracks[0].load(.formatDescriptions).first,
              CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_AV1,
              let audio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AVError(.formatUnsupported)
        }
        let composition = AVMutableComposition()
        guard let destination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw AVError(.formatUnsupported)
        }
        let range = try await audio.load(.timeRange)
        try destination.insertTimeRange(range, of: audio, at: range.start)
        try Task.checkCancellation()
        return SoftwareVideo(asset: asset, track: tracks[0], item: AVPlayerItem(asset: composition))
    }

    private init(asset: AVURLAsset, track: AVAssetTrack, item: AVPlayerItem) {
        self.asset = asset
        self.track = track
        self.item = item
        layer.videoGravity = .resizeAspect
    }

    // AVPlayer also posts time-jump notifications for small clock corrections
    // when it starts or changes rate. Restarting for those would trigger a loop.
    public func synchronize() {
        guard let clockPosition else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0, now - clockTime)
        let change = item.currentTime().seconds - clockPosition
        if change < -0.12 || change > elapsed * 2 + 0.12 { restart() }
    }

    public func restart() {
        let previous = decodeTask
        previous?.cancel()
        monitor?.cancel()
        layer.flushAndRemoveImage()
        layer.controlTimebase = item.timebase
        lastFrame = nil
        finished = false
        let start = CMTimeMaximum(.zero, item.currentTime())
        guard start.isNumeric, start >= .zero, start < item.duration else {
            setWaiting(false)
            return
        }
        clockPosition = start.seconds
        clockTime = ProcessInfo.processInfo.systemUptime
        setWaiting(true)
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self else { return }
                self.synchronize()
                guard !Task.isCancelled else { return }
                self.clockPosition = self.item.currentTime().seconds
                self.clockTime = ProcessInfo.processInfo.systemUptime
                if self.finished { return }
                if let lastFrame = self.lastFrame, self.item.currentTime().seconds > lastFrame + 0.25 {
                    self.setWaiting(true)
                }
            }
        }
        // AVAssetReader may synchronously wait for network data. Keep it off
        // the main thread and bound the queue even while playback is paused.
        decodeTask = Task.detached(priority: .userInitiated) { [weak self, asset, track] in
            // Readers for a single asset must never overlap during rapid seeks.
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let reader = try FrameReader(asset: asset, track: track, start: start)
                try reader.startReading()
                let cancellation = reader.cancellation
                try await withTaskCancellationHandler {
                    while let frame = try reader.next() {
                        try Task.checkCancellation()
                        guard let self else { return }
                        try await self.display(DecodedFrame(sample: frame))
                    }
                } onCancel: {
                    cancellation.cancel()
                }
                await self?.complete(error: nil)
            } catch {
                await self?.complete(error: error)
            }
        }
    }

    private func display(_ decoded: DecodedFrame) async throws {
        let frame = decoded.sample
        let pts = frame.presentationTimeStamp.seconds
        guard pts.isFinite else { throw AVError(.decodeFailed) }
        while !layer.isReadyForMoreMediaData || (!waiting && pts > item.currentTime().seconds + 0.3) {
            if layer.status == .failed { throw layer.error ?? AVError(.decodeFailed) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try Task.checkCancellation()
        if layer.status == .failed { throw layer.error ?? AVError(.decodeFailed) }
        layer.enqueue(frame)
        lastFrame = pts
        if pts + 0.01 >= item.currentTime().seconds { setWaiting(false) }
    }

    private func complete(error: Error?) {
        guard !Task.isCancelled else { return }
        finished = true
        if let error { onFailure?(error) }
        else if lastFrame == nil && item.duration.seconds - item.currentTime().seconds > 0.25 {
            onFailure?(AVError(.decodeFailed))
        } else { setWaiting(false) }
    }

    private func setWaiting(_ value: Bool) {
        guard waiting != value else { return }
        waiting = value
        onWaiting?(value)
    }

    public func stop() {
        decodeTask?.cancel()
        monitor?.cancel()
        clockPosition = nil
        decodeTask = nil
        monitor = nil
        onWaiting = nil
        onFailure = nil
        layer.flushAndRemoveImage()
        layer.controlTimebase = nil
        layer.removeFromSuperlayer()
    }
}
