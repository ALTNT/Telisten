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

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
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

    var body: some View {
        Group {
            if let image = platformImage {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                ArtworkTile(symbol: fallbackSymbol, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
        .task(id: track.id) {
            await model.loadArtwork(for: track)
        }
    }

    private var platformImage: Image? {
        guard let data = model.artworkData[track.id] else { return nil }
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #elseif os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #else
        return nil
        #endif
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
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #elseif os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #else
        return nil
        #endif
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
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #elseif os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #else
        return nil
        #endif
    }
}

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
            Color.telistenBackground
            if let image = platformImage {
                GeometryReader { geometry in
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .blur(radius: 64, opaque: true)
                        .saturation(1.35)
                        .scaleEffect(1.18)
                        .opacity(colorScheme == .dark ? 0.34 : 0.20)
                        .clipped()
                }
                .overlay {
                    let tint = colorScheme == .dark ? Color.black : Color.white
                    LinearGradient(
                        colors: [tint.opacity(0.28), tint.opacity(0.78)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.45), value: track?.id)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var platformImage: Image? {
        guard let track, let data = model.artworkData[track.id] else { return nil }
        #if os(iOS) || os(visionOS)
        guard let image = UIImage(data: data) else { return nil }
        return Image(uiImage: image)
        #elseif os(macOS)
        guard let image = NSImage(data: data) else { return nil }
        return Image(nsImage: image)
        #else
        return nil
        #endif
    }
}
