import SwiftUI
import UniformTypeIdentifiers

struct MusePlaylistActions: View {
    @EnvironmentObject private var store: MusePlaylists
    let songs: [Song]
    var body: some View {
        let favorites = Set(store.library.favorites)
        Button(L10n.text(songs.allSatisfy { favorites.contains($0.id) } ? "lists.unfavorite" : "lists.favorite")) {
            store.toggleFavorites(songs)
        }
        if !store.library.lists.isEmpty {
            Menu(L10n.text("lists.addTo")) {
                ForEach(store.library.lists) { list in
                    Button(list.name) { store.edit(list.id) { $0.tracks += songs.map(\.id) } }
                }
            }
        }
    }
}

struct MusePlaylistsView: View {
    @EnvironmentObject private var store: MusePlaylists
    @EnvironmentObject private var model: MuseModel
    @EnvironmentObject private var lan: LANAudio
    let query: String
    @State private var selected: UUID?
    @State private var draft: NamedPlaylist?
    @State private var deleting = false
    @State private var indexed: [String: Song] = [:]
    @State private var transferring = false

    private var list: NamedPlaylist? { store.library.lists.first { $0.id == selected } }
    private var ids: [String] { list?.tracks ?? store.library.favorites }
    private var queue: [Song] { [model.current].compactMap { $0 } + model.upcoming }
    private struct IndexKey: Equatable {
        let local: UInt64
        let remote: [UUID]
    }

    var body: some View {
        let peers = Set(lan.trusted.keys).union([lan.activeLibrary].compactMap { $0 }).sorted()
        let catalogs = peers.compactMap(lan.index)
        VStack(alignment: .leading) {
            HStack {
                Picker(L10n.text("lists.title"), selection: $selected) {
                    Text(L10n.text("lists.favorites")).tag(nil as UUID?)
                    ForEach(store.library.lists) { Text($0.name).tag(Optional($0.id)) }
                }
                Menu {
                    Button(L10n.text("lists.new")) { draft = NamedPlaylist(name: "", tracks: []) }
                    Button(L10n.text("lists.saveQueue")) { draft = NamedPlaylist(name: "", tracks: queue.map(\.id)) }
                        .disabled(queue.isEmpty)
                    if let list {
                        Button(L10n.text("lists.rename")) { draft = list }
                        Button(L10n.text("common.remove"), role: .destructive) { deleting = true }
                    }
                    Divider()
                    Button(L10n.text("lists.import")) { readFile() }
                    Button(L10n.text("lists.export")) { writeFile() }
                        .disabled(ids.contains { indexed[$0]?.url.isFileURL == false })
                } label: { Label(L10n.text("lists.manage"), systemImage: "ellipsis.circle") }
                .disabled(transferring)
                if transferring { ProgressView().controlSize(.small) }
                Spacer()
            }
            .padding([.horizontal, .top])
            let entries = ids.enumerated().filter { _, id in
                guard !query.isEmpty else { return true }
                guard let song = indexed[id] else { return id.localizedStandardContains(query) }
                return [song.museTitle, song.museArtist, song.museAlbum].contains { $0.localizedStandardContains(query) }
            }
            if entries.isEmpty && !query.isEmpty { MuseNoResults() }
            else if entries.isEmpty {
                ContentUnavailableView(L10n.text("lists.empty"), systemImage: "music.note.list")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(entries, id: \.offset) { offset, id in
                    HStack {
                        if let song = indexed[id] {
                            Button { play(from: offset) } label: { Image(systemName: "play.fill") }
                                .accessibilityLabel(L10n.text("tracks.playFrom"))
                            Text(song.museTitle)
                            MuseFormatBadge(song: song)
                            Text(song.museArtist).foregroundStyle(.secondary)
                        } else {
                            Label(L10n.text("lists.unavailable", id), systemImage: "exclamationmark.triangle")
                        }
                        Spacer()
                        Menu {
                            Button(L10n.text("queue.up")) { move(offset, by: -1) }.disabled(offset == 0)
                            Button(L10n.text("queue.down")) { move(offset, by: 1) }.disabled(offset + 1 == ids.count)
                            Button(L10n.text("common.remove"), role: .destructive) { change { $0.remove(at: offset) } }
                        } label: { Image(systemName: "ellipsis") }.fixedSize()
                    }
                }
            }
        }
        .task(id: peers) { for peer in peers { lan.loadCached(peer) } }
        .task(id: IndexKey(local: model.libraryRevision, remote: catalogs.map(\.search.id))) {
            let tracks = model.tracks
            let result = await Task.detached(priority: .utility) {
                let all = tracks + catalogs.flatMap { $0.albums.flatMap(\.songs) }
                return Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }.value
            if !Task.isCancelled { indexed = result }
        }
        .sheet(item: $draft) { value in
            PlaylistNameForm(value: value, existing: store.library.lists) { edited in
                try store.save(edited)
                selected = edited.id
                draft = nil
            }
        }
        .confirmationDialog(L10n.text("lists.confirmDelete"), isPresented: $deleting) {
            Button(L10n.text("common.remove"), role: .destructive) {
                store.update { $0.lists.removeAll { $0.id == selected } }
                if list == nil { selected = nil }
            }
        }
    }

    private func change(_ action: (inout [String]) -> Void) {
        if let selected { store.edit(selected) { action(&$0.tracks) } }
        else { store.update { action(&$0.favorites) } }
    }
    private func move(_ offset: Int, by delta: Int) { change { $0.swapAt(offset, offset + delta) } }
    private func play(from offset: Int) {
        // Never silently skip unavailable tracks when playing a saved list.
        if let missing = ids.first(where: { indexed[$0] == nil }) { store.error = L10n.text("lists.unavailable", missing); return }
        model.play(ids.compactMap { indexed[$0] }, at: offset)
    }
    private func readFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["m3u", "m3u8"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        let tracks = model.tracks
        transferring = true
        Task {
            defer { transferring = false }
            do { draft = try await MuseLibraryWork.run { try MuseM3U.read(file, songs: tracks) } }
            catch { store.error = error.localizedDescription }
        }
    }
    private func writeFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = ["m3u8"].compactMap { UTType(filenameExtension: $0) }
        panel.nameFieldStringValue = (list?.name ?? L10n.text("lists.favorites")) + ".m3u8"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        let ids = self.ids, tracks = model.tracks
        transferring = true
        Task {
            defer { transferring = false }
            do { try await MuseLibraryWork.run { try MuseM3U.write(ids, to: file, songs: tracks) } }
            catch { store.error = error.localizedDescription }
        }
    }
}

private struct PlaylistNameForm: View {
    @Environment(\.dismiss) private var dismiss
    @State var value: NamedPlaylist
    let existing: [NamedPlaylist]
    @State private var saveError: String?
    let save: (NamedPlaylist) throws -> Void
    var body: some View {
        let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = existing.contains { $0.id != value.id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        Form {
            TextField(L10n.text("lists.name"), text: $value.name)
            if duplicate { Text(L10n.text("lists.duplicate")).foregroundStyle(.secondary) }
            if let saveError { Text(saveError).foregroundStyle(.red) }
            HStack {
                Button(L10n.text("common.cancel")) { dismiss() }
                Button(L10n.text("common.done")) {
                    value.name = name
                    do { try save(value) } catch { saveError = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || duplicate)
            }
        }.padding().frame(width: 340)
    }
}
