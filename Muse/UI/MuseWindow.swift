import SwiftUI

enum MusePage: Hashable {
    case albums, artists, playlists, tracks(MuseTrackScope), remoteAlbums(String), remoteArtists(String)
    case formatAlbums(MuseSourceFormat, peer: String? = nil)

    var format: MuseSourceFormat? {
        if case .formatAlbums(let format, _) = self { return format }
        return nil
    }

    func destination(forAlbum album: MuseAlbum?, peer source: String?) -> Self {
        if peer == source, let format, album?.sourceFormats.contains(format) == true { return self }
        return source.map(Self.remoteAlbums) ?? .albums
    }

    func selectedAlbum(_ id: String?, in albums: [MuseAlbum]) -> MuseAlbum? {
        guard let id, let album = albums.first(where: { $0.id == id }),
              format.map(album.sourceFormats.contains) ?? true else { return nil }
        return album
    }

    var peer: String? {
        switch self {
        case .remoteAlbums(let id), .remoteArtists(let id): return id
        case .formatAlbums(_, let id): return id
        default: return nil
        }
    }

    var title: String {
        switch self {
        case .albums, .remoteAlbums: return L10n.text("browser.albums")
        case .artists, .remoteArtists: return L10n.text("browser.artists")
        case .tracks(let scope): return scope.title
        case .formatAlbums(let format, _): return format.rawValue
        case .playlists: return L10n.text("lists.title")
        }
    }
}

private enum MuseSidebarItem: Hashable {
    case page(MusePage), device(String)
}

struct MuseWindow: View {
    @Environment(\.museTheme) private var theme
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var model: MuseModel
    @EnvironmentObject private var playlists: MusePlaylists
    @State private var page: MusePage? = .albums
    @State private var selectedDevice: String?
    @State private var query = ""
    @State private var albumID: String?
    @State private var chosenArea: String?
    @State private var wallQuery = ""
    @State private var wallArtist: String?
    @State private var includeParticipation = false
    @State private var artists: [MuseArtist] = []
    @EnvironmentObject private var lan: LANAudio
    @State private var renameID: String?
    @State private var alias = ""
    @State private var expandedLibraries: Set<String> = []
    @State private var queueOpen = false
    @State private var nowPlaying = false
    @SceneStorage("librarySidebarOpen") private var sidebarOpen = true
    @State private var pendingRemoval: URL?
    @State private var hiddenNotice: String?
    @State private var folders: [MuseFolder] = []
    @State private var albums: [MuseAlbum] = []
    @State private var searchIndex = MuseSearchIndex(tracks: [])
    @State private var filteredAlbums: [MuseAlbum] = []
    @State private var filteredKey: AlbumQueryKey?
    @State private var filterRevision: UInt64 = 0
    @AppStorage("albumWallSort") private var albumSort = MuseAlbumSort.title
    @FocusState private var searching: Bool
    private struct IndexKey: Equatable {
        let revision: UInt64
        let roots: [URL]
        let sort: MuseAlbumSort
        let locale: Locale
    }
    private struct AlbumQueryKey: Equatable {
        let index: UUID?
        let peer: String?
        let format: MuseSourceFormat?
        let query: String
        let artist: String?
        let participation: Bool
        let sort: MuseAlbumSort
    }
    private var activeSearch: MuseSearchIndex? {
        if let peer = page?.peer { return lan.index(peer)?.search }
        return searchIndex
    }
    private var sidebarDevices: [String] {
        guard lan.role != .server else { return [] }
        return Set(lan.trusted.keys).union([lan.activeLibrary].compactMap { $0 }).sorted { lan.name($0) < lan.name($1) }
    }
    private var activeAlbums: [MuseAlbum] { page?.peer.map { lan.index($0)?.sorted(albumSort) ?? [] } ?? albums }
    private var activeArtists: [MuseArtist] { page?.peer.map { lan.index($0)?.artists ?? [] } ?? artists }
    private var albumQueryKey: AlbumQueryKey {
        let detail = (page ?? .albums).selectedAlbum(albumID, in: activeAlbums)
        return AlbumQueryKey(index: activeSearch?.id, peer: page?.peer, format: page?.format, query: detail != nil ? wallQuery : query,
                             artist: wallArtist, participation: includeParticipation, sort: albumSort)
    }

