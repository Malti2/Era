import Foundation
import SwiftData
import Combine
import os

// Persistenz hinter Repository-Protokollen (Spec 13.1): die App spricht nur mit
// den Protokollen, die SwiftData-Implementierung ist austauschbar (z.B. Sync spaeter).

protocol SongRepository {
    func insertSong(_ song: Song)
    func deleteSong(_ song: Song)
    func allSongs() throws -> [Song]
    func allVersions() throws -> [SongVersion]
    func version(matchingHash hash: String, duration: Double) throws -> SongVersion?
}

protocol TagRepository {
    func ensureStatusTags()
    func allTags() throws -> [Tag]
    func tag(named name: String) throws -> Tag?
    func makeTag(named name: String, scope: Tag.Scope, isStatus: Bool) -> Tag
    func deleteTag(_ tag: Tag)
}

protocol PackRepository {
    func insertPack(_ pack: Pack)
    func deletePack(_ pack: Pack)
    func allPacks() throws -> [Pack]
}

protocol PlaylistRepository {
    func insertPlaylist(_ playlist: Playlist)
    func deletePlaylist(_ playlist: Playlist)
    func allPlaylists() throws -> [Playlist]
    func appendEntry(song: Song, version: SongVersion?, to playlist: Playlist)
    func removeEntry(_ entry: PlaylistEntry, from playlist: Playlist)
}

enum Persistence {
    static let log = Logger(subsystem: "de.malte.era", category: "persistence")
    static let shared: ModelContainer = makeContainer()

    static func makeContainer(inMemory: Bool = false) -> ModelContainer {
        let schema = Schema([Song.self, SongVersion.self, Tag.self, Pack.self, Playlist.self, PlaylistEntry.self, PlayEvent.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: inMemory)
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            // Schema conflict (beta installs): back the store up before resetting,
            // never delete silently. The UI surfaces the reset once via the flag.
            let url = config.url
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let backup = url.deletingLastPathComponent().appendingPathComponent("EraStore-backup-\(stamp).sqlite")
            try? FileManager.default.moveItem(at: url, to: backup)
            try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("sqlite-wal"))
            try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("sqlite-shm"))
            let recovered = try? ModelContainer(for: schema, configurations: [config])
            if recovered != nil {
                UserDefaults.standard.set(true, forKey: "persistence.libraryWasReset")
                UserDefaults.standard.set(backup.lastPathComponent, forKey: "persistence.libraryResetBackup")
                return recovered!
            }
            // Restore failed too: put the backup back and stay in memory so the app keeps working.
            try? FileManager.default.moveItem(at: backup, to: url)
            let fallback = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            Persistence.log.error("store recovery failed, running in memory: \(error.localizedDescription)")
            UserDefaults.standard.set(true, forKey: "persistence.runningInMemory")
            do {
                return try ModelContainer(for: schema, configurations: [fallback])
            } catch {
                fatalError("Era: not even an in-memory store could be created: \(error)")
            }
        }
    }
}

@MainActor
final class EraStore: ObservableObject {
    let context: ModelContext

    init(context: ModelContext) {
        self.context = context
    }

    /// Set when a save fails, so the UI can tell the user once instead of losing edits silently.
    @Published var saveError: String?

    func save() {
        do {
            try context.save()
        } catch {
            Persistence.log.error("save failed: \(error.localizedDescription)")
            saveError = error.localizedDescription
        }
    }

    // The store owns its own ModelContext, while views hand in models fetched
    // through the SwiftUI environment context. Deleting a model that is not
    // registered in this context is a silent no-op, so every write re-resolves
    // the object here first.
    func resolve<T: PersistentModel>(_ model: T) -> T {
        context.model(for: model.persistentModelID) as? T ?? model
    }
}

