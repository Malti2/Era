import Foundation

/// Progress state for staging or importing a batch of audio files.
struct ImportProgress: Equatable, Sendable {
    enum Phase: String, Equatable, Sendable {
        case staging
        case importing
    }

    let phase: Phase
    var completed: Int
    let total: Int
    var currentFile: String

    init(phase: Phase, completed: Int = 0, total: Int, currentFile: String = "") {
        self.phase = phase
        let clampedTotal = max(0, total)
        self.total = clampedTotal
        self.completed = min(max(0, completed), clampedTotal)
        self.currentFile = currentFile
    }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }

    var isFinished: Bool {
        total > 0 && completed >= total
    }

    mutating func advance(to fileName: String) {
        currentFile = fileName
    }

    mutating func finishOne() {
        completed = min(completed + 1, total)
    }
}

/// Pure helper for searching songs in the MassImport song picker.
enum ImportSongPickerFilter {
    struct Candidate: Equatable, Identifiable, Sendable {
        let id: UUID
        let title: String
        let artist: String
        let album: String
    }

    /// Returns candidates matching `query` (case/diacritic-insensitive across title, artist, album),
    /// with `suggestedID` pinned first when present in the filtered results.
    static func filter(
        _ candidates: [Candidate],
        query: String,
        suggestedID: UUID? = nil
    ) -> [Candidate] {
        let terms = query
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)

        let matched: [Candidate]
        if terms.isEmpty {
            matched = candidates
        } else {
            matched = candidates.filter { item in
                let haystack = "\(item.title) \(item.artist) \(item.album)"
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                return terms.allSatisfy { haystack.contains($0) }
            }
        }

        return matched.sorted { lhs, rhs in
            if let suggestedID {
                if lhs.id == suggestedID && rhs.id != suggestedID { return true }
                if rhs.id == suggestedID && lhs.id != suggestedID { return false }
            }
            let titleCmp = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            return lhs.artist.localizedCaseInsensitiveCompare(rhs.artist) == .orderedAscending
        }
    }
}
