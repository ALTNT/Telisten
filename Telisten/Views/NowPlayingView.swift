import SwiftUI

struct NowPlayingView: View {
    private enum DisplayMode: Equatable {
        case cover
        case lyrics
        case queue
    }

    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var displayMode: DisplayMode = .cover
    #if os(macOS)
    @State private var desktopRightTab: DisplayMode = .lyrics
    #endif
    #if os(iOS)
    @Binding var presentationDetent: PresentationDetent
    var showsCloseButton = false
    #endif
    var isEmbedded = false

    var body: some View {
        Group {
            #if os(macOS)
            desktopContent
            #else
            if isEmbedded {
                playerContent
            } else {
                NavigationStack { playerContent }
            }
            #endif
        }
        #if os(iOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #elseif os(macOS)
        .frame(minWidth: 700, idealWidth: 840, minHeight: 500, idealHeight: 570)
        #else
        .frame(minWidth: 380, minHeight: 640)
        #endif
        .sheet(isPresented: isEmbedded ? .constant(false) : $model.showPlaylistSheet) {
            if let track = model.playlistTrack {
                PlaylistSheet(model: model, track: track)
                    .allowsApplicationTermination()
            }
        }
        .sheet(isPresented: isEmbedded ? .constant(false) : $model.showListenTogetherSheet) {
            ListenTogetherView(model: model)
                .allowsApplicationTermination()
        }
        .task(id: model.player.track?.id) {
            guard let track = model.player.track else { return }
            await model.loadLyrics(for: track)
        }
    }

