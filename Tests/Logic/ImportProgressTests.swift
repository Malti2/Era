import XCTest
@testable import Era

final class ImportProgressTests: XCTestCase {
    func testProgressClampsBoundsAndComputesFraction() {
        let empty = ImportProgress(phase: .staging, completed: 5, total: 0)
        XCTAssertEqual(empty.total, 0)
        XCTAssertEqual(empty.completed, 0)
        XCTAssertEqual(empty.fraction, 0)
        XCTAssertFalse(empty.isFinished)

        var progress = ImportProgress(phase: .importing, completed: -2, total: 4)
        XCTAssertEqual(progress.completed, 0)
        XCTAssertEqual(progress.fraction, 0)
        XCTAssertFalse(progress.isFinished)

        progress.advance(to: "track1.flac")
        XCTAssertEqual(progress.currentFile, "track1.flac")

        progress.finishOne()
        XCTAssertEqual(progress.completed, 1)
        XCTAssertEqual(progress.fraction, 0.25, accuracy: 0.0001)

        progress.finishOne()
        progress.finishOne()
        progress.finishOne()
        XCTAssertTrue(progress.isFinished)
        XCTAssertEqual(progress.fraction, 1.0, accuracy: 0.0001)

        // Extra finishOne stays clamped at total.
        progress.finishOne()
        XCTAssertEqual(progress.completed, 4)
    }

    func testSongPickerFilterPinsSuggestionAndMatchesMultiWordQuery() {
        let idA = UUID()
        let idB = UUID()
        let idC = UUID()
        let candidates = [
            ImportSongPickerFilter.Candidate(id: idC, title: "Zebra Demo", artist: "Nova", album: "Unreleased"),
            ImportSongPickerFilter.Candidate(id: idA, title: "Alpha", artist: "Beta", album: "First EP"),
            ImportSongPickerFilter.Candidate(id: idB, title: "Café Nights", artist: "Élan", album: "Late Sessions")
        ]

        // Empty query: suggested song pinned first, rest alphabetical.
        let all = ImportSongPickerFilter.filter(candidates, query: "", suggestedID: idC)
        XCTAssertEqual(all.map(\.id), [idC, idA, idB])

        // Case + diacritic insensitive multi-word match across title & album.
        let cafe = ImportSongPickerFilter.filter(candidates, query: "cafe sessions", suggestedID: idC)
        XCTAssertEqual(cafe.map(\.id), [idB])

        // Artist match.
        let byArtist = ImportSongPickerFilter.filter(candidates, query: "beta", suggestedID: nil)
        XCTAssertEqual(byArtist.map(\.id), [idA])

        // No match returns empty.
        let none = ImportSongPickerFilter.filter(candidates, query: "nonexistent", suggestedID: idC)
        XCTAssertTrue(none.isEmpty)
    }
}
