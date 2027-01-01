import Foundation

/// TDLib callbacks may outlive the view. Resume the caller once, even when
/// timeout, cancellation and a late server response arrive concurrently.
final class VideoListRequest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var continuation: CheckedContinuation<Value, Error>?
    private var timer: Task<Void, Never>?

    static func run(
        timeout: Duration = .seconds(30),
        start: @Sendable (@escaping @Sendable (Result<Value, Error>) -> Void) throws -> Void
    ) async throws -> Value {
        let request = VideoListRequest()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.begin(continuation, timeout: timeout)
                guard !Task.isCancelled else {
                    request.finish(.failure(CancellationError()))
                    return
                }
                do { try start { request.finish($0) } }
                catch { request.finish(.failure(error)) }
            }
        } onCancel: {
            request.finish(.failure(CancellationError()))
        }
    }

    private func begin(_ continuation: CheckedContinuation<Value, Error>, timeout: Duration) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        timer = Task { [weak self] in
            do { try await Task.sleep(for: timeout) }
            catch { return }
            self?.finish(.failure(URLError(.timedOut)))
        }
        lock.unlock()
    }

    private func finish(_ result: Result<Value, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        let timer = self.timer
        self.continuation = nil
        self.timer = nil
        lock.unlock()
        timer?.cancel()
        continuation?.resume(with: result)
    }
}

// Each caller owns a subscription. Leaving a channel cancels the underlying
// work only when no other view or player still needs the result.
actor VideoSharedRequests<Value: Sendable> {
    private struct Entry {
        let task: Task<Value, Error>
        var subscribers: Set<UUID>
    }
    private var entries: [String: Entry] = [:]

    func run(_ key: String, operation: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let id = UUID()
        let task: Task<Value, Error>
        if let entry = entries[key] {
            task = entry.task
            entries[key]?.subscribers.insert(id)
        } else {
            task = Task { try await operation() }
            entries[key] = Entry(task: task, subscribers: [id])
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            Task { await self.unsubscribe(key, id) }
        }
        // A second probe must start fresh even if another subscriber has
        // not resumed yet. A cancelled, replaced entry has different IDs.
        if entries[key]?.subscribers.contains(id) == true { entries[key] = nil }
        try Task.checkCancellation()
        return try result.get()
    }

    private func unsubscribe(_ key: String, _ id: UUID) {
        guard entries[key]?.subscribers.remove(id) != nil, entries[key]?.subscribers.isEmpty == true else { return }
        entries.removeValue(forKey: key)?.task.cancel()
    }
}

enum VideoListSource: String, Sendable, CaseIterable {
    case video, document
}

struct VideoChannelCursor: Sendable {
    // Zero starts a search. Removing a source means its history is exhausted.
    var offsets: [VideoListSource: Int64] = [.video: 0, .document: 0]
    var failed: Set<VideoListSource> = []

    var pending: [VideoListSource] {
        VideoListSource.allCases.filter { offsets[$0] != nil && (failed.isEmpty || failed.contains($0)) }
    }

    var available: [VideoListSource] {
        VideoListSource.allCases.filter { offsets[$0] != nil && !failed.contains($0) }
    }

    mutating func accept(_ page: VideoPage, from source: VideoListSource) {
        offsets[source] = page.nextOffset
        failed.remove(source)
    }

    static func combine(_ items: [VideoItem], _ additions: [VideoItem]) -> [VideoItem] {
        var seen = Set<String>()
        return (additions + items).filter {
            ($0.duration <= 0 || $0.duration >= 300) && seen.insert($0.id).inserted
        }.sorted { $0.messageID > $1.messageID }
    }
}

struct VideoFolder: Identifiable, Hashable, Sendable {
    var id: Int
    var title: String
}

struct CachedVideoBuffer: Identifiable, Sendable {
    var id: String
    var title: String
    var byteCount: Int64
    var isPartial: Bool?
}

struct VideoBufferInventory: Sendable {
    var items: [CachedVideoBuffer]
    var nativeVideoBytes: Int64
    var documentBytes: Int64
    var unlistedBytes: Int64
}

struct VideoItem: Identifiable, Hashable, Sendable, Codable {
    var id: String { "\(chatID):\(messageID)" }
    var chatID: Int64
    var messageID: Int64
    var fileID: Int
    var fileName: String
    var mimeType: String
    var caption: String
    var duration: TimeInterval
    var size: Int64
    var width: Int
    var height: Int
    var thumbnail: Data?
    var hasComments: Bool
    // Older or locally constructed items may not have a message timestamp.
    var date: Date? = nil
    var remoteFileID: String = ""
    var isVideoDocument = false
    var playbackClientID: Int32? = nil

    var title: String {
        let line = caption.split(separator: "\n").first.map(String.init) ?? ""
        return line.isEmpty ? fileName : line
    }

    var streamingMimeType: String {
        let mime = mimeType.lowercased().split(separator: ";").first.map(String.init) ?? ""
        if mime.hasPrefix("video/") { return mime }
        // Telegram documents can carry application/octet-stream even for MP4.
        switch (fileName as NSString).pathExtension.lowercased() {
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        default: return "video/mp4"
        }
    }

