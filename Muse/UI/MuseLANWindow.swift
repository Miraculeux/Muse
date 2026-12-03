import SwiftUI

struct MuseLANWindow: View {
    @EnvironmentObject private var model: MuseModel
    @StateObject private var lan = LANAudio()
    @State private var remote = false
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.text("lan.title"), systemImage: "network").font(.title2.bold())
                Spacer()
                Button(L10n.text("common.done")) { dismiss() }
            }
            Text(L10n.text("lan.help")).font(.callout).foregroundStyle(.secondary)
            Toggle(L10n.text("lan.enable"), isOn: Binding(get: { lan.enabled }, set: {
                if $0 { lan.start(model) } else { lan.disable() }
            }))
            if let error = lan.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let peer = lan.pending {
                HStack {
                    Text(L10n.text("lan.invite", peer.displayName))
                    Button(L10n.text("lan.allow")) { lan.accept(true) }
                    Button(L10n.text("common.cancel")) { lan.accept(false) }
                }
            } else if let peer = lan.connected {
                Text(L10n.text("lan.connected", peer.displayName)).font(.headline)
                Picker("", selection: $remote) {
                    Text(L10n.text("lan.push")).tag(false)
                    Text(L10n.text("lan.pull")).tag(true)
                }.pickerStyle(.segmented)
                TextField(L10n.text("search.hint"), text: $query)
                List {
                    if remote {
                        ForEach(lan.remoteTracks.filter { matches($0.title, $0.artist) }) { track in
                            row(track.title, track.artist) { lan.pull(track) }
                        }
                    } else {
                        ForEach(model.tracks.filter { LANAudio.supported($0) && matches($0.museTitle, $0.museArtist) }) { song in
                            row(song.museTitle, song.museArtist) { lan.push(song) }
                        }
                    }
                }
                if !lan.title.isEmpty {
                    HStack { Text(lan.title); Spacer(); Button(L10n.text("lan.stop")) { lan.stopAudio() } }
                }
            } else if lan.enabled {
                if let peer = lan.connecting {
                    Text(L10n.text("lan.wait", peer.displayName))
                } else {
                    Text(L10n.text("lan.nearby")).font(.headline)
                    ForEach(lan.peers, id: \.self) { peer in
                        Button(peer.displayName) { lan.invite(peer) }
                    }
                }
            }
            Spacer(minLength: 0)
        }.padding(20).frame(width: 560, height: 480)
            .onChange(of: model.busy == nil) { _, finished in if finished { lan.refreshLibrary() } }
            .onDisappear { lan.disable() }
    }

    private func matches(_ title: String, _ artist: String) -> Bool {
        query.isEmpty || title.localizedStandardContains(query) || artist.localizedStandardContains(query)
    }
    private func row(_ title: String, _ artist: String, action: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) { Text(title); Text(artist).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            Button(action: action) { Image(systemName: "play.fill") }.accessibilityLabel(L10n.text("lan.play"))
        }
    }
}
