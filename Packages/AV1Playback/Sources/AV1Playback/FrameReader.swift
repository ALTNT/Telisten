@preconcurrency import AVFoundation
import CDav1dVideo

// One reader and decoder per seek. AVAssetReader supplies compressed samples
// from the existing resource loader, including the preceding sync frame.
final class FrameReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let context: OpaquePointer
    private let start: CMTime

    // cancelReading is the only operation allowed concurrently with a blocked
    // copyNextSampleBuffer. Never wait for a remote read on the UI thread.
    struct Cancellation: @unchecked Sendable {
        fileprivate let reader: AVAssetReader

        func cancel() {
            DispatchQueue.global(qos: .userInitiated).async { reader.cancelReading() }
        }
    }

    var cancellation: Cancellation { Cancellation(reader: reader) }

    init(asset: AVAsset, track: AVAssetTrack, start: CMTime) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AVError(.formatUnsupported) }
        reader.add(output)
        self.start = start
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        guard let decoder = decoderCreate() else { throw AVError(.decoderNotFound) }
        context = decoder
    }

    deinit {
        decoderDestroy(context)
    }

    func startReading() throws {
        try Task.checkCancellation()
        if reader.status == .unknown, !reader.startReading() {
            throw reader.error ?? AVError(.decodeFailed)
        }
    }

    func next() throws -> CMSampleBuffer? {
        while true {
            try Task.checkCancellation()
            var status: OSStatus = 0
            if let frame = decoderCopyFrame(context, &status) {
                if frame.presentationTimeStamp < start { continue }
                return frame
            }
            guard status == 0 else { throw NSError(domain: "dav1d", code: Int(status)) }
            guard let packet = output.copyNextSampleBuffer() else {
                guard reader.status == .completed else { throw reader.error ?? AVError(.decodeFailed) }
                return nil
            }
            // Empty samples carry edit-list boundaries rather than AV1 data.
            if packet.totalSampleSize == 0 { continue }
            guard packet.presentationTimeStamp.isNumeric else { throw AVError(.decodeFailed) }
            let result = decoderSubmit(context, packet)
            guard result == 0 else { throw NSError(domain: "dav1d", code: Int(result)) }
        }
    }
}
