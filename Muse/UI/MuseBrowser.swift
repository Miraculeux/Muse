import SwiftUI

struct MuseTrackTable: View {
    let songs: [Song]
    let model: MuseModel
    let currentID: String?
    let remotePlay: (([Song], Song) -> Void)?
    let displayedCounts: [String: Int]?
    let showsAddedDate: Bool
    @State private var selection = Set<String>()
    @State private var order: [KeyPathComparator<Song>]
    @State private var sortedRows: [Song] = []
    @State private var sortedKey: SortKey?
    private struct SortKey: Equatable {
        let songs: [Song]
        let order: [KeyPathComparator<Song>]
        let locale: Locale
    }

    init(_ songs: [Song], model: MuseModel, albumOrder: Bool = false, displayedCounts: [String: Int]? = nil, showsAddedDate: Bool = false,
         remotePlay: (([Song], Song) -> Void)? = nil) {
        self.songs = songs
        self.model = model
        self.remotePlay = remotePlay
        self.displayedCounts = displayedCounts
        self.showsAddedDate = showsAddedDate
        currentID = model.current?.id
        _order = State(initialValue: albumOrder ? [] : [KeyPathComparator(\Song.museTitle)])
    }

    var body: some View {
        let key = SortKey(songs: songs, order: order, locale: L10n.current.locale)
        let rows = order.isEmpty ? songs : sortedRows
        VStack(spacing: 0) {
            HStack {
                Button {
                    if let first = rows.first { play(rows, first) }
                } label: { Label(L10n.text("tracks.playAll"), systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
                Menu {
                    Button(L10n.text("tracks.nextAll")) { model.enqueue(rows, next: true) }
                    Button(L10n.text("tracks.queueAll")) { model.enqueue(rows, next: false) }
                } label: { Label(L10n.text("tracks.enqueue"), systemImage: "text.badge.plus") }
                .fixedSize()
                if songs.first?.url.isFileURL != false { MuseUPnPMenu(songs: rows).fixedSize() }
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
                        MuseFormatBadge(song: song)
                        if let count = displayedCounts?[song.id] {
                            Text(L10n.text("library.playCount", "\(count)")).font(.caption).foregroundStyle(.secondary)
                        }
                        if showsAddedDate, let date = song.addedAt {
                            Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
                        }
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
                TableColumn(L10n.text("tracks.bitDepth"), value: \.bitDepth) { Text($0.bitDepth > 0 ? "\($0.bitDepth) bit" : "—") }
                    .width(66)
                TableColumn(L10n.text("tracks.sampleRate"), value: \.rate) { Text($0.museSampleRate ?? "—") }
                    .width(100)
                TableColumn(L10n.text("tracks.fileType"), value: \.museFileType).width(78)
            } rows: {
                ForEach(rows) { song in
                    TableRow(song).contextMenu {
                        let picked = selection.contains(song.id) ? rows.filter { selection.contains($0.id) } : [song]
                        Button(picked.count == 1 ? L10n.text("tracks.playFrom") : L10n.text("tracks.playSelection")) {
                            play(picked.count == 1 ? rows : picked, picked.first ?? song)
                        }
                        Button(L10n.text("queue.next")) { model.enqueue(picked, next: true) }
                        Button(L10n.text("queue.append")) { model.enqueue(picked, next: false) }
                        MusePlaylistActions(songs: picked)
                        if song.url.isFileURL {
                            MuseUPnPMenu(songs: picked)
                            Divider()
                            Button(L10n.text("seeker.open")) { museOpenInSeeker((picked.first ?? song).url) }
                        }
                    }
                }
            }
            .contextMenu(forSelectionType: String.self) { _ in EmptyView() } primaryAction: { ids in
                if let first = rows.first(where: { ids.contains($0.id) }) {
                    play(rows, first)
                }
            }
        }
        .disabled(!order.isEmpty && sortedKey != key)
        .task(id: key) {
            do {
                let result = try await MuseLibraryWork.sorted(songs, using: order)
                try Task.checkCancellation()
                sortedRows = result; sortedKey = key
            } catch is CancellationError {
            } catch {
                NSLog("Muse: track sorting failed: %@", error.localizedDescription)
            }
        }
    }
    private func play(_ songs: [Song], _ first: Song) {
        if let remotePlay { remotePlay(songs, first) } else { model.play(songs, from: first) }
    }
}

struct MuseIndexedTracks: View {
    let index: MuseSearchIndex
    let scope: MuseTrackScope
    let query: String
    @ObservedObject var model: MuseModel
    @State private var rows: [Song] = []
    @State private var completed: QueryKey?
    @State private var errorText: String?
    private struct QueryKey: Equatable {
        let index: UUID
        let scope: MuseTrackScope
        let playCountRevision: UInt64
        let query: String
    }

    var body: some View {
        let key = QueryKey(index: index.id, scope: scope, playCountRevision: scope == .frequent ? model.playCountRevision : 0, query: query)
        Group {
            if let errorText { Text(errorText) }
            else if completed == nil { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
            else if case .folder = scope, rows.isEmpty && query.isEmpty {
                ContentUnavailableView(L10n.text("folder.empty"), systemImage: "folder",
                                       description: Text(L10n.text("folder.empty.help")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty && query.isEmpty {
                ContentUnavailableView(L10n.text(scope == .frequent ? "library.noPlays" : "library.empty"),
                                       systemImage: scope == .frequent ? "music.note" : "music.note.list")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty { MuseNoResults() }
            else { MuseTrackTable(rows, model: model, albumOrder: scope == .recent || scope == .frequent,
                                  displayedCounts: scope == .frequent ? model.playCounts : nil, showsAddedDate: scope == .recent) }
        }
        .disabled(completed != key)
        .overlay {
            if completed != nil && completed != key {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(.regularMaterial)
            }
        }
        .task(id: key) {
            do {
                let result = try await index.tracks(in: scope, query: query, counts: scope == .frequent ? model.playCounts : [:])
                try Task.checkCancellation()
                rows = result; completed = key; errorText = nil
            } catch is CancellationError {
            } catch {
                errorText = error.localizedDescription; completed = key
            }
        }
    }
}

struct MuseCoverWall<Item: Identifiable>: View {
    let items: [Item]
    let active: Bool
    let cover: KeyPath<Item, URL?>
    let title: KeyPath<Item, String>
    let subtitle: (Item) -> String
    var play: ((Item) -> Void)? = nil
    var reveal: ((Item) -> Void)? = nil
    var openInMediaTagger: ((Item) -> Void)? = nil
    var enqueue: ((Item) -> Void)? = nil
    let open: (Item) -> Void
    @State private var selectedID: Item.ID?
    @State private var hoveredID: Item.ID?
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { geometry in
            let columns = max(1, Int((max(0, geometry.size.width - 40) + 20) / 158))
            ScrollViewReader { proxy in
                ScrollView {
                    cards(columns: columns)
                        .focusable(interactions: .edit)
                        .focused($focused)
                        .focusEffectDisabled()
                        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                            guard active, !items.isEmpty else { return .ignored }
                            let index = selectedID.flatMap { id in items.firstIndex { $0.id == id } }
                            let target = Self.destination(from: index, key: press.key, columns: columns, count: items.count)
                            selectedID = items[target].id
                            proxy.scrollTo(items[target].id)
                            return .handled
                        }
                        .onKeyPress(keys: [.return, .space]) { _ in
                            guard active, let item = items.first(where: { $0.id == selectedID }) else { return .ignored }
                            open(item); return .handled
                        }
                }
                .onChange(of: active, initial: true) { _, visible in
                    if visible { focused = true }
                }
            }
        }
    }

    static func destination(from index: Int?, key: KeyEquivalent, columns: Int, count: Int) -> Int {
        guard let index else { return 0 }
        switch key {
        case .leftArrow: return max(0, index - 1)
        case .rightArrow: return min(count - 1, index + 1)
        case .upArrow: return index >= columns ? index - columns : index
        case .downArrow: return (index / columns + 1) * columns < count ? min(count - 1, index + columns) : index
        default: return index
        }
    }

    private func cards(columns: Int) -> some View {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0, maximum: 215), spacing: 20), count: columns),
                      alignment: .leading, spacing: 22) {
                ForEach(items) { item in
                    let name = item[keyPath: title], detail = subtitle(item)
                    let selected = selectedID == item.id
                    VStack(alignment: .leading, spacing: 4) {
                        MuseCover(url: item[keyPath: cover])
                            .overlay(alignment: .topTrailing) {
                                if selected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 20, height: 20)
                                        .background(.black.opacity(0.82), in: Circle())
                                        .overlay { Circle().strokeBorder(.white.opacity(0.9), lineWidth: 1) }
                                        .padding(6)
                                        .accessibilityHidden(true)
                                        .allowsHitTesting(false)
                                }
                            }
                            .padding(.bottom, 4)
                        Text(name).font(.headline).lineLimit(1)
                        Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 12)
                                .fill((focused ? Color.accentColor : Color.secondary).opacity(0.18))
                                .padding(-5)
                        }
                    }
                    .contentShape(Rectangle())
                    .overlay {
                        CoverPointerTarget { count in
                            selectedID = item.id
                            focused = true
                            if count == 2 { open(item) }
                        }
                        .accessibilityHidden(true)
                    }
                    .help("\(name) · \(detail)")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.text("common.itemArtist", "\(name)", "\(detail)"))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityAction { open(item) }
                    .accessibilityActions {
                        if let play {
                            Button(L10n.text("album.play", "\(name)")) {
                                selectedID = item.id
                                focused = true
                                play(item)
                            }
                        }
                    }
                    .overlay(alignment: .top) {
                        if let play, hoveredID == item.id {
                            let label = L10n.text("album.play", "\(name)")
                            Color.clear.aspectRatio(1, contentMode: .fit).allowsHitTesting(false)
                                .overlay {
                                    Button {
                                        selectedID = item.id
                                        focused = true
                                        play(item)
                                    } label: {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 21, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .offset(x: 1)
                                            .frame(width: 48, height: 48)
                                            .background(LinearGradient(colors: [.white.opacity(0.22), .black.opacity(0.45)],
                                                                       startPoint: .top, endPoint: .bottom), in: Circle())
                                            .background(.black.opacity(0.68), in: Circle())
                                            .overlay { Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1) }
                                            .shadow(color: .black.opacity(0.45), radius: 3, y: 3)
                                            .contentShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityHidden(true)
                                    .help(label)
                                }
                        }
                    }
                    .onHover { inside in
                        if inside { hoveredID = item.id }
                        else if hoveredID == item.id { hoveredID = nil }
                    }
                    .contextMenu {
                        if let reveal { Button(L10n.text("seeker.open")) { reveal(item) } }
                        if let openInMediaTagger { Button(L10n.text("mediatagger.open")) { openInMediaTagger(item) } }
                        if let enqueue { Button(L10n.text("queue.append")) { enqueue(item) } }
                    }
                    .id(item.id)
                }

            }.padding(20)
    }
}

struct CoverPointerTarget: NSViewRepresentable {
    let clicked: (Int) -> Void

    final class Surface: NSView {
        var clicked: ((Int) -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) {
                clicked?(event.clickCount)
            }
        }
    }

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.clicked = clicked }
}

struct MuseAlbumDetail: View {
    let album: MuseAlbum
    let query: String
    let model: MuseModel
    let back: () -> Void
    let showArtist: (String) -> Void
    @Binding var chosenArea: String?
    var remotePlay: (([Song], Song) -> Void)? = nil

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
                    if let artist = album.creditedArtist {
                        Button(artist) { showArtist(artist) }.buttonStyle(.link).font(.headline)
                    } else {
                        Text(album.artist).font(.headline).foregroundStyle(.secondary)
                    }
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
                MuseTrackTable(rows, model: model, albumOrder: true, remotePlay: remotePlay).id(area)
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