    #if os(macOS)
    private var desktopContent: some View {
        GeometryReader { geometry in
            let leftColumnWidth = min(350, max(280, geometry.size.width * 0.40))
            let artworkSize = min(leftColumnWidth - 28, max(180, geometry.size.height - 290), 270)

            VStack(spacing: 0) {
                desktopTopBar

                HStack(spacing: 26) {
                    VStack(spacing: 0) {
                        Spacer(minLength: 4)

                        if let track = model.player.track {
                            TrackArtwork(
                                model: model,
                                track: track,
                                size: artworkSize,
                                fallbackSymbol: "music.note",
                                cornerRadius: min(18, artworkSize * 0.08)
                            )
                            .scaleEffect(model.player.isPlaying ? 1.0 : 0.94)
                            .shadow(
                                color: .black.opacity(model.player.isPlaying ? 0.30 : 0.16),
                                radius: model.player.isPlaying ? 24 : 12,
                                y: model.player.isPlaying ? 14 : 6
                            )
                            .animation(.spring(response: 0.45, dampingFraction: 0.78), value: model.player.isPlaying)

                            Spacer(minLength: 16)

                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(track.displayTitle)
                                        .font(.title3.bold())
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(track.displayArtist)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                favoriteButton(for: track, size: 36)
                            }
                            .padding(.bottom, 14)
                        }

                        PlaybackTimeline(model: model, showsFormatBadge: true, horizontalPadding: 0)
                            .padding(.bottom, 12)

                        PlaybackControls(model: model, compact: true, horizontalPadding: 0)
                            .padding(.bottom, 12)

                        HStack(spacing: 10) {
                            Image(systemName: "speaker.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Slider(
                                value: Binding(
                                    get: { Double(model.player.volume) },
                                    set: { model.player.volume = Float($0) }
                                ),
                                in: 0...1
                            )
                            .accessibilityLabel("Volume")
                            .accessibilityValue("\(Int(model.player.volume * 100))%")
                            Image(systemName: "speaker.wave.3.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 4)

                        Spacer(minLength: 4)
                    }
                    .frame(width: leftColumnWidth)

                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                        .padding(.vertical, 8)

                    VStack(spacing: 12) {
                        HStack(spacing: 6) {
                            desktopTabButton(title: "Lyrics", symbol: "quote.bubble", tab: .lyrics)
                            desktopTabButton(
                                title: "Up Next",
                                symbol: "list.bullet",
                                badgeCount: model.queue.isEmpty ? nil : model.queue.count,
                                tab: .queue
                            )
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12)

                        Group {
                            if desktopRightTab == .queue {
                                PlaybackQueue(model: model)
                            } else {
                                LyricsPanel(model: model, style: .player)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 22)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                ArtworkBackdrop(model: model, track: model.player.track)
            }
        }
    }

    private var desktopTopBar: some View {
        HStack(spacing: 10) {
            if let listenTogetherSubtitle {
                Button {
                    model.showListenTogetherSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.caption.weight(.semibold))
                        Text(listenTogetherSubtitle)
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.telistenAccent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.telistenAccent.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 8)

            Button {
                model.showListenTogetherSheet = true
            } label: {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isListeningTogether ? Color.telistenAccent : .primary.opacity(0.84))
                    .frame(width: 30, height: 30)
                    .background(
                        isListeningTogether ? Color.telistenAccent.opacity(0.15) : Color.primary.opacity(0.08),
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .help(localizedUI("Listen Together"))
            .accessibilityLabel("Listen Together")

            OpenLyricsWindowButton()
                .labelStyle(.iconOnly)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.84))
                .frame(width: 30, height: 30)
                .background(Color.primary.opacity(0.08), in: Circle())
                .buttonStyle(.plain)

            if let track = model.player.track {
                Button {
                    model.openPlaylistPicker(for: track)
                } label: {
                    Image(systemName: "text.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.84))
                        .frame(width: 30, height: 30)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .help(localizedUI("Save to playlist"))
                .accessibilityLabel("Save to playlist")
                .accessibilityHint("Saves this track to a private playlist")
            }

            Button {
                closePlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.84))
                    .frame(width: 30, height: 30)
                    .background(Color.primary.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private func desktopTabButton(
        title: String,
        symbol: String,
        badgeCount: Int? = nil,
        tab: DisplayMode
    ) -> some View {
        let isActive = desktopRightTab == tab
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                desktopRightTab = tab
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                Text(localizedUI(title))
                    .font(.subheadline.weight(isActive ? .semibold : .medium))
                if let badgeCount {
                    Text("\(badgeCount)")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                isActive ? Color.primary.opacity(0.11) : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
    #endif

    private var playerContent: some View {
        GeometryReader { geometry in
            let isCompactHeight = geometry.size.height < 640
            VStack(spacing: 0) {
                topBar
                    .frame(maxWidth: 560)

                if showsDetails {
                    stageContent(for: geometry.size, isCompactHeight: isCompactHeight)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    VStack(spacing: isCompactHeight ? 12 : 18) {
                        timeline
                        controls
                        bottomUtilityBar
                    }
                    .frame(maxWidth: 560)
                    .padding(.top, displayMode == .cover ? 10 : 8)
                    .padding(.bottom, bottomDeckPadding(for: geometry))
                } else {
                    VStack(spacing: 14) {
                        compactTrackHeader(tappableToReturn: false)
                        timeline
                        controls
                        MediumLyricRegion(model: model, player: model.player)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    }
                    .frame(maxWidth: 560)
                    .padding(.bottom, 12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                ArtworkBackdrop(model: model, track: model.player.track)
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #else
            .navigationTitle("")
            #endif
        }
    }

    private func bottomDeckPadding(for geometry: GeometryProxy) -> CGFloat {
        #if os(iOS)
        return geometry.safeAreaInsets.bottom > 0 ? 8 : 16
        #else
        return 20
        #endif
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            #if os(iOS)
            if !isEmbedded {
                Capsule()
                    .fill(Color.primary.opacity(0.24))
                    .frame(width: 38, height: 5)
                    .padding(.top, 8)
                    .contentShape(Rectangle().inset(by: -12))
                    .gesture(
                        DragGesture(minimumDistance: 24)
                            .onEnded { value in
                                if value.translation.height > 72, abs(value.translation.width) < 90 {
                                    closePlayer()
                                }
                            }
                    )
            }
            #endif

            HStack(spacing: 10) {
                #if os(iOS)
                if showsCloseButton {
                    Button {
                        closePlayer()
                    } label: {
                        Image(systemName: isEmbedded ? "xmark" : "chevron.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.86))
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.09), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
                #endif

                if let listenTogetherSubtitle {
                    Button {
                        model.showListenTogetherSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.caption.weight(.semibold))
                            Text(listenTogetherSubtitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Color.telistenAccent)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(Color.telistenAccent.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Spacer(minLength: 8)

                #if os(macOS) || os(visionOS)
                OpenLyricsWindowButton()
                    .labelStyle(.iconOnly)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.84))
                    .frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.09), in: Circle())
                    .buttonStyle(.plain)
                #endif

                if let track = model.player.track {
                    Button {
                        model.openPlaylistPicker(for: track)
                    } label: {
                        Image(systemName: "text.badge.plus")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.86))
                            .frame(width: 34, height: 34)
                            .background(Color.primary.opacity(0.09), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Save to playlist")
                    .accessibilityHint("Saves this track to a private playlist")
                }

                #if !os(iOS)
                Button {
                    closePlayer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.86))
                        .frame(width: 32, height: 32)
                        .background(Color.primary.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                #endif
            }
            .padding(.horizontal, 22)
            .padding(.top, isEmbedded ? 10 : 4)
            .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private func stageContent(for size: CGSize, isCompactHeight: Bool) -> some View {
        switch displayMode {
        case .cover:
            coverStage(for: size, isCompactHeight: isCompactHeight)
                .transition(.opacity.combined(with: .scale(scale: 0.98)))
        case .lyrics:
            VStack(spacing: 10) {
                compactTrackHeader(tappableToReturn: true)
                    .frame(maxWidth: 560)
                LyricsPanel(model: model, style: isEmbedded ? .spread : .player)
                    .frame(maxWidth: 640, maxHeight: .infinity)
            }
            .transition(.opacity)
        case .queue:
            VStack(spacing: 10) {
                compactTrackHeader(tappableToReturn: true)
                    .frame(maxWidth: 560)
                queueHeader
                    .frame(maxWidth: 560)
                queue
                    .frame(maxWidth: 560, maxHeight: .infinity)
            }
            .transition(.opacity)
        }
    }

    private func coverStage(for size: CGSize, isCompactHeight: Bool) -> some View {
        let maxWidth = min(size.width - 56, 340)
        let maxHeight = max(150, size.height * (isCompactHeight ? 0.36 : 0.42))
        let artworkSize = max(140, min(maxWidth, maxHeight))

        return VStack(spacing: 0) {
            Spacer(minLength: 8)

            if let track = model.player.track {
                TrackArtwork(
                    model: model,
                    track: track,
                    size: artworkSize,
                    fallbackSymbol: "music.note",
                    cornerRadius: min(20, artworkSize * 0.085)
                )
                .scaleEffect(model.player.isPlaying ? 1.0 : 0.92)
                .shadow(
                    color: .black.opacity(model.player.isPlaying ? 0.34 : 0.18),
                    radius: model.player.isPlaying ? 28 : 14,
                    y: model.player.isPlaying ? 16 : 8
                )
                .animation(.spring(response: 0.45, dampingFraction: 0.78), value: model.player.isPlaying)
                #if os(iOS)
                .gesture(
                    DragGesture(minimumDistance: 30)
                        .onEnded { value in
                            if !isEmbedded, value.translation.height > 90, abs(value.translation.width) < 80 {
                                closePlayer()
                            }
                        }
                )
                #endif

                Spacer(minLength: 14)

                VStack(spacing: 10) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(track.displayTitle)
                                .font(.title3.bold())
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(track.displayArtist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        favoriteButton(for: track, size: 38)
                    }

                    NowPlayingLyricPeek(model: model, player: model.player) {
                        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                            displayMode = .lyrics
                        }
                    }
                }
                .padding(.horizontal, 26)
                .frame(maxWidth: 560)
            }

            Spacer(minLength: 6)
        }
    }

    private func compactTrackHeader(tappableToReturn: Bool) -> some View {
        HStack(spacing: 12) {
            if let track = model.player.track {
                Button {
                    guard tappableToReturn else { return }
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                        displayMode = .cover
                    }
                } label: {
                    HStack(spacing: 12) {
                        TrackArtwork(model: model, track: track, size: 50, cornerRadius: 10)
                            .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.displayTitle)
                                .font(.subheadline.bold())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(track.displayArtist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!tappableToReturn)

                favoriteButton(for: track, size: 34)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 4)
    }

    private func favoriteButton(for track: Track, size: CGFloat) -> some View {
        let isFav = model.isFavorite(track)
        return Button {
            model.toggleFavorite(track)
        } label: {
            Image(systemName: isFav ? "heart.fill" : "heart")
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(isFav ? Color.telistenAccent : .primary.opacity(0.82))
                .frame(width: size, height: size)
                .background(
                    (isFav ? Color.telistenAccent.opacity(0.15) : Color.primary.opacity(0.09)),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(localizedUI(isFav ? "Unfavorite" : "Favorite"))
    }

    private var queueHeader: some View {
        HStack {
            Text("Up Next")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if !model.queue.isEmpty {
                Text("\(model.queue.count)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 2)
    }

    private var bottomUtilityBar: some View {
        HStack(spacing: 0) {
            modeBarButton(
                title: "Lyrics",
                symbol: displayMode == .lyrics ? "quote.bubble.fill" : "quote.bubble",
                isActive: displayMode == .lyrics
            ) {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    displayMode = displayMode == .lyrics ? .cover : .lyrics
                }
            }

            Spacer(minLength: 16)

            modeBarButton(
                title: "Listen Together",
                symbol: "dot.radiowaves.left.and.right",
                isActive: isListeningTogether,
                usesAccentWhenActive: true
            ) {
                model.showListenTogetherSheet = true
            }

            Spacer(minLength: 16)

            modeBarButton(
                title: "Up Next",
                symbol: "list.bullet",
                isActive: displayMode == .queue
            ) {
                withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                    displayMode = displayMode == .queue ? .cover : .queue
                }
            }
        }
        .padding(.horizontal, 44)
        .padding(.top, 2)
    }

    private func modeBarButton(
        title: String,
        symbol: String,
        isActive: Bool,
        usesAccentWhenActive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(
                    isActive
                        ? (usesAccentWhenActive ? Color.telistenAccent : Color.primary)
                        : Color.secondary
                )
                .frame(width: 44, height: 34)
                .background(
                    isActive
                        ? (usesAccentWhenActive ? Color.telistenAccent.opacity(0.16) : Color.primary.opacity(0.14))
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(localizedUI(title))
        .accessibilityValue(isActive ? "Selected" : "")
    }

    private func closePlayer() {
        #if os(iOS)
        model.showNowPlaying = false
        #else
        dismiss()
        #endif
    }

    private var isListeningTogether: Bool {
        if case .live = model.listenTogetherState { return true }
        return false
    }

    private var showsDetails: Bool {
        #if os(iOS)
        presentationDetent == .large
        #else
        true
        #endif
    }

    private var listenTogetherSubtitle: String? {
        guard case let .live(session) = model.listenTogetherState else { return nil }
        return "Live in \(session.chat.title)"
    }

    private var timeline: some View {
        PlaybackTimeline(model: model, showsFormatBadge: true)
    }

    private var controls: some View {
        PlaybackControls(model: model, compact: isEmbedded)
    }

    private var queue: some View {
        PlaybackQueue(model: model)
    }
}

private struct PlaybackQueue: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if let playlist = model.importedPlaylists.first(where: { $0.id == model.playingImportedPlaylistID }) {
                    ForEach(playlist.entries) { entry in
                        let isPlayingEntry = entry.id == model.playingImportedEntryID
                        Button { model.playImportedEntry(entry.id, in: playlist.id) } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title.isEmpty ? entry.songID : entry.title)
                                        .font(.subheadline.weight(isPlayingEntry ? .semibold : .medium))
                                        .foregroundStyle(isPlayingEntry ? Color.telistenAccent : .primary)
                                        .lineLimit(1)
                                    Text(entry.artists.joined(separator: " / "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if isPlayingEntry {
                                    Image(systemName: "waveform")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.telistenAccent)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                isPlayingEntry ? Color.telistenAccent.opacity(0.13) : Color.primary.opacity(0.045),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(model.resolvingImportedEntryID != nil)
                    }
                } else {
                    ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, track in
                        let isCurrent = index == model.currentQueueIndex
                        HStack(spacing: 12) {
                            TrackArtwork(model: model, track: track, size: 42, cornerRadius: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.displayTitle)
                                    .font(.subheadline.weight(isCurrent ? .semibold : .medium))
                                    .foregroundStyle(isCurrent ? Color.telistenAccent : .primary)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    AudioFormatPill(track: track)
                                    Text(track.displayArtist)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if isCurrent {
                                Image(systemName: "waveform")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.telistenAccent)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            isCurrent ? Color.telistenAccent.opacity(0.13) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { model.play(track, from: model.queue) }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .scrollIndicators(.hidden)
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .black, location: 0.05),
                    .init(color: .black, location: 0.92),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

private struct NowPlayingLyricPeek: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: AudioPlayer
    let onOpenLyrics: () -> Void

    var body: some View {
        if let lyricLine = activeSyncedLyricLine {
            Button(action: onOpenLyrics) {
                HStack(spacing: 6) {
                    Image(systemName: "quote.bubble.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(lyricLine)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.84))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .transition(.opacity)
            .accessibilityLabel("Show lyrics")
        }
    }

    private var activeSyncedLyricLine: String? {
        guard let track = player.track,
              case let .loaded(lyrics) = model.lyricsState,
              lyrics.trackID == track.id,
              lyrics.isSynced else { return nil }
        let timedLines = lyrics.lines.filter {
            $0.time != nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let first = timedLines.first else { return nil }
        let current = timedLines.last(where: { ($0.time ?? .infinity) <= player.currentTime }) ?? first
        return current.text
    }
}

private struct MediumLyricRegion: View {
    @ObservedObject var model: AppModel
    @ObservedObject var player: AudioPlayer

    var body: some View {
        if let lyricWindow {
            VStack(spacing: 2) {
                ForEach(Array(lyricWindow.enumerated()), id: \.offset) { index, line in
                    Text(line)
                        .font(.system(
                            size: index == 1 ? 23 : 20,
                            weight: index == 1 ? .semibold : .regular
                        ))
                        .foregroundStyle(index == 1 ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.68)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 24)
            .animation(.easeInOut(duration: 0.2), value: lyricWindow)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Current lyrics")
        } else {
            switch model.lyricsState {
            case .idle, .loading:
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Finding lyrics…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            case .unavailable, .loaded:
                Label("No lyrics found", systemImage: "quote.bubble")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
            case .failed:
                Label("Lyrics unavailable", systemImage: "wifi.exclamationmark")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var lyricWindow: [String]? {
        guard let track = player.track,
              case let .loaded(lyrics) = model.lyricsState,
              lyrics.trackID == track.id else { return nil }
        let lines = lyrics.lines.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !lines.isEmpty else { return nil }

        let currentIndex: Int
        if lyrics.isSynced {
            currentIndex = lines.lastIndex(where: {
                guard let time = $0.time else { return false }
                return time <= player.currentTime
            }) ?? 0
        } else if player.duration > 0 {
            let progress = min(max(player.currentTime / player.duration, 0), 1)
            currentIndex = min(Int(progress * Double(lines.count)), lines.count - 1)
        } else {
            currentIndex = 0
        }

        return (-1...3).map { offset in
            let index = currentIndex + offset
            return lines.indices.contains(index) ? lines[index].text : " "
        }
    }
}

private struct PlaybackTimeline: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var player: AudioPlayer
    var showsFormatBadge: Bool
    var horizontalPadding: CGFloat
    @State private var scrubFraction: CGFloat?
    @State private var isHovered = false

    init(model: AppModel, showsFormatBadge: Bool = false, horizontalPadding: CGFloat = 26) {
        self.model = model
        self._player = ObservedObject(wrappedValue: model.player)
        self.showsFormatBadge = showsFormatBadge
        self.horizontalPadding = horizontalPadding
    }

    var body: some View {
        let duration = player.duration
        let canSeek = duration.isFinite && duration > 0
        let fraction = scrubFraction ?? (canSeek ? CGFloat(min(max(player.currentTime / duration, 0), 1)) : 0)
        let displayedTime = scrubFraction.map { TimeInterval($0) * duration } ?? player.currentTime
        let remaining = max(0, duration - displayedTime)
        let isDragging = scrubFraction != nil
        let isExpanded = isDragging || isHovered

        VStack(spacing: 8) {
            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                let trackHeight: CGFloat = isExpanded ? 8 : 5

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.16))
                        .frame(height: trackHeight)

                    Capsule()
                        .fill(Color.primary.opacity(isExpanded ? 0.95 : 0.78))
                        .frame(width: width * fraction, height: trackHeight)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle().inset(by: -12))
                .animation(.easeOut(duration: 0.14), value: isExpanded)
                #if os(macOS)
                .onHover { isHovered = $0 }
                #endif
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard canSeek else { return }
                            scrubFraction = min(max(value.location.x / width, 0), 1)
                        }
                        .onEnded { value in
                            guard canSeek else {
                                scrubFraction = nil
                                return
                            }
                            let finalFraction = min(max(value.location.x / width, 0), 1)
                            scrubFraction = nil
                            player.seek(to: TimeInterval(finalFraction) * duration)
                        }
                )
            }
            .frame(height: 18)
            .accessibilityElement()
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(DisplayFormat.duration(displayedTime)) of \(DisplayFormat.duration(duration))")

            ZStack {
                HStack {
                    Text(DisplayFormat.duration(displayedTime))
                    Spacer()
                    Text("−\(DisplayFormat.duration(remaining))")
                }
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)

                if showsFormatBadge, let track = player.track {
                    AudioFormatPill(track: track)
                }
            }
        }
        .padding(.horizontal, horizontalPadding)
    }
}

private struct PlaybackControls: View {
    @ObservedObject var model: AppModel
    var compact = false
    var horizontalPadding: CGFloat? = nil

    var body: some View {
        HStack(spacing: 0) {
            playbackModeMenu

            Spacer(minLength: compact ? 8 : 16)

            HStack(spacing: compact ? 22 : 34) {
                Button("Previous", systemImage: "backward.fill") { model.previous() }
                    .labelStyle(.iconOnly)
                    .font(.system(size: compact ? 24 : 28, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.92))
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())

                if model.player.isLoading {
                    ProgressView()
                        .controlSize(.large)
                        .frame(width: 64, height: 64)
                        .accessibilityLabel("Loading track")
                } else {
                    Button {
                        model.player.toggle()
                    } label: {
                        Image(systemName: model.player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: compact ? 36 : 42, weight: .bold))
                            .foregroundStyle(.primary)
                            .offset(x: model.player.isPlaying ? 0 : 2)
                            .frame(width: 64, height: 64)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel(localizedUI(model.player.isPlaying ? "Pause" : "Play"))
                }

                Button("Next", systemImage: "forward.fill") { model.next() }
                    .labelStyle(.iconOnly)
                    .font(.system(size: compact ? 24 : 28, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.92))
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }

            Spacer(minLength: compact ? 8 : 16)

            Button {
                model.player.toggleMute()
            } label: {
                Image(systemName: model.player.volumeSymbolName)
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(model.player.isMuted ? Color.telistenAccent : .secondary)
            .accessibilityLabel(localizedUI(model.player.isMuted ? "Unmute" : "Mute"))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, horizontalPadding ?? (compact ? 14 : 22))
    }

    private var playbackModeMenu: some View {
        Menu {
            ForEach(PlaybackMode.allCases, id: \.rawValue) { mode in
                Button {
                    model.setPlaybackMode(mode)
                } label: {
                    Label(
                        localizedUI(mode.title),
                        systemImage: mode == model.playbackMode ? "checkmark" : mode.symbolName
                    )
                }
            }
        } label: {
            Image(systemName: model.playbackMode.symbolName)
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .foregroundStyle(model.playbackMode == .order ? .secondary : Color.telistenAccent)
        .accessibilityLabel("Play mode")
        .accessibilityValue(model.playbackMode.title)
    }
}

#if os(iOS)
/// A tabletop separates content for viewing from controls for touching. Both
/// regions share the existing player; changing the layout never restarts audio.
struct TabletopPlayerView<Collection: View>: View {
    @ObservedObject var model: AppModel
    let upperRegionHeight: CGFloat
    @ViewBuilder var collection: () -> Collection
    @State private var showsQueue = false

    var body: some View {
        VStack(spacing: 0) {
            stage
                .frame(height: max(0, upperRegionHeight - 16))
                .clipped()

            // Leave the screen midpoint free of text, sliders and tap targets.
            Color.clear.frame(height: 32).accessibilityHidden(true)

            VStack(spacing: 8) {
                PlaybackTimeline(model: model, showsFormatBadge: true)
                    .frame(maxWidth: 580)
                PlaybackControls(model: model)
                    .frame(maxWidth: 480)
            }
            .padding(.bottom, 10)
            .frame(maxWidth: .infinity)

            Divider().padding(.horizontal, 24)
            Group {
                if showsQueue {
                    NavigationStack {
                        PlaybackQueue(model: model)
                            .navigationTitle("Up Next")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .topBarLeading) {
                                    Button("Browse", systemImage: "chevron.left") { showsQueue = false }
                                }
                            }
                    }
                } else {
                    collection()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .background {
            ArtworkBackdrop(model: model, track: model.player.track)
        }
        .task(id: model.player.track?.id) {
            guard let track = model.player.track else { return }
            await model.loadLyrics(for: track)
        }
    }

    private var stage: some View {
        GeometryReader { geometry in
            VStack(spacing: 8) {
                HStack {
                    Button("Listen Together", systemImage: "dot.radiowaves.left.and.right") {
                        model.showListenTogetherSheet = true
                    }
                    Spacer()
                    Button(showsQueue ? "Browse music" : "Up Next", systemImage: "list.bullet") {
                        showsQueue.toggle()
                    }
                    .accessibilityValue(showsQueue ? "Shown" : "Hidden")
                    if let track = model.player.track {
                        Button("Save to playlist", systemImage: "text.badge.plus") {
                            model.openPlaylistPicker(for: track)
                        }
                    }
                    Button("Close", systemImage: "xmark") { model.showNowPlaying = false }
                        .accessibilityIdentifier("tabletop.close")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(TabletopActionStyle())

                HStack(spacing: 20) {
                    if let track = model.player.track {
                        VStack(alignment: .leading, spacing: 12) {
                            if geometry.size.height >= 240 {
                                TrackArtwork(
                                    model: model, track: track,
                                    size: min(180, max(72, geometry.size.height - 158)),
                                    cornerRadius: 16
                                )
                                .shadow(color: .black.opacity(0.16), radius: 14, y: 8)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(track.displayTitle)
                                    .font(.title2.bold())
                                    .lineLimit(2)
                                Text(track.displayArtist)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                if case let .live(session) = model.listenTogetherState {
                                    Text("Live in \(session.chat.title)")
                                        .font(.caption)
                                        .foregroundStyle(Color.telistenAccent)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(width: min(230, geometry.size.width * 0.34), alignment: .leading)
                    }
                    LyricsPanel(model: model, style: .tabletop)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 12)
        }
    }
}

private struct TabletopActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(Color.telistenAccent)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}
#endif

struct DesktopLyricsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        LyricsPanel(model: model, style: .desktop)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                ArtworkBackdrop(model: model, track: model.player.track)
            }
            .navigationTitle(model.player.track?.displayTitle ?? "Lyrics")
            .task(id: model.player.track?.id) {
                guard let track = model.player.track else { return }
                await model.loadLyrics(for: track)
            }
    }
}

struct LyricsPanel: View {
    enum Style: Equatable {
        case player
        case spread
        case tabletop
        case desktop
    }

    @ObservedObject var model: AppModel
    @ObservedObject private var player: AudioPlayer
    var style: Style
    @State private var isShowingMatchChooser = false

    init(model: AppModel, style: Style = .player) {
        self.model = model
        self._player = ObservedObject(wrappedValue: model.player)
        self.style = style
    }

    var body: some View {
        Group {
            switch model.lyricsState {
            case .idle, .loading:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Finding lyrics…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case let .loaded(lyrics):
                VStack(spacing: 8) {
                    if model.lyricsCandidates.count > 1 {
                        lyricsChooser(selected: lyrics)
                    }
                    lyricsScroll(lyrics)
                }
            case .unavailable:
                lyricsPlaceholder(
                    "No lyrics found",
                    symbol: "quote.bubble",
                    description: "This track may be instrumental or missing from LRCLIB."
                )
            case let .failed(message):
                lyricsPlaceholder(
                    "Lyrics unavailable",
                    symbol: "wifi.exclamationmark",
                    description: localizedUI(message)
                )
            }
        }
        .padding(.horizontal, style == .desktop ? 42 : (style == .tabletop ? 0 : 12))
        .padding(.top, style == .desktop ? 10 : 0)
        .padding(.bottom, 0)
    }

    private func lyricsPlaceholder(_ title: String, symbol: String, description: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(description)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private func lyricsChooser(selected: TrackLyrics) -> some View {
        Button {
            isShowingMatchChooser = true
        } label: {
            HStack(spacing: 9) {
                Image(systemName: selected.isSynced ? "clock" : "text.alignleft")
                    .foregroundStyle(Color.telistenAccent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(candidateTitle(selected))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(candidateDetail(selected))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(selectionPosition(selected))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.075), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .sheet(isPresented: $isShowingMatchChooser) {
            lyricsMatchSheet(selected: selected)
                .allowsApplicationTermination()
                #if os(iOS)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                #endif
        }
        .accessibilityLabel("Lyrics match")
        .accessibilityValue("\(selected.isSynced ? "Timed" : "Plain"), \(candidateDetail(selected))")
        .accessibilityHint("Choose another lyrics match")
    }

    private func lyricsMatchSheet(selected: TrackLyrics) -> some View {
        NavigationStack {
            List(model.lyricsCandidates, id: \.matchKey) { candidate in
                Button {
                    model.selectLyrics(candidate)
                    isShowingMatchChooser = false
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: candidate.isSynced ? "clock" : "text.alignleft")
                            .font(.body.weight(.medium))
                            .foregroundStyle(Color.telistenAccent)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidateTitle(candidate))
                                .font(.body)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text(candidateDetail(candidate))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if candidate.matchKey == selected.matchKey {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.telistenAccent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .navigationTitle("Lyrics")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { isShowingMatchChooser = false }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func candidateTitle(_ candidate: TrackLyrics) -> String {
        let title = candidate.matchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = candidate.matchedArtist?.trimmingCharacters(in: .whitespacesAndNewlines)
        let identity = [title, artist]
            .compactMap { value in value?.isEmpty == false ? value : nil }
            .joined(separator: " — ")
        return identity.isEmpty ? candidate.source : identity
    }

    private func candidateDetail(_ candidate: TrackLyrics) -> String {
        let duration = candidate.matchedDuration.map(DisplayFormat.duration) ?? "Unknown length"
        let edition = candidate.matchedAlbum?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let edition, !edition.isEmpty {
            return "\(duration) · \(edition)"
        }
        let artist = candidate.matchedArtist?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let artist, !artist.isEmpty {
            return "\(duration) · \(artist)"
        }
        return "\(duration) · \(candidate.source)"
    }

    private func selectionPosition(_ selected: TrackLyrics) -> String {
        let index = model.lyricsCandidates.firstIndex(where: { $0.matchKey == selected.matchKey }) ?? 0
        return "\(index + 1)/\(model.lyricsCandidates.count)"
    }

    private func lyricsScroll(_ lyrics: TrackLyrics) -> some View {
        let activeID = activeLineID(in: lyrics)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(
                    alignment: .leading,
                    spacing: style == .desktop ? 24 : (lyrics.isSynced ? 18 : 11)
                ) {
                    ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { index, line in
                        let isActive = activeID == line.id
                        let isPast = activeID.flatMap { active in
                            lyrics.lines.firstIndex(where: { $0.id == active })
                        }.map { index < $0 } ?? false
                        lyricLine(line)
                            .font(lyricFont(isSynced: lyrics.isSynced, isActive: isActive))
                            .foregroundStyle(isActive || !lyrics.isSynced ? Color.primary : Color.secondary)
                            .opacity(lyricOpacity(isSynced: lyrics.isSynced, isActive: isActive, isPast: isPast))
                            .scaleEffect(isActive ? (style == .desktop ? 1.035 : 1.02) : 1, anchor: .leading)
                            .id(line.id)
                    }
                    Link("Lyrics by \(lyrics.source)", destination: model.lyricsServerURL)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.telistenAccent.opacity(0.85))
                        .padding(.top, 16)
                }
                .padding(.horizontal, style == .desktop ? 28 : (style == .tabletop ? 12 : 16))
                .padding(
                    .vertical,
                    (style == .desktop ? 28 : (style == .tabletop ? 14 : 24))
                        + (style == .desktop ? 150 : (lyrics.isSynced ? (style == .player ? 110 : 48) : 12))
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.09),
                        .init(color: .black, location: 0.87),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .onAppear {
                guard lyrics.isSynced, let lineID = activeID else { return }
                proxy.scrollTo(lineID, anchor: .center)
            }
            .onChange(of: activeID) { lineID in
                guard lyrics.isSynced, let lineID else { return }
                withAnimation(.easeInOut(duration: 0.28)) {
                    proxy.scrollTo(lineID, anchor: .center)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: activeID)
        }
    }

    @ViewBuilder
    private func lyricLine(_ line: LyricLine) -> some View {
        if let time = line.time {
            Button {
                model.player.seek(to: time)
            } label: {
                Text(line.text.isEmpty ? " " : line.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Seek to \(DisplayFormat.duration(time))")
            #if os(visionOS)
            .hoverEffect(.highlight)
            #endif
        } else {
            Text(line.text.isEmpty ? " " : line.text)
        }
    }

    private func lyricFont(isSynced: Bool, isActive: Bool) -> Font {
        if style == .desktop {
            return .system(size: isActive ? 34 : 27, weight: isActive ? .bold : .semibold)
        }
        if style == .tabletop {
            return .system(size: isActive ? 28 : 22, weight: isActive ? .bold : .medium)
        }
        return isSynced ? (isActive ? .title2.bold() : .title3.weight(.semibold)) : .body
    }

    private func lyricOpacity(isSynced: Bool, isActive: Bool, isPast: Bool) -> Double {
        guard isSynced, !isActive else { return 1 }
        if style == .desktop { return isPast ? 0.3 : 0.58 }
        return isPast ? 0.34 : 0.58
    }

    private func activeLineID(in lyrics: TrackLyrics) -> Int? {
        guard lyrics.isSynced else { return nil }
        let timedLines = lyrics.lines.filter { $0.time != nil }
        guard let first = timedLines.first else { return nil }
        return timedLines.last(where: { ($0.time ?? .infinity) <= player.currentTime })?.id ?? first.id
    }
}