extension EraStore: SongRepository {
    func insertSong(_ song: Song) { context.insert(song); save() }
    /// Inserts a song into the store context without saving immediately (for batch imports).
    func stageInsertSong(_ song: Song) { context.insert(song) }
    func deleteSong(_ song: Song) {
        let song = resolve(song)
        for playlist in (try? allPlaylists()) ?? [] {
            for entry in playlist.entries where entry.song?.id == song.id { context.delete(entry) }
        }
        let removedID = song.id
        for v in song.versions { VersionFiles.delete(version: v) }
        context.delete(song)
        save()
        SpotlightIndexer.remove(ids: [removedID])
    }
    func allSongs() throws -> [Song] { try context.fetch(FetchDescriptor<Song>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])) }
    func allVersions() throws -> [SongVersion] { try context.fetch(FetchDescriptor<SongVersion>()) }

    /// Moves every version from `source` under `target`, then removes the
    /// source Song identity. Playlist entries keep pointing at the moved
    /// version, but now resolve through the surviving target song.
    func mergeSongAsVersions(_ source: Song, into target: Song) {
        let source = resolve(source)
        let target = resolve(target)
        guard source.id != target.id else { return }

        var nextSortIndex = (target.versions.map(\.sortIndex).max() ?? -1) + 1
        for version in source.sortedVersions {
            source.versions.removeAll { $0.id == version.id }
            version.song = target
            version.sortIndex = nextSortIndex
            nextSortIndex += 1
            target.versions.append(version)
        }
        target.notes = VersionMarkers.mergedNotes(target.notes, source.notes)
        for tag in source.tags where !target.tags.contains(where: { $0.id == tag.id }) {
            target.tags.append(tag)
        }
        for playlist in (try? allPlaylists()) ?? [] {
            for entry in playlist.entries where entry.song?.id == source.id {
                entry.song = target
            }
        }
        let removedID = source.id
        context.delete(source)
        save()
        SpotlightIndexer.remove(ids: [removedID])
        SpotlightIndexer.update(songs: [target])
    }

    /// Renames a version; blank names are ignored. Returns whether anything changed.
    @discardableResult
    func renameVersion(_ version: SongVersion, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = resolve(version)
        guard !trimmed.isEmpty, trimmed != version.name else { return false }
        version.name = trimmed
        save()
        return true
    }

    /// Detaches a version from its song into a new song of its own. The last
    /// remaining version stays put. Returns the new song.
    @discardableResult
    func separateVersion(_ version: SongVersion) -> Song? {
        let version = resolve(version)
        guard let song = version.song, song.versions.count > 1 else { return nil }
        song.versions.removeAll { $0.id == version.id }
        let newSong = Song(title: version.displayTitle, artist: version.displayArtist, album: version.displayAlbum, era: song.era, year: version.year)
        newSong.versions.append(version)
        version.song = newSong
        newSong.primaryVersionID = version.id
        newSong.tags = song.tags
        context.insert(newSong)
        if song.primaryVersionID == version.id { song.primaryVersionID = song.sortedVersions.first?.id }
        // Entries that pointed at the moved version follow it to the new song.
        for playlist in (try? allPlaylists()) ?? [] {
            for entry in playlist.entries where entry.versionID == version.id && entry.song?.id == song.id {
                entry.song = newSong
            }
        }
        save()
        return newSong
    }

    /// Deletes one version and its files; the last remaining version is kept
    /// (delete the song instead). Playlist entries fall back to the primary version.
    func deleteVersion(_ version: SongVersion) {
        let version = resolve(version)
        guard let song = version.song, song.versions.count > 1 else { return }
        VersionFiles.delete(version: version)
        song.versions.removeAll { $0.id == version.id }
        if song.primaryVersionID == version.id { song.primaryVersionID = song.sortedVersions.first?.id }
        for playlist in (try? allPlaylists()) ?? [] {
            for entry in playlist.entries where entry.versionID == version.id { entry.versionID = nil }
        }
        context.delete(version)
        save()
    }

    func version(matchingHash hash: String, duration: Double) throws -> SongVersion? {
        // Hash ist der Primaerabgleich, Dauer das zweite Kriterium (Spec 13.3)
        // Nur die Treffer mit gleichem Hash laden statt der ganzen Bibliothek (Import ruft das pro Datei auf).
        let candidates = try context.fetch(FetchDescriptor<SongVersion>(predicate: #Predicate { $0.pcmHash == hash }))
        return candidates.first { abs($0.duration - duration) < 0.5 }
    }
}

extension EraStore: TagRepository {
    func ensureStatusTags() {
        let existing = (try? allTags()) ?? []
        for name in StatusTag.all where !existing.contains(where: { $0.name == name }) {
            context.insert(Tag(name: name, scope: .global, isStatus: true))
        }
        save()
    }
    func allTags() throws -> [Tag] { try context.fetch(FetchDescriptor<Tag>(sortBy: [SortDescriptor(\.name)])) }
    func tag(named name: String) throws -> Tag? { try allTags().first { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame } }
    func makeTag(named name: String, scope: Tag.Scope = .personal, isStatus: Bool = false) -> Tag {
        if let existing = try? tag(named: name) { return existing }
        let tag = Tag(name: name, scope: scope, isStatus: isStatus)
        context.insert(tag); save()
        return tag
    }
    /// Finds or inserts a tag without saving immediately (for batch imports).
    func makeTagDeferred(named name: String, scope: Tag.Scope = .personal, isStatus: Bool = false) -> Tag {
        if let existing = try? tag(named: name) { return existing }
        let tag = Tag(name: name, scope: scope, isStatus: isStatus)
        context.insert(tag)
        return tag
    }
    func deleteTag(_ tag: Tag) { context.delete(resolve(tag)); save() }
}

extension EraStore {
    /// Verworfene Pack-Vorschlaege (UserDefaults, kein Schema-Eingriff noetig).
    private static let dismissedKey = "dismissedPackSuggestionNames"

    func suggestPacksFromLibrary() {
        guard let songs = try? allSongs(), !songs.isEmpty,
              let packs = try? allPacks(), let tags = try? allTags() else { return }
        var existingNames = Set(packs.map { $0.name.lowercased() })
        existingNames.formUnion(UserDefaults.standard.stringArray(forKey: EraStore.dismissedKey) ?? [])
        // Das dynamische "Favorites"-Pack existiert immer - kein doppelter Vorschlag
        let dynamicNames: Set<String> = ["favoriten", "favorite", "meistgespielt", "recently added"]
        for tag in tags {
            let count = songs.filter { $0.tags.contains { $0.id == tag.id } }.count
            guard count >= 2,
                  !existingNames.contains(tag.name.lowercased()),
                  !dynamicNames.contains(tag.name.lowercased()) else { continue }
            let pack = Pack(name: tag.name, tagIDs: tag.isStatus ? [] : [tag.id],
                            statusNames: tag.isStatus ? [tag.name] : [], confirmed: false)
            context.insert(pack)
        }
        save()
    }
}

extension EraStore: PackRepository {
    func insertPack(_ pack: Pack) { context.insert(pack); save() }
    func deletePack(_ pack: Pack) { context.delete(resolve(pack)); save() }
    /// Verwirft einen Pack-Vorschlag dauerhaft - erscheint beim naechsten Start nicht erneut.
    func dismissPackSuggestion(_ pack: Pack) {
        var dismissed = UserDefaults.standard.stringArray(forKey: EraStore.dismissedKey) ?? []
        let name = pack.name.lowercased()
        if !dismissed.contains(name) {
            dismissed.append(name)
            UserDefaults.standard.set(dismissed, forKey: EraStore.dismissedKey)
        }
        context.delete(pack)
        save()
    }
    func allPacks() throws -> [Pack] { try context.fetch(FetchDescriptor<Pack>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])) }
}

