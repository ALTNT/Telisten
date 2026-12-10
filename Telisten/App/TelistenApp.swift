import SwiftUI
#if os(macOS)
import AppKit
#endif

enum AppAppearance: String {
    static let storageKey = "app.appearance"

    case system, light, dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

@main
struct TelistenApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @AppStorage(AppAppearance.storageKey) private var appearance = AppAppearance.system
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.system
    @StateObject private var model = TelistenApp.playbackModel
    @MainActor private static let playbackModel = AppModel()
    @MainActor private static var startupTask: Task<Void, Never>?
    #if os(macOS)
    @NSApplicationDelegateAdaptor(TelistenAppDelegate.self) private var appDelegate
    @AppStorage("floatingLyrics.locked") private var lyricsLocked = false
    #elseif os(iOS)
    @UIApplicationDelegateAdaptor(TelistenMediaAppDelegate.self) private var mediaAppDelegate
    #endif

    var body: some Scene {
        WindowGroup(id: "library") {
            RootView(model: model)
                .environment(\.locale, language.locale ?? locale)
                .preferredColorScheme(appearance.colorScheme)
                #if os(macOS)
                .environment(\.openLyricsWindow, { LyricsWindow.open(model: model) })
                #endif
                .task { await startIfNeeded() }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .background:
                        model.applicationDidEnterBackground()
                    case .active:
                        Task { await model.applicationDidBecomeActive() }
                    default:
                        break
                    }
                }
                #if os(visionOS)
                .frame(minWidth: 760, minHeight: 560)
                #else
                .frame(minWidth: 360, minHeight: 560)
                #endif
        }
        #if os(visionOS)
        .defaultSize(width: 1_080, height: 720)
        .windowResizability(.contentMinSize)
        #endif
        #if os(macOS)
        .defaultSize(width: 1_080, height: 720)
        .commands {
            CommandMenu(language.localized("Playback")) {
                Button(language.localized(model.player.isPlaying ? "Pause" : "Play")) { model.player.toggle() }
                    .keyboardShortcut(.space, modifiers: [])
                Button(language.localized("Previous")) { model.previous() }
                    .keyboardShortcut(.leftArrow, modifiers: [.command])
                Button(language.localized("Next")) { model.next() }
                    .keyboardShortcut(.rightArrow, modifiers: [.command])
                Divider()
                OpenLyricsWindowButton()
                    .environment(\.locale, language.locale ?? locale)
                    .environment(\.openLyricsWindow, { LyricsWindow.open(model: model) })
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Toggle(language.localized("Lock Floating Lyrics"), isOn: $lyricsLocked)
            }
        }
        #endif

        #if os(visionOS)
        // A stable value brings the existing lyrics window forward on repeated opens.
        WindowGroup(language.localized("Floating Lyrics"), id: LyricsWindow.id, for: String.self) { _ in
            FloatingLyricsView(model: model)
                .task { await startIfNeeded() }
        } defaultValue: {
            LyricsWindow.currentPlayback
        }
        .windowResizability(.contentSize)
        #if os(visionOS)
        .windowStyle(.plain)
        .defaultWindowPlacement { _, _ in
            WindowPlacement(.utilityPanel)
        }
        #endif
        #endif
    }

    @MainActor
    private func startIfNeeded() async {
        #if os(macOS)
        appDelegate.model = model
        #endif
        _ = await Self.startedModel()
        if scenePhase == .active {
            await model.applicationDidBecomeActive()
        }
    }

    @MainActor
    static func startedModel() async -> AppModel {
        // A cold start from Siri and the library window must share one player and session.
        if startupTask == nil {
            startupTask = Task { await playbackModel.start() }
        }
        await startupTask?.value
        return playbackModel
    }
}

#if os(macOS)
@MainActor
private final class TelistenAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var isTerminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isTerminating { return .terminateLater }
        guard let model else { return .terminateNow }
        isTerminating = true
        let telegram = model.prepareToTerminate()
        Task.detached {
            await telegram.shutdown()
            // AppKit waits in modal-panel mode, which need not run MainActor tasks.
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                MainActor.assumeIsolated {
                    sender.reply(toApplicationShouldTerminate: true)
                }
            }
        }
        return .terminateLater
    }
}
#endif
