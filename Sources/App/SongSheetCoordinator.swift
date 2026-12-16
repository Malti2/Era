import SwiftUI

// Zentraler Koordinator fuer Sheets aus Kontextmenues (VersionDrawer, ShareSheet):
// Sheets innerhalb von .contextMenu verschwinden mit dem Menue, deshalb haengen sie
// einmal zentral an ContentView.
@MainActor
final class SongSheetCoordinator: ObservableObject {
    @Published var drawerSong: Song?
    @Published var shareItem: ShareItem?

    func presentVersionDrawer(for song: Song) {
        drawerSong = song
    }

    func presentShare(url: URL) {
        shareItem = ShareItem(url: url)
    }
}
