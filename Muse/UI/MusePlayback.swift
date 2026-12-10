import SwiftUI

struct MusePlayer: View {
    @EnvironmentObject var model: MuseModel
    @Binding var queueOpen: Bool
    let showOutput: () -> Void
    let openAlbum: (Song) -> Void
    let canOpenAlbum: Bool
    let remoteLyrics: TimedLyrics?
    @State private var loadedLyrics: (url: URL, lyrics: TimedLyrics)?
    private var lyricURL: URL? {
        guard let song = model.current, song.url.isFileURL, song.sacd == nil else { return nil }
        return song.url
    }
    var body: some View {
        MusePlaybackProgress(model: model, clock: model.playbackClock,
                             lyrics: remoteLyrics ?? loadedLyrics.flatMap { $0.url == lyricURL ? $0.lyrics : nil },
                             controls: controls)
        .task(id: lyricURL) {
            loadedLyrics = nil
            guard let url = lyricURL else { return }
            do {
                let lyrics = try await MuseLibraryWork.run { try TimedLyrics.load(for: url) }
                try Task.checkCancellation()
                if let lyrics { loadedLyrics = (url, lyrics) }
            } catch is CancellationError {
                return
            } catch {
                NSLog("Muse: could not read lyrics: %@", error.localizedDescription)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 8).background(.bar)
    }

    private var controls: some View {
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                Button {
                    if let song = model.current { openAlbum(song) }
                } label: {
                    MuseCover(url: model.current?.cover, radius: 5).frame(width: 46)
                }.buttonStyle(.plain).disabled(!canOpenAlbum)
                    .accessibilityLabel(L10n.text("player.showAlbum")).help(L10n.text("player.showAlbum.help"))
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.current?.museTitle ?? L10n.text("player.idle")).font(.headline).lineLimit(1)
                    Text(model.current?.museArtist ?? L10n.text("player.idle.help"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(minWidth: 105, idealWidth: 190, maxWidth: 220, alignment: .leading)
                .contextMenu {
                    if let song = model.current {
                        Text(song.museFormat)
                        if song.url.isFileURL { Button(L10n.text("seeker.open")) { museOpenInSeeker(song.url) } }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                ForEach(PlaybackMode.allCases, id: \.self) { mode in
                    let selected = model.playbackMode == mode
                    let title = L10n.text("player.mode.\(mode.rawValue)")
                    Button { model.setPlaybackMode(mode) } label: {
                        Image(systemName: mode.symbol)
                            .frame(width: 26, height: 24)
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            .background(selected ? Color.accentColor.opacity(0.14) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).help(title).accessibilityLabel(title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack(spacing: 12) {
                transport(L10n.text("player.previous"), "backward.end.fill", model.previous)
                transport(model.playing ? L10n.text("player.pause") : L10n.text("player.play"), model.playing ? "pause.circle.fill" : "play.circle.fill", model.toggle)
                    .font(.title)
                transport(L10n.text("player.next"), "forward.end.fill", model.next)
                transport(L10n.text("player.releaseOutput"), model.outputIsExclusive ? "lock.fill" : "lock.open", model.pauseAndReleaseOutput)
                    .accessibilityValue(L10n.text(model.outputIsExclusive ? "status.exclusive" : "status.shared"))
                    .disabled(!model.canReleaseOutput)
            }.disabled(model.current == nil && model.upcoming.isEmpty)
                .padding(.horizontal, 6)
            Toggle(isOn: $queueOpen) {
                Label(L10n.text("queue.title"), systemImage: "list.bullet")
                    .labelStyle(.iconOnly)
            }
            .toggleStyle(.button)
            .help(queueOpen ? L10n.text("queue.hide") : L10n.text("queue.show"))
            outputControls.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var outputControls: some View {
        HStack(spacing: 16) {
            HStack(spacing: 5) {
                Button(action: model.toggleMute) {
                    Image(systemName: model.hardwareVolume ? "lock.fill" : (model.outputMuted ? "speaker.slash" : "speaker.wave.2"))
                        .frame(width: 20, height: 22).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(L10n.text(model.outputMuted ? "player.unmute" : "player.mute"))
                    .help(model.hardwareVolume ? L10n.text("player.volume.hardware") : L10n.text(model.outputMuted ? "player.unmute" : "player.mute"))
                Group {
                    if let level = model.headphoneDeviceLevel {
                        MuseVolumeControl(value: Double(level) * 100, range: 0...100,
                                          step: MuseVolumeScale.jackStepPercent, fineStep: MuseVolumeScale.jackFinePercent,
                                          unit: .jackPercent, muted: level == 0, live: true,
                                          detail: L10n.text("volume.headphones.level"),
                                          commit: { model.setHeadphoneDeviceLevel(Float($0 / 100)) })
                    } else {
                        MuseVolumeControl(value: model.volumeDecibels, range: MuseVolumeScale.range,
                                          step: 1, fineStep: 0.1, unit: .decibels, muted: model.volume == 0, live: true,
                                          unavailableLabel: model.hardwareVolume ? L10n.text("volume.hardware") : nil,
                                          commit: model.setVolumeDecibels)
                    }
                }.frame(width: 280)
            }.foregroundStyle(.secondary).disabled(model.hardwareVolume)
                .help(model.hardwareVolume ? L10n.text("player.volume.hardware") : L10n.text("player.volume.help"))
            Button(action: showOutput) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(model.signal.isEmpty ? L10n.text("signal.none") : model.signal, systemImage: "waveform.path.ecg")
                        .font(.caption.bold()).foregroundStyle(Color.accentColor)
                    Text(model.effectiveDevice?.name ?? L10n.text("output.none")).font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1).frame(minWidth: 86, idealWidth: 150, maxWidth: 190, alignment: .leading)
            }.buttonStyle(.plain).help(L10n.text("output.show"))
        }
    }

    private func transport(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }
}

private struct MusePlaybackProgress<Controls: View>: View {
    let model: MuseModel
    @ObservedObject var clock: MusePlaybackClock
    let lyrics: TimedLyrics?
    let controls: Controls
    @GestureState private var draft: Double?

    var body: some View {
        let position = draft ?? clock.seconds
        VStack(spacing: 6) {
            if let lyrics {
                let line = lyrics.line(at: position)
                Text(verbatim: line ?? " ").font(.body).lineLimit(1)
                    .id(line).frame(maxWidth: .infinity).accessibilityHidden(line == nil)
            }
            controls
            MuseTimeline(model: model, duration: clock.duration, seconds: position, draft: $draft)
                .id(model.current?.id).frame(minWidth: 105)
        }
    }
}

private struct MuseTimeline: View {
    let model: MuseModel
    let duration: Double
    let seconds: Double
    let draft: GestureState<Double?>
    @FocusState private var timelineFocused: Bool
    @State private var scrub: MuseModel.Scrub?

    var body: some View {
        let canSeek = model.current != nil && duration.isFinite && duration > 0
        let end = canSeek ? duration : 1
        let position = min(end, max(0, seconds))
        VStack(spacing: 2) {
            GeometryReader { geometry in
                let inset: CGFloat = 6
                let width = max(1, geometry.size.width - 2 * inset)
                let x = width * position / end
                let time = { (location: CGFloat) in end * min(1, max(0, (location - inset) / width)) }
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(height: 4)
                    Capsule().fill(Color.accentColor).frame(width: x, height: 4)
                    Circle().fill(.primary).frame(width: 2 * inset)
                        .overlay {
                            if timelineFocused {
                                Circle().strokeBorder(Color.accentColor, lineWidth: 2)
                            }
                        }
                        .offset(x: x - inset)
                }
                .padding(.horizontal, inset)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .updating(draft) { event, value, _ in value = time(event.location.x) }
                    .onChanged { _ in
                        if scrub == nil { scrub = model.beginScrub() }
                    }
                    .onEnded { event in
                        if let scrub { model.finishScrub(scrub, at: time(event.location.x)) }
                        scrub = nil
                    })
                .onChange(of: draft.wrappedValue != nil) { _, dragging in
                    if !dragging { cancelPendingScrub() }
                }
                .onDisappear { cancelPendingScrub() }
            }
            .frame(height: 20)
            .focusable()
            .focused($timelineFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                if direction == .left { model.seek(max(0, position - 5)) }
                if direction == .right { model.seek(min(end, position + 5)) }
            }
            .accessibilityRepresentation {
                Slider(value: Binding(get: { position }, set: { model.seek($0) }), in: 0...end) {
                    Text(L10n.text("player.progress"))
                }
            }
            .disabled(!canSeek)
            HStack {
                Text(museTime(canSeek && position == end ? ceil(end) : position))
                Spacer()
                Text(canSeek ? museTime(ceil(duration)) : "—")
            }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func cancelPendingScrub() {
        guard let pending = scrub else { return }
        scrub = nil
        model.cancelScrub(pending)
    }
}

struct MuseQueue: View {
    @EnvironmentObject var model: MuseModel

    var body: some View {
        let revision = model.queueRevision
        let upcoming = model.upcoming
        VStack(alignment: .leading, spacing: 0) {
            if let current = model.current {
                HStack(spacing: 12) {
                    MuseCover(url: current.cover, radius: 5).frame(width: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Label(model.playing ? L10n.text("player.now") : L10n.text("tracks.current"), systemImage: "waveform")
                            .font(.caption).foregroundStyle(Color.accentColor)
                        MuseQueueTitle(title: current.museTitle).font(.headline)
                        Text(current.museArtist).foregroundStyle(.secondary).font(.caption).lineLimit(1)
                    }
                }.padding(18)
                Divider()
            }
            if upcoming.isEmpty {
                ContentUnavailableView(L10n.text("queue.empty"), systemImage: "text.line.first.and.arrowtriangle.forward",
                                       description: Text(L10n.text("queue.empty.help")))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section(L10n.text("queue.upcoming", "\(upcoming.count)")) {
                        ForEach(Array(upcoming.enumerated()), id: \.offset) { i, song in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(i + 1)").font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary).frame(width: 26, alignment: .trailing)
                                VStack(alignment: .leading, spacing: 3) {
                                    MuseQueueTitle(title: song.museTitle)
                                    HStack(spacing: 6) {
                                        Text(song.museArtist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                        Spacer(minLength: 0)
                                        Text(museTime(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                                    }
                                }
                                Menu {
                                    Button(L10n.text("queue.up")) { model.moveQueued(from: IndexSet(integer: i), to: i - 1, revision: revision) }
                                        .disabled(i == 0)
                                    Button(L10n.text("queue.down")) { model.moveQueued(from: IndexSet(integer: i), to: i + 2, revision: revision) }
                                        .disabled(i + 1 == upcoming.count)
                                    Divider()
                                    if song.url.isFileURL { Button(L10n.text("seeker.open")) { museOpenInSeeker(song.url) } }
                                    Button(L10n.text("queue.remove"), role: .destructive) { model.removeQueued(at: IndexSet(integer: i), revision: revision) }
                                } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(L10n.text("queue.actions"))
                            }.padding(.vertical, 3)
                        }
                        .onMove { model.moveQueued(from: $0, to: $1, revision: revision) }
                        .onDelete { model.removeQueued(at: $0, revision: revision) }
                    }
                }.listStyle(.inset)
            }
        }
    }
}

struct MuseQueueTitle: View {
    let title: String
    var body: some View {
        Text(title)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(title)
    }
}

struct MuseOutputSettings: View {
    @EnvironmentObject var model: MuseModel
    @EnvironmentObject private var raatMonitor: RAATMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var pending: Int?
    @State private var pendingUID = ""
    private var deviceName: String {
        model.effectiveDevice?.name ?? L10n.text("output.none")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(L10n.text("output.title"), systemImage: "hifispeaker.2").font(.title2.bold())
                Spacer()
                Button(L10n.text("common.done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(20)
            Divider()
            Form {
                Section(L10n.text("output.deviceSection")) {
                    Picker(L10n.text("output.device"), selection: Binding(get: { model.selectedUID }, set: { model.chooseDevice($0) })) {
                        Text(L10n.text("output.follow")).tag("")
                        ForEach(model.devices.filter { !$0.uid.isEmpty }, id: \.uid) { Text($0.name).tag($0.uid) }
                        if !model.selectedUID.isEmpty && !model.devices.contains(where: { $0.uid == model.selectedUID }) {
                            Text(L10n.text("output.offline")).tag(model.selectedUID)
                        }
                    }
                    HStack {
                        Text(deviceName).font(.headline)
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button(L10n.text("output.refresh")) { model.refreshDevices() }
                    }
                    let rates = (model.effectiveDevice?.rates ?? []).sorted().map {
                        ($0 / 1000).formatted(.number.precision(.fractionLength(0...3))) + " kHz"
                    }
                    LabeledContent(L10n.text("output.carriers"), value: rates.isEmpty ? L10n.text("output.unknown") : rates.joined(separator: L10n.text("common.listSeparator")))
                    Text(L10n.text("output.carriers.help"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("RAAT") {
                    Button(L10n.text(raatMonitor.discovering ? "raat.searching" : "raat.discover")) {
                        raatMonitor.refresh()
                    }.disabled(raatMonitor.discovering)
                    if let error = raatMonitor.discoveryError { Text(error).foregroundStyle(.secondary) }
                    if let error = raatMonitor.listenerError { Text(error).foregroundStyle(.secondary) }
                    if raatMonitor.searched && raatMonitor.endpoints.isEmpty { Text(L10n.text("raat.none")) }
                    ForEach(raatMonitor.endpoints) { device in
                        LabeledContent(device.name, value: "\(device.address):\(device.port)")
                    }
                    Text(L10n.text("raat.help")).font(.caption).foregroundStyle(.secondary)
                }
                Section(L10n.text("output.pcm")) {
                    Picker("ReplayGain", selection: $model.replayGainMode) {
                        ForEach(ReplayGainMode.allCases, id: \.self) { mode in
                            Text(L10n.text("replayGain." + mode.rawValue)).tag(mode)
                        }
                    }
                    Text(L10n.text("replayGain.help")).font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("integer.setting"), isOn: Binding(get: { model.strictFLAC }, set: model.setStrictFLAC))
                    Text(L10n.text("integer.help")).font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("output.exclusive"), isOn: Binding(get: { model.preferExclusivePCM },
                                                          set: { model.setPreferExclusivePCM($0) }))
                    Text(L10n.text("output.exclusive.help"))
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("volume.speaker.manage"), isOn: $model.manageSpeakerVolume)
                        .disabled(!model.preferExclusivePCM)
                    Text(L10n.text("volume.speaker.help")).font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("volume.headphones.manage"), isOn: $model.manageHeadphoneVolume)
                        .disabled(!model.preferExclusivePCM)
                    Text(L10n.text("volume.headphones.help")).font(.caption).foregroundStyle(.secondary)
                    Button(L10n.text("volume.keys.authorize"), action: model.requestVolumeKeys)
                    Text(L10n.text("volume.keys.help")).font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("output.match"), isOn: Binding(get: { model.matchUSBRate },
                                                               set: { model.setMatchUSBRate($0) }))
                    Text(L10n.text("output.match.help"))
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle(L10n.text("output.dsdRate"), isOn: Binding(get: { model.preferDSDPCMRate },
                                                                        set: { model.setPreferDSDPCMRate($0) }))
                    Text(L10n.text("output.dsdRate.help"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(L10n.text("signal.path")) {
                    LabeledContent(L10n.text("signal.current"), value: model.signal.isEmpty ? L10n.text("signal.none") : model.signal)
                    if !model.signalDetail.isEmpty {
                        Text(model.signalDetail).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Section(L10n.text("lan.adaptive.title")) {
                        Toggle(L10n.text("lan.adaptive.setting"), isOn: $model.adaptiveNetworkPlayback)
                        Text(L10n.text("lan.adaptive.help")).font(.caption).foregroundStyle(.secondary)
                        if !model.networkStatus.isEmpty { Text(model.networkStatus).foregroundStyle(.secondary) }
                    }
                }
                Section(L10n.text("dop.capability")) {
                    Toggle(L10n.text("lan.preferDoP"), isOn: $model.allowNetworkDSDConversion)
                    Text(L10n.text("lan.preferDoP.help")).font(.caption).foregroundStyle(.secondary)
                    Picker(L10n.text("dop.limit"), selection: Binding(get: { model.confirmedMultiplier }, set: { value in
                        if value == 0 { model.confirmDoP(0) }
                        else if let device = model.effectiveDevice { pendingUID = device.uid; pending = value }
                    })) {
                        Text(L10n.text("dop.unknown")).tag(0)
                        ForEach([64, 128, 256, 512], id: \.self) { Text("DSD\($0, format: .number.grouping(.never))").tag($0) }
                    }.disabled(model.effectiveDevice == nil)
                    Text(L10n.text("dop.caution"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        }
        .frame(width: 500, height: 525)
        .onAppear { model.refreshDevices() }
        .alert(L10n.text("dop.confirm"), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { value in
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("dop.confirm.rate", "\(value)")) {
                if model.effectiveDevice?.uid == pendingUID { model.confirmDoP(value) }
            }
        } message: { value in
            Text(L10n.text("dop.confirm.help", "\(deviceName)", "\(value)"))
        }
    }
}
