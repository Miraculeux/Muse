import SwiftUI

struct MusePlayer: View {
    @EnvironmentObject var model: MuseModel
    let showOutput: () -> Void
    let openAlbum: (Song) -> Void
    let canOpenAlbum: Bool
    @State private var draft: Double?

    var body: some View {
        let duration = model.current?.duration ?? 0
        let canSeek = duration.isFinite && duration > 0
        let end = canSeek ? duration : 1
        let position = min(end, max(0, draft ?? model.position))
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                Button {
                    if let song = model.current { openAlbum(song) }
                } label: {
                    MuseCover(url: model.current?.cover, radius: 5).frame(width: 46)
                }.buttonStyle(.plain).disabled(!canOpenAlbum)
                    .accessibilityLabel("查看当前专辑").help("查看当前曲目的专辑")
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.current?.museTitle ?? "尚未播放").font(.headline).lineLimit(1)
                    Text(model.current?.museArtist ?? "从资料库选择一首曲目")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }.frame(minWidth: 105, idealWidth: 190, maxWidth: 220, alignment: .leading)
                .contextMenu {
                    if let song = model.current {
                        Text(song.museFormat)
                        Button("在访达中显示") { museReveal([song]) }
                    }
                }
            HStack(spacing: 12) {
                transport("上一首", "backward.end.fill", model.previous)
                transport(model.playing ? "暂停" : "播放", model.playing ? "pause.circle.fill" : "play.circle.fill", model.toggle)
                    .font(.title)
                transport("下一首", "forward.end.fill", model.next)
            }.disabled(model.current == nil && model.upcoming.isEmpty)
            VStack(spacing: 2) {
                Slider(value: Binding(get: { position }, set: { draft = $0 }), in: 0...end) { editing in
                    if !editing, let draft {
                        if canSeek { model.seek(draft) }
                        self.draft = nil
                    }
                }.accessibilityLabel("播放进度").disabled(!canSeek)
                HStack {
                    Text(museTime(position))
                    Spacer()
                    Text(canSeek ? museTime(duration) : "—")
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }.frame(minWidth: 105)
            HStack(spacing: 5) {
                Image(systemName: model.isDoP ? "lock.fill" : "speaker.wave.2")
                Slider(value: $model.volume, in: 0...1).frame(width: 74).accessibilityLabel("音量")
            }.foregroundStyle(.secondary).disabled(model.isDoP)
                .help(model.isDoP ? "DoP 直通时请使用硬件调节音量" : "播放音量")
            Button(action: showOutput) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(model.signal.isEmpty ? "暂无信号" : model.signal, systemImage: "waveform.path.ecg")
                        .font(.caption.bold()).foregroundStyle(Color.accentColor)
                    Text(model.effectiveDevice?.name ?? "无可用输出").font(.caption).foregroundStyle(.secondary)
                }.lineLimit(1).frame(minWidth: 86, idealWidth: 150, maxWidth: 190, alignment: .leading)
            }.buttonStyle(.plain).help("查看信号路径与输出设备")
        }
        .padding(.horizontal, 18).padding(.vertical, 12).background(.bar)
        .onChange(of: model.current?.id) { _, _ in draft = nil }
    }

    private func transport(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }
}

struct MuseQueue: View {
    @EnvironmentObject var model: MuseModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let current = model.current {
                HStack(spacing: 12) {
                    MuseCover(url: current.cover, radius: 5).frame(width: 52)
                    VStack(alignment: .leading, spacing: 3) {
                        Label(model.playing ? "正在播放" : "当前曲目", systemImage: "waveform")
                            .font(.caption).foregroundStyle(Color.accentColor)
                        Text(current.museTitle).font(.headline)
                        Text(current.museArtist).foregroundStyle(.secondary).font(.caption)
                    }.lineLimit(1)
                }.padding(18)
                Divider()
            }
            if model.upcoming.isEmpty {
                ContentUnavailableView("队列为空", systemImage: "text.line.first.and.arrowtriangle.forward",
                                       description: Text("在曲目上点按右键，选择「下一首播放」或「加入队尾」。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    Section("接下来 · \(model.upcoming.count) 首") {
                        ForEach(Array(model.upcoming.enumerated()), id: \.offset) { i, song in
                            HStack(spacing: 12) {
                                Text("\(i + 1)").font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary).frame(width: 26, alignment: .trailing)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(song.museTitle)
                                    Text(song.museArtist).font(.caption).foregroundStyle(.secondary)
                                }.lineLimit(1)
                                Spacer()
                                Text(museTime(song.duration)).monospacedDigit().foregroundStyle(.secondary)
                                Menu {
                                    Button("上移") { model.moveQueued(from: IndexSet(integer: i), to: i - 1) }
                                        .disabled(i == 0)
                                    Button("下移") { model.moveQueued(from: IndexSet(integer: i), to: i + 2) }
                                        .disabled(i + 1 == model.upcoming.count)
                                    Divider()
                                    Button("在访达中显示") { museReveal([song]) }
                                    Button("从队列移除", role: .destructive) { model.removeQueued(at: IndexSet(integer: i)) }
                                } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("曲目操作")
                            }.padding(.vertical, 3)
                        }
                        .onMove { model.moveQueued(from: $0, to: $1) }
                        .onDelete { model.removeQueued(at: $0) }
                    }
                }.listStyle(.inset)
            }
        }
    }
}

