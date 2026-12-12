import SwiftUI

enum MusePage: Hashable {
    case albums, artists, playlists, tracks(MuseTrackScope), remoteAlbums(String), remoteArtists(String)
    case formatAlbums(MuseSourceFormat)

    var format: MuseSourceFormat? {
        if case .formatAlbums(let format) = self { return format }
        return nil
    }

    func destination(forLocalAlbum album: MuseAlbum) -> Self {
        if let format, album.sourceFormats.contains(format) { return self }
        return .albums
    }

    var peer: String? {
        switch self { case .remoteAlbums(let id), .remoteArtists(let id): return id; default: return nil }
    }

    var title: String {
        switch self {
        case .albums, .remoteAlbums: return L10n.text("browser.albums")
        case .artists, .remoteArtists: return L10n.text("browser.artists")
        case .tracks(let scope): return scope.title
        case .formatAlbums(let format): return format.rawValue
        case .playlists: return L10n.text("lists.title")
        }
    }
}

private enum MuseSidebarItem: Hashable {
    case page(MusePage), device(String)
}

enum MuseSettingsPanel: String, Identifiable {
    case output, eq, network
    var id: Self { self }
}

struct MuseWindow: View {
    @Binding var settingsPanel: MuseSettingsPanel?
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
    private enum NetworkPanelRequest { case invitation, upnp }
    @State private var pendingNetworkPanel: NetworkPanelRequest?
    @EnvironmentObject private var lan: LANAudio
    @EnvironmentObject private var upnp: UPnPModel
    @State private var renameID: String?
    @State private var alias = ""
    @State private var expandedLibraries: Set<String> = []
    @State private var queueOpen = false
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
        let index: UUID
        let format: MuseSourceFormat?
        let query: String
        let artist: String?
        let participation: Bool
        let sort: MuseAlbumSort
    }
    private var activeSearch: MuseSearchIndex { page?.peer.flatMap { lan.index($0)?.search } ?? searchIndex }
    private var sidebarDevices: [String] {
        guard lan.role != .server else { return [] }
        return Set(lan.trusted.keys).union([lan.activeLibrary].compactMap { $0 }).sorted { lan.name($0) < lan.name($1) }
    }
    private var activeAlbums: [MuseAlbum] { page?.peer.map { lan.index($0)?.sorted(albumSort) ?? [] } ?? albums }
    private var activeArtists: [MuseArtist] { page?.peer.map { lan.index($0)?.artists ?? [] } ?? artists }
    private var albumQueryKey: AlbumQueryKey {
        let detail = albumID.map { id in activeAlbums.contains { $0.id == id } } ?? false
        return AlbumQueryKey(index: activeSearch.id, format: page?.format, query: detail ? wallQuery : query,
                             artist: wallArtist, participation: includeParticipation, sort: albumSort)
    }

    private var content: some View {
        VStack(spacing: 0) {
            NavigationSplitView(columnVisibility: Binding(
                get: { sidebarOpen ? .all : .detailOnly },
                set: { sidebarOpen = $0 != .detailOnly }
            )) {
                sidebar.background(MuseSidebarDragPolicy())
                    .navigationSplitViewColumnWidth(min: museSidebarMinimumWidth, ideal: museSidebarMinimumWidth, max: musePanelMaximumWidth)
                    .toolbar(removing: .sidebarToggle)
            } detail: {
                MuseQueueSplit(isPresented: queueOpen) { libraryDetail } panel: { queuePanel }
                    .navigationTitle(page?.title ?? L10n.text("browser.library"))
                    .toolbar { toolbar }
            }
            Divider()
            playerBar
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
    }

    @ViewBuilder private var playerBar: some View {
        if lan.receivingAudio && !lan.managed {
            HStack { Image(systemName: "network"); Text(lan.title); Spacer(); Button(L10n.text("lan.stop")) { lan.stopAudio() } }.padding()
        } else { MusePlayer(queueOpen: $queueOpen, showOutput: { settingsPanel = .output }, openAlbum: { song in
            if !song.url.isFileURL, let peer = model.remotePeer {
                page = .remoteAlbums(peer); query = ""; wallQuery = ""; wallArtist = nil
                chosenArea = song.area; albumID = song.url.deletingLastPathComponent().absoluteString
                return
            }
            guard let album = albums.first(where: { $0.id == song.albumID }) else { return }
            let destination = page?.destination(forLocalAlbum: album) ?? .albums
            if page != destination { wallQuery = ""; wallArtist = nil }
            else if albumID == nil { wallQuery = query }
            page = destination
            query = ""
            chosenArea = song.area
            albumID = song.albumID
        }, canOpenAlbum: model.current.map { song in !song.url.isFileURL || albums.contains { $0.id == song.albumID } } ?? false,
            remoteLyrics: lan.lyrics(for: model.current?.url, peer: model.remotePeer)) }
    }
    var body: some View {
        content.frame(minWidth: 850, minHeight: 520)
        .alert(L10n.text("lists.title"), isPresented: Binding(get: { playlists.error != nil }, set: { if !$0 { playlists.error = nil } })) {
            Button(L10n.text("common.done")) { playlists.error = nil }
        } message: { Text(playlists.error ?? "") }
        .sheet(item: $settingsPanel, onDismiss: {
            if let request = pendingNetworkPanel {
                pendingNetworkPanel = nil
                if request == .upnp || lan.pending != nil { settingsPanel = .network }
            }
        }) { panel in
            switch panel {
            case .output: MuseOutputSettings()
            case .eq: MuseEQEditor(initial: model.eqPresets.active(on: model.eqOutputUID), outputUID: model.eqOutputUID)
            case .network: MuseLANWindow(lan: lan)
            }
        }
        .onChange(of: model.busy == nil) { _, finished in if finished { lan.refreshLibrary() } }
        .onChange(of: model.playing) { _, playing in if playing && lan.receivingAudio && !lan.managed { lan.stopAudio() } }
        .onChange(of: lan.pending) { _, pending in if pending != nil { requestNetworkPanel(.invitation) } }
        .onChange(of: upnp.panelRequest) { _, _ in requestNetworkPanel(.upnp) }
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
                if page?.peer == nil, let albumID, !albums.contains(where: { album in
                    album.id == albumID && (page?.format.map { album.sourceFormats.contains($0) } ?? true)
                }) { leaveAlbum() }
            } catch is CancellationError {
                // A newer library snapshot superseded this one.
            } catch {
                NSLog("Muse: library indexing failed: %@", error.localizedDescription)
            }
        }
        .task(id: albumQueryKey) {
            guard page == nil || page == .albums || page?.format != nil || page?.peer.map({ page == .remoteAlbums($0) }) == true else { return }
            let key = albumQueryKey
            guard !key.query.isEmpty || key.artist != nil || key.format != nil else { return }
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

    private func requestNetworkPanel(_ request: NetworkPanelRequest) {
        if settingsPanel == nil { settingsPanel = .network }
        else if settingsPanel != .network && pendingNetworkPanel != .upnp { pendingNetworkPanel = request }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "waveform").font(.title2.bold()).foregroundStyle(.teal)
                Text("Muse").font(.system(.title2, design: .rounded).bold())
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
                    ForEach(MuseSourceFormat.allCases, id: \.self) { format in
                        Label(format.rawValue, systemImage: "opticaldisc").tag(MuseSidebarItem.page(.formatAlbums(format)))
                    }
                    Label(MuseTrackScope.recent.title, systemImage: "clock").tag(MuseSidebarItem.page(.tracks(.recent)))
                    Label(MuseTrackScope.frequent.title, systemImage: "chart.bar").tag(MuseSidebarItem.page(.tracks(.frequent)))
                    Label(L10n.text("lists.title"), systemImage: "music.note.list").tag(MuseSidebarItem.page(.playlists))
                    ForEach(sidebarDevices, id: \.self) { id in
                        DisclosureGroup(isExpanded: Binding(
                            get: { expandedLibraries.contains(id) },
                            set: { if $0 { expandedLibraries.insert(id) } else { expandedLibraries.remove(id) } }
                        )) {
                            Label(L10n.text("browser.albums"), systemImage: "square.grid.2x2")
                                .tag(MuseSidebarItem.page(.remoteAlbums(id)))
                            Label(L10n.text("browser.artists"), systemImage: "person.2")
                                .tag(MuseSidebarItem.page(.remoteArtists(id)))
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
            Divider()
            Button { model.addFolder() } label: { Label(L10n.text("menu.add"), systemImage: "folder.badge.plus") }
                .buttonStyle(.plain).padding(14).disabled(model.busy != nil)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Toggle(isOn: $sidebarOpen) {
                Label(L10n.text("sidebar.toggle"), systemImage: "sidebar.left")
            }.help(L10n.text("sidebar.toggle"))
        }
        ToolbarItemGroup {
            Group {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L10n.text("search.hint"), text: $query).textFieldStyle(.plain)
                        .focused($searching).frame(width: 158)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(L10n.text("search.clear"))
                    }
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background { Button(L10n.text("search.title")) { searching = true }.keyboardShortcut("f").hidden() }
            }
            Button { model.rescan() } label: { Label(L10n.text("library.rescan"), systemImage: "arrow.clockwise") }
                .disabled(model.busy != nil || model.roots.isEmpty).help(L10n.text("library.rescan.help"))
            Button { settingsPanel = .output } label: { Label(L10n.text("output.title"), systemImage: "hifispeaker.2") }
                .help(L10n.text("output.settings.help"))
            Button { settingsPanel = .eq } label: {
                Label(L10n.text("eq.title"), systemImage: "slider.vertical.3")
            }.help(L10n.text("eq.edit"))
            Button { settingsPanel = .network } label: { Label(L10n.text("lan.title"), systemImage: "network") }
                .help(L10n.text("lan.title"))
            Toggle(isOn: $queueOpen) { Label(L10n.text("queue.title"), systemImage: "sidebar.right") }
                .help(queueOpen ? L10n.text("queue.hide") : L10n.text("queue.show"))
        }
    }

    @ViewBuilder private var browser: some View {
        let peer = page?.peer
        let albums = activeAlbums
        let artists = activeArtists
        if peer != nil && albums.isEmpty { MuseNoResults() }
        else if model.tracks.isEmpty && (page == .albums || page == .artists || page?.format != nil || page == nil) {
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
            let detail = albumID.flatMap { id in albums.first { $0.id == id } }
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
                        HStack(alignment: .firstTextBaseline) {
                            Text(L10n.text("browser.albums")).font(.largeTitle.bold())
                            Spacer()
                            Picker(L10n.text("album.sort"), selection: $albumSort) {
                                ForEach(MuseAlbumSort.allCases, id: \.self) { sort in
                                    Text(L10n.text("album.sort.\(sort.rawValue)")).tag(sort)
                                }
                            }.pickerStyle(.menu).fixedSize()
                            Text(L10n.text("library.albums.count", "\(matches.count)")).foregroundStyle(.secondary)
                        }.padding(.horizontal, 20).padding(.top, 16)
                        MuseCoverWall(items: matches, active: detail == nil && !searching,
                                      cover: \.cover, title: \.title, subtitle: \.artist, play: { album in
                            let songs = album.defaultSongs
                            guard let first = songs.first else { return }
                            if let peer { lan.play(songs, starting: first, from: peer) }
                            else { model.play(songs, from: first) }
                        }, reveal: peer == nil ? { album in
                            if let folder = album.songs.first?.albumDirectory { museOpenInSeeker(folder) }
                        } : nil, enqueue: peer == nil ? { album in
                            model.enqueue(album.defaultSongs, next: false)
                        } : nil) { album in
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

    private func leaveAlbum() { albumID = nil; query = wallQuery }
}

private let museSidebarMinimumWidth: CGFloat = 168
private let musePanelMaximumWidth: CGFloat = 400

struct MuseSidebarDragPolicy: NSViewRepresentable {
    final class Probe: NSView {
        private weak var observedItem: NSSplitViewItem?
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

struct MuseQueueSplit<Detail: View, Panel: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width = musePanelMaximumWidth
    @State private var revealing = false
    let isPresented: Bool
    @ViewBuilder let detail: () -> Detail
    @ViewBuilder let panel: () -> Panel

    var body: some View {
        HStack(spacing: 0) {
            detail().frame(maxWidth: .infinity, maxHeight: .infinity)
            ZStack {
                if isPresented || revealing {
                    panel().modifier(MuseQueueResize(width: $width))
                }
            }
            .modifier(MuseQueueReveal(width: isPresented ? width : 0))
            .allowsHitTesting(isPresented)
            .accessibilityHidden(!isPresented)
            .onGeometryChange(for: Bool.self) { $0.size.width > 0 } action: { revealing = $0 }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isPresented)
        .onChange(of: isPresented) { _, open in
            if open { width = musePanelMaximumWidth }
        }
    }
}

private struct MuseQueueReveal: ViewModifier, Animatable {
    var width: CGFloat
    var animatableData: CGFloat {
        get { width }
        set { width = newValue }
    }

    func body(content: Content) -> some View {
        content.frame(width: width, alignment: .leading).clipped()
    }
}

struct MuseQueueResize: ViewModifier {
    static func width(start: CGFloat, translation: CGFloat) -> CGFloat {
        min(musePanelMaximumWidth, max(238, start - translation))
    }
    @Binding var width: CGFloat
    @State private var dragStart: CGFloat?

    func body(content: Content) -> some View {
        content.frame(width: width)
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
                            width = Self.width(start: start, translation: value.translation.width)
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
