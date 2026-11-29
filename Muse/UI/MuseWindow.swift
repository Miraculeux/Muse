import SwiftUI

private enum MusePage: Hashable {
    case albums, tracks, folder(URL)

    var title: String {
        switch self {
        case .albums: return "专辑墙"
        case .tracks: return "全部曲目"
        case .folder(let url): return url.lastPathComponent
        }
    }
}

struct MuseWindow: View {
    @EnvironmentObject var model: MuseModel
    @State private var page: MusePage? = .albums
    @State private var query = ""
    @State private var albumID: String?
    @State private var chosenArea: String?
    @State private var wallQuery = ""
    @State private var outputOpen = false
    @State private var queueOpen = false
    @State private var pendingRemoval: URL?
    @State private var hiddenNotice: String?
    @State private var folders: [MuseFolder] = []
    @State private var albums: [MuseAlbum] = []
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                sidebar.navigationSplitViewColumnWidth(min: 168, ideal: 198, max: 290)
            } detail: {
                VStack(alignment: .leading, spacing: 0) {
                    if let message = model.busy {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(message.isEmpty ? "正在处理…" : message)
                        }.font(.callout).padding(10)
                        Divider()
                    }
                    if let message = model.notice, !message.isEmpty, message != hiddenNotice {
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: "info.circle")
                            Text(message).textSelection(.enabled)
                            Spacer()
                            Button { hiddenNotice = message } label: { Image(systemName: "xmark") }
                                .buttonStyle(.plain).accessibilityLabel("关闭提示")
                        }.font(.callout).padding(10)
                        Divider()
                    }
                    MuseBrowserSnapshot(page: page, albumID: albumID, area: chosenArea, query: query, albums: albums,
                                        tracks: model.tracks, currentID: model.current?.id,
                                        busy: model.busy != nil) { browser }
                        .equatable()
                }
                .navigationTitle(page?.title ?? "资料库")
                .toolbar { toolbar }
            }
            .inspector(isPresented: $queueOpen) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("播放队列").font(.title3.bold())
                        Spacer()
                        Button { queueOpen = false } label: { Image(systemName: "sidebar.right") }
                            .buttonStyle(.plain).accessibilityLabel("收起播放队列").help("收起播放队列")
                    }.padding(16)
                    Divider()
                    MuseQueue()
                }.inspectorColumnWidth(min: 238, ideal: 280, max: 400)
            }
            Divider()
            MusePlayer(showOutput: { outputOpen = true }, openAlbum: { song in
                guard albums.contains(where: { $0.id == song.albumID }) else { return }
                if page != .albums { wallQuery = "" }
                else if albumID == nil { wallQuery = query }
                page = .albums
                query = ""
                chosenArea = song.area
                albumID = song.albumID
            }, canOpenAlbum: model.current.map { song in albums.contains { $0.id == song.albumID } } ?? false)
        }
        .frame(minWidth: 850, minHeight: 520)
        .sheet(isPresented: $outputOpen) { MuseOutputSettings().environmentObject(model) }
        .alert("移除资料库文件夹？",
               isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
               presenting: pendingRemoval) { url in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) { model.removeFolder(url) }
        } message: { url in
            Text("「\(url.path)」将不再纳入扫描。磁盘上的音乐文件不会被删除。")
        }
        .onChange(of: model.tracks, initial: true) { _, tracks in
            albums = Dictionary(grouping: tracks, by: \.albumID).map { MuseAlbum(id: $0.key, songs: $0.value) }.sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                if order != .orderedSame { return order == .orderedAscending }
                let artist = $0.artist.localizedStandardCompare($1.artist)
                return artist == .orderedSame ? $0.id < $1.id : artist == .orderedAscending
            }
            if let albumID, !albums.contains(where: { $0.id == albumID }) { leaveAlbum() }
            folders = MuseFolder.tree(roots: model.roots, tracks: tracks)
        }
        .onChange(of: model.roots) { _, roots in
            folders = MuseFolder.tree(roots: roots, tracks: model.tracks)
            if case let .folder(url) = page,
               !roots.contains(where: { url.standardizedFileURL.pathComponents.starts(with: $0.standardizedFileURL.pathComponents) }) {
                page = .albums
            }
        }
        .onChange(of: model.notice) { _, _ in hiddenNotice = nil }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "waveform").font(.title2.bold()).foregroundStyle(.teal)
                Text("Muse").font(.system(.title2, design: .rounded).bold())
            }.padding(.horizontal, 18).padding(.vertical, 16)
            List(selection: Binding(get: { page }, set: { newPage in
                guard newPage != page else { return }
                page = newPage; query = ""; albumID = nil; chosenArea = nil; wallQuery = ""
            })) {
                Section("资料库") {
                    Label("专辑墙", systemImage: "square.grid.2x2").tag(MusePage.albums)
                    Label("全部曲目", systemImage: "music.note.list").tag(MusePage.tracks)
                }
                Section("音乐文件夹") {
                    ForEach(folders) { root in
                        OutlineGroup(root, children: \.children) { folder in
                            Label(folder.id.lastPathComponent, systemImage: "folder")
                                .lineLimit(1).help(folder.id.path)
                                .tag(MusePage.folder(folder.id))
                                .contextMenu {
                                    Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([folder.id]) }
                                    if model.roots.contains(folder.id) {
                                        Divider()
                                        Button("移除文件夹…", role: .destructive) { pendingRemoval = folder.id }
                                    }
                                }
                        }
                    }
                }
            }.listStyle(.sidebar)
            Divider()
            Button { model.addFolder() } label: { Label("添加音乐文件夹…", systemImage: "folder.badge.plus") }
                .buttonStyle(.plain).padding(14).disabled(model.busy != nil)
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Group {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索曲目、艺术家或专辑", text: $query).textFieldStyle(.plain)
                        .focused($searching).frame(width: 158)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel("清除搜索")
                    }
                }.padding(.horizontal, 8).padding(.vertical, 5)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
                    .background { Button("搜索") { searching = true }.keyboardShortcut("f").hidden() }
            }
            Button { model.rescan() } label: { Label("重新扫描", systemImage: "arrow.clockwise") }
                .disabled(model.busy != nil || model.roots.isEmpty).help("重新扫描资料库")
            Button { outputOpen = true } label: { Label("音频输出", systemImage: "hifispeaker.2") }
                .help("信号路径与输出设置")
            Toggle(isOn: $queueOpen) { Label("播放队列", systemImage: "sidebar.right") }
                .help(queueOpen ? "收起播放队列" : "显示播放队列")
        }
    }

    @ViewBuilder private var browser: some View {
        if model.tracks.isEmpty && (page == .albums || page == .tracks || page == nil) {
            ContentUnavailableView {
                Label("资料库还没有音乐", systemImage: "opticaldisc")
            } description: {
                Text("添加音乐所在的文件夹，Muse 将按专辑整理曲目。")
            } actions: {
                Button("添加音乐文件夹…") { model.addFolder() }
                    .buttonStyle(.borderedProminent).disabled(model.busy != nil)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if page == .albums || page == nil {
            if let albumID, let album = albums.first(where: { $0.id == albumID }) {
                MuseAlbumDetail(album: album, query: query, model: model, back: leaveAlbum, chosenArea: $chosenArea).id(albumID)
            } else {
                let matches = query.isEmpty ? albums : albums.filter { album in album.songs.contains { $0.museMatches(query) } }
                if matches.isEmpty { MuseNoResults() }
                else {
                    HStack(alignment: .firstTextBaseline) {
                        Text("专辑墙").font(.largeTitle.bold())
                        Spacer()
                        Text("\(matches.count) 张专辑").foregroundStyle(.secondary)
                    }.padding(.horizontal, 20).padding(.top, 16)
                    MuseAlbumWall(albums: matches) { id in wallQuery = query; query = ""; chosenArea = nil; albumID = id }
                }
            }
        } else {
            let rows = model.tracks.filter { song in
                if case .folder(let directory) = page, !MuseFolder.contains(song, in: directory) { return false }
                return query.isEmpty || song.museMatches(query)
            }
            if rows.isEmpty && query.isEmpty {
                ContentUnavailableView("文件夹中没有曲目", systemImage: "folder",
                                       description: Text("重新扫描以查找此文件夹及子文件夹中的音乐。"))
            } else if rows.isEmpty { MuseNoResults() }
            else { MuseTrackTable(rows, model: model).id(page) }
        }
    }

    private func leaveAlbum() { albumID = nil; query = wallQuery }
}

// Position updates drive the transport, not directory filtering or table sorting.
private struct MuseBrowserSnapshot<Content: View>: View, Equatable {
    let page: MusePage?
    let albumID: String?
    let area: String?
    let query: String
    let albums: [MuseAlbum]
    let tracks: [Song]
    let currentID: String?
    let busy: Bool
    @ViewBuilder let content: () -> Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.page == rhs.page && lhs.albumID == rhs.albumID && lhs.area == rhs.area && lhs.query == rhs.query
        && lhs.currentID == rhs.currentID && lhs.busy == rhs.busy
        && lhs.tracks == rhs.tracks && lhs.albums == rhs.albums
    }

    var body: some View { content() }
}
