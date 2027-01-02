@preconcurrency import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ArtworkImageNormalizer {
    static let defaultMaxPixelSize = 600
    private static let passthroughByteLimit = 140 * 1_024

    /// Downscales oversized album art and re-encodes as JPEG so disk and RAM caches
    /// never hold multi-megabyte 3000×3000 FLAC/MP3 embedded covers.
    static func normalize(
        _ data: Data,
        maxPixelSize: Int = defaultMaxPixelSize,
        compressionQuality: CGFloat = 0.84
    ) -> Data {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return data
        }
        if data.count <= passthroughByteLimit,
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           max(width, height) <= maxPixelSize {
            return data
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              cgImage.width > 0, cgImage.height > 0 else {
            return data
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return data
        }
        let encodeOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality
        ]
        CGImageDestinationAddImage(destination, cgImage, encodeOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination), output.length > 0 else {
            return data
        }
        let encoded = output as Data
        // Keep the smaller representation when the source is already compact.
        if data.count <= passthroughByteLimit, encoded.count >= data.count {
            return data
        }
        return encoded
    }
}

enum EmbeddedArtworkReader {
    private static let maxArtworkBytes = 16 * 1_024 * 1_024

    static func artwork(from url: URL) async -> Data? {
        if let flac = try? flacArtwork(from: url), !flac.isEmpty {
            return flac
        }
        let asset = AVURLAsset(url: url)
        guard let metadata = try? await asset.load(.commonMetadata) else { return nil }
        for item in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork) {
            if let data = try? await item.load(.dataValue), !data.isEmpty, data.count <= maxArtworkBytes {
                return data
            }
        }
        return nil
    }

    static func flacArtwork(from url: URL) throws -> Data? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.read(upToCount: 4) == Data("fLaC".utf8) else { return nil }
        var fallback: Data?
        while !Task.isCancelled, let header = try file.read(upToCount: 4), header.count == 4 {
            let isLast = (header[0] & 0x80) != 0
            let blockType = header[0] & 0x7f
            let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
            if blockType == 6, length > 32, length <= maxArtworkBytes + 4096 {
                guard let block = try file.read(upToCount: length), block.count == length else { return fallback }
                if let parsed = parseFlacPictureBlock(block) {
                    if parsed.pictureType == 3 { return parsed.data }
                    if fallback == nil { fallback = parsed.data }
                }
            } else {
                try file.seek(toOffset: file.offset() + UInt64(length))
            }
            if isLast { break }
        }
        return fallback
    }

    private static func parseFlacPictureBlock(_ block: Data) -> (pictureType: UInt32, data: Data)? {
        var bytes = block[...]
        func readUInt32BE() -> UInt32? {
            guard bytes.count >= 4 else { return nil }
            let slice = bytes.prefix(4)
            bytes = bytes.dropFirst(4)
            return slice.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }
        guard let pictureType = readUInt32BE(),
              let mimeLength = readUInt32BE(),
              bytes.count >= Int(mimeLength) else { return nil }
        let mimeData = bytes.prefix(Int(mimeLength))
        bytes = bytes.dropFirst(Int(mimeLength))
        // RFC/FLAC uses "-->" for an external URI instead of embedded image bytes.
        if String(data: mimeData, encoding: .ascii) == "-->" { return nil }
        guard let descLength = readUInt32BE(),
              bytes.count >= Int(descLength) + 20 else { return nil }
        bytes = bytes.dropFirst(Int(descLength) + 16)
        guard let dataLength = readUInt32BE(),
              dataLength > 0, Int(dataLength) <= maxArtworkBytes,
              bytes.count >= Int(dataLength) else { return nil }
        return (pictureType, Data(bytes.prefix(Int(dataLength))))
    }
}

actor ArtworkStore {
    private let root: URL
    private let oversizedMigrationBytes = 180 * 1_024

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        root = caches.appending(path: "Telisten/Artwork", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func data(for track: Track) -> Data? {
        let fileURL = url(for: track)
        guard let raw = try? Data(contentsOf: fileURL), !raw.isEmpty else { return nil }
        guard raw.count > oversizedMigrationBytes else { return raw }
        let normalized = ArtworkImageNormalizer.normalize(raw)
        if normalized.count < raw.count {
            try? normalized.write(to: fileURL, options: .atomic)
        }
        return normalized
    }

    @discardableResult
    func save(_ data: Data, for track: Track) -> Data {
        let normalized = ArtworkImageNormalizer.normalize(data)
        try? normalized.write(to: url(for: track), options: .atomic)
        return normalized
    }

    private func url(for track: Track) -> URL {
        root.appending(path: track.id.replacingOccurrences(of: ":", with: "-") + ".image")
    }
}
