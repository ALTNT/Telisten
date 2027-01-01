@preconcurrency import AVFoundation
import Foundation

private actor VideoReadProbe {
    var reads = 0
    func recordRead() { reads += 1 }
    var started = false
    var cancelled = false
    func begin() { started = true }
    func cancel() { cancelled = true }
}

@main
enum VideoTests {
    static func item(_ id: Int64, caption: String = "#沧元图 第103集", duration: Double = 1301,
                     width: Int = 1920, height: Int = 1080, size: Int64 = 672_000_000) -> VideoItem {
        VideoItem(chatID: id == 1 ? -100 : -200, messageID: id, fileID: Int(id),
                  fileName: "episode.mp4", mimeType: "video/mp4", caption: caption,
                  duration: duration, size: size, width: width, height: height,
                  thumbnail: nil, hasComments: true)
    }

    static func log(_ value: String) { FileHandle.standardOutput.write(Data((value + "\n").utf8)) }

    static func main() async throws {
        var seeks = VideoSeekState()
        let firstSeek = seeks.begin(20)
        let secondSeek = seeks.begin((seeks.target ?? 10) + 10)
        let lastSeek = seeks.begin((seeks.target ?? 10) + 10)
        precondition(!seeks.finish(secondSeek) && !seeks.finish(firstSeek) && seeks.target == 40)
        precondition(seeks.finish(lastSeek) && seeks.target == nil && !seeks.finish(lastSeek))
        log("PASS: 20/30/40 second rapid seeks ignore stale and duplicate completions")
        precondition(VideoGestureTarget.doubleTapOffset(fraction: 0.1) == -10)
        precondition(VideoGestureTarget.doubleTapOffset(fraction: 0.5) == 0)
        precondition(VideoGestureTarget.doubleTapOffset(fraction: 0.9) == 10)
        precondition(VideoGestureTarget.scrub(start: 50, fraction: -0.5, duration: 3600) == 0)
        precondition(VideoGestureTarget.scrub(start: 50, fraction: 0.5, duration: 3600) == 140)
        precondition(VideoGestureTarget.scrub(start: 50, fraction: 0.5, duration: 60) == 60)
        precondition(VideoGestureTarget.scrub(start: 50, fraction: 0.5, duration: .nan) == nil)
        log("PASS: double tap zones, swipe distance, timeline bounds and unavailable duration")

        precondition(!VideoStallRecovery.canResume(empty: true, likelyToKeepUp: true, buffered: 5, remaining: 10, rate: 1))
        precondition(!VideoStallRecovery.canResume(empty: false, likelyToKeepUp: false, buffered: 2, remaining: 10, rate: 2))
        precondition(VideoStallRecovery.canResume(empty: false, likelyToKeepUp: false, buffered: 4, remaining: .nan, rate: 2))
        precondition(VideoStallRecovery.canResume(empty: false, likelyToKeepUp: false, buffered: 0.5, remaining: 0.5, rate: 1))
        precondition(!VideoStallRecovery.canResume(empty: false, likelyToKeepUp: true, buffered: 1, remaining: 0, rate: 1))
        log("PASS: stall recovery respects playback rate, empty buffers and the end of the video")

        let logMarker = "diagnostic_export_test_\(UUID().uuidString)"
        PlaybackDiagnostics.log(logMarker)
        let exportedLogs = try await PlaybackDiagnostics.exportLogs()
        defer { try? FileManager.default.removeItem(at: exportedLogs) }
        let report = try String(contentsOf: exportedLogs, encoding: .utf8)
        // Export must flush events already queued by the caller.
        precondition(report.contains(logMarker))
        precondition(report.contains("Telisten diagnostics\nApp:") && report.contains("\nSystem:"))
        precondition(report.contains("--- playback.log ---"))
        let secondExport = try await PlaybackDiagnostics.exportLogs()
        defer { try? FileManager.default.removeItem(at: secondExport) }
        precondition(secondExport != exportedLogs, "Share snapshots must not overwrite one another")
        log("PASS: diagnostic snapshot includes queued events, version header and unique export files")

        let playlist = VideoPlaylist([item(100), item(90), item(80)])
        precondition(playlist.neighbor(of: item(90), by: 1)?.id == item(100).id)
        precondition(playlist.neighbor(of: item(90), by: -1)?.id == item(80).id)
        precondition(playlist.neighbor(of: item(80), by: -1) == nil)
        precondition(playlist.neighbor(of: item(100), by: 1) == nil)
        precondition(playlist.neighbor(of: item(75), by: 1) == nil)
        log("PASS: video playlist follows channel chronology without wrapping at either end")

        let videoPage = VideoPage(items: [item(100), item(90), item(80)], nextOffset: 80)
        let documentPage = VideoPage(items: [item(90), item(85)], nextOffset: 85)
        var cursor = VideoChannelCursor()
        cursor.accept(videoPage, from: .video)
        cursor.failed.insert(.document)
        precondition(cursor.pending == [.document] && cursor.offsets[.document] == 0 && cursor.available == [.video])
        cursor.accept(documentPage, from: .document)
        precondition(cursor.offsets[.video] == 80 && cursor.offsets[.document] == 85)
        let combined = VideoChannelCursor.combine(videoPage.items, documentPage.items + [item(99, duration: 15)])
        precondition(combined.map(\.messageID) == [100, 90, 85, 80])
        cursor.accept(VideoPage(items: [], nextOffset: nil), from: .video)
        precondition(cursor.pending == [.document])
        log("PASS: independent video and document cursors, failed-source retry and stable sorted previews")
        let merged = VideoPageMerge.merge([videoPage, documentPage])
        precondition(merged.nextOffset == 85)
        precondition(merged.items.map(\.messageID) == [100, 90, 85])
        let partialFirstPage = VideoPageMerge.merge([videoPage], retryOffset: 0)
        precondition(partialFirstPage.nextOffset == 0)
        precondition(partialFirstPage.items.map(\.messageID) == [100, 90, 80])
        let partialLaterPage = VideoPageMerge.merge([videoPage], retryOffset: 120)
        precondition(partialLaterPage.nextOffset == 120)
        precondition(partialLaterPage.items.count == 3)
        let unrelatedDocuments = VideoPageMerge.merge([VideoPage(items: [], nextOffset: 70)])
        precondition(unrelatedDocuments.items.isEmpty && unrelatedDocuments.nextOffset == 70)
        log("PASS: partial video pages retain results and retry cursors; merged pages deduplicate without skipping")

        let immediate = try await VideoListRequest<Int>.run { completion in
            completion(.success(42))
            completion(.success(99))
        }
        precondition(immediate == 42, "Only the first callback may resume a request")
        let timeoutStarted = Date()
        do {
            _ = try await VideoListRequest<Int>.run(timeout: .milliseconds(20)) { _ in }
            preconditionFailure("A missing TDLib callback must time out")
        } catch let error as URLError { precondition(error.code == .timedOut) }
        precondition(Date().timeIntervalSince(timeoutStarted) < 1)
        do {
            _ = try await VideoListRequest<Int>.run(timeout: .milliseconds(20)) { completion in
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(100)) {
                    completion(.success(1))
                }
            }
            preconditionFailure("Late result must not bypass timeout")
        } catch let error as URLError { precondition(error.code == .timedOut) }
        // Let the late callback run: a second continuation resume would crash.
        try await Task.sleep(for: .milliseconds(150))
        let requestProbe = VideoReadProbe()
        let pendingRequest = Task {
            try await VideoListRequest<Int>.run { _ in
                Task { await requestProbe.begin() }
            }
        }
        while !(await requestProbe.started) { try await Task.sleep(for: .milliseconds(5)) }
        let cancellationStarted = Date()
        pendingRequest.cancel()
        do { _ = try await pendingRequest.value; preconditionFailure("Cancelled request returned a value") }
        catch is CancellationError { }
        precondition(Date().timeIntervalSince(cancellationStarted) < 1)
        let cancelledBeforeStart = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VideoListRequest<Int>.run { _ in
                preconditionFailure("An already cancelled request must not send a query")
            }
        }
        do { _ = try await cancelledBeforeStart.value; preconditionFailure("Cancelled request returned a value") }
        catch is CancellationError { }
        let failedRequest = URLError(.notConnectedToInternet)
        do {
            _ = try await VideoListRequest<Int>.run { $0(.failure(failedRequest)) }
            preconditionFailure("TDLib error must reach the caller")
        } catch let error as URLError { precondition(error.code == .notConnectedToInternet) }
        log("PASS: callback success/error, missing callback timeout, late/duplicate callbacks and immediate cancellation")

        let original = item(1, caption: "#沧元图 #4K 第103集 评论区1080P", width: 3840, height: 2160)
        let correct = item(2)
        precondition(!original.is1080p, "A 4K caption mentioning 1080P must not count as 1080P")
        precondition(correct.is1080p)
        precondition(item(3, width: 1080, height: 1920).is1080p)
        precondition(!item(3, width: 1280, height: 720).is1080p)
        precondition(item(3, width: 1920, height: 804).is1080p)
        precondition(item(3, width: 804, height: 1920).is1080p)
        precondition(!item(3, width: 3840, height: 1080).is1080p)
        precondition(!item(3, caption: "第103集 1080P", width: 3840, height: 1608).is1080p)
        precondition(item(3, caption: "第 103 集 1080p", width: 0, height: 0).is1080p)
        precondition(!item(3, caption: "第103集 21080p", width: 0, height: 0).is1080p)
        precondition(!item(3, caption: "#4K 第103集 评论区1080P", width: 0, height: 0).is1080p)
        precondition(!item(3, caption: "第103集 评论区1080P", width: 0, height: 0).is1080p)
        var genericDocument = correct
        genericDocument.mimeType = "application/octet-stream"
        precondition(genericDocument.streamingMimeType == "video/mp4")
        genericDocument.fileName = "episode.MOV"
        precondition(genericDocument.streamingMimeType == "video/quicktime")
        let wrongEpisode = item(3, caption: "#沧元图 第104集 1080P")
        let advert = item(4, caption: "1080P", duration: 15)
        precondition(VideoItem.preferred1080p(in: [original, wrongEpisode, advert, correct], for: original)?.id == correct.id)
        precondition(VideoItem.preferred1080p(in: [wrongEpisode, advert], for: original) == nil)
        let document = item(5, caption: "#沧元图 第103集 1080P", duration: 0, width: 0, height: 0)
        precondition(VideoItem.preferred1080p(in: [document], for: original)?.id == document.id)
        precondition(VideoItem.preferred1080p(in: [item(5, caption: "1080P", duration: 0, width: 0, height: 0)], for: original) == nil)
        precondition(item(6, caption: "Series S02E003 1080P").episode == "3")
        precondition(item(6, caption: "Series EP.003 1080P").episode == "3")
        let fakeLabel = item(6, caption: "第103集 1080P", width: 0, height: 0)
        precondition(VideoItem.preferred1080p(in: [fakeLabel, correct], for: original)?.id == correct.id)
        precondition(VideoItem.preferred1080p(in: [], for: original) == nil)

        // Reproduce the reported cropped video and conflicting 4K metadata.
        let wideOriginal = item(10, caption: "#斗破苍穹 #4K 第218集 评论区1080P", duration: 1362,
                                width: 3840, height: 1608, size: 1_200_000_000)
        let cropped = item(11, caption: "#斗破苍穹 第218集 1080P", duration: 1362,
                           width: 1920, height: 804, size: 664_468_643)
        var labeled = item(12, caption: "#斗破苍穹 第218集 1080P", duration: 1362,
                           width: 3840, height: 1608, size: 700_000_000)
        precondition(VideoItem.preferred1080p(in: [cropped], for: wideOriginal)?.id == cropped.id)
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal)?.id == labeled.id)
        precondition(VideoItem.preferred1080p(in: [labeled, cropped], for: wideOriginal)?.id == cropped.id)
        labeled.caption = "#斗破苍穹 第219集 1080P"
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal) == nil)
        labeled.caption = "#斗破苍穹 第218集 1080P"
        labeled.duration = 15
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal) == nil)
        labeled.duration = 1362
        labeled.size = wideOriginal.size
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal) == nil)
        labeled.size = 700_000_000
        labeled.caption = "#斗破苍穹 第218集 4K 评论区1080P"
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal) == nil)
        labeled.caption = "#斗破苍穹 第218集 评论区1080P"
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal) == nil)
        labeled.caption = "#斗破苍穹 第218集 1080P"
        labeled.width = 1280
        labeled.height = 720
        precondition(VideoItem.preferred1080p(in: [labeled], for: wideOriginal) == nil)
        log("PASS: cropped 1080P and smaller labeled copies, confirmed-resolution priority, conflicting episode/runtime/size and comment-reference rejection")

        // The original remains the matching target even when no comment count
        // exists. Both paging identifiers must come from the resolved thread.
        var uncounted = original
        uncounted.hasComments = false
        var lookup = VideoCommentLookup(original: uncounted)
        precondition(lookup.canLoadMore)
        lookup.resolveThread(chatID: -200, messageID: 250)
        precondition(lookup.original.id == uncounted.id && lookup.offset == 0)
        var forwardedRoot = correct
        forwardedRoot.fileID = original.fileID
        precondition(lookup.consume(VideoPage(items: [forwardedRoot], nextOffset: 500)) == nil)
        precondition(lookup.chatID == -200 && lookup.messageID == 250)
        precondition(lookup.offset == 500 && lookup.canLoadMore)
        precondition(lookup.consume(VideoPage(items: [], nextOffset: 400)) == nil)
        precondition(lookup.canLoadMore && lookup.offset == 400)
        let matchedReply = lookup.consume(VideoPage(items: [correct], nextOffset: 300))
        precondition(matchedReply?.chatID == correct.chatID && matchedReply?.size == 672_000_000)
        precondition(lookup.chatID == -200 && lookup.messageID == 250)
        var repeated = VideoCommentLookup(original: original)
        _ = repeated.consume(VideoPage(items: [], nextOffset: 500))
        _ = repeated.consume(VideoPage(items: [], nextOffset: 500))
        precondition(!repeated.canLoadMore)
        var limited = VideoCommentLookup(original: original)
        for page in 0..<10 { _ = limited.consume(VideoPage(items: [], nextOffset: Int64(1000 - page))) }
        precondition(!limited.canLoadMore)
        log("PASS: resolved discussion anchor across pages, absent comment count, forwarded root exclusion, text-only pages, reply size and pagination bounds")

        let window = VideoBufferWindow(offset: 3_000_000_001, fileSize: 4_000_000_000)
        precondition(window.length == 32 * 1_024 * 1_024)
        precondition(window.offset % (1_024 * 1_024) == 0)
        precondition(window.contains(offset: 3_000_000_001, length: 524_288))
        precondition(!window.contains(offset: window.offset - 1, length: 1))
        precondition(!window.contains(offset: window.offset + window.length, length: 1))
        let tail = VideoBufferWindow(offset: 3_999_999_999, fileSize: 4_000_000_000)
        precondition(tail.offset + tail.length == 4_000_000_000)
        precondition(tail.contains(offset: 3_999_999_999, length: 1))
        // Replay the overlapping reads around the seek to 531.44 seconds.
        let seek = VideoBufferWindow(offset: 782_893_056, fileSize: 1_886_165_737)
        precondition(seek.canReuse(offset: 783_286_272, length: 65_536, downloadOffset: 782_237_696, active: true))
        precondition(!seek.canReuse(offset: 783_286_272, length: 65_536, downloadOffset: 548_405_248, active: true))
        precondition(!seek.canReuse(offset: 783_286_272, length: 65_536, downloadOffset: seek.offset, active: false))
        precondition(!seek.canReuse(offset: 550_895_616, length: 65_536, downloadOffset: seek.offset, active: true))
        var wrongWindow = VideoDownloadProgress(now: 0)
        precondition(!wrongWindow.stalled(available: 0, prefix: 0, matching: false, attempt: 0, now: 0))
        precondition(wrongWindow.stalled(available: 0, prefix: 1024, matching: false, attempt: 0, now: 2))
        var frozen = VideoDownloadProgress(now: 0)
        precondition(!frozen.stalled(available: 0, prefix: 1024, matching: true, attempt: 0, now: 0))
        precondition(frozen.stalled(available: 0, prefix: 1024, matching: true, attempt: 0, now: 6))
        var slow = VideoDownloadProgress(now: 0)
        for step in 0...4 {
            precondition(!slow.stalled(available: 0, prefix: Int64(step * 1024), matching: true, attempt: 0, now: Double(step * 5)))
        }
        precondition(slow.stalled(available: 0, prefix: 4096, matching: true, attempt: 0, now: 35))
        var retry = VideoDownloadProgress(now: 0)
        precondition(!retry.stalled(available: 0, prefix: 0, matching: true, attempt: 1, now: 6))
        precondition(retry.stalled(available: 0, prefix: 0, matching: true, attempt: 1, now: 7))
        var slowRetry = VideoDownloadProgress(now: 0)
        precondition(!slowRetry.stalled(available: 0, prefix: 0, matching: true, attempt: 1, now: 0))
        precondition(!slowRetry.stalled(available: 0, prefix: 512, matching: true, attempt: 1, now: 7))
        var finalRetry = VideoDownloadProgress(now: 0)
        precondition(!finalRetry.stalled(available: 0, prefix: 0, matching: true, attempt: 2, now: 7))
        precondition(finalRetry.stalled(available: 0, prefix: 0, matching: true, attempt: 2, now: 15))
        // Pre-existing partial bytes at the requested offset must not count as new progress.
        var partialFrozen = VideoDownloadProgress(now: 0, available: 196_608)
        precondition(!partialFrozen.stalled(available: 196_608, prefix: 196_608, matching: true, attempt: 0, now: 5))
        precondition(partialFrozen.stalled(available: 196_608, prefix: 196_608, matching: true, attempt: 0, now: 6))
        precondition(!partialFrozen.madeProgress)
        var partialRetry = VideoDownloadProgress(now: 0, available: 196_608)
        precondition(!partialRetry.stalled(available: 196_608, prefix: 196_608, matching: true, attempt: 1, now: 6))
        precondition(partialRetry.stalled(available: 196_608, prefix: 196_608, matching: true, attempt: 1, now: 7))
        precondition(!partialRetry.madeProgress)
        var partialAdvancing = VideoDownloadProgress(now: 0, available: 196_608)
        precondition(!partialAdvancing.stalled(available: 196_608, prefix: 196_608, matching: true, attempt: 1, now: 1))
        precondition(!partialAdvancing.stalled(available: 204_800, prefix: 204_800, matching: true, attempt: 1, now: 7))
        precondition(partialAdvancing.madeProgress)
        log("PASS: seek window reuse, wrong offset, frozen window, partial baseline, slow prefix and retry grace")
        var stalled = VideoDownloadProgress(now: 100)
        precondition(!stalled.timedOut(available: 0, now: 114))
        precondition(stalled.timedOut(available: 0, now: 115))
        var advancing = VideoDownloadProgress(now: 100)
        precondition(!advancing.timedOut(available: 100, now: 114))
        precondition(!advancing.timedOut(available: 100, now: 128))
        precondition(advancing.timedOut(available: 100, now: 129))
        var deadline = VideoDownloadProgress(now: 100)
        for step in 1...5 { precondition(!deadline.timedOut(available: Int64(step), now: Double(100 + step * 10))) }
        precondition(deadline.timedOut(available: 6, now: 160))
        log("PASS: bounded 32 MB read-ahead, 4 GB offsets, tail clipping, stalled-download timeout and total deadline")

        // A ready two-byte header must not wait for a speculative 512 KB
        // audio-prefetch block elsewhere in the file.
        let headerProbe = VideoReadProbe()
        let header = StreamingAudioResource(fileSize: 16 * 1_024 * 1_024, mimeType: "video/mp4") { _, length in
            await headerProbe.recordRead()
            return Data(repeating: 42, count: Int(length))
        }
        for length in [2, 2, 65536, 65536] {
            let result = try await header.bytes(at: 0, length: length)
            precondition(result.count == length)
        }
        let reads = await headerProbe.reads
        precondition(reads == 2)
        // 64 KiB header rereads across 0..7 MiB (112 chunks) must all stay cached within the 8 MiB budget.
        let largeHeaderProbe = VideoReadProbe()
        let largeHeader = StreamingAudioResource(fileSize: 16 * 1_024 * 1_024, mimeType: "video/mp4") { _, length in
            await largeHeaderProbe.recordRead()
            return Data(repeating: 7, count: Int(length))
        }
        for _ in 0..<2 {
            for index in 0..<112 {
                let chunk = try await largeHeader.bytes(at: Int64(index) * 65_536, length: 65_536)
                precondition(chunk.count == 65_536)
            }
        }
        let largeHeaderReads = await largeHeaderProbe.reads
        precondition(largeHeaderReads == 112)
        log("PASS: repeated MP4 header reads reuse matching lengths across full 8 MiB budget")
        let exactRead = StreamingAudioResource(fileSize: 8 * 1_024 * 1_024, mimeType: "video/mp4") { offset, length in
            precondition(offset == 4_000_000 && length == 2)
            return Data([1, 2])
        }
        let exactBytes = try await exactRead.bytes(at: 4_000_000, length: 2)
        precondition(exactBytes == Data([1, 2]))
        let probe = VideoReadProbe()
        let cancellable = StreamingAudioResource(fileSize: 8 * 1_024 * 1_024, mimeType: "video/mp4") { offset, length in
            if offset == 0 {
                await probe.begin()
                do { try await Task.sleep(for: .seconds(30)) }
                catch { await probe.cancel(); throw error }
            }
            return Data(repeating: 0, count: Int(length))
        }
        let oldRead = Task { try await cancellable.bytes(at: 0, length: 64) }
        for _ in 0..<200 {
            if await probe.started { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let started = await probe.started
        precondition(started)
        oldRead.cancel()
        do { _ = try await oldRead.value; preconditionFailure("Cancelled read returned bytes") }
        catch is CancellationError { }
        let cancelled = await probe.cancelled
        precondition(cancelled, "Cancellation must reach the byte provider")
        let soughtBytes = try await cancellable.bytes(at: 4_000_000, length: 64)
        precondition(soughtBytes.count == 64)
        log("PASS: exact video ranges, cancelled read reaches provider, and seek after cancellation")

        let avc = try await makeMovie(.h264)
        let avcPatch = try await inspect(avc)
        precondition(avcPatch == nil)
        try await decode(avc)
        let movie = try await makeMovie(.hevc)
        let originalPatch = try await inspect(movie)
        precondition(originalPatch == nil)
        // Retag the system encoder's valid hvc1 entry, leaving its HEVC samples intact.
        let stsd = movie.range(of: Data("stsd".utf8))!
        let type = stsd.upperBound + 12
        precondition(movie[type..<(type + 4)].elementsEqual("hvc1".utf8))
        var tagged = movie
        tagged.replaceSubrange(type..<(type + 4), with: "hev1".utf8)
        try await probeHEVC(tagged)
        guard let patch = try await inspect(tagged) else { preconditionFailure("Valid HEVC configuration was rejected") }
        precondition(patch.typeOffset == type)
        precondition(patch.apply(to: tagged, at: 0) == movie)
        for index in type..<(type + 4) {
            precondition(patch.apply(to: tagged[index...index], at: Int64(index)).elementsEqual(movie[index...index]))
        }
        try await decode(tagged, patch: patch)
        var broken = tagged
        let config = broken.range(of: Data("hvcC".utf8))!.upperBound
        broken[config + 22] = 0
        let invalidPatch = try await inspect(broken)
        precondition(invalidPatch == nil)
        // A sparse extended-size mdat simulates a >4 GiB movie without allocating it.
        let moov = tagged.range(of: Data("moov".utf8))!.lowerBound - 4
        let movieTail = Data(tagged[moov...])
        let head = Data([0,0,0,8] + Array("ftyp".utf8) + [0,0,0,1] + Array("mdat".utf8) + [0,0,0,1,0,0,0,0])
        let base: Int64 = 8 + 4_294_967_296
        let large = try await HEVCCompatibility.inspect(size: base + Int64(movieTail.count)) { offset, count in
            let start = Int(offset >= base ? offset - base : offset)
            return (offset >= base ? movieTail : head).subdata(in: start..<(start + Int(count)))
        }
        precondition(large?.typeOffset == base + Int64(type - moov))
        let malformed = try await inspect(Data([0,0,0,1] + Array("moov".utf8) + Array(repeating: 255, count: 8)))
        precondition(malformed == nil)
        log("PASS: HEVC retry, byte-exact split reads, invalid configuration, 64-bit box offsets and streamed H.264/HEVC decoding")
    }

    static func probeHEVC(_ data: Data) async throws {
        let resource = StreamingAudioResource(fileSize: Int64(data.count), mimeType: "video/mp4") { offset, length in
            data.subdata(in: Int(offset)..<(Int(offset) + Int(length)))
        }
        defer { resource.cancelAll() }
        let asset = AVURLAsset(url: URL(string: "telisten-video://test/hev1.mp4")!)
        asset.resourceLoader.setDelegate(resource, queue: DispatchQueue(label: "video-hevc-probe"))
        let playable = try await asset.load(.isPlayable)
        log("Original hev1 playable=\(playable)")
        // Systems that already support this file never need the retry.
        if !playable {
            let tracks = try await asset.loadTracks(withMediaType: .video)
            precondition(tracks.count == 1)
            let formats = try await tracks[0].load(.formatDescriptions)
            precondition(formats.count == 1 && CMFormatDescriptionGetMediaSubType(formats[0]) == 0x68657631)
        }
    }

    static func inspect(_ data: Data) async throws -> HEVCCompatibility? {
        try await HEVCCompatibility.inspect(size: Int64(data.count)) { offset, count in
            data.subdata(in: Int(offset)..<(Int(offset) + Int(count)))
        }
    }

    static func makeMovie(_ codec: AVVideoCodecType) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("telisten-video-\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        log("Generating MP4 fixture")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180
        ])
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<3 {
            log("Writing frame \(frame)")
            let deadline = Date().addingTimeInterval(20)
            while !input.isReadyForMoreMediaData {
                precondition(Date() < deadline && writer.status == .writing, "Video encoder did not become ready")
                try await Task.sleep(for: .milliseconds(10))
            }
            var pixel: CVPixelBuffer?
            precondition(CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32ARGB, nil, &pixel) == kCVReturnSuccess)
            let buffer = pixel!
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 127, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            precondition(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 3)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(seconds: 1, preferredTimescale: 600))
        log("Finishing MP4")
        await writer.finishWriting()
        precondition(writer.status == .completed, "Could not generate MP4 fixture")
        return try Data(contentsOf: url)
    }

    static func decode(_ data: Data, patch: HEVCCompatibility? = nil) async throws {
        let resource = StreamingAudioResource(fileSize: Int64(data.count), mimeType: "video/mp4") { offset, length in
            precondition(offset >= 0 && length > 0)
            let bytes = data.subdata(in: Int(offset)..<min(data.count, Int(offset) + Int(length)))
            return patch?.apply(to: bytes, at: offset) ?? bytes
        }
        defer { resource.cancelAll() }
        let path = patch == nil ? "clip.mp4" : "hev1.hvc1.mp4"
        let asset = AVURLAsset(url: URL(string: "telisten-video://test/\(path)")!)
        asset.resourceLoader.setDelegate(resource, queue: DispatchQueue(label: "video-test-loader"))
        log("Loading streamed MP4 metadata")
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration)
        precondition(playable && abs(duration.seconds - 1) < 0.1)
        log("Decoding streamed MP4 frame")
        let generator = AVAssetImageGenerator(asset: asset)
        let image = try await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
        precondition(image.image.width == 320 && image.image.height == 180)
    }
}
