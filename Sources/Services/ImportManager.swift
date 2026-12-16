import Foundation
import AVFoundation
import UniformTypeIdentifiers
import SwiftUI

struct StagedImport: Identifiable {
    let id = UUID()
    let sourceURL: URL
    let name: String
    var title: String
    var artist: String
    var album: String
    var year: Int?
    var suggestedSongID: UUID?
    var linkToSongID: UUID?
    var statusName: String?
    var tagNames: [String] = []
    var versionName: String = "OG"
    var error: String?
}

@MainActor
final class ImportManager: ObservableObject {
    static let shared = ImportManager()

    @Published var isImporting = false
    @Published var progress: ImportProgress?
    @Published var message: String?
    @Published var staged: [StagedImport] = []
    @Published var showMassImport = false

    private var cancelRequested = false

    // Security-scoped URLs (folder picks use asCopy: false). Access stays open
    // from staging until the import is confirmed or cancelled, because the
    // staged files live inside the picked folder.
    private var heldScopes: [URL] = []

    private func holdScopes(for urls: [URL]) {
        for url in urls where url.startAccessingSecurityScopedResource() {
            heldScopes.append(url)
        }
    }

    func releaseScopes() {
        for url in heldScopes { url.stopAccessingSecurityScopedResource() }
        heldScopes.removeAll()
    }

    func cancelStaging() {
        cancelRequested = true
        staged = []
        progress = nil
        releaseScopes()
    }

    func cancelCurrentOperation() {
        cancelRequested = true
    }

