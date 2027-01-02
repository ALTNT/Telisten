import SwiftUI

struct PlayerBar: View {
    @ObservedObject var model: AppModel
    #if os(macOS)
    @Binding var showsLyrics: Bool
    #endif
    var bottomSafeArea: CGFloat = 0
    var usesWideLayout = false

    var body: some View {
        VStack(spacing: 0) {
            if !usesWideLayout {
                PlayerBarCompactSeek(player: model.player)
            } else {
                Divider()
            }
            Group {
                if usesWideLayout {
                    wideBarContent
                } else {
                    compactBarContent
                }
            }
            #if os(visionOS)
            .buttonStyle(.borderless)
            .controlSize(.large)
            #else
            .buttonStyle(.plain)
            #endif
            .padding(.horizontal, usesWideLayout ? 16 : 12)
            .padding(.vertical, usesWideLayout ? 9 : 7)
        }
        .overlay(alignment: .bottom) {
            if bottomSafeArea > 0, !usesWideLayout {
                PlayerBarSafeAreaLyrics(model: model, player: model.player, bottomSafeArea: bottomSafeArea)
            }
        }
        // A single surface covers both controls and safe-area lyrics. Separate
        // materials sample different backgrounds and create a seam in dark mode.
        .background {
            Rectangle()
                .fill(.regularMaterial)
                .padding(.bottom, -bottomSafeArea)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private var wideBarContent: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                if let track = model.player.track {
                    Button {
                        model.showNowPlaying = true
                    } label: {
                        HStack(spacing: 10) {
                            TrackArtwork(model: model, track: track, size: 44)
                                .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.displayTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    AudioFormatPill(track: track)
                                    Text(track.displayArtist)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Show Now Playing: \(track.displayTitle) by \(track.displayArtist)")
                    Button {
                        model.toggleFavorite(track)
                    } label: {
                        Image(systemName: model.isFavorite(track) ? "heart.fill" : "heart")
                            .font(.callout)
                            .foregroundStyle(model.isFavorite(track) ? Color.telistenAccent : .secondary)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(localizedUI(model.isFavorite(track) ? "Unfavorite" : "Favorite"))
                }
            }
            .frame(minWidth: 180, maxWidth: 260, alignment: .leading)

            VStack(spacing: 5) {
                HStack(spacing: 18) {
                    Button(model.playbackMode.title, systemImage: model.playbackMode.symbolName) {
                        model.cyclePlaybackMode()
                    }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .accessibilityValue(model.playbackMode.title)
                    .accessibilityHint("Switches to \(model.playbackMode.next.title.lowercased())")

                    Button("Previous", systemImage: "backward.fill") { model.previous() }
                        .labelStyle(.iconOnly)

                    playPauseButton(size: 30)

                    Button("Next", systemImage: "forward.fill") { model.next() }
                        .labelStyle(.iconOnly)

                    PlayerBarWideLyricSnippet(model: model, player: model.player)
                }
                .font(.callout)

                PlayerBarWideSeekRow(player: model.player)
            }
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)

            HStack(spacing: 11) {
                #if os(macOS)
                Button(showsLyrics ? "Hide Lyrics" : "Lyrics", systemImage: "quote.bubble") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showsLyrics.toggle()
                    }
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(showsLyrics ? Color.telistenAccent : .secondary)
                .help(localizedUI(showsLyrics ? "Hide Lyrics" : "Lyrics"))
                .accessibilityValue(showsLyrics ? "Shown" : "Hidden")
                .keyboardShortcut("l", modifiers: .command)
                #elseif os(iOS)
                Button("Lyrics", systemImage: "quote.bubble") {
                    model.showNowPlaying = true
                }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                #endif
                #if os(macOS) || os(visionOS)
                OpenLyricsWindowButton()
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                #endif
                #if os(macOS)
                Button {
                    model.player.toggleMute()
                } label: {
                    Image(systemName: model.player.volumeSymbolName)
                        .frame(width: 24, height: 24)
                }
                .foregroundStyle(model.player.isMuted ? Color.telistenAccent : Color.secondary)
                .accessibilityLabel(localizedUI(model.player.isMuted ? "Unmute" : "Mute"))
                Slider(
                    value: Binding(
                        get: { Double(model.player.volume) },
                        set: { model.player.volume = Float($0) }
                    ),
                    in: 0...1
                )
                .frame(width: 96)
                .accessibilityLabel("Volume")
                .accessibilityValue("\(Int(model.player.volume * 100))%")
                #endif
            }
            .font(.callout)
            #if os(macOS)
            .frame(minWidth: 160, maxWidth: 240, alignment: .trailing)
            #else
            .frame(minWidth: 44, maxWidth: 120, alignment: .trailing)
            #endif
        }
    }