    private var content: some View {
        let layout = nowPlaying ? AnyLayout(ZStackLayout()) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            NavigationSplitView(columnVisibility: Binding(
                get: { sidebarOpen ? .all : .detailOnly },
                set: { sidebarOpen = $0 != .detailOnly }
            )) {
                sidebar.background(MuseSidebarDragPolicy())
                    .navigationSplitViewColumnWidth(min: museSidebarMinimumWidth, ideal: museSidebarMinimumWidth, max: musePanelMaximumWidth)
                    .toolbar(removing: .sidebarToggle)
            } detail: {
                MuseQueueSplit(isPresented: queueOpen) { libraryDetail } panel: { queuePanel }
                    .scrollContentBackground(.hidden)
                    .background { MuseBackdrop().overlay(theme.veil) }
                    .navigationTitle(page?.title ?? L10n.text("browser.library"))
                    .toolbar { toolbar }
            }
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .toolbarVisibility(nowPlaying ? .hidden : .automatic, for: .windowToolbar)
            .opacity(nowPlaying ? 0 : 1)
            .disabled(nowPlaying)
            .allowsHitTesting(!nowPlaying)
            .accessibilityHidden(nowPlaying)
            playerBar
        }
        .background { MuseBackdrop() }
        .overlay(alignment: .top) {
            if nowPlaying, let message = model.notice, !message.isEmpty, message != hiddenNotice {
                HStack {
                    Image(systemName: "info.circle")
                    Text(message).lineLimit(2).textSelection(.enabled).help(message)
                    Button { hiddenNotice = message } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(L10n.text("common.dismiss"))
                }
                .font(.callout).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 72).padding(.top, 10)
            }
        }
        .onChange(of: nowPlaying) { _, active in if active { searching = false } }
        .onChange(of: model.current == nil || (lan.receivingAudio && !lan.managed)) { _, unavailable in
            if unavailable { nowPlaying = false }
        }
    }

    private var libraryDetail: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = model.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(message.isEmpty ? L10n.text("common.busy") : message)
                }.font(.callout).padding(10)
                Divider()
            }
            if let message = model.notice, !message.isEmpty, message != hiddenNotice {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "info.circle")
                    Text(message).textSelection(.enabled)
                    if let first = model.scanProblems.first {
                        if model.scanProblems.count == 1 {
                            Button(L10n.text("seeker.open")) { museOpenInSeeker(first.url) }
                                .buttonStyle(.link).help(first.url.path)
                        } else {
                            Menu(L10n.text("seeker.open")) {
                                ForEach(Array(model.scanProblems.enumerated()), id: \.offset) { _, problem in
                                    Button(problem.url.path) { museOpenInSeeker(problem.url) }
                                }
                            }.fixedSize()
                        }
                    }
                    Spacer()
                    Button { hiddenNotice = message } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel(L10n.text("common.dismiss"))
                }.font(.callout).padding(10)
                Divider()
            }
            if let id = page?.peer, lan.activeLibrary != id {
                Label(L10n.text("lan.offline"), systemImage: "network.slash").font(.callout).padding(8)
            }
            if let id = page?.peer {
                if let error = lan.error { Text(error).font(.callout).foregroundStyle(.secondary) }
                browser.id(id).environment(\.remoteCoverRevision, lan.catalogRevision)
            } else if page == .playlists { MusePlaylistsView(query: query) }
            else { MuseBrowserSnapshot(locale: L10n.current.locale, page: page, albumID: albumID, area: chosenArea, query: query, albums: albums,
                                wallArtist: wallArtist, includeParticipation: includeParticipation, searching: searching, albumSort: albumSort, tracks: model.tracks, currentID: model.current?.id,
                                busy: model.busy != nil, indexRevision: searchIndex.id, filterRevision: filterRevision) { browser }
                .equatable() }
        }
    }

    private var queuePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.text("queue.title")).font(.title3.bold()).padding(16)
            Divider()
            MuseQueue()
        }
        .background(.ultraThinMaterial)
    }

    @ViewBuilder private var playerBar: some View {
        if lan.receivingAudio && !lan.managed {
            HStack { Image(systemName: "network"); Text(lan.title); Spacer(); Button(L10n.text("lan.stop")) { lan.stopAudio() } }.padding()
        } else { MusePlayer(queueOpen: $queueOpen, nowPlaying: $nowPlaying, showOutput: { openWindow(id: "audio-output") }, openAlbum: { song in
            nowPlaying = false
            let destination: MusePage
            let id: String
            if !song.url.isFileURL, let peer = song.sourcePeer ?? model.remotePeer {
                id = song.url.deletingLastPathComponent().absoluteString
                let album = lan.index(peer)?.albums.first { $0.id == id }
                destination = (page ?? .albums).destination(forAlbum: album, peer: peer)
            } else {
                id = song.albumID
                guard let album = albums.first(where: { $0.id == id }) else { return }
                destination = (page ?? .albums).destination(forAlbum: album, peer: nil)
            }
            if page != destination { wallQuery = ""; wallArtist = nil }
            else if albumID == nil { wallQuery = query }
            page = destination
            query = ""
            chosenArea = song.area
            albumID = id
        }, canOpenAlbum: model.current.map { song in !song.url.isFileURL || albums.contains { $0.id == song.albumID } } ?? false,
            remoteLyrics: lan.lyrics(for: model.current?.url, peer: model.remotePeer))
            .environment(\.remoteCoverRevision, lan.catalogRevision) }
    }
    var body: some View {
        content.frame(minWidth: 850, minHeight: 520)
        .alert(L10n.text("lists.title"), isPresented: Binding(get: { playlists.error != nil }, set: { if !$0 { playlists.error = nil } })) {
            Button(L10n.text("common.done")) { playlists.error = nil }
        } message: { Text(playlists.error ?? "") }
        .onChange(of: lan.role) { _, role in
            if role == .server && page?.peer != nil { page = .albums; leaveAlbum() }
        }
        .onChange(of: sidebarDevices) { _, devices in
            if let selectedDevice, !devices.contains(selectedDevice) { self.selectedDevice = nil }
            expandedLibraries.formIntersection(devices)
        }
        .onChange(of: page) { _, _ in selectedDevice = nil }
        .onChange(of: page?.peer) { _, id in if let id { lan.loadCached(id) } }
        .onChange(of: lan.trusted) { previous, current in
            if let id = page?.peer, previous[id] != nil && current[id] == nil { page = .albums; leaveAlbum() }
        }
        .alert(L10n.text("lan.rename"), isPresented: Binding(get: { renameID != nil }, set: { if !$0 { renameID = nil } })) {
            TextField(L10n.text("lan.name"), text: $alias)
            Button(L10n.text("common.done")) { if let renameID { lan.rename(renameID, alias) } }
            Button(L10n.text("common.cancel"), role: .cancel) {}
        }
        .alert(L10n.text("folder.confirm"),
               isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
               presenting: pendingRemoval) { url in
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("common.remove"), role: .destructive) { model.removeFolder(url) }
        } message: { url in
            Text(L10n.text("folder.remove.detail", "\(url.path)"))
        }
        .task(id: IndexKey(revision: model.libraryRevision, roots: model.roots, sort: albumSort, locale: L10n.current.locale)) {
            let tracks = model.tracks, roots = model.roots, sort = albumSort
            do {
                let index = try await MuseLibraryIndex.build(tracks: tracks, roots: roots, sort: sort)
                try Task.checkCancellation()
                albums = index.albums; artists = index.artists; folders = index.folders; searchIndex = index.search
            } catch is CancellationError {
                // A newer library snapshot superseded this one.
            } catch {
                NSLog("Muse: library indexing failed: %@", error.localizedDescription)
            }
        }
        .onChange(of: activeSearch?.id) { _, index in
            if index != nil, albumID != nil, (page ?? .albums).selectedAlbum(albumID, in: activeAlbums) == nil {
                leaveAlbum()
            }
        }
        .task(id: albumQueryKey) {
            guard page == nil || page == .albums || page?.format != nil || page?.peer.map({ page == .remoteAlbums($0) }) == true else { return }
            let key = albumQueryKey
            guard let activeSearch, !key.query.isEmpty || key.artist != nil || key.format != nil else { return }
            do {
                let result = try await activeSearch.albums(activeAlbums, artists: activeArtists, query: key.query,
                                                          artist: key.artist, includeParticipation: key.participation, format: key.format)
                try Task.checkCancellation()
                filteredAlbums = result; filteredKey = key; filterRevision &+= 1
            } catch is CancellationError {
            } catch {
                NSLog("Muse: album filtering failed: %@", error.localizedDescription)
            }
        }
        .onChange(of: model.roots) { _, roots in
            if case let .tracks(.folder(url)) = page,
               !roots.contains(where: { url.standardizedFileURL.pathComponents.starts(with: $0.standardizedFileURL.pathComponents) }) {
                page = .albums
            }
        }
        .onChange(of: model.notice) { _, _ in hiddenNotice = nil }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "waveform").font(.title.bold()).foregroundStyle(theme.accent)
                Text("Muse").font(.system(size: 22, weight: .bold, design: .rounded))
            }.padding(.horizontal, 18).padding(.vertical, 16)
            List(selection: Binding(get: { selectedDevice.map(MuseSidebarItem.device) ?? page.map(MuseSidebarItem.page) }, set: { item in
                if case let .device(id) = item { selectedDevice = id; return }
                selectedDevice = nil
                let newPage: MusePage?
                if case let .page(destination) = item { newPage = destination } else { newPage = nil }
                guard newPage != page else { return }
                page = newPage; query = ""; albumID = nil; chosenArea = nil; wallQuery = ""; wallArtist = nil
            })) {
                Section(L10n.text("browser.library")) {
                    Label(L10n.text("browser.albums"), systemImage: "square.grid.2x2").tag(MuseSidebarItem.page(.albums))
                    Label(L10n.text("browser.artists"), systemImage: "person.2").tag(MuseSidebarItem.page(.artists))
                    Label(MuseTrackScope.all.title, systemImage: "music.note.list").tag(MuseSidebarItem.page(.tracks(.all)))
                    Label(MuseTrackScope.recent.title, systemImage: "clock").tag(MuseSidebarItem.page(.tracks(.recent)))
                    Label(MuseTrackScope.frequent.title, systemImage: "star").tag(MuseSidebarItem.page(.tracks(.frequent)))
                }
                Section(L10n.text("browser.formats")) { formatLinks(peer: nil) }
                Section(L10n.text("lists.title")) {
                    Label(L10n.text("browser.playlists"), systemImage: "heart").tag(MuseSidebarItem.page(.playlists))
                }
                if !sidebarDevices.isEmpty {
                    Section(L10n.text("browser.devices")) {
                        deviceLinks
                    }
                }
                Section(L10n.text("folder.section")) {
                    ForEach(folders) { root in
                        OutlineGroup(root, children: \.children) { folder in
                            Label(folder.id.lastPathComponent, systemImage: "folder")
                                .lineLimit(1).help(folder.id.path)
                                .tag(MuseSidebarItem.page(.tracks(.folder(folder.id))))
                                .contextMenu {
                                    Button(L10n.text("seeker.open")) { museOpenInSeeker(folder.id) }
                                    if model.roots.contains(folder.id) {
                                        Divider()
                                        Button(L10n.text("folder.remove"), role: .destructive) { pendingRemoval = folder.id }
                                    }
                                }
                        }
                    }
                }
            }.listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .labelStyle(MuseSidebarLabelStyle())
            Button { model.addFolder() } label: { Label(L10n.text("menu.add"), systemImage: "plus") }
                .buttonStyle(.plain).padding(.horizontal, 20).padding(.vertical, 16).disabled(model.busy != nil)
        }
    }

    private var deviceLinks: some View {
        ForEach(sidebarDevices, id: \.self) { id in
            DisclosureGroup(isExpanded: Binding(
                get: { expandedLibraries.contains(id) },
                set: { if $0 { expandedLibraries.insert(id) } else { expandedLibraries.remove(id) } }
            )) {
                Label(L10n.text("browser.albums"), systemImage: "square.grid.2x2")
                    .tag(MuseSidebarItem.page(.remoteAlbums(id)))
                Label(L10n.text("browser.artists"), systemImage: "person.2")
                    .tag(MuseSidebarItem.page(.remoteArtists(id)))
                formatLinks(peer: id)
            } label: {
                Label(lan.name(id), systemImage: "desktopcomputer")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .overlay {
                        CoverPointerTarget { count in
                            selectedDevice = id
                            guard count == 2 else { return }
                            if expandedLibraries.contains(id) { expandedLibraries.remove(id) }
                            else { expandedLibraries.insert(id) }
                        }.accessibilityHidden(true)
                    }.tag(MuseSidebarItem.device(id))
                    .contextMenu {
                        Button(L10n.text("lan.rename")) { alias = lan.name(id); renameID = id }
                    }
            }
        }
    }

    private func formatLinks(peer: String?) -> some View {
        ForEach(MuseSourceFormat.allCases, id: \.self) { format in
            Label(format.rawValue, systemImage: "opticaldisc")
                .tag(MuseSidebarItem.page(.formatAlbums(format, peer: peer)))
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Toggle(isOn: $sidebarOpen) {
                Label(L10n.text("sidebar.toggle"), systemImage: "sidebar.left")
            }.help(L10n.text("sidebar.toggle"))
        }
        ToolbarItem(placement: .navigation) {
            Group {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L10n.text("search.hint"), text: $query).textFieldStyle(.plain)
                        .focused($searching).frame(minWidth: 145, idealWidth: 220, maxWidth: 260)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(L10n.text("search.clear"))
                    }
                }.padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.primary.opacity(0.06), in: Capsule())
                    .background { Button(L10n.text("search.title")) { searching = true }.keyboardShortcut("f").hidden() }
            }
        }
        ToolbarItemGroup {
            Button { model.rescan() } label: { Label(L10n.text("library.rescan"), systemImage: "arrow.clockwise") }
                .disabled(model.busy != nil || model.roots.isEmpty).help(L10n.text("library.rescan.help"))
            Button { openWindow(id: "audio-output") } label: { Label(L10n.text("output.title"), systemImage: "hifispeaker.2") }
                .help(L10n.text("output.settings.help"))
            Button { openWindow(id: "playback-preferences") } label: {
                Label(L10n.text("output.preferences"), systemImage: "gearshape")
            }.help(L10n.text("output.preferences.help"))
            Button { openWindow(id: "headphone-eq") } label: {
                Label(L10n.text("eq.title"), systemImage: "slider.vertical.3")
            }.help(L10n.text("eq.edit"))
            Button { openWindow(id: "network-pairing") } label: { Label(L10n.text("lan.title"), systemImage: "network") }
                .help(L10n.text("lan.title"))
            SettingsLink {
                Label(L10n.text("settings.title"), systemImage: "paintpalette")
            }.help(L10n.text("settings.title"))
            Toggle(isOn: $queueOpen) { Label(L10n.text("queue.title"), systemImage: "sidebar.right") }
                .help(queueOpen ? L10n.text("queue.hide") : L10n.text("queue.show"))
        }
    }

    @ViewBuilder private var browser: some View {
        let peer = page?.peer
        let albums = activeAlbums
        let artists = activeArtists
        if peer != nil && albums.isEmpty { MuseNoResults() }
        else if peer == nil && model.tracks.isEmpty && (page == .albums || page == .artists || page?.format != nil || page == nil) {
            ContentUnavailableView {
                Label(L10n.text("library.empty"), systemImage: "opticaldisc")
            } description: {
                Text(L10n.text("library.empty.help"))
            } actions: {
                Button(L10n.text("menu.add")) { model.addFolder() }
                    .buttonStyle(.borderedProminent).disabled(model.busy != nil)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if page == .artists || peer.map({ page == .remoteArtists($0) }) == true {
            let matches = query.isEmpty ? artists : artists.filter { $0.name.localizedStandardContains(query) }
            if matches.isEmpty { MuseNoResults() }
            else {
                MuseCoverWall(items: matches, active: !searching, cover: \.cover, title: \.name,
                              subtitle: { L10n.text("library.albums.count", "\($0.albumIDs.count)") }) { artist in
                    page = peer.map(MusePage.remoteAlbums) ?? .albums; albumID = nil; chosenArea = nil; query = ""; wallQuery = ""
                    wallArtist = artist.name; includeParticipation = true
                }
            }
        } else if page == .albums || page?.format != nil || page == nil || peer != nil {
            let detail = (page ?? .albums).selectedAlbum(albumID, in: albums)
            let filter = detail == nil ? query : wallQuery
            let filtering = !filter.isEmpty || wallArtist != nil || page?.format != nil
            let matches = filtering ? filteredAlbums : albums
            let pending = filtering && filteredKey != albumQueryKey
            ZStack {
                VStack(spacing: 0) {
                    if let wallArtist {
                        HStack {
                            Label(wallArtist, systemImage: "person")
                            Button { self.wallArtist = nil } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel(L10n.text("album.clearArtist"))
                            Spacer()
                        }.padding(.horizontal, 20).padding(.top, 12)
                    }
                    if pending {
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if matches.isEmpty, let format = page?.format, filter.isEmpty, wallArtist == nil {
                        ContentUnavailableView(L10n.text("library.format.empty", format.rawValue), systemImage: "opticaldisc")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if matches.isEmpty { MuseNoResults() }
                    else {
                        MuseAlbumHeading(count: matches.count, sort: $albumSort)
                        MuseCoverWall(items: matches, active: detail == nil && !searching,
                                      cover: \.cover, title: \.title, subtitle: \.artist,
                                      currentID: currentAlbumID, play: { album in
                            let songs = album.defaultSongs
                            guard let first = songs.first else { return }
                            if let peer { lan.play(songs, starting: first, from: peer) }
                            else { model.play(songs, from: first) }
                        }, reveal: peer == nil ? { album in
                            if let folder = album.songs.first?.albumDirectory { museOpenInSeeker(folder) }
                        } : nil, openInMediaTagger: peer == nil ? { album in
                            if let folder = album.songs.first?.albumDirectory { museOpenInMediaTagger(folder) }
                        } : nil, enqueue: { album in
                            model.enqueue(album.defaultSongs, next: false)
                        }) { album in
                            wallQuery = query; query = ""; chosenArea = nil; albumID = album.id
                        }
                    }
                }
                .opacity(detail == nil ? 1 : 0)
                .disabled(detail != nil || pending)
                .allowsHitTesting(detail == nil)
                .accessibilityHidden(detail != nil)
                if let detail {
                    MuseAlbumDetail(album: detail, query: query, model: model, back: leaveAlbum, showArtist: { artist in
                        wallArtist = artist; includeParticipation = false; wallQuery = ""; chosenArea = nil; leaveAlbum()
                    }, chosenArea: $chosenArea, remotePlay: peer.map { id in
                        { songs, first in lan.play(songs, starting: first, from: id) }
                    }).id(detail.id)
                }
            }
        } else if case .tracks(let scope) = page {
            MuseIndexedTracks(index: searchIndex, scope: scope, query: query, model: model).id(page)
        }
    }

    private var currentAlbumID: String? {
        guard let song = model.current, song.sourcePeer == page?.peer else { return nil }
        return song.url.isFileURL ? song.albumID : song.url.deletingLastPathComponent().absoluteString
    }

    private func leaveAlbum() { albumID = nil; query = wallQuery }
}

private struct MuseSidebarLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 9) {
            configuration.icon.font(.system(size: 15)).frame(width: 18)
            configuration.title.font(.system(size: 14)).lineLimit(1)
        }
        .padding(.vertical, 5)
    }
}