struct MuseOutputSettings: View {
    @EnvironmentObject var model: MuseModel
    @Environment(\.dismiss) private var dismiss
    @State private var pending: Int?
    @State private var pendingUID = ""
    private var deviceName: String {
        model.effectiveDevice?.name ?? "无可用输出"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("音频输出", systemImage: "hifispeaker.2").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(20)
            Divider()
            Form {
                Section("输出设备") {
                    Picker("设备", selection: Binding(get: { model.selectedUID }, set: { model.chooseDevice($0) })) {
                        Text("跟随系统默认").tag("")
                        ForEach(model.devices.filter { !$0.uid.isEmpty }, id: \.uid) { Text($0.name).tag($0.uid) }
                        if !model.selectedUID.isEmpty && !model.devices.contains(where: { $0.uid == model.selectedUID }) {
                            Text("未连接的设备").tag(model.selectedUID)
                        }
                    }
                    HStack {
                        Text(deviceName).font(.headline)
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("刷新设备") { model.refreshDevices() }
                    }
                    let rates = (model.effectiveDevice?.rates ?? []).sorted().map {
                        ($0 / 1000).formatted(.number.precision(.fractionLength(0...3))) + " kHz"
                    }
                    LabeledContent("设备报告的载波采样率", value: rates.isEmpty ? "未报告" : rates.joined(separator: "、"))
                    Text("这些采样率仅表示设备可接收相应的 PCM 载波，不代表 DAC 支持 DoP。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("PCM 输出") {
                    Toggle("优先独占 USB DAC", isOn: Binding(get: { model.preferExclusivePCM },
                                                          set: { model.setPreferExclusivePCM($0) }))
                    Text("适用于 FLAC、MP3 和 DSD 转 PCM。不能独占时尝试共享播放，实际模式见信号路径。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("USB DAC 采样率跟随曲目", isOn: Binding(get: { model.matchUSBRate },
                                                               set: { model.setMatchUSBRate($0) }))
                    Text("适用于 FLAC 和 MP3。切换采样率可能短暂影响使用同一设备的其他应用。")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("DSD 转 PCM 时优先使用 176.4 kHz", isOn: Binding(get: { model.preferDSDPCMRate },
                                                                        set: { model.setPreferDSDPCMRate($0) }))
                    Text("仅对 USB 输出生效。不能使用 176.4 kHz 时尝试 88.2 kHz，再回退到设备当前采样率。不影响 DoP。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("信号路径") {
                    LabeledContent("当前信号", value: model.signal.isEmpty ? "暂无信号" : model.signal)
                    if !model.signalDetail.isEmpty {
                        Text(model.signalDetail).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Section("DAC 能力确认") {
                    Picker("已确认的 DoP 上限", selection: Binding(get: { model.confirmedMultiplier }, set: { value in
                        if value == 0 { model.confirmDoP(0) }
                        else if let device = model.effectiveDevice { pendingUID = device.uid; pending = value }
                    })) {
                        Text("未确认 / PCM").tag(0)
                        ForEach([64, 128, 256, 512], id: \.self) { Text("DSD\($0, format: .number.grouping(.never))").tag($0) }
                    }.disabled(model.effectiveDevice == nil)
                    Text("仅在 DAC 明确支持相应倍率的 DoP 输入时确认；原生 DSD 与 DoP 支持并不等同。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.formStyle(.grouped)
        }
        .frame(width: 500, height: 525)
        .onAppear { model.refreshDevices() }
        .alert("确认设备支持 DoP？", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { value in
            Button("取消", role: .cancel) {}
            Button("确认支持 DSD\(value)") {
                if model.effectiveDevice?.uid == pendingUID { model.confirmDoP(value) }
            }
        } message: { value in
            Text("请查阅「\(deviceName)」的规格，确认其支持通过 DoP 接收 DSD\(value)。不支持的设备可能播放噪声；不确定时请选择 PCM。")
        }
    }
}