extension EraStore: PlaylistRepository {
    func insertPlaylist(_ playlist: Playlist) { context.insert(playlist); save() }
    func deletePlaylist(_ playlist: Playlist) { context.delete(resolve(playlist)); save() }
    func allPlaylists() throws -> [Playlist] { try context.fetch(FetchDescriptor<Playlist>(sortBy: [SortDescriptor(\.dateAdded, order: .reverse)])) }
    func appendEntry(song: Song, version: SongVersion?, to playlist: Playlist) {
        let playlist = resolve(playlist)
        // One entry per song: duplicates are refused here and hidden in the UI.
        guard !playlist.entries.contains(where: { $0.song?.id == song.id }) else { return }
        let entry = PlaylistEntry(position: (playlist.entries.map(\.position).max() ?? -1) + 1, song: resolve(song), versionID: version?.id)
        entry.playlist = playlist
        context.insert(entry); save()
    }
    func removeEntry(_ entry: PlaylistEntry, from playlist: Playlist) {
        let playlist = resolve(playlist)
        playlist.entries.removeAll { $0.id == entry.id }
        context.delete(resolve(entry))
        for (index, rest) in playlist.sortedEntries.enumerated() { rest.position = index }
        save()
    }

    /// Adds songs in the given order, skipping ones already in the playlist.
    /// Returns how many were actually added.
    @discardableResult
    func addSongs(_ songs: [Song], to playlist: Playlist) -> Int {
        let playlist = resolve(playlist)
        var added = 0
        for song in songs where !playlist.entries.contains(where: { $0.song?.id == song.id }) {
            let song = resolve(song)
            let entry = PlaylistEntry(position: (playlist.entries.map(\.position).max() ?? -1) + 1, song: song, versionID: song.primaryVersion?.id)
            entry.playlist = playlist
            context.insert(entry)
            added += 1
        }
        if added > 0 { save() }
        return added
    }