extension View {
    func musePanel(_ title: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .background(.background.opacity(0.62), in: Circle())
                    .accessibilityHidden(true)
                Text(title).font(.title.bold()).accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 20).padding(.top, 14)
            self.scrollContentBackground(.hidden)
        }
        .background { MuseBackdrop().overlay(.background.opacity(0.23)) }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .modifier(MuseAppearance())
    }

    func musePanelCard() -> some View {
        modifier(MusePanelCard())
    }
}

private struct MusePanelCard: ViewModifier {
    @Environment(\.museTheme) private var theme

    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(theme.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(theme.border) }
    }
}

private struct MuseAlbumHeading: View {
    let count: Int
    @Binding var sort: MuseAlbumSort

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.text("browser.albums")).font(.system(size: 32, weight: .bold))
                    .minimumScaleFactor(0.6)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text(L10n.text("library.albums.count", "\(count)")).foregroundStyle(.secondary)
                        sortPicker
                    }
                    sortPicker
                    Menu {
                        sortPicker
                    } label: {
                        Label(L10n.text("album.sort"), systemImage: "arrow.up.arrow.down").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton).fixedSize().help(L10n.text("album.sort"))
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 24)
        .frame(height: 108)
        .clipped()
    }

    private var sortPicker: some View {
        Picker(L10n.text("album.sort"), selection: $sort) {
            ForEach(MuseAlbumSort.allCases, id: \.self) { value in
                Text(L10n.text("album.sort.\(value.rawValue)")).tag(value)
            }
        }.pickerStyle(.menu).labelsHidden().fixedSize()
    }
}