    static let supportedExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "caf", "flac"]

    static var importableTypes: [UTType] {
        var types: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff, .appleProtectedMPEG4Audio]
        for raw in ["public.flac-audio", "org.xiph.flac", "com.apple.coreaudio-format", "public.aifc-audio"] {
            if let t = UTType(raw) { types.append(t) }
        }
        return types
    }

    // MARK: - Direkt-Import (einzeln/mehrere, Ordner-Inhalt)

    func importFiles(_ urls: [URL], into store: EraStore, linkTo song: Song? = nil, versionName: String = "OG") async {
        releaseScopes()
        holdScopes(for: urls)
        defer {
            progress = nil
            isImporting = false
            cancelRequested = false
            releaseScopes()
        }
        let targets = expandFolders(urls)
        cancelRequested = false
        isImporting = true
        var currentProgress = ImportProgress(phase: .importing, total: targets.count)
        progress = currentProgress

        var imported = 0, dupes = 0, relinked = 0
        var errors: [(String, String)] = []
        var touchedSongs: [UUID: Song] = [:]
        var cancelled = false

        for source in targets {
            if cancelRequested || Task.isCancelled {
                cancelled = true
                break
            }
            let name = source.lastPathComponent
            currentProgress.advance(to: name)
            progress = currentProgress

            let ext = source.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else {
                errors.append((name, String(localized: "Unsupported format")))
                currentProgress.finishOne()
                progress = currentProgress
                continue
            }
            do {
                let result = try await storeOne(
                    sourceURL: source,
                    ext: ext,
                    name: name,
                    into: store,
                    linkTo: song,
                    versionName: versionName,
                    save: false
                )
                switch result.outcome {
                case .imported:
                    imported += 1
                    if let s = result.song { touchedSongs[s.id] = s }
                case .duplicate:
                    dupes += 1
                case .relinked:
                    relinked += 1
                }
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                errors.append((name, error.localizedDescription))
            }
            currentProgress.finishOne()
            progress = currentProgress
        }

        if imported > 0 || relinked > 0 {
            store.save()
        }
        if imported > 0 {
            store.suggestPacksFromLibrary()
            SpotlightIndexer.update(songs: Array(touchedSongs.values))
        }
        message = summary(imported: imported, dupes: dupes, relinked: relinked, errors: errors, cancelled: cancelled)
    }

    /// relinked: bekannte Version (z.B. aus einem Backup), deren Audiodatei fehlte, hat ihre Datei zurueck.
    enum StoreOutcome { case imported, duplicate, relinked }

    struct StoreResult {
        let outcome: StoreOutcome
        let song: Song?
    }

    @discardableResult
    func storeOne(
        sourceURL: URL,
        ext: String,
        name: String,
        into store: EraStore,
        linkTo song: Song?,
        versionName: String,
        versionTitle: String? = nil,
        year: Int? = nil,
        statusName: String? = nil,
        tagNames: [String] = [],
        save: Bool = true
    ) async throws -> StoreResult {
        // Stream-friendly staging via FileManager.copyItem (avoids loading large WAV/FLAC files into RAM).
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
        try fm.copyItem(at: sourceURL, to: tmp)
        var tmpConsumed = false
        defer {
            if !tmpConsumed { try? fm.removeItem(at: tmp) }
        }

        guard let hashed = await AudioHasher.hash(url: tmp) else {
            throw NSError(domain: "EraImport", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Audio file could not be read")])
        }
        if cancelRequested || Task.isCancelled { throw CancellationError() }
        if let existing = try store.version(matchingHash: hashed.hash, duration: hashed.duration) {
            let targetURL = LibraryFiles.url(for: existing)
            if !fm.fileExists(atPath: targetURL.path) {
                try moveOrCopy(from: tmp, to: targetURL)
                tmpConsumed = true
                return StoreResult(outcome: .relinked, song: existing.song)
            }
            return StoreResult(outcome: .duplicate, song: existing.song)
        }

        let meta = await MetadataService.read(url: tmp)
        if cancelRequested || Task.isCancelled { throw CancellationError() }
        let versionID = UUID()
        let fileName = "\(versionID.uuidString).\(ext)"
        let destination = LibraryFiles.root.appendingPathComponent(fileName)
        try moveOrCopy(from: tmp, to: destination)
        tmpConsumed = true

        var artworkFile: String?
        if let art = meta.artworkData {
            let artName = "\(versionID.uuidString).img"
            try? art.write(to: LibraryFiles.artworkURL(artName), options: .atomic)
            artworkFile = artName
        }

        let version = SongVersion(name: versionName, fileName: fileName, pcmHash: hashed.hash, duration: hashed.duration, year: year ?? meta.year)
        version.id = versionID
        version.artworkFile = artworkFile

        let target: Song
        if let song {
            target = store.resolve(song)
            version.titleOverride = versionTitle
            version.sortIndex = (target.versions.map(\.sortIndex).max() ?? -1) + 1
            target.versions.append(version)
            version.song = target
        } else {
            target = Song(
                title: meta.title?.isEmpty == false ? meta.title! : fallbackTitle(from: name),
                artist: meta.artist ?? "",
                album: meta.album ?? "",
                era: meta.era ?? "",
                year: meta.year
            )
            target.trackNumber = meta.trackNumber
            target.discNumber = meta.discNumber
            target.versions.append(version)
            version.song = target
            target.primaryVersionID = version.id
            store.stageInsertSong(target)
        }
        if let statusName, let status = try? store.tag(named: statusName) {
            if !target.tags.contains(where: { $0.id == status.id }) { target.tags.append(status) }
        }
        for tagName in tagNames {
            let tag = store.makeTagDeferred(named: tagName)
            if !target.tags.contains(where: { $0.id == tag.id }) { target.tags.append(tag) }
        }
        if save { store.save() }
        return StoreResult(outcome: .imported, song: target)
    }

    private func moveOrCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            try fm.copyItem(at: source, to: destination)
            try? fm.removeItem(at: source)
        }
    }

    // MARK: - Massenimport (Staging + Vorschlaege, ein Durchgang - Spec 4)

    func stage(_ urls: [URL], existing songs: [Song]) async {
        if staged.isEmpty { releaseScopes() }
        holdScopes(for: urls)
        let targets = expandFolders(urls)
        cancelRequested = false
        var currentProgress = ImportProgress(phase: .staging, total: targets.count)
        progress = currentProgress
        defer {
            progress = nil
            cancelRequested = false
        }

        var items: [StagedImport] = []
        let candidates = songs.map { TitleCandidate(id: $0.id, title: $0.title, artist: $0.artist) }
        for source in targets {
            if cancelRequested || Task.isCancelled { break }
            let name = source.lastPathComponent
            currentProgress.advance(to: name)
            progress = currentProgress

            let ext = source.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else {
                var item = StagedImport(sourceURL: source, name: name, title: name, artist: "", album: "")
                item.error = String(localized: "Unsupported format")
                items.append(item)
                currentProgress.finishOne()
                progress = currentProgress
                continue
            }
            var item = StagedImport(sourceURL: source, name: name, title: fallbackTitle(from: name), artist: "", album: "")
            let meta = await MetadataService.read(url: source)
            if let t = meta.title, !t.isEmpty { item.title = t }
            item.artist = meta.artist ?? ""
            item.album = meta.album ?? ""
            item.year = meta.year
            if let hit = TitleMatching.suggest(title: item.title, artist: item.artist, in: candidates) {
                item.suggestedSongID = hit.id
                if let suggestedName = hit.versionName { item.versionName = suggestedName }
            }
            items.append(item)
            currentProgress.finishOne()
            progress = currentProgress
        }
        if !cancelRequested && !Task.isCancelled && !items.isEmpty {
            staged.append(contentsOf: items)
            showMassImport = true
        }
    }

    func confirmStaged(into store: EraStore, songs: [Song]) async {
        let items = staged
        staged = []
        cancelRequested = false
        isImporting = true
        defer {
            progress = nil
            isImporting = false
            cancelRequested = false
            releaseScopes()
        }

        let validItems = items.filter { $0.error == nil }
        var currentProgress = ImportProgress(phase: .importing, total: validItems.count)
        progress = currentProgress

        var imported = 0, dupes = 0, relinked = 0
        var errors: [(String, String)] = []
        var touchedSongs: [UUID: Song] = [:]
        var cancelled = false

        for item in validItems {
            if cancelRequested || Task.isCancelled {
                cancelled = true
                break
            }
            currentProgress.advance(to: item.name)
            progress = currentProgress

            do {
                let link = item.linkToSongID.flatMap { id in songs.first { $0.id == id } }
                let result = try await storeOne(
                    sourceURL: item.sourceURL,
                    ext: item.sourceURL.pathExtension.lowercased(),
                    name: item.name,
                    into: store,
                    linkTo: link,
                    versionName: item.versionName,
                    versionTitle: link.flatMap { TitleMatching.versionTitle(importing: item.title, songTitle: $0.title) },
                    year: item.year,
                    statusName: item.statusName,
                    tagNames: item.tagNames,
                    save: false
                )
                switch result.outcome {
                case .imported:
                    imported += 1
                    if let s = result.song { touchedSongs[s.id] = s }
                case .duplicate:
                    dupes += 1
                case .relinked:
                    relinked += 1
                }
            } catch is CancellationError {
                cancelled = true
                break
            } catch {
                errors.append((item.name, error.localizedDescription))
            }
            currentProgress.finishOne()
            progress = currentProgress
        }

        if imported > 0 || relinked > 0 {
            store.save()
        }
        if imported > 0 {
            store.suggestPacksFromLibrary()
            SpotlightIndexer.update(songs: Array(touchedSongs.values))
        }
        message = summary(imported: imported, dupes: dupes, relinked: relinked, errors: errors, cancelled: cancelled)
    }

    // MARK: - Hilfe

    func expandFolders(_ urls: [URL]) -> [URL] {
        var result: [URL] = []
        var queue = urls
        while let url = queue.popLast() {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                if let contents = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    queue.append(contentsOf: contents.filter { !$0.lastPathComponent.hasPrefix(".") })
                }
            } else if !url.lastPathComponent.hasPrefix(".") {
                result.append(url)
            }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func fallbackTitle(from fileName: String) -> String {
        URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
    }

    func importFilesForTest(_ urls: [URL], into store: EraStore) async -> String {
        var lines: [String] = []
        for source in expandFolders(urls) {
            let name = source.lastPathComponent
            let ext = source.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else {
                lines.append("\(name): SKIP Unsupported format")
                continue
            }
            do {
                let attrs = try FileManager.default.attributesOfItem(atPath: source.path)
                let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
                lines.append("\(name): size \(size) bytes")
                let hashed = await AudioHasher.hash(url: source)
                lines.append("\(name): hash=\(hashed == nil ? "NIL [\(AudioHasher.lastError)]" : "ok") duration=\(hashed?.duration ?? -1)")
                let result = try await storeOne(sourceURL: source, ext: ext, name: name, into: store, linkTo: nil, versionName: "OG")
                lines.append("\(name): \(result.outcome == .imported ? "IMPORTED" : "DUPE")")
            } catch {
                lines.append("\(name): ERROR \(error.localizedDescription)")
            }
        }
        let fileCount = (try? FileManager.default.contentsOfDirectory(atPath: LibraryFiles.root.path))?.count ?? -1
        lines.append("EraLibrary files: \(fileCount)")
        return lines.joined(separator: "\n")
    }

    private func summary(imported: Int, dupes: Int, relinked: Int = 0, errors: [(String, String)], cancelled: Bool = false) -> String? {
        var parts: [String] = []
        if imported > 0 { parts.append(String(localized: "\(imported) songs imported")) }
        if relinked > 0 { parts.append(String(localized: "\(relinked) missing audio files restored")) }
        if dupes > 0 { parts.append(String(localized: "\(dupes) files already in the library")) }
        if !errors.isEmpty {
            if errors.count == 1 {
                parts.append("\(errors[0].0): \(errors[0].1)")
            } else {
                let reasons = Dictionary(grouping: errors, by: { $0.1 }).map { "\($0.value.count)x \($0.key)" }.sorted()
                parts.append(String(localized: "\(errors.count) files not imported (\(reasons.joined(separator: ", ")))"))
            }
        }
        if cancelled { parts.append(String(localized: "Import cancelled")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