    /// Creates a playlist, optionally pre-filled. Blank names are refused.
    @discardableResult
    func createPlaylist(named name: String, songs: [Song] = []) -> Playlist? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let playlist = Playlist(name: trimmed)
        context.insert(playlist)
        addSongs(songs, to: playlist)
        save()
        return playlist
    }

    /// Renames a playlist; blank names are ignored. Returns whether anything changed.
    @discardableResult
    func renamePlaylist(_ playlist: Playlist, to name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let playlist = resolve(playlist)
        guard !trimmed.isEmpty, trimmed != playlist.name else { return false }
        playlist.name = trimmed
        save()
        return true
    }

    /// Reorders the full, unfiltered entry list (offsets as shown in the list).
    func moveEntries(in playlist: Playlist, from source: IndexSet, to destination: Int) {
        let playlist = resolve(playlist)
        let reordered = Reordering.move(playlist.sortedEntries, from: source, to: destination)
        for (index, entry) in reordered.enumerated() where entry.position != index { entry.position = index }
        save()
    }

    func resetEverything() {
        for song in (try? allSongs()) ?? [] { for version in song.versions { VersionFiles.delete(version: version) } }
        try? FileManager.default.removeItem(at: LibraryFiles.root)
        for entry in (try? context.fetch(FetchDescriptor<PlaylistEntry>())) ?? [] { context.delete(entry) }
        for playlist in (try? allPlaylists()) ?? [] { context.delete(playlist) }
        for pack in (try? allPacks()) ?? [] { context.delete(pack) }
        for song in (try? allSongs()) ?? [] { context.delete(song) }
        for tag in (try? allTags()) ?? [] { context.delete(tag) }
        for event in (try? context.fetch(FetchDescriptor<PlayEvent>())) ?? [] { context.delete(event) }
        save()
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "de.malte.era")
        SpotlightIndexer.clearAll()
    }
}

// MARK: - Dateiablage (App-Container, relativer Pfad + Hash - Spec 13.2)

enum LibraryFiles {
    static var root: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("EraLibrary", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static var artworkDir: URL {
        let url = root.appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static func url(for version: SongVersion) -> URL { root.appendingPathComponent(version.fileName) }
    static func artworkURL(_ file: String) -> URL { artworkDir.appendingPathComponent(file) }

    static func librarySizeText() -> String {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let art = (try? FileManager.default.contentsOfDirectory(at: artworkDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let total = (files + art).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        if total == 0 { return "0 KB" }
        return ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
    }
}

enum VersionFiles {
    static func delete(version: SongVersion) {
        try? FileManager.default.removeItem(at: LibraryFiles.url(for: version))
        if let art = version.artworkFile {
            try? FileManager.default.removeItem(at: LibraryFiles.artworkURL(art))
            ArtworkCache.evict(art)
        }
    }
}
