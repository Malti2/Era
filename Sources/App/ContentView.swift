import SwiftUI
import SwiftData
import CoreSpotlight

enum AppScreen: String {
    case home, packs, library, search
}

struct ContentView: View {
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var store: EraStore
    @EnvironmentObject private var playlistPicker: PlaylistPickerCoordinator
    @EnvironmentObject private var libraryActions: LibraryActionCoordinator
    @EnvironmentObject private var songSheets: SongSheetCoordinator
    @State private var selection: AppScreen = .home
    @AppStorage(AppSettings.librarySectionKey) private var librarySectionRaw = LibrarySection.songs.rawValue
    @State private var showNowPlaying = false
    @State private var showOnboarding = false
    @State private var showStats = false
    @StateObject private var launchUpdater = UpdateService()
    @State private var showUpdatePrompt = false
    @AppStorage(AppSettings.hasOnboardedKey) private var hasOnboarded = false
    @State private var showResetNotice = false
    @State private var restoreMessage: String?
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--era-library") { _selection = State(initialValue: .library) }
        else if args.contains("--era-packs") { _selection = State(initialValue: .packs) }
        else if args.contains("--era-search") { _selection = State(initialValue: .search) }
        if args.contains("--era-player") { _showNowPlaying = State(initialValue: true) }
        if args.contains("--era-onboarding") { _showOnboarding = State(initialValue: true) }
        if args.contains("--era-update-demo") { _showUpdatePrompt = State(initialValue: true) }
    }

    var body: some View {
        TabView(selection: $selection) {
            Tab(String(localized: "Home"), systemImage: "house.fill", value: .home) {
                HomeView(showNowPlaying: $showNowPlaying)
            }
            Tab(String(localized: "Collections"), systemImage: "square.stack.fill", value: .packs) {
                PacksView(showNowPlaying: $showNowPlaying)
            }
            Tab(String(localized: "Library"), systemImage: "music.note.house.fill", value: .library) {
                LibraryView(showNowPlaying: $showNowPlaying)
            }
            Tab(String(localized: "Search"), systemImage: "magnifyingglass", value: .search, role: .search) {
                SearchView(showNowPlaying: $showNowPlaying)
            }
        }
        .eraAdaptiveTabs()
        .background {
            // ⌘F springt in die Suche (iPad/Mac mit Tastatur)
            Button("") { selection = .search }.keyboardShortcut("f", modifiers: .command)
                .hidden().accessibilityHidden(true)
        }
        .eraTabMinimize()
        .modifier(MiniPlayerAccessory(isVisible: player.current != nil && !showNowPlaying, open: { showNowPlaying = true }))
        .sheet(isPresented: $showNowPlaying) { NowPlayingView() }
        .sheet(isPresented: $showStats) { NavigationStack { StatsView() } }
        .sheet(isPresented: $playlistPicker.isPresented) { PlaylistPickerSheet(songs: playlistPicker.songs) }
        .sheet(item: $songSheets.drawerSong) { song in VersionDrawer(song: song) }
        .sheet(item: $songSheets.shareItem) { item in ShareSheet(items: [item.url]) }
        .sheet(isPresented: $showUpdatePrompt) {
            let demoRelease = UpdateService.Release(
                version: "27.0.3", notes: "Preview of the update drawer.",
                ipaURL: URL(string: "https://github.com/Malti2/Era/releases/latest")!,
                ipaName: "Era-unsigned.ipa")
            UpdatePromptView(
                currentVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?",
                release: launchUpdater.presentedRelease ?? demoRelease,
                updater: launchUpdater)
        }
        .task {
            let args = ProcessInfo.processInfo.arguments
            guard !args.contains("--era-demo"), !args.contains("--era-update-demo"), hasOnboarded else { return }
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
            await launchUpdater.check(currentVersion: version)
            if let release = launchUpdater.availableRelease,
               UserDefaults.standard.string(forKey: "updates.snoozedVersion") != release.version { showUpdatePrompt = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .eraSwitchScreen)) { note in
            if let raw = note.userInfo?["screen"] as? String, let screen = AppScreen(rawValue: raw) { selection = screen }
        }
        // Cmd+O / Cmd+N: Observer leben hier (ContentView ist immer gemountet), nicht erst
        // in LibraryView - der Import und der Playlist-Dialog greifen sofort, auch wenn
        // die Library in der Session noch nie offen war.
        .onReceive(NotificationCenter.default.publisher(for: .eraImportMusic)) { _ in
            selection = .library
            libraryActions.requestImport()
        }
        .onReceive(NotificationCenter.default.publisher(for: .eraNewPlaylist)) { _ in
            selection = .library
            librarySectionRaw = LibrarySection.playlists.rawValue
            libraryActions.requestNewPlaylist()
        }
        .onOpenURL { url in
            guard url.scheme == "era" else { return }
            switch url.host {
            case "resume":
                player.resumeOrPlay()
            case "stats":
                showStats = true
            case "song":
                let idString = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if let uuid = UUID(uuidString: idString), let song = findSong(uuid), let v = song.primaryVersion {
                    player.play(v, from: [v])
                    showNowPlaying = true
                }
            default:
                break
            }
        }
        .sheet(isPresented: $showOnboarding) { OnboardingView() }
        .overlay(alignment: .top) { playbackErrorToast.animation(.easeInOut(duration: 0.25), value: player.playbackError) }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                player.persistSession()
                AutoBackupService.runIfDue(store: store)
            }
        }
        .alert(String(localized: "Library Was Reset"), isPresented: $showResetNotice) {
            if let latest = AutoBackupService.files().first {
                Button(String(localized: "Restore Latest Backup")) {
                    UserDefaults.standard.set(false, forKey: "persistence.libraryWasReset")
                    do {
                        let summary = try AutoBackupService.restore(latest, into: store)
                        restoreMessage = LibraryToolsView.message(for: summary)
                    } catch let error as BackupError {
                        restoreMessage = LibraryToolsView.message(for: error)
                    } catch {
                        restoreMessage = error.localizedDescription
                    }
                }
            }
            Button(String(localized: "OK")) { UserDefaults.standard.set(false, forKey: "persistence.libraryWasReset") }
        } message: {
            Text(String(localized: "Your library database could not be migrated and was reset. A backup of the old database was kept in the app container. Your audio files are still in Files and can be re-imported."))
        }
        .alert(String(localized: "Restore Finished"), isPresented: Binding(get: { restoreMessage != nil }, set: { if !$0 { restoreMessage = nil } })) {
            Button(String(localized: "OK")) { restoreMessage = nil }
        } message: {
            Text(restoreMessage ?? "")
        }
        .alert(String(localized: "Saving Failed"), isPresented: Binding(get: { store.saveError != nil }, set: { if !$0 { store.saveError = nil } })) {
            Button(String(localized: "OK")) { store.saveError = nil }
        } message: {
            Text(String(localized: "Your last change could not be saved. Free up storage space and try again.") + "\n" + (store.saveError ?? ""))
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            guard let idString = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                  let uuid = UUID(uuidString: idString),
                  let song = findSong(uuid) else { return }
            if let v = song.primaryVersion { player.play(v, from: [v]) }
            showNowPlaying = true
        }
        .onAppear {
            let args = ProcessInfo.processInfo.arguments
            // Erste Start: Einfuehrung zeigen (Screenshot-Modus ausgenommen)
            if !hasOnboarded && !args.contains("--era-demo") { showOnboarding = true }
            if !args.contains("--era-demo") && !args.contains("--era-player") { player.restoreSession() }
            if !args.contains("--era-demo"), UserDefaults.standard.bool(forKey: "persistence.libraryWasReset") { showResetNotice = true }
            if args.contains("--era-player"), player.current == nil {
                if args.contains("--era-queue") {
                    // Queue-Screenshot: alle Songs als Queue
                    if let songs = try? modelContext.fetch(FetchDescriptor<Song>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])),
                       let first = songs.first, let v = first.primaryVersion {
                        player.play(v, from: songs.compactMap(\.primaryVersion))
                    }
                } else if let first = firstSong(), let v = first.primaryVersion {
                    player.play(v, from: [v])
                }
            }
        }
    }

    @ViewBuilder private var playbackErrorToast: some View {
        if let message = player.playbackError {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.medium))
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .eraGlassRect(16)
                .padding(.horizontal, 16).padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(8))
                    withAnimation { player.playbackError = nil }
                }
                .onTapGesture { withAnimation { player.playbackError = nil } }
                .accessibilityAddTraits(.isButton)
                .accessibilityHint(Text("Dismiss"))
                .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private func findSong(_ uuid: UUID) -> Song? {
        var descriptor = FetchDescriptor<Song>(predicate: #Predicate { $0.id == uuid })
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }

    private func firstSong() -> Song? {
        var descriptor = FetchDescriptor<Song>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])
        descriptor.fetchLimit = 1
        return try? modelContext.fetch(descriptor).first
    }
}

// Mini-Player ueber der Tab-Leiste: nativ als Bottom-Accessory ab iOS 26.1,
// darunter als eigene Leiste ueber safeAreaInset.
private struct MiniPlayerAccessory: ViewModifier {
    let isVisible: Bool
    let open: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: isVisible) {
                MiniPlayer(open: open)
            }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                if isVisible {
                    MiniPlayer(open: open)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                }
            }
        }
    }
}
