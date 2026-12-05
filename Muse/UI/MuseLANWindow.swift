import SwiftUI

struct MuseLANWindow: View {
    @EnvironmentObject private var model: MuseModel
    @EnvironmentObject private var upnp: UPnPModel
    @ObservedObject var lan: LANAudio
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L10n.text("lan.title"), systemImage: "network").font(.title2.bold())
                Spacer()
                Button(L10n.text("common.done")) { dismiss() }
            }
            Picker(L10n.text("lan.role"), selection: Binding(get: { lan.role }, set: { lan.setRole($0, model: model) })) {
                ForEach(LANRole.allCases, id: \.self) { role in
                    Text(L10n.text("lan.role.\(role.rawValue)")).tag(role)
                }
            }.pickerStyle(.radioGroup)
            Text(L10n.text("lan.help")).font(.callout).foregroundStyle(.secondary)
            if !lan.enabled && lan.role != .off {
                Button(L10n.text("lan.retry")) { lan.setRole(lan.role, model: model) }
            }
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
                } else if lan.role.browses {
                    Text(L10n.text("lan.nearby")).font(.headline)
                    ForEach(lan.peers, id: \.self) { peer in
                        Button(peer.displayName) { lan.invite(peer) }
                    }
                } else {
                    Label(L10n.text("lan.listening"), systemImage: "antenna.radiowaves.left.and.right")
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
            MuseUPnPPanel(upnp: upnp)
        }.padding(20)
        }.frame(width: 620, height: 650)
    }
}