private let museSidebarMinimumWidth: CGFloat = 168
private let museQueueMinimumWidth: CGFloat = 238
private let musePreferredLibraryMinimumWidth: CGFloat = 282
private let musePanelMaximumWidth: CGFloat = 400

struct MuseSidebarDragPolicy: NSViewRepresentable {
    final class Probe: NSView {
        private weak var observedItem: NSSplitViewItem?
        private weak var initializedSplit: NSSplitView?
        private var observation: NSKeyValueObservation?
        private var widthLimits: [NSLayoutConstraint] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                scheduleUpdate()
            } else {
                observation = nil
                observedItem = nil
                NSLayoutConstraint.deactivate(widthLimits)
                widthLimits = []
            }
        }

        func scheduleUpdate() {
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        func apply() {
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor {
                if let split = view as? NSSplitView,
                   let controller = split.delegate as? NSSplitViewController,
                   let sidebar = controller.splitViewItems.first(where: { $0.behavior == .sidebar }) {
                    if let pane = split.arrangedSubviews.first(where: { self.isDescendant(of: $0) }),
                       widthLimits.first?.firstItem !== pane {
                        NSLayoutConstraint.deactivate(widthLimits)
                        let minimum = pane.widthAnchor.constraint(greaterThanOrEqualToConstant: museSidebarMinimumWidth)
                        // Allow the explicit hide command to collapse the pane.
                        minimum.priority = NSLayoutConstraint.Priority(999)
                        widthLimits = [minimum, pane.widthAnchor.constraint(lessThanOrEqualToConstant: musePanelMaximumWidth)]
                        NSLayoutConstraint.activate(widthLimits)
                    }
                    // AppKit can override SwiftUI's ideal width during initial layout.
                    if initializedSplit !== split, !sidebar.isCollapsed,
                       split.arrangedSubviews.first.map({ self.isDescendant(of: $0) }) == true {
                        initializedSplit = split
                        split.setPosition(museSidebarMinimumWidth, ofDividerAt: 0)
                        split.layoutSubtreeIfNeeded()
                    }
                    guard observedItem !== sidebar else { return }
                    observedItem = sidebar
                    observation = sidebar.observe(\.canCollapse, options: [.initial, .new]) { [weak self] item, change in
                        guard change.newValue == true else { return }
                        Task { @MainActor [weak self] in
                            if self?.observedItem === item, item.canCollapse { item.canCollapse = false }
                        }
                    }
                    return
                }
                ancestor = view.superview
            }
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) { view.scheduleUpdate() }
}

