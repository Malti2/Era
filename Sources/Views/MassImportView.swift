import SwiftUI
import SwiftData

// Massenimport (Spec 4): viele Dateien auf einmal, Zuordnung und Tagging direkt
// in der Liste, ein Durchgang zum Bestaetigen. Traegt auch Bulk-Tagging.
struct MassImportView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: EraStore
    @EnvironmentObject private var importer: ImportManager
    @Query private var songs: [Song]
    @Query private var tags: [Tag]

    @State private var bulkStatus: String = ""
    @State private var bulkTag = ""
    @State private var showFilePicker = false
    @State private var pickerTarget: PickerTarget?

    private struct PickerTarget: Identifiable {
        let id: UUID
    }

    private var statusNames: [String] { tags.filter { $0.isStatus }.map(\.name) }
    private var validCount: Int { importer.staged.filter { $0.error == nil }.count }
    private var pendingSuggestionCount: Int {
        importer.staged.filter { $0.error == nil && $0.suggestedSongID != nil && $0.linkToSongID == nil }.count
    }

    var body: some View {
        NavigationStack {
            List {
                if let progress = importer.progress {
                    progressSection(progress)
                }

                Section {
                    Button { showFilePicker = true } label: {
                        Label("Add Files", systemImage: "plus")
                    }
                    .disabled(importer.progress != nil)
                }

                if !importer.staged.isEmpty {
                    Section("For All") {
                        Picker("Status", selection: $bulkStatus) {
                            Text("No Status").tag("")
                            ForEach(statusNames, id: \.self) { Text($0).tag($0) }
                        }
                        HStack {
                            TextField("Tag for All", text: $bulkTag)
                            Button {
                                applyBulk()
                            } label: { Image(systemName: "arrow.down.circle.fill") }
                            .accessibilityLabel("Apply to All")
                            .disabled(bulkTag.trimmingCharacters(in: .whitespaces).isEmpty && bulkStatus.isEmpty)
                        }
                        if pendingSuggestionCount >= 2 {
                            Button {
                                acceptAllSuggestions()
                            } label: {
                                HStack {
                                    Label("Link All Suggestions", systemImage: "link.badge.plus")
                                    Spacer()
                                    Text("\(pendingSuggestionCount)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    Section("\(importer.staged.count) files") {
                        ForEach($importer.staged) { $item in
                            stagedRow($item)
                        }
                        .onDelete { importer.staged.remove(atOffsets: $0) }
                    }
                }
            }
            .navigationTitle("Bulk Import")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { importer.cancelStaging(); dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Import (\(validCount))") {
                        Task {
                            await importer.confirmStaged(into: store, songs: songs)
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(validCount == 0 || importer.progress != nil)
                }
            }
            .sheet(isPresented: $showFilePicker) {
                DocumentPicker(contentTypes: ImportManager.importableTypes) { urls in
                    showFilePicker = false
                    Task { await importer.stage(urls, existing: songs) }
                } onCancel: { showFilePicker = false }
            }
            .sheet(item: $pickerTarget) { target in
                if let index = importer.staged.firstIndex(where: { $0.id == target.id }) {
                    MassImportSongPickerView(
                        songs: songs,
                        suggestedID: $importer.staged[index].suggestedSongID,
                        selectedID: $importer.staged[index].linkToSongID
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func progressSection(_ progress: ImportProgress) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(progress.phase == .staging ? "Preparing files…" : "Importing…")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(progress.completed) / \(progress.total)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: progress.fraction)
                if !progress.currentFile.isEmpty {
                    Text(progress.currentFile)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Button("Stop Import", role: .destructive) {
                    importer.cancelCurrentOperation()
                }
                .font(.caption.weight(.medium))
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func stagedRow(_ item: Binding<StagedImport>) -> some View {
        let value = item.wrappedValue
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(value.title).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                if let error = value.error {
                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(1)
                }
            }
            Text(value.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            if value.error == nil {
                HStack(spacing: 8) {
                    Button {
                        pickerTarget = PickerTarget(id: value.id)
                    } label: {
                        Label(linkLabel(value), systemImage: "link")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)

                    if value.linkToSongID != nil {
                        Menu {
                            ForEach(VersionPreset.all, id: \.self) { preset in
                                Button(preset) { item.versionName.wrappedValue = preset }
                            }
                        } label: {
                            Text(value.versionName)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Color(.tertiarySystemFill), in: .capsule)
                        }
                    }
                }
                if value.statusName != nil || !value.tagNames.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            if let status = value.statusName, !status.isEmpty {
                                Button {
                                    item.statusName.wrappedValue = nil
                                } label: {
                                    Label(status, systemImage: "xmark")
                                        .labelStyle(.titleOnly)
                                        .font(.caption2.weight(.medium))
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.16), in: .capsule)
                                }
                                .buttonStyle(.plain)
                            }
                            ForEach(value.tagNames, id: \.self) { tag in
                                Button {
                                    item.tagNames.wrappedValue.removeAll { $0 == tag }
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(tag)
                                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                                    }
                                    .font(.caption2)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Color(.tertiarySystemFill), in: .capsule)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                if let suggested = value.suggestedSongID, value.linkToSongID == nil,
                   let match = songs.first(where: { $0.id == suggested }) {
                    Button {
                        item.linkToSongID.wrappedValue = match.id
                    } label: {
                        Text("Does this belong to “\(match.title)”? Tap to link it")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func linkLabel(_ item: StagedImport) -> String {
        if let id = item.linkToSongID, let song = songs.first(where: { $0.id == id }) {
            return "Version of “\(song.title)”"
        }
        return "New Song"
    }

    private func applyBulk() {
        let status = bulkStatus
        let tagName = bulkTag.trimmingCharacters(in: .whitespaces)
        for i in importer.staged.indices where importer.staged[i].error == nil {
            if !status.isEmpty { importer.staged[i].statusName = status }
            if !tagName.isEmpty && !importer.staged[i].tagNames.contains(tagName) {
                importer.staged[i].tagNames.append(tagName)
            }
        }
        bulkTag = ""
    }

    private func acceptAllSuggestions() {
        for i in importer.staged.indices where importer.staged[i].error == nil {
            if importer.staged[i].linkToSongID == nil, let suggested = importer.staged[i].suggestedSongID {
                importer.staged[i].linkToSongID = suggested
            }
        }
    }
}

/// Searchable song picker sheet for linking a staged import file as a version of an existing song.
struct MassImportSongPickerView: View {
    let songs: [Song]
    @Binding var suggestedID: UUID?
    @Binding var selectedID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var candidates: [ImportSongPickerFilter.Candidate] {
        songs.map {
            ImportSongPickerFilter.Candidate(id: $0.id, title: $0.title, artist: $0.displayArtist, album: $0.album)
        }
    }

    private var filtered: [ImportSongPickerFilter.Candidate] {
        ImportSongPickerFilter.filter(candidates, query: query, suggestedID: suggestedID)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        selectedID = nil
                        suggestedID = nil
                        dismiss()
                    } label: {
                        HStack {
                            Label("New Song", systemImage: "plus.circle")
                                .foregroundStyle(.primary)
                            Spacer()
                            if selectedID == nil {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                Section {
                    if filtered.isEmpty {
                        Text("No matching songs")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(filtered) { item in
                            Button {
                                selectedID = item.id
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(item.title)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            if item.id == suggestedID {
                                                Text("Suggested")
                                                    .font(.caption2.weight(.semibold))
                                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                                    .background(Color.accentColor.opacity(0.16), in: .capsule)
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                        }
                                        Text(item.album.isEmpty ? item.artist : "\(item.artist) · \(item.album)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if selectedID == item.id {
                                        Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: Text("Search songs"))
            .navigationTitle("Choose Song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}
