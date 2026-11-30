import AppKit
import AVFoundation
import Combine
import CoreAudio
import SwiftUI

@MainActor
final class MuseModel: ObservableObject {
    @Published private(set) var tracks: [Song] = []
    @Published private(set) var roots: [URL] = []
    @Published var busy: String?
    @Published var notice: String?
    @Published private(set) var current: Song?
    @Published private(set) var upcoming: [Song] = []
    @Published private(set) var playing = false
    @Published private(set) var position = 0.0
    @Published private(set) var isDoP = false
    @Published private(set) var signal = "未播放"
    @Published private(set) var signalDetail = "尚未建立输出链路"
    @Published private(set) var devices: [MuseDevice] = []
    @Published private(set) var selectedUID: String
    @Published private(set) var confirmedMultiplier = 0
    @Published private(set) var matchUSBRate: Bool
    @Published private(set) var preferDSDPCMRate: Bool
    @Published private(set) var preferExclusivePCM: Bool
    private var pcmLease: PCMExclusiveLease?
    private var exclusiveFile: ExclusiveFilePlayer?
    private var accessNote = "共享输出"
    private var matchingThisRoute = false
    private var rateNote: String?
    private var pcmDevice: MuseDevice?
    private var nextRateRead = Date.distantPast
    @Published var volume: Double {
        didSet {
            preferences.set(volume, forKey: "volume")
            native?.volume = Float(volume); streamed?.node.volume = Float(volume)
            exclusiveFile?.node.volume = Float(volume)
        }
    }
    private let preferences: UserDefaults, directory: URL
    private var index: MusicLibrary.Index = [:]
    private var scanTask: Task<Void, Never>?, transportTask: Task<Void, Never>?
    private var history: [Song] = []
    private var generation = UUID(), scanID = UUID()
    private var native: AVQueuePlayer?, dop: DoPSession?, streamed: PCMStream?
    private var prepared: (song: Song, item: AVPlayerItem)?
    private var playingItem: AVPlayerItem?
    private var tick: AnyCancellable?, monitor: OutputMonitor?
    private var routeUID: String?, endObserver: NSObjectProtocol?, failedObserver: NSObjectProtocol?
    private var forcePCM = false
    private var restoreOnScan = true
    private struct SavedQueue: Codable {
        var current: String?, upcoming: [String], history: [String], seconds: Double
    }