extension EnvironmentValues {
    @Entry var museQueuePresented = false
}

struct MuseQueueSplit<Detail: View, Panel: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width = musePanelMaximumWidth
    let isPresented: Bool
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let panel: () -> Panel

    var body: some View {
        GeometryReader { geometry in
            let limit = max(museQueueMinimumWidth, geometry.size.width - musePreferredLibraryMinimumWidth)
            let panelWidth = min(width, limit)
            // Only the panel slides. Intermediate widths would repeatedly reflow the album grid.
            detail().frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.museQueuePresented, isPresented)
                .padding(.trailing, isPresented ? panelWidth : 0)
                .overlay(alignment: .trailing) {
                    ZStack(alignment: .trailing) {
                        if isPresented {
                            panel().modifier(MuseQueueResize(width: $width, limit: limit))
                            .transition(.move(edge: .trailing))
                        }
                    }
                    .frame(width: panelWidth, alignment: .trailing)
                    .frame(maxHeight: .infinity)
                    .clipped()
                    .allowsHitTesting(isPresented)
                    .accessibilityHidden(!isPresented)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isPresented)
                    .onChange(of: isPresented) { _, open in
                        if !open { width = musePanelMaximumWidth }
                    }
                }
        }
    }
}

struct MuseQueueResize: ViewModifier {
    static func width(start: CGFloat, translation: CGFloat, limit: CGFloat = musePanelMaximumWidth) -> CGFloat {
        let visible = min(start, limit)
        let proposed = min(limit, musePanelMaximumWidth, max(museQueueMinimumWidth, visible - translation))
        // A click or a drag against the automatic limit must not overwrite the preferred width.
        return proposed == visible ? start : proposed
    }
    @Binding var width: CGFloat
    let limit: CGFloat
    @State private var dragStart: CGFloat?

