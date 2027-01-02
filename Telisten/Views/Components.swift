import CoreImage
import ImageIO
import SwiftUI
#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

extension View {
    func allowsApplicationTermination() -> some View {
        #if os(macOS)
        background(ApplicationTerminationWindowConfiguration())
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct ApplicationTerminationWindowConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowView() }

    func updateNSView(_ view: NSView, context: Context) {
        view.window?.preventsApplicationTerminationWhenModal = false
    }

    private final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Sheets must allow Dock Quit and Command-Q, including on macOS 13.
            // Configure each sheet's own window so nested sheets also allow quitting.
            window?.preventsApplicationTerminationWhenModal = false
        }
    }
}
#endif

extension Color {
    static let telistenAccent = Color(red: 0.96, green: 0.30, blue: 0.24)
    static let telistenBackground = Color.primary.opacity(0.035)
}

struct ArtworkTile: View {
    let symbol: String
    let size: CGFloat
    var cornerRadius: CGFloat? = nil

    var body: some View {
        let radius = cornerRadius ?? size * 0.22
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [.telistenAccent, Color(red: 0.54, green: 0.16, blue: 0.55)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.38, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct TrackArtwork: View {
    @ObservedObject var model: AppModel
    let track: Track
    let size: CGFloat
    var fallbackSymbol = "music.note"
    var cornerRadius: CGFloat? = nil

    var body: some View {
        let radius = cornerRadius ?? size * 0.22
        Group {
            if let image = platformImage {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                ArtworkTile(symbol: fallbackSymbol, size: size, cornerRadius: radius)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
        .task(id: track.id) {
            await model.loadArtwork(for: track)
        }
    }

    private var platformImage: Image? {
        guard let data = model.artworkData[track.id] else { return nil }
        return DecodedImageCache.shared.artworkImage(
            id: track.id,
            data: data,
            maxPixelSize: Self.pixelBucket(for: size)
        )
    }

    private static func pixelBucket(for pointSize: CGFloat) -> Int {
        if pointSize <= 64 { return 128 }
        if pointSize <= 128 { return 256 }
        return 640
    }
}

struct ChatAvatar: View {
    @ObservedObject var model: AppModel
    let chat: MusicChat
    let size: CGFloat
    var fallbackSymbol: String? = nil

    var body: some View {
        Group {
            if let image = platformImage {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(Color.secondary.opacity(0.12))
                    .overlay {
                        Image(systemName: fallbackSymbol ?? chat.symbolName)
                            .font(.system(size: size * 0.4, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle()
                .stroke(.white.opacity(0.12), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
        .task(id: "\(chat.id):\(chat.avatarPhotoID ?? 0)") {
            await model.loadAvatar(for: chat)
        }
    }

    private var platformImage: Image? {
        guard let data = model.chatAvatarData[chat.id] else { return nil }
        return DecodedImageCache.shared.avatarImage(id: "chat:\(chat.id)", data: data, pointSize: size)
    }
}

struct AccountAvatar: View {
    @ObservedObject var model: AppModel
    let account: TelegramAccount
    let size: CGFloat

    var body: some View {
        ZStack {
            if let image = platformImage {
                image
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                Circle()
                    .fill(Color.telistenAccent.opacity(0.12))
                    .overlay {
                        Text(account.initial)
                            .font(.system(size: size * 0.42, weight: .bold))
                            .foregroundStyle(Color.telistenAccent)
                    }
            }
        }
        .frame(width: size, height: size)
        .fixedSize()
        .clipShape(Circle())
        .overlay {
            Circle()
                .stroke(.white.opacity(0.14), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
        .task(id: "\(account.id):\(account.avatarPhotoID ?? 0)") {
            await model.loadAvatar(for: account)
        }
    }

    private var platformImage: Image? {
        guard let data = model.accountAvatarData[account.id] else { return nil }
        return DecodedImageCache.shared.avatarImage(id: "account:\(account.id)", data: data, pointSize: size)
    }
}

@MainActor
private final class DecodedImageCache {
    static let shared = DecodedImageCache()

    #if os(iOS) || os(visionOS)
    private typealias PlatformImage = UIImage
    #elseif os(macOS)
    private typealias PlatformImage = NSImage
    #endif

    #if os(iOS) || os(visionOS) || os(macOS)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let cache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 180
        #if os(iOS)
        cache.totalCostLimit = 16 * 1_024 * 1_024
        #else
        cache.totalCostLimit = 24 * 1_024 * 1_024
        #endif
        return cache
    }()
    #endif

    func artworkImage(id: String, data: Data, maxPixelSize: Int) -> Image? {
        #if os(iOS) || os(visionOS) || os(macOS)
        let key = cacheKey(prefix: "art", id: id, sizeBucket: maxPixelSize, data: data)
        if let cached = cache.object(forKey: key) {
            return swiftUIImage(cached)
        }
        guard let (image, cost) = decodeArtwork(from: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        cache.setObject(image, forKey: key, cost: cost)
        return swiftUIImage(image)
        #else
        return nil
        #endif
    }

    /// Pre-blurs a tiny 96px thumbnail once so ArtworkBackdrop draws a static
    /// texture without running a continuous full-window GPU Gaussian blur pass.
    func backdropImage(id: String, data: Data) -> Image? {
        #if os(iOS) || os(visionOS) || os(macOS)
        let key = cacheKey(prefix: "bg", id: id, sizeBucket: 96, data: data)
        if let cached = cache.object(forKey: key) {
            return swiftUIImage(cached)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 96
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cgThumb.width > 0, cgThumb.height > 0 else { return nil }
        let input = CIImage(cgImage: cgThumb)
        let blurred = input
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 12.0])
            .cropped(to: input.extent)
        let finalCG = ciContext.createCGImage(blurred, from: input.extent) ?? cgThumb
        let cost = finalCG.bytesPerRow * finalCG.height
        #if os(iOS) || os(visionOS)
        let image = UIImage(cgImage: finalCG)
        #else
        let image = NSImage(cgImage: finalCG, size: NSSize(width: finalCG.width, height: finalCG.height))
        #endif
        cache.setObject(image, forKey: key, cost: cost)
        return swiftUIImage(image)
        #else
        return nil
        #endif
    }

    func avatarImage(id: String, data: Data, pointSize: CGFloat) -> Image? {
        #if os(iOS) || os(visionOS) || os(macOS)
        let bucket = max(16, Int(pointSize.rounded()))
        let key = cacheKey(prefix: "ava", id: id, sizeBucket: bucket, data: data)
        if let cached = cache.object(forKey: key) {
            return swiftUIImage(cached)
        }
        #if os(macOS)
        guard let (image, cost) = circularMacAvatarImage(from: data, size: pointSize) else {
            return nil
        }
        #else
        let maxPixels = max(64, Int((pointSize * 3).rounded()))
        guard let (image, cost) = decodeArtwork(from: data, maxPixelSize: maxPixels) else {
            return nil
        }
        #endif
        cache.setObject(image, forKey: key, cost: cost)
        return swiftUIImage(image)
        #else
        return nil
        #endif
    }

    private func cacheKey(prefix: String, id: String, sizeBucket: Int, data: Data) -> NSString {
        var fingerprint: UInt64 = 1_469_598_103_934_665_603
        let head = data.prefix(16)
        let tail = data.suffix(16)
        for byte in head {
            fingerprint = (fingerprint ^ UInt64(byte)) &* 1_099_511_628_211
        }
        for byte in tail {
            fingerprint = (fingerprint ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return "\(prefix)|\(id)|\(sizeBucket)|\(data.count)|\(fingerprint)" as NSString
    }

    #if os(iOS) || os(visionOS) || os(macOS)
    private func swiftUIImage(_ image: PlatformImage) -> Image {
        #if os(iOS) || os(visionOS)
        Image(uiImage: image)
        #else
        Image(nsImage: image)
        #endif
    }

    private func decodeArtwork(from data: Data, maxPixelSize: Int) -> (PlatformImage, Int)? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
               cgImage.width > 0, cgImage.height > 0 {
                let cost = cgImage.bytesPerRow * cgImage.height
                #if os(iOS) || os(visionOS)
                return (UIImage(cgImage: cgImage), cost)
                #else
                let size = NSSize(width: cgImage.width, height: cgImage.height)
                return (NSImage(cgImage: cgImage, size: size), cost)
                #endif
            }
        }
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else { return nil }
        return (image, max(data.count, 1))
        #else
        guard let image = NSImage(data: data) else { return nil }
        return (image, max(data.count, 1))
        #endif
    }
    #endif
}

#if os(macOS)
/// Pre-scales and circularly clips avatars to the requested point size so AppKit
/// `NSToolbar` / `NSMenu` items never render a raw 640×640 `NSImage` at full size.
private func circularMacAvatarImage(from data: Data, size: CGFloat) -> (NSImage, Int)? {
    guard size > 0,
          let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let pixelSide = max(1, Int((size * 2).rounded()))
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(pixelSide * 2, 64)
    ]
    guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
          cgImage.width > 0, cgImage.height > 0 else { return nil }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: pixelSide,
        height: pixelSide,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    let canvas = CGRect(x: 0, y: 0, width: pixelSide, height: pixelSide)
    context.interpolationQuality = .high
    context.addEllipse(in: canvas)
    context.clip()
    let srcW = CGFloat(cgImage.width)
    let srcH = CGFloat(cgImage.height)
    let scale = max(canvas.width / srcW, canvas.height / srcH)
    let drawW = srcW * scale
    let drawH = srcH * scale
    let drawRect = CGRect(
        x: (canvas.width - drawW) * 0.5,
        y: (canvas.height - drawH) * 0.5,
        width: drawW,
        height: drawH
    )
    context.draw(cgImage, in: drawRect)
    guard let clipped = context.makeImage() else { return nil }
    let image = NSImage(cgImage: clipped, size: NSSize(width: size, height: size))
    image.isTemplate = false
    return (image, clipped.bytesPerRow * clipped.height)
}
#endif

private struct CardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(22)
            .background(.background, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .stroke(Color.secondary.opacity(0.35), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.05), radius: 14, y: 6)
    }
}

extension View {
    func telistenCard() -> some View { modifier(CardModifier()) }
}

struct AudioFormatPill: View {
    let track: Track

    var body: some View {
        if let label = track.audioFormatBadge {
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .tracking(0.3)
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .foregroundStyle(track.isLosslessFormat ? Color.telistenAccent : .secondary)
                .background(
                    (track.isLosslessFormat ? Color.telistenAccent : Color.secondary).opacity(0.13),
                    in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                )
        }
    }
}

struct ArtworkBackdrop: View {
    @ObservedObject var model: AppModel
    let track: Track?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            baseFill
            if let image = platformImage {
                GeometryReader { geometry in
                    ZStack {
                        image
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .saturation(colorScheme == .dark ? 1.65 : 1.45)
                            .scaleEffect(1.08)
                            .opacity(colorScheme == .dark ? 0.58 : 0.34)
                            .clipped()

                        // Soft radial bloom behind the hero artwork for depth.
                        RadialGradient(
                            colors: [
                                (colorScheme == .dark ? Color.white : Color.white).opacity(colorScheme == .dark ? 0.08 : 0.25),
                                .clear
                            ],
                            center: UnitPoint(x: 0.5, y: 0.32),
                            startRadius: 20,
                            endRadius: max(geometry.size.width, geometry.size.height) * 0.65
                        )
                    }
                }
                .overlay {
                    if colorScheme == .dark {
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.24), location: 0.0),
                                .init(color: .black.opacity(0.46), location: 0.48),
                                .init(color: .black.opacity(0.76), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    } else {
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(0.36), location: 0.0),
                                .init(color: .white.opacity(0.62), location: 0.52),
                                .init(color: .white.opacity(0.84), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                }
                .transition(.opacity)
            } else {
                // Subtle warm-tinted ambient gradient even before artwork loads.
                LinearGradient(
                    colors: [
                        Color.telistenAccent.opacity(colorScheme == .dark ? 0.20 : 0.11),
                        Color(red: 0.46, green: 0.16, blue: 0.56).opacity(colorScheme == .dark ? 0.16 : 0.08),
                        .clear
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        .animation(.easeInOut(duration: 0.45), value: track?.id)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var baseFill: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #elseif os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.telistenBackground
        #endif
    }

    private var platformImage: Image? {
        guard let track, let data = model.artworkData[track.id] else { return nil }
        return DecodedImageCache.shared.backdropImage(id: track.id, data: data)
    }
}