    private var compactBarContent: some View {
        HStack(spacing: 10) {
            if let track = model.player.track {
                Button {
                    model.showNowPlaying = true
                } label: {
                    HStack(spacing: 10) {
                        TrackArtwork(model: model, track: track, size: 42)
                            .shadow(color: .black.opacity(0.1), radius: 3, y: 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.displayTitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                AudioFormatPill(track: track)
                                Text(track.displayArtist)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Show Now Playing: \(track.displayTitle) by \(track.displayArtist)")
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 13) {
                Button("Previous", systemImage: "backward.fill") { model.previous() }
                    .labelStyle(.iconOnly)
                playPauseButton(size: 28)
                Button("Next", systemImage: "forward.fill") { model.next() }
                    .labelStyle(.iconOnly)
                Button(model.playbackMode.title, systemImage: model.playbackMode.symbolName) {
                    model.cyclePlaybackMode()
                }
                .labelStyle(.iconOnly)
                .accessibilityValue(model.playbackMode.title)
                .accessibilityHint("Switches to \(model.playbackMode.next.title.lowercased())")
            }
            .font(.callout)
        }
    }

    @ViewBuilder
    private func playPauseButton(size: CGFloat) -> some View {
        if model.player.isLoading {
            ProgressView()
                .controlSize(.small)
                .frame(width: size, height: size)
                .accessibilityLabel("Loading \(model.player.track?.displayTitle ?? "track")")
        } else {
            Button(model.player.isPlaying ? "Pause" : "Play", systemImage: model.player.isPlaying ? "pause.circle.fill" : "play.circle.fill") {
                model.player.toggle()
            }
            .labelStyle(.iconOnly)
            .font(.system(size: size))
        }
    }
}

private struct PlayerBarCompactSeek: View {
    @ObservedObject var player: AudioPlayer

    var body: some View {
        CompactSeekBar(
            currentTime: player.currentTime,
            duration: player.duration,
            onSeek: player.seek
        )
    }
}

private struct PlayerBarWideSeekRow: View {
    @ObservedObject var player: AudioPlayer

    var body: some View {
        HStack(spacing: 8) {
            Text(DisplayFormat.duration(player.currentTime))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .trailing)
            CompactSeekBar(
                currentTime: player.currentTime,
                duration: player.duration,
                onSeek: player.seek,
                barHeight: 4
            )
            Text(DisplayFormat.duration(player.duration))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 34, alignment: .leading)
        }
    }
}

private struct PlayerBarWideLyricSnippet: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: AudioPlayer

    var body: some View {
        if let lines = playerBarLyricPreview(model: model, player: player) {
            Button { model.showNowPlaying = true } label: {
                Text(lines[0])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 140, alignment: .leading)
            }
            .accessibilityLabel("Show lyrics")
        }
    }
}

private struct PlayerBarSafeAreaLyrics: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: AudioPlayer
    let bottomSafeArea: CGFloat

    var body: some View {
        if let lines = playerBarLyricPreview(model: model, player: player) {
            Button {
                model.showNowPlaying = true
            } label: {
                VStack(alignment: .center, spacing: 0) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: index == 0 ? 13.4 : 11.5, weight: index == 0 ? .semibold : .regular))
                            .foregroundStyle(index == 0 ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: bottomSafeArea, alignment: .center)
            }
            .buttonStyle(.plain)
            .offset(y: bottomSafeArea)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Lyrics preview")
        }
    }
}

@MainActor
private func playerBarLyricPreview(model: AppModel, player: AudioPlayer) -> [String]? {
    guard let track = player.track,
          case let .loaded(lyrics) = model.lyricsState,
          lyrics.trackID == track.id else { return nil }
    let lines = lyrics.lines.filter {
        !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard !lines.isEmpty else { return nil }

    let index: Int
    if lyrics.isSynced {
        index = lines.lastIndex(where: {
            guard let time = $0.time else { return false }
            return time <= player.currentTime
        }) ?? 0
    } else if player.duration > 0 {
        let progress = min(max(player.currentTime / player.duration, 0), 1)
        index = min(Int(progress * Double(lines.count)), lines.count - 1)
    } else {
        index = 0
    }

    return (0..<2).map { offset in
        let lineIndex = index + offset
        return lines.indices.contains(lineIndex) ? lines[lineIndex].text : " "
    }
}

private struct CompactSeekBar: View {
    let currentTime: TimeInterval
    let duration: TimeInterval
    let onSeek: (TimeInterval) -> Void
    var barHeight: CGFloat = 3

    @State private var scrubFraction: CGFloat?
    @State private var isHovered = false

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let fraction = scrubFraction ?? playbackFraction
            let showThumb = scrubFraction != nil || isHovered

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.secondary.opacity(0.22))
                    .frame(height: barHeight)

                Capsule()
                    .fill(Color.telistenAccent)
                    .frame(width: width * fraction, height: barHeight)

                if showThumb, canSeek {
                    Circle()
                        .fill(Color.telistenAccent)
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.16), radius: 2, y: 1)
                        .offset(x: min(max(width * fraction - 5, 0), max(width - 10, 0)))
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle().inset(by: -6))
            #if os(macOS)
            .onHover { isHovered = $0 }
            #endif
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard canSeek, width > 0 else { return }
                        scrubFraction = min(max(value.location.x / width, 0), 1)
                    }
                    .onEnded { value in
                        guard canSeek, width > 0 else {
                            scrubFraction = nil
                            return
                        }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        onSeek(duration * fraction)
                        scrubFraction = nil
                    }
            )
        }
        .frame(height: barHeight)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(DisplayFormat.duration(currentTime)) of \(DisplayFormat.duration(duration))")
        .accessibilityAdjustableAction { direction in
            guard canSeek else { return }
            let step = max(duration * 0.05, 10)
            switch direction {
            case .increment:
                onSeek(min(currentTime + step, duration))
            case .decrement:
                onSeek(max(currentTime - step, 0))
            @unknown default:
                break
            }
        }
    }

    private var canSeek: Bool {
        duration.isFinite && duration > 0
    }

    private var playbackFraction: CGFloat {
        guard canSeek else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }
}
