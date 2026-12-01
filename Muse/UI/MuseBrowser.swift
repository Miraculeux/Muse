import SwiftUI

struct MuseTrackTable: View {
    let songs: [Song]
    let model: MuseModel
    let currentID: String?
    @State private var selection = Set<String>()
    @State private var order: [KeyPathComparator<Song>]

    init(_ songs: [Song], model: MuseModel, albumOrder: Bool = false) {
        self.songs = songs
        self.model = model
        currentID = model.current?.id
        _order = State(initialValue: albumOrder ? [] : [KeyPathComparator(\Song.museTitle)])
    }

    var body: some View {
        let rows = order.isEmpty ? songs : songs.sorted(using: order)
        VStack(spacing: 0) {
            HStack {
                Button {
                    if let first = rows.first { model.play(rows, from: first) }
                } label: { Label(L10n.text("tracks.playAll"), systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
                Menu {
                    Button(L10n.text("tracks.nextAll")) { model.enqueue(rows, next: true) }
                    Button(L10n.text("tracks.queueAll")) { model.enqueue(rows, next: false) }
                } label: { Label(L10n.text("tracks.enqueue"), systemImage: "text.badge.plus") }
                .fixedSize()
                Spacer()
                Text(L10n.text("tracks.count", "\(rows.count)")).font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .disabled(rows.isEmpty)
            Divider()
            Table(of: Song.self, selection: $selection, sortOrder: $order) {
                TableColumn(L10n.text("tracks.title"), value: \.museTitle) { song in
                    HStack(spacing: 7) {
                        if currentID == song.id {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.accentColor)
                                .accessibilityLabel(L10n.text("tracks.current"))
                        }
                        Text(song.museTitle).lineLimit(1)
                        if let area = song.area, !area.isEmpty {
                            Text(museAreaName(area)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.help([song.museFormat, song.url.path].joined(separator: "\n"))
                }.width(min: 140, ideal: 220)
                TableColumn(L10n.text("tracks.artist"), value: \.museArtist).width(min: 75, ideal: 140)
                TableColumn(L10n.text("tracks.album"), value: \.museAlbum).width(min: 75, ideal: 150)
                TableColumn(L10n.text("tracks.disc"), value: \.albumDisc) { Text($0.albumDisc > 0 ? "\($0.albumDisc)" : "—") }
                    .width(32)
                TableColumn(L10n.text("tracks.number"), value: \.number) { Text($0.number > 0 ? "\($0.number)" : "—") }
                    .width(42)
                TableColumn(L10n.text("tracks.duration"), value: \.duration) { Text(museTime($0.duration)).monospacedDigit() }
                    .width(58)
            } rows: {
                ForEach(rows) { song in
                    TableRow(song).contextMenu {
                        let picked = selection.contains(song.id) ? rows.filter { selection.contains($0.id) } : [song]
                        Button(picked.count == 1 ? L10n.text("tracks.playFrom") : L10n.text("tracks.playSelection")) {
                            model.play(picked.count == 1 ? rows : picked, from: picked.first ?? song)
                        }
                        Button(L10n.text("queue.next")) { model.enqueue(picked, next: true) }
                        Button(L10n.text("queue.append")) { model.enqueue(picked, next: false) }
                        Divider()
                        Button(L10n.text("seeker.open")) { museOpenInSeeker((picked.first ?? song).url) }
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in EmptyView() } primaryAction: { ids in
                if let first = rows.first(where: { ids.contains($0.id) }) {
                    model.play(rows, from: first)
                }
            }
        }
    }
}

struct MuseAlbumWall: View {
    let albums: [MuseAlbum]
    let open: (String) -> Void
    @FocusState private var focusedAlbum: String?

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 215), spacing: 20)],
                      alignment: .leading, spacing: 22) {
                ForEach(albums) { album in
                    VStack(alignment: .leading, spacing: 4) {
                        MuseCover(url: album.cover)
                            .overlay {
                                if focusedAlbum == album.id {
                                    RoundedRectangle(cornerRadius: 9)
                                        .strokeBorder(Color.accentColor, lineWidth: 1)
                                        .allowsHitTesting(false)
                                }
                            }
                            .padding(.bottom, 4)
                        Text(album.title).font(.headline).lineLimit(1)
                        Text(album.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { open(album.id) }
                    .focusable()
                    .focused($focusedAlbum, equals: album.id)
                    .focusEffectDisabled()
                    .onKeyPress(keys: [.return, .space]) { _ in open(album.id); return .handled }
                    .help("\(album.title) · \(album.artist)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.text("common.itemArtist", "\(album.title)", "\(album.artist)"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { open(album.id) }
                }
            }.padding(20)
        }
    }
}

struct MuseAlbumDetail: View {
    let album: MuseAlbum
    let query: String
    let model: MuseModel
    let back: () -> Void
    @Binding var chosenArea: String?

    var body: some View {
        let areas = album.areas
        let area = chosenArea.flatMap { areas.contains($0) ? $0 : nil } ?? areas.first ?? ""
        let edition = album.songs(in: area)
        let rows = query.isEmpty ? edition : edition.filter { $0.museMatches(query) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 18) {
                MuseCover(url: album.cover).frame(width: 106)
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: back) { Label(L10n.text("browser.albums"), systemImage: "chevron.left") }
                        .buttonStyle(.link)
                    Text(album.title).font(.title.bold()).lineLimit(2)
                    Text(album.artist).font(.headline).foregroundStyle(.secondary)
                    Text(L10n.text("album.countDuration", "\(edition.count)", "\(museTime(edition.reduce(0) { $0 + $1.duration }))"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            if areas.count > 1 || !area.isEmpty {
                Picker(L10n.text("album.area"), selection: Binding(get: { area }, set: { chosenArea = $0 })) {
                    ForEach(areas, id: \.self) { Text(museAreaName($0)).tag($0) }
                }.pickerStyle(.segmented).fixedSize().padding(.horizontal, 20).padding(.bottom, 14)
            }
            Divider()
            if rows.isEmpty {
                MuseNoResults()
            } else {
                MuseTrackTable(rows, model: model, albumOrder: true).id(area)
            }
        }
    }
}

private func museAreaName(_ value: String) -> String {
    switch value.lowercased() {
    case "stereo", "2ch": return L10n.text("album.stereo")
    case "multichannel", "multi-channel", "multi", "mch": return L10n.text("album.multi")
    case "": return L10n.text("album.other")
    default: return value
    }
}

struct MuseNoResults: View {
    var body: some View {
        ContentUnavailableView(L10n.text("search.empty"), systemImage: "magnifyingglass",
                               description: Text(L10n.text("search.empty.help")))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
