import XCTest
import AVFoundation
@testable import AV1Playback

final class AV1PlaybackTests: XCTestCase {
    // Synthetic 160x96, 10 fps test pattern with silent AAC, one keyframe per second.
    func testDecodeAndSeek() async throws {
        try await checkFrames("av1-aac", format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        try await checkFrames("av1-10bit", format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
    }

    private func checkFrames(_ name: String, format: OSType) async throws {
        let asset = AVURLAsset(url: Bundle.module.url(forResource: name, withExtension: "mp4")!)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        for start in [0.0, 1.4] {
            let reader = try FrameReader(asset: asset, track: track, start: CMTime(seconds: start, preferredTimescale: 600))
            try reader.startReading()
            var frames = 0
            while let frame = try reader.next() {
                XCTAssertEqual(frame.presentationTimeStamp.seconds, start + Double(frames) / 10, accuracy: 0.001)
                let image = try XCTUnwrap(frame.imageBuffer)
                XCTAssertEqual(CVPixelBufferGetPixelFormatType(image), format)
                XCTAssertEqual(CVPixelBufferGetWidth(image), 160)
                XCTAssertEqual(CVPixelBufferGetHeight(image), 96)
                frames += 1
            }
            XCTAssertEqual(frames, start == 0 ? 30 : 16)
        }
    }
}

extension AV1PlaybackTests {
    @MainActor
    func testAudioClockAndSeek() async throws {
        let asset = AVURLAsset(url: Bundle.module.url(forResource: "av1-aac", withExtension: "mp4")!)
        let engine = try await SoftwareVideo.prepare(asset)
        let player = AVPlayer()
        player.automaticallyWaitsToMinimizeStalling = false
        var waits = 0
        engine.onWaiting = { waiting in
            if waiting {
                waits += 1
                player.pause()
            } else { player.play() }
        }
        engine.onFailure = { error in XCTFail("AV1 playback failed: \(error)") }
        player.replaceCurrentItem(with: engine.item)
        defer {
            engine.stop()
            player.replaceCurrentItem(with: nil)
        }
        for _ in 0..<100 where engine.item.status == .unknown {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard engine.item.status == .readyToPlay else { return XCTFail("Audio clock not ready") }
        for start in [0.0, 1.4, 0.3] {
            await player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
            if start == 0 { engine.restart() } else { engine.synchronize() }
            for _ in 0..<100 {
                // Clock calibration on play must not recursively restart the decoder.
                engine.synchronize()
                if player.currentTime().seconds > start + 0.15 && engine.layer.status == .rendering { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertGreaterThan(player.currentTime().seconds, start + 0.15)
            XCTAssertEqual(engine.layer.status, .rendering)
        }
        XCTAssertEqual(waits, 3)
    }
}
