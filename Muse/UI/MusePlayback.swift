import SwiftUI

struct MuseFormatBadge: View {
    @Environment(\.museTheme) private var theme
    let song: Song

    var body: some View {
        if let format = song.sourceFormat, format == .hiRes || format == .mqa {
            Image(format == .hiRes ? .hiResBadge : .mqaBadge)
                .renderingMode(.original)
                .resizable().scaledToFit()
                .frame(width: format == .hiRes ? 18 : 48, height: 18)
                .fixedSize()
                .accessibilityLabel(Text(verbatim: format.rawValue))
                .help(format.rawValue)
        } else if let label = song.formatBadge {
            Text(verbatim: label)
                .font(.system(.caption2, design: .rounded, weight: .semibold))
                .foregroundStyle(theme.onAccent)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(theme.accent, in: Capsule())
                .fixedSize()
        }
    }
}

struct MusePlayer: View {
    @Environment(\.museTheme) private var theme
    @EnvironmentObject var model: MuseModel
    @Binding var queueOpen: Bool
    @Binding var nowPlaying: Bool
    @State private var showQueue = false
    @State private var showVolume = false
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
        let lyrics = remoteLyrics ?? loadedLyrics.flatMap { $0.url == lyricURL ? $0.lyrics : nil }
        VStack(spacing: 0) {
            if nowPlaying, let song = model.current {
                MuseNowPlaying(model: model, song: song, clock: model.playbackClock, lyrics: lyrics,
                               close: { nowPlaying = false }, controls: expandedControls(song))
                    .onDisappear { showQueue = false; showVolume = false }
            } else {
                HStack(spacing: 12) {
                    trackInfo.frame(maxWidth: .infinity, alignment: .leading)
                    MusePlaybackProgress(model: model, clock: model.playbackClock, lyrics: lyrics, controls: transportControls)
                        .containerRelativeFrame(.horizontal) { width, _ in min(530, max(238, width * 0.36)) }
                    outputBar.frame(maxWidth: .infinity, alignment: .trailing)
                }
                .padding(.horizontal, 22).padding(.vertical, 12)
                .background(.ultraThinMaterial, in: UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18))
                .overlay(alignment: .top) { Divider().opacity(0.32).padding(.horizontal, 16) }
            }
        }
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
    }

    private var trackInfo: some View {
        HStack(spacing: 13) {
            Button {
                if let song = model.current { openAlbum(song) }
            } label: {
                MuseCover(url: model.current?.cover, radius: 8).frame(width: 54)
                    .shadow(color: theme.shadow, radius: 4, y: 2)
            }.buttonStyle(.plain).disabled(!canOpenAlbum)
                .accessibilityLabel(L10n.text("player.showAlbum")).help(L10n.text("player.showAlbum.help"))
            Button { nowPlaying = true } label: {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(model.current?.museTitle ?? L10n.text("player.idle")).font(.headline).lineLimit(1)
                        if let song = model.current { MuseFormatBadge(song: song) }
                        if model.current != nil {
                            Image(systemName: "chevron.up").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text(model.current?.museArtist ?? L10n.text("player.idle.help"))
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(model.current == nil)
                .help(L10n.text("player.expand")).accessibilityHint(L10n.text("player.expand"))
        }.frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                if let song = model.current {
                    Text(song.museFormat)
                    if song.url.isFileURL { Button(L10n.text("seeker.open")) { museOpenInSeeker(song.url) } }
                }
            }
    }

    private func modeButton(_ mode: PlaybackMode) -> some View {
        let selected = model.playbackMode == mode
        let title = L10n.text("player.mode.\(mode.rawValue)")
        return Button { model.setPlaybackMode(mode) } label: {
            Image(systemName: mode.symbol)
                .frame(width: 24, height: 26)
                .foregroundStyle(selected ? theme.accent : Color.secondary)
                .background(selected ? theme.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help(title).accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var transportControls: some View {
        HStack(spacing: 12) {
            modeButton(.repeatOne)
            modeButton(.repeatAll)
            HStack(spacing: 20) {
                playbackButtons
            }.font(.title3).disabled(model.current == nil && model.upcoming.isEmpty)
            modeButton(.sequential)
            modeButton(.shuffle)
        }
    }

    private var outputBar: some View {
        HStack(spacing: 9) {
            ViewThatFits(in: .horizontal) {
                volumeControls(width: model.jackVolume == nil ? 158 : 230).fixedSize(horizontal: true, vertical: false)
                volumeButton
            }.layoutPriority(1)
            Button(action: showOutput) {
                VStack(alignment: .leading, spacing: 2) {
                    if let rate = model.outputReadback.rate {
                        Text(verbatim: (model.outputReadback.isUSB ? "USB " : "") + museRateLabel(rate))
                            .font(.caption.monospacedDigit()).fixedSize()
                    }
                    Text(model.outputReadback.deviceName ?? L10n.text("output.none"))
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(minWidth: model.outputReadback.isUSB ? 94 : 62, maxWidth: 96, alignment: .leading)
            }.buttonStyle(.plain)
                .accessibilityLabel(L10n.text("output.show"))
                .accessibilityValue(outputDescription)
                .help(outputDescription)
            if model.outputIsExclusive {
                transport(L10n.text("player.releaseOutput"), "lock.fill", model.pauseAndReleaseOutput)
                    .accessibilityValue(L10n.text("status.exclusive"))
                    .disabled(!model.canReleaseOutput)
            }
            Divider().frame(height: 20)
            Toggle(isOn: $queueOpen) {
                Label(L10n.text("queue.title"), systemImage: "list.bullet")
                    .labelStyle(.iconOnly)
            }
            .toggleStyle(.button).buttonStyle(.plain)
            .foregroundStyle(queueOpen ? theme.accent : Color.primary)
            .help(queueOpen ? L10n.text("queue.hide") : L10n.text("queue.show"))
        }
    }

    private var outputDescription: String {
        let output = model.outputReadback
        let rate = output.rate.map { (output.isUSB ? "USB " : "") + museRateLabel($0) }
        return [L10n.text("output.show"), output.deviceName, rate, model.signal]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    @ViewBuilder private var playbackButtons: some View {
        transport(L10n.text("player.previous"), "backward.end.fill", model.previous)
        transport(model.playing ? L10n.text("player.pause") : L10n.text("player.play"),
                  model.playing ? "pause.circle.fill" : "play.circle.fill", model.toggle)
            .font(.system(size: 36))
            .foregroundStyle(theme.accent)
            .background(Circle().fill(theme.onAccent).frame(width: 26, height: 26))
        transport(L10n.text("player.next"), "forward.end.fill", model.next)
    }

    private func expandedControls(_ song: Song) -> some View {
        HStack(spacing: 22) {
            Menu {
                ForEach(PlaybackMode.allCases, id: \.self) { mode in
                    Button { model.setPlaybackMode(mode) } label: {
                        Label(L10n.text("player.mode.\(mode.rawValue)"), systemImage: mode.symbol)
                    }
                }
            } label: { Image(systemName: model.playbackMode.symbol) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(L10n.text("player.mode.\(model.playbackMode.rawValue)"))
            playbackButtons
            volumeButton
        }
        .font(.title3)
        .frame(maxWidth: .infinity)
        .overlay(alignment: .leading) {
            Button { openAlbum(song) } label: {
                Label(song.museAlbum, systemImage: "square.stack").lineLimit(1)
            }.buttonStyle(.plain).frame(maxWidth: 220, alignment: .leading)
                .disabled(!canOpenAlbum).help(L10n.text("player.showAlbum.help"))
        }
        .overlay(alignment: .trailing) {
            HStack(spacing: 18) {
                MuseFormatBadge(song: song)
                transport(L10n.text("output.show"), "waveform.path.ecg", showOutput)
                transport(L10n.text("queue.title"), "list.bullet") { showQueue.toggle() }
                    .popover(isPresented: $showQueue) { MuseQueue().frame(width: 350, height: 390) }
            }
        }
    }

    private var volumeIcon: String {
        if model.volumeLocked { return "hifispeaker" }
        return model.outputMuted ? "speaker.slash" : "speaker.wave.2"
    }

    private var volumeButton: some View {
        let label = model.volumeLocked ? (model.hardwareVolume ? "volume.hardware" : "volume.fixed.label") : "player.volume.help"
        return transport(L10n.text(label), volumeIcon) {
            showVolume.toggle()
        }.popover(isPresented: $showVolume) {
            HStack(spacing: 16) {
                volumeControls(width: 280)
                outputDetails
            }.padding()
        }
    }

    private func volumeControls(width: CGFloat) -> some View {
        let fixed = model.fixedUSBVolume && !model.hardwareVolume
        let lockedLabel = L10n.text(fixed ? "volume.fixed.label" : "volume.hardware")
        let lockedHelp = L10n.text(fixed ? "volume.fixed.help" : "player.volume.hardware")
        return HStack(spacing: 5) {
            Button(action: model.toggleMute) {
                Image(systemName: volumeIcon)
                    .frame(width: 20, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .accessibilityLabel(model.volumeLocked ? lockedLabel : L10n.text(model.outputMuted ? "player.unmute" : "player.mute"))
                .help(model.volumeLocked ? lockedHelp : L10n.text(model.outputMuted ? "player.unmute" : "player.mute"))
            Group {
                if let level = model.jackVolume {
                    JackVolumeControl(value: level, commit: model.setJackVolume)
                } else {
                    MuseVolumeControl(value: fixed ? 0 : model.volumeDecibels, range: MuseVolumeScale.range,
                                      step: 1, fineStep: 0.1, unit: .decibels, muted: !fixed && model.volume == 0, live: true,
                                      unavailableLabel: model.volumeLocked ? lockedLabel : nil,
                                      commit: model.setVolumeDecibels)
                }
            }.frame(width: width)
        }.foregroundStyle(.secondary).disabled(model.volumeLocked || model.preparingManagedJack)
            .help(model.volumeLocked ? lockedHelp : L10n.text("player.volume.help"))
    }

    private var outputDetails: some View {
        Button(action: showOutput) {
            VStack(alignment: .leading, spacing: 3) {
                Label(model.signal.isEmpty ? L10n.text("signal.none") : model.signal, systemImage: "waveform.path.ecg")
                    .font(.caption.bold()).foregroundStyle(Color.accentColor)
                HStack(spacing: 4) {
                    Text(model.outputReadback.deviceName ?? L10n.text("output.none"))
                    if let rate = model.outputReadback.rate {
                        Text(verbatim: (model.outputReadback.isUSB ? "· USB " : "· ") + museRateLabel(rate))
                            .fixedSize()
                    }
                }.font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).frame(minWidth: 86, idealWidth: 150, maxWidth: 190, alignment: .leading)
        }.buttonStyle(.plain).help(L10n.text("output.show"))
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
        VStack(spacing: 3) {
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

struct MuseTimeline: View {
    @Environment(\.museTheme) private var theme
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
        let total = canSeek ? museTime(ceil(duration)) : "—"
        HStack(spacing: 6) {
            // Reserve the full timestamp width so dragging never shifts the track's coordinate space.
            ZStack(alignment: .trailing) {
                Text(total).hidden()
                Text(museTime(canSeek && position == end ? ceil(end) : position))
            }.fixedSize()
            GeometryReader { geometry in
                let inset: CGFloat = 6
                let width = max(1, geometry.size.width - 2 * inset)
                let x = width * position / end
                let time = { (location: CGFloat) in end * min(1, max(0, (location - inset) / width)) }
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(height: 4)
                    Capsule().fill(Color.accentColor).frame(width: x, height: 4)
                    Circle().fill(timelineFocused ? theme.onAccent : .white).frame(width: 2 * inset)
                        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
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
            Text(total).fixedSize()
        }
        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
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
        // Row indices identify occurrences only within the same playback session.
        MuseQueueList(model: model).id(model.queueSession)
    }
}

private struct MuseQueueList: View {
    @ObservedObject var model: MuseModel
    @State private var selection: Int?

    var body: some View {
        let revision = model.queueRevision
        let rows = model.queueRows
        let currentIndex = model.current == nil ? nil : model.history.count
        if rows.isEmpty {
            ContentUnavailableView(L10n.text("queue.empty"), systemImage: "text.line.first.and.arrowtriangle.forward",
                                   description: Text(L10n.text("queue.empty.help")))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $selection) {
                ForEach(rows.indices, id: \.self) { index in
                    let song = rows[index]
                    HStack(spacing: 8) {
                        row(song, at: index, current: index == currentIndex)
                        Menu {
                            Button(L10n.text("queue.up")) { model.moveQueued(from: [index], to: index - 1, revision: revision) }
                                .disabled(index == 0)
                            Button(L10n.text("queue.down")) { model.moveQueued(from: [index], to: index + 2, revision: revision) }
                                .disabled(index + 1 == rows.count)
                            Divider()
                            if song.url.isFileURL { Button(L10n.text("seeker.open")) { museOpenInSeeker(song.url) } }
                            Button(L10n.text("queue.remove"), role: .destructive) { model.removeQueued(at: [index], revision: revision) }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel(L10n.text("queue.actions"))
                    }.tag(index)
                }
                .onMove { model.moveQueued(from: $0, to: $1, revision: revision) }
                .onDelete { model.removeQueued(at: $0, revision: revision) }
            }.listStyle(.inset)
            .contextMenu(forSelectionType: Int.self) { _ in } primaryAction: { indices in
                if let index = indices.first { model.playFromQueue(at: index, revision: revision) }
            }
        }
    }

    private func row(_ song: Song, at index: Int, current: Bool) -> some View {
        HStack(spacing: 8) {
            Group {
                if current {
                    Image(systemName: "waveform").foregroundStyle(Color.accentColor)
                        .accessibilityLabel(L10n.text("tracks.current"))
                } else {
                    Text("\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }.frame(width: 26, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                MuseQueueTitle(song: song)
                HStack(spacing: 6) {
                    Text(song.museArtist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(museTime(song.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                }
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct MuseQueueTitle: View {
    let song: Song
    var body: some View {
        HStack(spacing: 5) {
            Text(song.museTitle)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .help(song.museTitle)
            MuseFormatBadge(song: song)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MuseOutputSettings: View {
    @EnvironmentObject var model: MuseModel
    @EnvironmentObject private var raatMonitor: RAATMonitor
    @State private var pending: Int?
    @State private var pendingUID = ""
    @State private var pendingFixedOutput: MuseDevice?
    private var deviceName: String {
        model.effectiveDevice?.name ?? L10n.text("output.none")
    }

    var body: some View {
        Form {
            Section(L10n.text("output.deviceSection")) {
                Picker(L10n.text("output.device"), selection: Binding(get: { model.outputSelectionUID }, set: { model.chooseDevice($0) })) {
                    Text(L10n.text("output.follow")).tag("")
                    ForEach(model.devices.filter { !$0.uid.isEmpty }, id: \.uid) { Text($0.name).tag($0.uid) }
                    if !model.outputSelectionUID.isEmpty && !model.devices.contains(where: { $0.uid == model.outputSelectionUID }) {
                        Text(L10n.text("output.offline")).tag(model.outputSelectionUID)
                    }
                }
                LabeledContent(L10n.text("output.active"), value: deviceName)
                HStack {
                    if let rate = model.outputReadback.rate {
                        Text(museRateLabel(rate)).monospacedDigit()
                    }
                    Spacer()
                    Button(L10n.text("output.refresh")) { model.refreshDevices() }
                }
                if !model.outputReadback.isUSB {
                    Text(L10n.text("output.usbHint")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let device = model.effectiveDevice, model.outputReadback.isUSB {
                dacSettings(device)
            }
            Section(L10n.text("signal.path")) {
                if let song = model.current, song.sourceFormat == .mqa {
                    let specs = [song.bitDepth > 0 ? "\(song.bitDepth)-bit" : nil, song.museSampleRate]
                        .compactMap { $0 }.joined(separator: " / ")
                    LabeledContent(L10n.text("signal.file"), value: specs.isEmpty ? "MQA FLAC" : "MQA FLAC · " + specs)
                    if let rate = song.mqaOriginalRate, rate > 0 {
                        LabeledContent(L10n.text("signal.mqaOriginalRate"), value: museRateLabel(Double(rate)))
                    }
                } else if let song = model.current, !song.url.isFileURL, song.isOgg {
                    LabeledContent(L10n.text("signal.file"), value: song.museFileType)
                }
                LabeledContent(L10n.text("signal.current"), value: model.signal.isEmpty ? L10n.text("signal.none") : model.signal)
                if !model.signalDetail.isEmpty {
                    Text(model.signalDetail).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if model.current?.url.isFileURL == false, !model.networkStatus.isEmpty {
                    Text(model.networkStatus).foregroundStyle(.secondary)
                }
            }
            DisclosureGroup(L10n.text("output.raatDiscovery")) {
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
        }
        .formStyle(.grouped)
        .onAppear { model.refreshDevices() }
        .onChange(of: model.effectiveDevice?.uid) { _, _ in
            pending = nil
            pendingFixedOutput = nil
        }
        .alert(L10n.text("dop.confirm"), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { value in
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("dop.confirm.rate", "\(value)")) {
                if model.effectiveDevice?.uid == pendingUID { model.confirmDoP(value) }
            }
        } message: { value in
            Text(L10n.text("dop.confirm.help", "\(deviceName)", "\(value)"))
        }
        .alert(L10n.text("volume.fixed"), isPresented: Binding(get: { pendingFixedOutput != nil },
               set: { if !$0 { pendingFixedOutput = nil } }), presenting: pendingFixedOutput) { device in
            Button(L10n.text("common.cancel"), role: .cancel) {}
            Button(L10n.text("volume.fixed.enable")) { model.setFixedUSBVolume(true, for: device) }
        } message: { device in
            Text(L10n.text("volume.fixed.warning", device.name))
        }
    }

    private func dacSettings(_ device: MuseDevice) -> some View {
        Section(L10n.text("output.dacSettings", device.name)) {
            Text(device.uid).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            Toggle(L10n.text("volume.fixed"), isOn: Binding(get: { model.fixedUSBVolume }, set: { enabled in
                if enabled { pendingFixedOutput = device }
                else { model.setFixedUSBVolume(false, for: device) }
            }))
            Text(L10n.text("volume.fixed.help")).font(.caption).foregroundStyle(.secondary)
            DisclosureGroup(L10n.text("output.carriers")) {
                let rates = device.rates.sorted().map {
                    ($0 / 1000).formatted(.number.precision(.fractionLength(0...3))) + " kHz"
                }
                Text(rates.isEmpty ? L10n.text("output.unknown") : rates.joined(separator: L10n.text("common.listSeparator")))
                Text(L10n.text("output.carriers.help"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker(L10n.text("dop.limit"), selection: Binding(get: { model.confirmedMultiplier }, set: { value in
                guard model.effectiveDevice?.uid == device.uid else { return }
                if value == 0 { model.confirmDoP(0) }
                else { pendingUID = device.uid; pending = value }
            })) {
                Text(L10n.text("dop.unknown")).tag(0)
                ForEach(MuseModel.dopMultipliers, id: \.self) { Text("DSD\($0, format: .number.grouping(.never))").tag($0) }
            }
            Text(L10n.text("dop.caution")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct MusePlaybackPreferences: View {
    @EnvironmentObject var model: MuseModel
    @Environment(\.openWindow) private var openWindow
    @State private var confirmSpeakerVolume = false

    var body: some View {
        Form {
            Section(L10n.text("output.speakers")) {
                builtInAccess(Binding(get: { model.preferExclusiveSpeakers }, set: { enabled in
                    if enabled && model.manageSpeakerVolume { confirmSpeakerVolume = true }
                    else { model.setPreferExclusiveSpeakers(enabled) }
                }), manage: Binding(get: { model.manageSpeakerVolume }, set: { enabled in
                    if enabled { confirmSpeakerVolume = true }
                    else { model.manageSpeakerVolume = false }
                }), device: .speaker)
            }
            Section(L10n.text("output.headphones")) {
                builtInAccess(Binding(get: { model.preferExclusiveHeadphones }, set: model.setPreferExclusiveHeadphones),
                              manage: $model.manageHeadphoneVolume, device: .headphones)
            }
            Section(L10n.text("output.usbDACs")) {
                Toggle(L10n.text("output.usbExclusive"), isOn: Binding(get: { model.preferExclusiveUSB },
                                                                      set: model.setPreferExclusiveUSB))
                Text(L10n.text("output.usbExclusive.help")).font(.caption).foregroundStyle(.secondary)
                Toggle(L10n.text("output.match"), isOn: Binding(get: { model.matchUSBRate }, set: model.setMatchUSBRate))
                Text(L10n.text("output.match.help")).font(.caption).foregroundStyle(.secondary)
                Toggle(L10n.text("output.dsdRate"), isOn: Binding(get: { model.preferDSDPCMRate }, set: model.setPreferDSDPCMRate))
                Text(L10n.text("output.dsdRate.help")).font(.caption).foregroundStyle(.secondary)
                Button(L10n.text("output.manageDAC")) { openWindow(id: "audio-output") }
            }
            Section(L10n.text("integer.title")) {
                Toggle(L10n.text("integer.setting"), isOn: Binding(get: { model.strictFLAC }, set: model.setStrictFLAC))
                Text(L10n.text("integer.help")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L10n.text("output.volume")) {
                Picker("ReplayGain", selection: $model.replayGainMode) {
                    ForEach(ReplayGainMode.allCases, id: \.self) { mode in
                        Text(L10n.text("replayGain." + mode.rawValue)).tag(mode)
                    }
                }
                Text(L10n.text("replayGain.help")).font(.caption).foregroundStyle(.secondary)
                if model.hardwareVolume {
                    Text(L10n.text("replayGain.bypassed")).font(.caption)
                } else if model.fixedUSBVolume, let device = model.effectiveDevice {
                    Text(L10n.text("volume.fixed.bypass", device.name)).font(.caption)
                }
                Button(L10n.text("volume.keys.authorize"), action: model.requestVolumeKeys)
                Text(L10n.text("volume.keys.help")).font(.caption).foregroundStyle(.secondary)
            }
            Section(L10n.text("lan.adaptive.title")) {
                Toggle(L10n.text("lan.adaptive.setting"), isOn: $model.adaptiveNetworkPlayback)
                Text(L10n.text("lan.adaptive.help")).font(.caption).foregroundStyle(.secondary)
                Toggle(L10n.text("lan.preferDoP"), isOn: $model.allowNetworkDSDConversion)
                Text(L10n.text("lan.preferDoP.help")).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .alert(L10n.text("volume.speaker.confirm"), isPresented: $confirmSpeakerVolume) {
            Button(L10n.text("common.cancel"), role: .cancel) {}
            if !model.preferExclusiveSpeakers {
                Button(L10n.text("volume.speaker.exclusiveOnly")) {
                    model.manageSpeakerVolume = false
                    model.setPreferExclusiveSpeakers(true)
                }
            }
            Button(L10n.text("volume.speaker.enable"), role: .destructive) {
                model.manageSpeakerVolume = true
                model.setPreferExclusiveSpeakers(true)
            }
        } message: {
            Text(L10n.text("volume.speaker.help"))
        }
    }

    private func builtInAccess(_ exclusive: Binding<Bool>, manage: Binding<Bool>, device: HAL.BuiltInOutput) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L10n.text("output.exclusive"), isOn: exclusive)
            Text(L10n.text(exclusive.wrappedValue ? "output.exclusive.help" : "output.shared.help"))
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Toggle(L10n.text(device == .speaker ? "volume.speaker.manage" : "volume.headphones.manage"), isOn: manage)
                    .disabled(!exclusive.wrappedValue)
                if exclusive.wrappedValue || manage.wrappedValue {
                    Text(L10n.text(device == .speaker ? "volume.speaker.help" : "volume.headphones.help"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.leading, 20)
        }
    }
}