    var is1080p: Bool {
        // Real dimensions take priority: 4K posts often mention a 1080P copy.
        if width > 0, height > 0 {
            let short = min(width, height)
            let long = max(width, height)
            // Widescreen releases can crop the black bars to 1920 x 804.
            return long <= 1920 && ((1_000...1_100).contains(short)
                || (long == 1920 && (720...1080).contains(short)))
        }
        return has1080pLabel
    }

    private var has1080pLabel: Bool {
        let text = "\(fileName) \(caption)"
        if text.range(of: #"(?i)(?<![a-z0-9])(?:4k|2160p)(?![a-z0-9])"#, options: .regularExpression) != nil { return false }
        // A reference to a copy in the comments does not label this file.
        if text.range(of: #"(?i)(?:[评評][论論]|comments?)"#, options: .regularExpression) != nil { return false }
        return text.range(
            of: #"(?i)(?<!\d)1080\s*[pi]?(?!\d)"#, options: .regularExpression
        ) != nil
    }

    var episode: String? {
        let text = "\(caption) \(fileName)"
        let patterns = [#"第\s*(\d+)\s*[集话話]"#, #"(?i)\b(?:ep(?:isode)?[ ._-]*|s\d+e)(\d+)\b"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                  let range = Range(match.range(at: 1), in: text) else { continue }
            return Int(text[range]).map(String.init)
        }
        return nil
    }

    static func preferred1080p(in replies: [VideoItem], for original: VideoItem) -> VideoItem? {
        replies.filter { candidate in
            guard candidate.id != original.id, candidate.fileID != original.fileID else { return false }
            // Some comment copies retain 4K metadata despite an explicit 1080P
            // label. Accept only a smaller file with matching episode and runtime;
            // this does not change the original post's resolution classification.
            let labeledCopy = candidate.has1080pLabel
                && max(candidate.width, candidate.height) > 1920
                && max(original.width, original.height) > 1920
                && original.episode != nil && original.episode == candidate.episode
                && original.duration > 0 && candidate.duration > 0
                && original.size > 0 && candidate.size > 0 && candidate.size < original.size
            guard candidate.is1080p || labeledCopy else { return false }
            if let lhs = original.episode, let rhs = candidate.episode, lhs != rhs { return false }
            if original.duration > 0, candidate.duration > 0 {
                return abs(original.duration - candidate.duration) <= max(10, original.duration * 0.02)
            }
            // Documents may have no duration; require an explicit matching episode.
            return original.episode != nil && original.episode == candidate.episode
        }.sorted {
            // Prefer dimensions that confirm 1080P over conflicting labels.
            if $0.is1080p != $1.is1080p { return $0.is1080p }
            let lhsKnown = $0.width > 0 && $0.height > 0
            let rhsKnown = $1.width > 0 && $1.height > 0
            if lhsKnown != rhsKnown { return lhsKnown }
            if $0.size != $1.size { return $0.size < $1.size }
            return $0.messageID > $1.messageID
        }.first
    }
}

struct VideoPlaylist {
    let items: [VideoItem]

    init(_ videos: [VideoItem]) {
        // Channel searches return newest first. Next should advance to a newer post.
        items = videos.sorted { $0.messageID < $1.messageID }
    }

    func neighbor(of video: VideoItem, by step: Int) -> VideoItem? {
        guard let index = items.firstIndex(where: { $0.id == video.id }),
              items.indices.contains(index + step) else { return nil }
        return items[index + step]
    }
}

struct VideoPage: Sendable {
    var items: [VideoItem]
    var nextOffset: Int64?
}

enum VideoPageMerge {
    static func merge(_ pages: [VideoPage], retryOffset: Int64? = nil) -> VideoPage {
        let next = retryOffset ?? pages.compactMap(\.nextOffset).max()
        // A partial page must retry the same cursor to avoid skipping documents
        // that were not returned. Its already-loaded videos remain visible.
        let boundary = retryOffset == nil ? (next ?? Int64.min) : Int64.min
        var seen: Set<String> = []
        return VideoPage(
            items: pages.flatMap(\.items)
                .filter { $0.messageID >= boundary && seen.insert($0.id).inserted }
                .sorted { $0.messageID > $1.messageID },
            nextOffset: next
        )
    }
}

/// Keep the original for matching, but page using the resolved discussion's
/// chat and root message so all cursor IDs belong to the same chat.
struct VideoCommentLookup {
    let original: VideoItem
    private(set) var offset: Int64 = 0
    private(set) var canLoadMore = true
    private var pageCount = 0
    private var replies: [VideoItem] = []
    private var threadChatID: Int64?
    private var threadMessageID: Int64?

    init(original: VideoItem) { self.original = original }

    var chatID: Int64 { threadChatID ?? original.chatID }
    var messageID: Int64 { threadMessageID ?? original.messageID }

    mutating func resolveThread(chatID: Int64, messageID: Int64) {
        threadChatID = chatID
        threadMessageID = messageID
        offset = 0
        canLoadMore = true
        pageCount = 0
        replies = []
    }

    mutating func consume(_ page: VideoPage) -> VideoItem? {
        replies.append(contentsOf: page.items.filter { $0.fileID != original.fileID })
        pageCount += 1
        // Empty video results can still contain text comments. The cursor must
        // come from all raw messages, otherwise older video replies are missed.
        if let next = page.nextOffset, next > 0, (offset == 0 || next < offset), pageCount < 10 {
            offset = next
        } else { canLoadMore = false }
        return VideoItem.preferred1080p(in: replies, for: original)
    }
}

struct VideoPlaybackChoice: Sendable {
    var original: VideoItem
    var selected: VideoItem
    var commentsUnavailable: Bool = false
}

/// A finite forward window lets TDLib keep downloading between AVPlayer reads
/// without turning a short viewing session into a whole-file download.
struct VideoBufferWindow {
    static let capacity: Int64 = 32 * 1_024 * 1_024
    let offset: Int64
    let length: Int64

    init(offset: Int64, fileSize: Int64) {
        self.offset = max(0, offset - offset % (1_024 * 1_024))
        length = min(Self.capacity, max(0, fileSize - self.offset))
    }

    // A cancelled AVPlayer request can leave a different TDLib transfer active.
    func canReuse(offset: Int64, length: Int64, downloadOffset: Int64, active: Bool) -> Bool {
        active && downloadOffset == self.offset && contains(offset: offset, length: length)
    }

    func contains(offset: Int64, length: Int64) -> Bool {
        offset >= self.offset && length >= 0 && offset <= self.offset + self.length
            && length <= self.offset + self.length - offset
    }
}

enum VideoGestureTarget {
    static func doubleTapOffset(fraction: Double) -> Double {
        if fraction < 1.0 / 3 { return -10 }
        if fraction > 2.0 / 3 { return 10 }
        return 0
    }

    static func scrub(start: Double, fraction: Double, duration: Double) -> Double? {
        guard start.isFinite, fraction.isFinite, duration.isFinite, duration > 0 else { return nil }
        // Limit one full-width swipe to three minutes even for long films.
        return min(duration, max(0, start + fraction * min(duration, 180)))
    }
}

// AVPlayer can report the previous time until a seek finishes. Accumulate
// taps against the requested position and ignore superseded completions.
struct VideoSeekState {
    private(set) var target: Double?
    private var requestID: UUID?

    mutating func begin(_ seconds: Double) -> UUID {
        let id = UUID()
        target = seconds
        requestID = id
        return id
    }

    mutating func finish(_ id: UUID) -> Bool {
        guard requestID == id else { return false }
        target = nil
        requestID = nil
        return true
    }
}

enum VideoStallRecovery {
    static func canResume(empty: Bool, likelyToKeepUp: Bool, buffered: Double, remaining: Double, rate: Float) -> Bool {
        // Only count contiguous data at the playhead. A short final segment
        // must be able to resume even when it cannot fill two seconds.
        guard !empty, rate > 0, !remaining.isFinite || remaining > 0 else { return false }
        return likelyToKeepUp || buffered >= 2 * Double(rate)
            || (remaining.isFinite && buffered > 0 && buffered + 0.05 >= remaining)
    }
}

struct VideoDownloadProgress {
    private let started: TimeInterval
    private var lastProgress: TimeInterval
    private var available: Int64

    init(now: TimeInterval, available: Int64 = 0) {
        started = now
        lastProgress = now
        self.available = max(0, available)
    }

    private var prefix: Int64?
    private(set) var advanced = false
    private var mismatchSince: TimeInterval?

    var madeProgress: Bool { advanced }

    mutating func stalled(available: Int64, prefix: Int64, matching: Bool, attempt: Int, now: TimeInterval) -> Bool {
        if matching {
            mismatchSince = nil
            // An aligned window can still be filling the gap before the requested byte.
            if let previous = self.prefix, prefix > previous {
                lastProgress = now
                advanced = true
            }
            self.prefix = prefix
        } else {
            if mismatchSince == nil { mismatchSince = now }
            if now - (mismatchSince ?? now) >= 2 { return true }
        }
        if available > self.available { advanced = true }
        // Bound the second completely idle window too. Any progress or a
        // final attempt after transport recovery keeps the full grace period.
        let idleLimit: TimeInterval = attempt == 0 ? 6 : 7
        return timedOut(available: available, now: now) || (attempt < 2 && matching && !advanced && now - started >= idleLimit)
    }

    mutating func timedOut(available: Int64, now: TimeInterval) -> Bool {
        if available > self.available {
            self.available = available
            lastProgress = now
        }
        // A stalled transfer must release the per-file gate so later seeks and
        // retries cannot remain queued behind an unfinished synchronous call.
        return now - lastProgress >= 15 || now - started >= 60
    }
}