    init(preferences: UserDefaults = .standard, directory: URL = MusicLibrary.folder, activate: Bool = true) {
        self.preferences = preferences; self.directory = directory
        volume = preferences.object(forKey: "volume") as? Double ?? 0.7
        selectedUID = preferences.string(forKey: "outputUID") ?? ""
        matchUSBRate = preferences.object(forKey: "matchUSBRate") as? Bool ?? true
        preferDSDPCMRate = preferences.object(forKey: "preferDSDPCMRate") as? Bool ?? true
        preferExclusivePCM = preferences.object(forKey: "preferExclusivePCM") as? Bool ?? true
        roots = (preferences.stringArray(forKey: "roots") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        guard activate else { return }
        refreshDevices()
        monitor = OutputMonitor { [weak self] in Task { @MainActor in self?.deviceChanged() } }
        tick = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.updateClock() }
        let center = NotificationCenter.default
        endObserver = center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            guard let item = n.object as? AVPlayerItem else { return }
            Task { @MainActor in self?.didEnd(item) }
        }
        failedObserver = center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] n in
            guard let item = n.object as? AVPlayerItem else { return }
            let message = (n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                if self?.playingItem === item { self?.fail(message ?? "音频播放失败") }
            }
        }
        rescan()
    }
    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failedObserver { NotificationCenter.default.removeObserver(failedObserver) }
    }
    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.prompt = "加入音乐库"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !roots.contains(url.standardizedFileURL) { roots.append(url.standardizedFileURL) }
        saveRoots()
    }
    func removeFolder(_ url: URL) { roots.removeAll { $0 == url }; saveRoots() }
    private func saveRoots() { preferences.set(roots.map(\.path), forKey: "roots"); rescan() }
    func rescan() {
        scanTask?.cancel()
        let id = UUID(); scanID = id
        let roots = roots, directory = directory
        let cache = directory.appendingPathComponent("library-v1.json")
        busy = "正在读取曲库…"
        scanTask = Task { [weak self] in
            let worker = Task.detached(priority: .utility) { [weak self] in
                var previous: MusicLibrary.Index = [:]
                if FileManager.default.fileExists(atPath: cache.path) {
                    do { previous = try JSONDecoder().decode(MusicLibrary.Index.self, from: Data(contentsOf: cache)) }
                    catch {
                        await MainActor.run { [weak self] in
                            if self?.scanID == id { self?.notice = "曲库索引无法读取，将重新扫描：\(error.localizedDescription)" }
                        }
                    }
                }
                return try await MusicLibrary.scan(roots: roots, old: previous, directory: directory) { [weak self] count in
                    Task { @MainActor in if self?.scanID == id { self?.busy = "已扫描 \(count) 个文件…" } }
                }
            }
            do {
                let (result, errors) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                              onCancel: { worker.cancel() })
                guard let self, self.scanID == id, !Task.isCancelled else { return }
                self.index = result
                self.tracks = result.values.flatMap(\.songs).sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
                if self.restoreOnScan, self.current == nil, self.upcoming.isEmpty,
                   let data = self.preferences.data(forKey: "lastQueue"),
                   let saved = try? JSONDecoder().decode(SavedQueue.self, from: data) {
                    let byID = Dictionary(self.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    self.current = saved.current.flatMap { byID[$0] }
                    self.upcoming = saved.upcoming.compactMap { byID[$0] }
                    self.history = saved.history.compactMap { byID[$0] }
                    if self.current != nil { self.position = saved.seconds; self.signal = "已暂停" }
                }
                self.restoreOnScan = false
                self.busy = nil
                if let first = errors.first { self.notice = "\(errors.count) 项扫描提示：\(first)" }
                let serialized = try JSONEncoder().encode(result)
                try serialized.write(to: cache, options: .atomic)
            } catch {
                guard self?.scanID == id, !Task.isCancelled else { return }
                self?.busy = nil; self?.notice = error.localizedDescription
            }
        }
    }

    var effectiveDevice: MuseDevice? {
        let uid = selectedUID.isEmpty ? AudioOutputs.defaultUID() : selectedUID
        return devices.first { $0.uid == uid }
    }
    func refreshDevices() {
        devices = AudioOutputs.list()
        confirmedMultiplier = effectiveDevice.map { preferences.integer(forKey: "confirmed.\($0.uid)") } ?? 0
    }
    func chooseDevice(_ uid: String) {
        if uid == selectedUID { return }
        selectedUID = uid; preferences.set(uid, forKey: "outputUID")
        refreshDevices()
        if playing, let current { begin(current, at: position) }
    }
    func confirmDoP(_ multiplier: Int) {
        guard [0,64,128,256,512].contains(multiplier), let device = effectiveDevice else { return }
        preferences.set(multiplier, forKey: "confirmed.\(device.uid)")
        confirmedMultiplier = multiplier
        if playing, let current, current.isDSD { begin(current, at: position) }
    }
    func setMatchUSBRate(_ enabled: Bool) {
        guard enabled != matchUSBRate else { return }
        matchUSBRate = enabled
        preferences.set(enabled, forKey: "matchUSBRate")
        if playing, let current, !current.isDSD, let device = effectiveDevice, HAL.usb(device.id) {
            begin(current, at: position)
        }
    }
    func setPreferDSDPCMRate(_ enabled: Bool) {
        guard enabled != preferDSDPCMRate else { return }
        preferDSDPCMRate = enabled
        preferences.set(enabled, forKey: "preferDSDPCMRate")
        if playing, !isDoP, let current, current.isDSD, let device = effectiveDevice, HAL.usb(device.id) {
            begin(current, at: position, pcmOnly: forcePCM)
        }
    }
    func setPreferExclusivePCM(_ enabled: Bool) {
        guard enabled != preferExclusivePCM else { return }
        preferExclusivePCM = enabled; preferences.set(enabled, forKey: "preferExclusivePCM")
        if playing, !isDoP, let current, let device = effectiveDevice, HAL.usb(device.id) {
            begin(current, at: position, pcmOnly: forcePCM)
        }
    }
    private func configurePCMAccess(_ device: MuseDevice, sharedReason: String?) {
        if let sharedReason { accessNote = "共享输出：\(sharedReason)"; return }
        guard preferExclusivePCM, HAL.usb(device.id) else { return }
        do {
            pcmLease = try PCMExclusiveLease(device: device)
            accessNote = "独占输出（Core Audio）"
        } catch { accessNote = "共享输出：无法取得独占，\(error.localizedDescription)" }
    }
    private func deviceChanged() {
        refreshDevices()
        guard playing, let song = current, let routeUID, routeUID != effectiveDevice?.uid else { return }
        if effectiveDevice == nil {
            // Do not redirect any frames from the old exclusive stream.
            stopTransport(); playing = false; isDoP = false
            signal = "输出已断开"; signalDetail = "选择可用输出后可继续播放"; notice = signalDetail
        } else { begin(song, at: position, pcmOnly: true) }
    }
    func play(_ songs: [Song], from song: Song) {
        guard let i = songs.firstIndex(where: { $0.id == song.id }) else { return }
        history.removeAll(); upcoming = Array(songs.dropFirst(i + 1))
        begin(song)
    }
    func enqueue(_ songs: [Song], next: Bool) {
        if next { upcoming.insert(contentsOf: songs, at: 0) } else { upcoming += songs }
        prepareNext()
    }
    func removeQueued(at offsets: IndexSet) { upcoming.remove(atOffsets: offsets); prepareNext() }
    func moveQueued(from source: IndexSet, to dest: Int) { upcoming.move(fromOffsets: source, toOffset: dest); prepareNext() }
    func next() {
        guard !upcoming.isEmpty else { stopTransport(); current = nil; position = 0; signal = "未播放"; signalDetail = "播放队列已结束"; return }
        if let current { history.append(current) }
        begin(upcoming.removeFirst())
    }
    func previous() {
        if position > 3 { seek(0); return }
        guard let previous = history.popLast() else { seek(0); return }
        if let current { upcoming.insert(current, at: 0) }
        begin(previous)
    }
    func toggle() {
        if playing { updateClock(); stopTransport(); signal = "已暂停"; signalDetail = "继续播放时重新检查输出设备" }
        else if let current { begin(current, at: position) }
        else if !upcoming.isEmpty { next() }
    }
    func seek(_ seconds: Double) {
        guard let current, seconds.isFinite else { return }
        let t = max(0, current.duration > 0 ? min(seconds, current.duration) : seconds)
        if playing { begin(current, at: t, pcmOnly: forcePCM) } else { position = t }
    }

    private func stopTransport() {
        generation = UUID()
        transportTask?.cancel(); transportTask = nil
        native?.pause(); native?.removeAllItems(); native = nil; prepared = nil; playingItem = nil
        matchingThisRoute = false; pcmDevice = nil; rateNote = nil
        streamed?.stop(); streamed = nil; dop?.stop(); dop = nil
        exclusiveFile?.stop(); exclusiveFile = nil
        pcmLease?.release(); pcmLease = nil; accessNote = "共享输出"
        playing = false; isDoP = false; routeUID = nil
    }
    func shutdown() {
        scanTask?.cancel()
        if !restoreOnScan || current != nil || !upcoming.isEmpty {
            let saved = SavedQueue(current: current?.id, upcoming: upcoming.map(\.id),
                                   history: history.suffix(100).map(\.id), seconds: position)
            if let data = try? JSONEncoder().encode(saved) { preferences.set(data, forKey: "lastQueue") }
        }
        stopTransport()
    }
    private func pcmDetail(_ song: Song, _ device: MuseDevice?) -> String {
        let output = device.flatMap { HAL.value($0.id, kAudioDevicePropertyNominalSampleRate, zero: Double(0)) }
        let rate = output.map { "\($0 / 1000) kHz" } ?? "采样率未知"
        let path = "源文件 \(song.rate / 1000) kHz → PCM → \(device?.name ?? "未知设备")（\(rate)）\n\(accessNote)"
        if let output, output == song.rate { return path }
        let reason = rateNote ?? (matchingThisRoute ? "设备未保持源采样率" : "跟随设备当前设置")
        return path + "\n" + reason
    }
    private func fail(_ message: String) {
        stopTransport(); signal = "播放失败"; signalDetail = message; notice = message
    }
    private func begin(_ song: Song, at seconds: Double = 0, pcmOnly: Bool = false, sharedReason: String? = nil) {
        stopTransport()
        let token = generation
        forcePCM = pcmOnly; position = seconds; current = song; playing = true
        signal = "准备中"; signalDetail = song.sacd == nil ? "正在打开音频" : "正在读取 SACD 曲目…"
        refreshDevices()
        guard let device = effectiveDevice else { fail("当前没有可用的目标输出设备"); return }
        routeUID = device.uid
        transportTask = Task { [weak self] in
            do {
                let url: URL
                if let track = song.sacd { url = try await SACD.materialize(track, from: song.url) }
                else { url = song.url }
                try Task.checkCancellation()
                guard let self, self.generation == token else { return }
                if !song.isDSD {
                    self.configurePCMAccess(device, sharedReason: sharedReason)
                    self.pcmDevice = device
                    self.matchingThisRoute = self.matchUSBRate && HAL.usb(device.id)
                    if self.matchingThisRoute {
                        self.signalDetail = "正在匹配 USB 输出采样率…"
                        let note = try await PCMRateMatch.configure(device, rate: song.rate)
                        try Task.checkCancellation()
                        guard self.generation == token, self.effectiveDevice?.uid == device.uid else { return }
                        self.rateNote = note
                    }
                    if self.pcmLease != nil {
                        self.exclusiveFile = try ExclusiveFilePlayer(url: url, device: device, start: seconds, volume: self.volume) { [weak self] in
                            guard let self, self.generation == token, self.exclusiveFile != nil else { return }
                            self.next()
                        }
                        self.signal = "\(url.pathExtension.uppercased()) · PCM"
                        self.signalDetail = self.pcmDetail(song, device)
                        return
                    }
                    let item = AVPlayerItem(url: url), player = AVQueuePlayer()
                    player.audioOutputDeviceUniqueID = device.uid; player.volume = Float(self.volume)
                    player.insert(item, after: nil); self.native = player; self.playingItem = item
                    if seconds > 0 { await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 44100),
                                                       toleranceBefore: .zero, toleranceAfter: .zero) }
                    guard self.generation == token else { return }
                    self.signal = "\(url.pathExtension.uppercased()) · PCM"
                    self.signalDetail = self.pcmDetail(song, device)
                    self.prepareNext(); player.play(); return
                }
                let label = song.rate > 0 ? "DSD\(Int((song.rate / 44100).rounded()))" : "DSD"
                var reason = "设备的 DoP 能力未经确认，或已选择 PCM"
                if pcmOnly { reason = "输出链路改变，已安全切换至 PCM" }
                else if self.confirmedMultiplier > 0 {
                    do {
                        let session = try DoPSession(url: url, device: device, confirmedMultiplier: self.confirmedMultiplier, start: seconds)
                        try session.start()
                        self.dop = session; self.isDoP = true; self.signal = "\(label) · DoP"
                        self.signalDetail = "\(label) → DoP 载体 \(song.rate / 16000) kHz → \(device.name)（未读取 DAC 锁定状态）"
                        return
                    } catch { reason = error.localizedDescription }
                }
                self.configurePCMAccess(device, sharedReason: sharedReason)
                if self.preferDSDPCMRate, HAL.usb(device.id) {
                    self.signalDetail = "正在选择 DSD 转 PCM 的输出采样率…"
                    let failures = try await PCMRateMatch.preferDSDConversionRates { rate in
                        try await PCMRateMatch.configure(device, rate: rate)
                    }
                    try Task.checkCancellation()
                    guard self.generation == token else { return }
                    guard self.effectiveDevice?.uid == device.uid, HAL.uid(device.id) == device.uid else {
                        throw MuseError.message("USB 输出已更改")
                    }
                    for message in failures { reason += "\n\(message)" }
                }
                let stream = try PCMStream(url: url, device: device, start: seconds, volume: self.volume) { [weak self] message in
                    guard let self, self.generation == token else { return }
                    if let message { self.fail(message) } else { self.next() }
                }
                self.streamed = stream; self.signal = "\(label) → PCM"
                self.signalDetail = "\(label) → 双声道 PCM \(stream.sampleRate / 1000) kHz → \(device.name)\n\(self.accessNote)\n\(reason)"
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                if self.pcmLease != nil {
                    self.begin(song, at: seconds, pcmOnly: song.isDSD, sharedReason: "独占启动失败：\(error.localizedDescription)")
                } else { self.fail("\(self.accessNote)：\(error.localizedDescription)") }
            }
        }
    }
    private func prepareNext() {
        guard let native, let playingItem, native.currentItem === playingItem else { return }
        if let prepared, prepared.song.id == upcoming.first?.id { return }
        if let prepared { native.remove(prepared.item); self.prepared = nil }
        guard let song = upcoming.first, !song.isDSD, let current,
              PCMRateMatch.canPrequeue(current: current.rate, next: song.rate, matching: matchingThisRoute) else { return }
        let item = AVPlayerItem(url: song.url)
        if native.canInsert(item, after: playingItem) {
            native.insert(item, after: playingItem); prepared = (song, item)
        }
    }
    private func didEnd(_ item: AVPlayerItem) {
        guard playingItem === item else { return }
        if let prepared, prepared.song.id == upcoming.first?.id {
            if let current { history.append(current) }
            current = upcoming.removeFirst(); self.prepared = nil
            playingItem = prepared.item; position = 0
            signal = "\(prepared.song.url.pathExtension.uppercased()) · PCM"
            signalDetail = pcmDetail(prepared.song, effectiveDevice)
            prepareNext()
        } else { next() }
    }
    private func updateClock() {
        guard playing else { return }
        if let pcmLease, !pcmLease.held, let current {
            begin(current, at: position, pcmOnly: current.isDSD, sharedReason: "设备不再授予独占权限")
            return
        }
        if let exclusiveFile { position = exclusiveFile.position; return }
        if let dop {
            if let failure = dop.failure {
                let seconds = dop.position
                if let song = current, effectiveDevice != nil {
                    notice = "DoP 输出中断：\(failure)"
                    begin(song, at: seconds, pcmOnly: true)
                } else { fail(failure) }
            } else if dop.finished { next() } else { position = dop.position }
        } else if let streamed { position = streamed.position }
        else if let native {
            if let current, Date() >= nextRateRead {
                nextRateRead = Date().addingTimeInterval(1)
                let detail = pcmDetail(current, pcmDevice)
                if detail != signalDetail { signalDetail = detail }
            }
            if let item = playingItem, item.status == .failed {
                fail(item.error?.localizedDescription ?? "无法解码此音频"); return
            }
            let t = native.currentTime().seconds
            if t.isFinite { position = t }
            prepareNext()
        }
    }
}