    func body(content: Content) -> some View {
        content.frame(width: min(width, limit))
            .overlay(alignment: .leading) {
                Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
                    .frame(width: 8).contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
                    }
                    .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .onChanged { value in
                            let start = dragStart ?? width
                            dragStart = start
                            width = Self.width(start: start, translation: value.translation.width, limit: limit)
                        }
                        .onEnded { _ in dragStart = nil })
            }
    }
}

// Position updates drive the transport, not directory filtering or table sorting.
private struct MuseBrowserSnapshot<Content: View>: View, Equatable {
    let locale: Locale
    let page: MusePage?
    let albumID: String?
    let area: String?
    let query: String
    let albums: [MuseAlbum]
    let wallArtist: String?
    let includeParticipation: Bool
    let searching: Bool
    let albumSort: MuseAlbumSort
    let tracks: [Song]
    let currentID: String?
    let busy: Bool
    let indexRevision: UUID
    let filterRevision: UInt64
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.indexRevision == rhs.indexRevision && lhs.filterRevision == rhs.filterRevision
        && lhs.locale == rhs.locale && lhs.page == rhs.page && lhs.albumID == rhs.albumID && lhs.area == rhs.area && lhs.query == rhs.query
        && lhs.searching == rhs.searching && lhs.wallArtist == rhs.wallArtist && lhs.includeParticipation == rhs.includeParticipation && lhs.albumSort == rhs.albumSort && lhs.currentID == rhs.currentID && lhs.busy == rhs.busy
        && lhs.tracks == rhs.tracks && lhs.albums == rhs.albums
    }

    var body: some View { content() }
}
