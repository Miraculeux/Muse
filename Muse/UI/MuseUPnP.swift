import SwiftUI

struct MuseUPnPMenu: View {
    @EnvironmentObject private var upnp: UPnPModel
    let songs: [Song]
    var body: some View {
        Menu {
            ForEach(upnp.renderers) { renderer in
                Button(renderer.name) { upnp.cast(songs, on: renderer) }
            }
            if upnp.renderers.isEmpty { Text(L10n.text("upnp.noDevices")) }
            QueueAction(controller: upnp.controller, songs: songs)
        } label: { Label(L10n.text("upnp.playOn"), systemImage: "hifispeaker") }
            .disabled(!upnp.ready || songs.isEmpty || songs.contains(where: { !$0.url.isFileURL }))
    }

    private struct QueueAction: View {
        @ObservedObject var controller: UPnPController
        let songs: [Song]
        var body: some View {
            if controller.current != nil {
                Divider()
                Button(L10n.text("upnp.append")) { controller.append(songs) }.disabled(controller.busy)
            }
        }
    }
}

struct MuseUPnPPanel: View {
    @EnvironmentObject private var model: MuseModel
    @ObservedObject var upnp: UPnPModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(L10n.text("upnp.title")).font(.headline)
            Toggle(L10n.text("upnp.enable"), isOn: Binding(get: { upnp.enabled }, set: upnp.setEnabled))
            Text(L10n.text("upnp.privacy")).font(.caption).foregroundStyle(.secondary)
            if upnp.enabled {
                HStack {
                    Label(L10n.text(upnp.ready ? "upnp.ready" : "upnp.starting"), systemImage: "network")
                    Spacer()
                    Button(L10n.text("upnp.refresh")) { upnp.ready ? upnp.refresh() : upnp.retry() }
                }
                if let error = upnp.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                if upnp.renderers.isEmpty { Text(L10n.text("upnp.noDevices")).foregroundStyle(.secondary) }
                else {
                    let songs = [model.current].compactMap { $0 } + model.upcoming
                    Menu(L10n.text("upnp.castQueue")) {
                        ForEach(upnp.renderers) { renderer in
                            Button(renderer.name) {
                                upnp.cast(songs, on: renderer)
                            }
                        }
                    }.disabled(!upnp.ready || songs.isEmpty || songs.contains { !$0.url.isFileURL })
                    Text(L10n.text("upnp.libraryHelp")).font(.caption).foregroundStyle(.secondary)
                }
                MuseUPnPControls(controller: upnp.controller)
            }
        }
    }
}

private struct MuseUPnPControls: View {
    @ObservedObject var controller: UPnPController
    @State private var seek = 0.0
    @State private var seeking = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let renderer = controller.renderer {
                Label(renderer.name, systemImage: "hifispeaker.fill").font(.headline)
                Text(controller.current?.title ?? L10n.text("player.idle")).lineLimit(1)
                HStack {
                    Button { controller.skip(-1) } label: { Image(systemName: "backward.end.fill") }
                        .disabled(controller.index == 0).help(L10n.text("player.previous"))
                    Button { controller.toggle() } label: { Image(systemName: controller.playing ? "pause.fill" : "play.fill") }
                        .disabled(controller.current == nil || (controller.playing && !controller.canPause))
                        .help(L10n.text(controller.playing ? "player.pause" : "player.play"))
                    Button { controller.stop() } label: { Image(systemName: "stop.fill") }.help(L10n.text("lan.stop"))
                    Button { controller.skip(1) } label: { Image(systemName: "forward.end.fill") }
                        .disabled(controller.index + 1 >= controller.queue.count).help(L10n.text("player.next"))
                    Spacer()
                    Text(L10n.text("upnp.state.\(controller.state)")).foregroundStyle(.secondary)
                    if controller.busy { ProgressView().controlSize(.small) }
                }.disabled(controller.busy)
                HStack {
                    Text(museTime(controller.position)).monospacedDigit()
                    Slider(value: Binding(get: { seeking ? seek : controller.position }, set: { seek = $0 }),
                           in: 0...max(1, controller.duration), onEditingChanged: { editing in
                        seeking = editing
                        if !editing { controller.seek(seek) }
                    }).disabled(!controller.canSeek || controller.duration <= 0 || controller.busy)
                        .accessibilityLabel(L10n.text("upnp.seek"))
                    Text(museTime(controller.duration)).monospacedDigit()
                }
                HStack {
                    Button { controller.toggleMute() } label: {
                        Image(systemName: controller.muted ? "speaker.slash" : "speaker.wave.2")
                    }.disabled(!controller.canMute).help(L10n.text("upnp.mute"))
                    if let service = renderer.rendering {
                        if let range = controller.volumeDBRange {
                            let width = range.upperBound - range.lowerBound
                            MuseVolumeControl(value: controller.volumeDecibels, range: range,
                                              step: min(width, max(1, service.volumeDBStep)),
                                              fineStep: min(width, max(0.1, service.volumeDBStep)),
                                              unit: .decibels, muted: controller.muted, commit: controller.setVolumeDecibels)
                                .id(renderer.id)
                        } else {
                            let step = min(100, 100 * service.volumeStep / (service.volumeRange.upperBound - service.volumeRange.lowerBound))
                            MuseVolumeControl(value: 100 * controller.volume, range: 0...100, step: step, fineStep: step,
                                              unit: .percent, muted: controller.muted,
                                              commit: { controller.setVolume($0 / 100) })
                                .disabled(!controller.canVolume).id(renderer.id)
                        }
                    }
                }.disabled(controller.busy)
                if controller.volumeDBRange == nil {
                    Text(L10n.text("upnp.volumeNoDB")).font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(L10n.text("upnp.volumePrecision")).font(.caption).foregroundStyle(.secondary)
                }
                if let warning = controller.volumeDBError ?? renderer.rendering?.volumeDBWarning {
                    Text(L10n.text("upnp.volumeDBFailed", warning)).font(.caption).foregroundStyle(.secondary)
                }
                if !controller.queue.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(controller.queue.indices, id: \.self) { index in
                                HStack {
                                    if index == controller.index { Image(systemName: "speaker.wave.2.fill") }
                                    Text(controller.queue[index].title).lineLimit(1)
                                    Spacer()
                                    if index > controller.index {
                                        Button { controller.remove(at: index) } label: { Image(systemName: "minus.circle") }
                                            .buttonStyle(.plain).disabled(controller.busy).help(L10n.text("common.remove"))
                                    }
                                }
                            }
                        }
                    }.frame(maxHeight: 140)
                }
            }
            if let error = controller.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let warning = controller.eventWarning { Text(warning).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
