import AppIntents

struct PlaySongIntent: AppIntent {
    static let title: LocalizedStringResource = "Play Song by Name"
    static let openAppWhenRun = true

    @Parameter(title: "Song Name", requestValueDialog: "What song would you like to play?")
    var songName: String

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$songName)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = await TelistenApp.startedModel()
        let track: Track?
        do {
            track = try await model.playSong(named: songName)
        } catch let error as CancellationError {
            throw error
        } catch {
            return .result(dialog: "Unable to search Telegram right now.")
        }
        guard let track else {
            return .result(dialog: "No song found for \(songName).")
        }
        try Task.checkCancellation()
        guard model.player.track?.id == track.id else { throw CancellationError() }
        if model.player.isPlaying {
            return .result(dialog: "Playing \(track.displayTitle).")
        }
        if model.player.isLoading {
            return .result(dialog: "Preparing \(track.displayTitle).")
        }
        return .result(dialog: "Unable to play \(track.displayTitle).")
    }
}

struct TelistenShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlaySongIntent(),
            phrases: ["Play music with \(.applicationName)"],
            shortTitle: "Play Song by Name",
            systemImageName: "music.note"
        )
    }
}
