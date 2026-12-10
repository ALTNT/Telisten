#if os(iOS)
import Intents
import UIKit

final class TelistenMediaAppDelegate: NSObject, UIApplicationDelegate {
    // Siri can request a handler again between resolving a song and playing it.
    private let mediaHandler = SiriMediaHandler()

    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        guard intent is INPlayMediaIntent else { return nil }
        return mediaHandler
    }
}

@MainActor
private final class SiriMediaHandler: NSObject, INPlayMediaIntentHandling {
    private struct SongRequest: Sendable {
        let supported: Bool
        let identifier: String?
        let name: String?
        let artist: String?

        init(_ intent: INPlayMediaIntent) {
            let item = intent.mediaItems?.first
            let search = intent.mediaSearch
            let type = search?.mediaType ?? item?.type ?? .unknown
            supported = type == .song || type == .music || type == .unknown
            identifier = item?.identifier
            name = search?.mediaName ?? item?.title
            artist = search?.artistName ?? item?.artist
        }
    }

    private var resolvedSong: (track: Track, accountID: String?)?

    nonisolated func resolveMediaItems(for intent: INPlayMediaIntent) async -> [INPlayMediaMediaItemResolutionResult] {
        let request = SongRequest(intent)
        guard request.supported else { return [.unsupported(forReason: .unsupportedMediaType)] }
        do {
            guard let track = try await resolveSong(request) else { return [.unsupported()] }
            let item = INMediaItem(identifier: track.id, title: track.displayTitle, type: .song, artwork: nil, artist: track.artist)
            return INPlayMediaMediaItemResolutionResult.successes(with: [item])
        } catch {
            return [.unsupported(forReason: .serviceUnavailable)]
        }
    }

    nonisolated func handle(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
        let request = SongRequest(intent)
        guard request.supported else {
            return INPlayMediaIntentResponse(code: .failureUnknownMediaType, userActivity: nil)
        }
        let code = await playSong(request)
        return INPlayMediaIntentResponse(code: code, userActivity: nil)
    }

    private func resolveSong(_ request: SongRequest) async throws -> Track? {
        let model = await TelistenApp.startedModel()
        guard let track = try await findSong(request, in: model) else { return nil }
        resolvedSong = (track, model.activeAccountID)
        return track
    }

    private func playSong(_ request: SongRequest) async -> INPlayMediaIntentResponseCode {
        let model = await TelistenApp.startedModel()
        do {
            guard let track = try await findSong(request, in: model) else { return .failure }
            try Task.checkCancellation()
            await model.playResolvedSong(track)
            guard model.player.track?.id == track.id else { return .failure }
            if model.player.isPlaying { return .success }
            return model.player.isLoading ? .inProgress : .failure
        } catch {
            return .failure
        }
    }

    private func findSong(_ request: SongRequest, in model: AppModel) async throws -> Track? {
        guard !model.isAddingAccount else { return nil }
        // Play the track returned to Siri even if the library changes after resolution.
        if let resolvedSong, resolvedSong.track.id == request.identifier {
            guard resolvedSong.accountID == model.activeAccountID else { throw CancellationError() }
            return resolvedSong.track
        }
        guard let name = request.name else { return nil }
        return try await model.findSong(named: name, artist: request.artist)
    }
}
#endif
