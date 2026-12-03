import SwiftUI

struct MuseLANWindow: View {
    @EnvironmentObject private var model: MuseModel
    @ObservedObject var lan: LANAudio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.text("lan.title"), systemImage: "network").font(.title2.bold())
                Spacer()
                Button(L10n.text("common.done")) { dismiss() }
            }
            Text(L10n.text("lan.help")).font(.callout).foregroundStyle(.secondary)
            Toggle(L10n.text("lan.discoverOnLaunch"), isOn: $lan.discoverOnLaunch)
            Toggle(L10n.text("lan.enable"), isOn: Binding(get: { lan.enabled }, set: {
                if $0 { lan.start(model) } else { lan.disable() }
            }))
            if let error = lan.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let peer = lan.pending {
                HStack {
                    Text(L10n.text("lan.invite", peer.displayName))
                    Button(L10n.text(lan.canRememberInvitation ? "lan.remember" : "lan.allow")) { lan.accept(true) }
                    Button(L10n.text("common.cancel")) { lan.accept(false) }
                }
            } else if let peer = lan.connected {
                Text(L10n.text("lan.connected", peer.displayName)).font(.headline)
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
            if !lan.trusted.isEmpty {
                Menu(L10n.text("lan.forget")) {
                    ForEach(lan.trusted.keys.sorted(), id: \.self) { id in
                        Button("\(lan.trusted[id] ?? "") · \(id.prefix(8))") { lan.forget(id) }
                    }
                }.fixedSize()
            }
        }.padding(20).frame(width: 520, height: 320)
    }
}
