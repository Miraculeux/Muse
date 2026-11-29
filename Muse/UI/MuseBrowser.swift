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
                } label: { Label("播放全部", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent)
                Menu {
                    Button("插播全部") { model.enqueue(rows, next: true) }
                    Button("全部加入队尾") { model.enqueue(rows, next: false) }
                } label: { Label("加入队列", systemImage: "text.badge.plus") }
                .fixedSize()
                Spacer()
                Text("\(rows.count) 首曲目").font(.callout).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18).padding(.vertical, 10)
            .disabled(rows.isEmpty)
            Divider()
            Table(rows, selection: $selection, sortOrder: $order) {
                TableColumn("曲目", value: \.museTitle) { song in
                    HStack(spacing: 7) {
                        if currentID == song.id {
                            Image(systemName: "speaker.wave.2.fill").foregroundStyle(Color.accentColor)
                                .accessibilityLabel("当前曲目")
                        }
                        Text(song.museTitle).lineLimit(1)
                        if let area = song.area, !area.isEmpty {
                            Text(museAreaName(area)).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }.help([song.museFormat, song.url.path].joined(separator: "\n"))
                }.width(min: 140, ideal: 220)
                TableColumn("艺术家", value: \.museArtist).width(min: 75, ideal: 140)
                TableColumn("专辑", value: \.museAlbum).width(min: 75, ideal: 150)
                TableColumn("碟", value: \.disc) { Text($0.disc > 0 ? "\($0.disc)" : "—") }
                    .width(32)
                TableColumn("音轨", value: \.number) { Text($0.number > 0 ? "\($0.number)" : "—") }
                    .width(42)
                TableColumn("时长", value: \.duration) { Text(museTime($0.duration)).monospacedDigit() }
                    .width(58)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                let picked = rows.filter { ids.contains($0.id) }
                if let first = picked.first {
                    Button(picked.count == 1 ? "从此曲播放" : "播放所选曲目") {
                        model.play(picked.count == 1 ? rows : picked, from: first)
                    }
                    Button("下一首播放") { model.enqueue(picked, next: true) }
                    Button("加入队尾") { model.enqueue(picked, next: false) }
                    Divider()
                    Button("在访达中显示") { museReveal(picked) }
                }
            } primaryAction: { ids in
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

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 215), spacing: 20)],
                      alignment: .leading, spacing: 22) {
                ForEach(albums) { album in
                    Button { open(album.id) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            MuseCover(url: album.cover).padding(.bottom, 4)
                            Text(album.title).font(.headline).lineLimit(1)
                            Text(album.artist).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("\(album.title) · \(album.artist)")
                    .accessibilityLabel("\(album.title)，\(album.artist)")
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
                    Button(action: back) { Label("专辑墙", systemImage: "chevron.left") }
                        .buttonStyle(.link)
                    Text(album.title).font(.title.bold()).lineLimit(2)
                    Text(album.artist).font(.headline).foregroundStyle(.secondary)
                    Text("\(edition.count) 首曲目 · \(museTime(edition.reduce(0) { $0 + $1.duration }))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(20)
            if areas.count > 1 || !area.isEmpty {
                Picker("音区", selection: Binding(get: { area }, set: { chosenArea = $0 })) {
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
    case "stereo", "2ch": return "立体声"
    case "multichannel", "multi-channel", "multi", "mch": return "多声道"
    case "": return "其他音轨"
    default: return value
    }
}

struct MuseNoResults: View {
    var body: some View {
        ContentUnavailableView("没有匹配的曲目", systemImage: "magnifyingglass",
                               description: Text("试试其他曲名、艺术家或专辑名称。"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
