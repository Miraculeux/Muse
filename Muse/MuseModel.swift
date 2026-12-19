import AppKit
import AVFoundation
import Combine
import CoreAudio
import SwiftUI

final class PlaybackActivity {
    private let begin: (ProcessInfo.ActivityOptions) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private var token: NSObjectProtocol?

    init(begin: @escaping (ProcessInfo.ActivityOptions) -> NSObjectProtocol = {
        ProcessInfo.processInfo.beginActivity(options: $0, reason: "Playing Muse audio")
    }, end: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }) {
        self.begin = begin; self.end = end
    }

    func setActive(_ active: Bool) {
        if active {
            if token == nil { token = begin(.userInitiated) }
        } else if let token {
            self.token = nil
            end(token)
        }
    }

    deinit { if let token { end(token) } }
}

enum PlaybackMode: String, CaseIterable {
    case repeatOne, repeatAll, sequential, shuffle

    var symbol: String {
        switch self {
        case .repeatOne: return "repeat.1"
        case .repeatAll: return "repeat"
        case .sequential: return "list.number"
        case .shuffle: return "shuffle"
        }
    }
}

@MainActor
final class MusePlaybackClock: ObservableObject {
    @Published fileprivate(set) var seconds = 0.0
    @Published fileprivate(set) var duration = 0.0
}

@MainActor
final class MuseModel: ObservableObject {
    @Published private(set) var tracks: [Song] = [] {
        didSet { libraryRevision &+= 1 }
    }
    private(set) var libraryRevision: UInt64 = 0
    @Published private(set) var playCounts: [String: Int]
    private(set) var playCountRevision: UInt64 = 0
    @Published private(set) var roots: [URL] = []
    @Published private var busyMessage: L10n.Message?
    @Published private var noticeMessage: L10n.Message? {
        didSet { scanProblems = [] }
    }
    private(set) var scanProblems: [MusicLibrary.ScanProblem] = []
    var busy: String? { busyMessage?.text }
    var notice: String? { noticeMessage?.text }
    @Published private(set) var current: Song? {
        didSet { updatePausedMediaKeys() }
    }
    private(set) var queueRevision: UInt64 = 0
    private(set) var queueSession: UInt64 = 0
    @Published private(set) var upcoming: [Song] = [] {
        didSet { queueRevision &+= 1 }
    }
    @Published private(set) var playbackMode: PlaybackMode
    private var playlist: [Song] = []
    private struct ShuffleAnchor: Codable {
        let songID: String, historyRow: Int, occurrence: Int
    }
    private var shuffleAnchor: ShuffleAnchor?
    // While stopped at queue end, only entries added after this boundary are pending.
    private var idlePlaylistStart = 0
    private weak var remoteLAN: LANAudio?
    var remotePeer: String? { current?.sourcePeer }
    private let playbackActivity: PlaybackActivity
    @Published private(set) var playing = false {
        didSet {
            playbackActivity.setActive(playing)
            updatePlaybackTimer()
            if oldValue && !playing, monitor != nil {
                Task { @MainActor [weak self] in
                    guard let self, self.monitor != nil, !self.playing else { return }
                    self.observeOutputRate(self.effectiveDevice)
                }
            }
            updatePausedMediaKeys()
            directoryWatcher?.setIdle(serverIdle && !playing)
        }
    }
    let playbackClock = MusePlaybackClock()
    private(set) var position: Double {
        get { playbackClock.seconds }
        set { playbackClock.seconds = newValue; updatePausedMediaKeys() }
    }
    @Published private(set) var isDoP = false
    @Published private(set) var strictFLAC: Bool
    private var integerPCM: ExclusiveIntegerSession?
    private struct DoPBoundary {
        let song: Song
        let time: Double
        let duration: Double
    }
    private var dopBoundaries: ArraySlice<DoPBoundary> = []
    private var dopTrackStart = 0.0
    private var localDoPOffset = 0.0
    @Published private var preparingHardwareVolume = false
    var hardwareVolume: Bool { preparingHardwareVolume || isDoP || integerPCM != nil }
    @Published private var fixedUSBOutputs: Set<String>
    var fixedUSBVolume: Bool { !fixedUSBOutputs.isEmpty && effectiveDevice.map { fixedUSBOutputs.contains($0.uid) } == true }
    var volumeLocked: Bool { hardwareVolume || fixedUSBVolume }
    var volumeKeyLeaseID: UUID? {
        guard playing, let lease = pcmLease ?? networkPCM?.lease, !volumeLocked, lease.held else { return nil }
        return lease.id
    }
    var acceptsVolumeKeys: Bool { volumeKeyLeaseID != nil }
    func requestVolumeKeys() { mediaKeys?.requestVolumeKeys() }
    func reportVolumeKeyFailure() { noticeMessage = .key("volume.keys.failed") }
    @Published private var signalMessage = L10n.Message.key("status.idle")
    @Published private var detailMessage = L10n.Message.key("status.noRoute")
    var signal: String { signalMessage.text }
    var signalDetail: String { detailMessage.text }
    @Published private(set) var devices: [MuseDevice] = []
    @Published private(set) var selectedUID: String
    private var queueAirPlayUID: String?
    enum SharedRoute: Equatable {
        case airPlay(String), other
        init(device: AudioHardwareDevice) throws {
            self = try device.transportType == kAudioDeviceTransportTypeAirPlay ? .airPlay(device.uid) : .other
        }
    }
    private var lastNativeRoute: SharedRoute?
    private let readSharedRoute: @MainActor (MuseModel) throws -> SharedRoute?
    var outputSelectionUID: String { queueAirPlayUID ?? selectedUID }
    @Published private(set) var confirmedMultiplier = 0
    @Published var allowNetworkDSDConversion: Bool {
        didSet {
            preferences.set(allowNetworkDSDConversion, forKey: "allowNetworkDSDConversion")
            remoteLAN?.updateCapabilities(resetSelection: true)
            if playing, current?.url.isFileURL == false, current?.isDSD == true, let remoteLAN {
                restartRemotePlayback(remoteLAN, at: remoteLAN.position)
            }
            else if !playing, current?.isDSD == true, remoteLAN?.holdingPCM == true {
                position = remoteLAN?.position ?? position; stopTransport()
            }
        }
    }
    @Published var adaptiveNetworkPlayback: Bool {
        didSet {
            preferences.set(adaptiveNetworkPlayback, forKey: "adaptiveNetworkPlayback")
            remoteLAN?.updateCapabilities(resetSelection: true)
            if playing, current?.url.isFileURL == false, let remoteLAN {
                restartRemotePlayback(remoteLAN, at: remoteLAN.position)
            }
            else if !playing, remoteLAN?.holdingPCM == true {
                position = remoteLAN?.position ?? position; stopTransport()
            }
        }
    }
    @Published private(set) var networkStatus = ""
    func remoteNetworkStatus(_ text: String) { networkStatus = text }
    @Published private(set) var matchUSBRate: Bool
    @Published private(set) var preferDSDPCMRate: Bool
    @Published private(set) var preferExclusiveUSB: Bool
    @Published private(set) var preferExclusiveHeadphones: Bool
    @Published private(set) var preferExclusiveSpeakers: Bool
    @Published var manageSpeakerVolume: Bool {
        didSet { preferences.set(manageSpeakerVolume, forKey: "manageSpeakerVolume") }
    }
    @Published var manageHeadphoneVolume: Bool {
        didSet { preferences.set(manageHeadphoneVolume, forKey: "manageHeadphoneVolume") }
    }
    var headphoneDeviceLevel: Float? { pcmLease?.headphoneLevel }
    private(set) var preparingManagedJack = false
    enum JackKey { case up, down, mute }
    func handleJackKey(_ key: JackKey) {
        guard let jackVolume else { noticeMessage = .key("volume.device.unavailable"); return }
        switch key {
        case .up: setJackVolume(jackVolume.nudged(up: true))
        case .down: setJackVolume(jackVolume.nudged(up: false))
        case .mute: toggleMute()
        }
    }
    private var jackSoftwareDB: Int?
    var jackVolume: JackVolume? { headphoneDeviceLevel.map { level in jackSoftwareDB.map(JackVolume.software) ?? .hardware(level) } }
    private var localRenderVolume: Double { jackVolume?.gain ?? pcmLevels(forOutput: pcmDevice?.uid, replayGain: nil).volume }
    var outputMuted: Bool { headphoneDeviceLevel.map { $0 == 0 } ?? (volume == 0) }
    func setJackVolume(_ next: JackVolume) {
        guard let pcmLease, let device = pcmDevice, let previous = jackVolume else {
            noticeMessage = .key("volume.device.unavailable"); return
        }
        do {
            guard pcmLease.headphoneRouteIsValid else { throw MuseError.message(L10n.text("volume.device.unavailable")) }
            if case .software(let db) = next, !(-30 ... -1).contains(db) { throw MuseError.message(L10n.text("volume.invalid")) }
            guard next != previous else { return }
            // Attenuate before unmuting or raising hardware; release attenuation only after the hardware write.
            if next.gain < previous.gain { applyLocalGain(next.gain) }
            if next.scalar != previous.scalar { try pcmLease.setHeadphoneLevel(next.scalar) }
            if next.gain > previous.gain { applyLocalGain(next.gain) }
            if case .software(let db) = next { jackSoftwareDB = db } else { jackSoftwareDB = nil }
            if next == .hardware(0) {
                preferences.set(previous.stored, forKey: "jackCombinedBeforeMute.\(device.uid)")
            }
            preferences.set(next.stored, forKey: "jackCombinedLevel.\(device.uid)")
            objectWillChange.send()
        } catch {
            // A partial HAL write can change the audible gain. Stop and restore the lease snapshot.
            fail(.literal(error.localizedDescription))
        }
    }
    @Published private(set) var headphoneEQ: HeadphoneEQ?
    @Published private(set) var eqPresets = HeadphonePresets()
    @Published private(set) var eqOutputUID: String?
    private(set) var eqLoadError: String?
    func auditionHeadphoneEQ(_ draft: HeadphoneEQ) throws {
        applyHeadphoneEQ(try draft.validated())
    }

    func applyHeadphoneEQ(_ value: HeadphoneEQ?) {
        guard value != headphoneEQ else { return }
        headphoneEQ = value
        refreshHeadphoneEQ()
    }
    func restoreHeadphoneEQ() {
        let saved = eqPresets.active(on: eqOutputUID)?.eq
        if headphoneEQ != saved { headphoneEQ = saved }
        // A receiver can still be rendering on the previously selected output.
        refreshHeadphoneEQ()
    }
    func saveEQPreset(_ preset: HeadphonePreset, forEditedOutput uid: String?) throws {
        try editEQPresets {
            try $0.save(preset)
            if let uid, uid == eqOutputUID { try $0.select(preset.id, on: uid) }
        }
    }
    func editEQPresets(_ edit: (inout HeadphonePresets) throws -> Void) throws {
        if let eqLoadError { throw MuseError.message(eqLoadError) }
        var next = eqPresets
        try edit(&next)
        try next.write(to: directory)
        eqPresets = next
        restoreHeadphoneEQ()
    }
    @Published var replayGainMode: ReplayGainMode {
        didSet {
            guard replayGainMode != oldValue else { return }
            preferences.set(replayGainMode.rawValue, forKey: "replayGainMode")
            if let current {
                playingItem?.setGain(gain(for: current))
                streamed?.outputGain.set(volume: localRenderVolume, gain: gain(for: current))
                if exclusiveFile != nil { prepareNext() }
            }
            if let prepared { prepared.item.setGain(gain(for: prepared.song)) }
            remoteLAN?.refreshVolume()
        }
    }
    func pcmLevels(forOutput uid: String?, replayGain: ReplayGain?) -> (volume: Double, gain: Float) {
        if let uid, fixedUSBOutputs.contains(uid) { return (1, 1) }
        return (volume, replayGain?.multiplier(replayGainMode) ?? 1)
    }
    func validateFixedOutput(expected uid: String, actual readUID: @autoclosure () -> String?) throws {
        guard !fixedUSBOutputs.isEmpty else { return }
        let actual = readUID()
        guard uid != actual else { return }
        if fixedUSBOutputs.contains(uid) || actual.map(fixedUSBOutputs.contains) == true {
            throw MuseError.message(L10n.text("output.usbChanged"))
        }
    }
    private func gain(for song: Song?) -> Float { pcmLevels(forOutput: pcmDevice?.uid, replayGain: song?.replayGain).gain }
    func headphoneEQ(forOutput uid: String?) -> HeadphoneEQ? {
        guard let uid else { return nil }
        return uid == eqOutputUID ? headphoneEQ : eqPresets.active(on: uid)?.eq
    }
    private func refreshHeadphoneEQ() {
        let eq = headphoneEQ(forOutput: routeUID)
        playingItem?.setEQ(eq)
        prepared?.item.setEQ(eq)
        exclusiveFile?.setEQ(eq)
        streamed?.outputGain.setEQ(eq)
        remoteLAN?.refreshHeadphoneEQ()
    }
    private var pcmLease: PCMExclusiveLease?
    private var networkPCM: (deviceID: AudioDeviceID, lease: PCMExclusiveLease, starting: Bool)?
    private var networkInputRate: Double?
    private var exclusiveFile: ExclusiveFilePlayer?
    private(set) var accessNote = L10n.Message.key("status.shared")
    private var matchingThisRoute = false
    private var rateNote: String?
    private var pcmDevice: MuseDevice?
    private var expectedJack: MuseDevice?
    private var nextRateRead = Date.distantPast
    struct OutputReadback: Equatable {
        let deviceName: String?
        let rate: Double?
        var isUSB = false
    }
    @Published private(set) var outputReadback = OutputReadback(deviceName: nil, rate: nil)

    private func refreshOutputRate(_ device: MuseDevice?) {
        let rate = device.flatMap { HAL.value($0.id, kAudioDevicePropertyNominalSampleRate, zero: Double(0)) }
            .flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        let readback = OutputReadback(deviceName: device?.name, rate: rate, isUSB: device.map { HAL.usb($0.id) } ?? false)
        if readback != outputReadback { outputReadback = readback }
    }
    private func applyLocalGain(_ value: Double) {
        native?.volume = Float(value)
        streamed?.outputGain.set(volume: value, gain: gain(for: current))
        exclusiveFile?.setVolume(value)
    }
    @Published var volume: Double {
        didSet {
            if volume == 0, oldValue > 0 { preferences.set(oldValue, forKey: "volumeBeforeMute") }
            preferences.set(volume, forKey: "volume")
            applyLocalGain(localRenderVolume)
            remoteLAN?.refreshVolume()
        }
    }
    func toggleMute() {
        guard !volumeLocked else { return }
        if let level = jackVolume, let device = pcmDevice {
            if level != .hardware(0) { setJackVolume(.hardware(0)); return }
            do {
                let saved = try JackVolume.saved(in: preferences, key: "jackCombinedBeforeMute.\(device.uid)")
                    ?? JackVolume.saved(in: preferences, key: "jackBeforeMute.\(device.uid)", hardwareOnly: true)
                guard saved != .hardware(0) else { throw MuseError.message(L10n.text("volume.invalid")) }
                setJackVolume(saved ?? .software(-30))
            } catch { fail(.literal(error.localizedDescription)) }
            return
        }
        if volume > 0 { volume = 0; return }
        do {
            let gain = try MuseVolumeScale.savedGain(in: preferences, key: "volumeBeforeMute") ?? 0.7
            guard gain > 0 else { throw MuseError.message(L10n.text("volume.invalid")) }
            volume = gain
        } catch { noticeMessage = .literal(error.localizedDescription) }
    }
    var volumeDecibels: Double { MuseVolumeScale.decibels(for: volume) }
    func setVolumeDecibels(_ decibels: Double) {
        guard !volumeLocked else { return }
        guard decibels.isFinite || decibels == -.infinity else {
            noticeMessage = .key("volume.invalid"); return
        }
        volume = MuseVolumeScale.gain(for: decibels)
    }
    private let preferences: UserDefaults, directory: URL
    private let deviceProvider: () -> [MuseDevice]
    private var scanTask: Task<Void, Never>?, transportTask: Task<Void, Never>?
    private var directoryWatcher: LibraryDirectoryWatcher?
    private var scanDelay: Task<Void, Never>?
    private var scanDirty = false, scansStopped = false
    @Published private(set) var history: [Song] = [] {
        didSet { queueRevision &+= 1 }
    }
    private var generation = UUID(), scanID = UUID()
    private var native: AVQueuePlayer?, dop: ExclusiveIntegerSession?, streamed: PCMStream?
    private var prepared: (song: Song, item: PCMPlaybackItem)?
    private var preparingItem: (songID: String, task: Task<Void, Never>)?
    private var headTask: Task<Void, Never>?
    private var headSongID: String?
    private var nextHead: PCMHead?
    private var sacdAsset: SACDAsset?
    private var playingItem: PCMPlaybackItem?
    private var nativeScrubID: UUID?
    private var tick: AnyCancellable?, monitor: OutputMonitor?
    private var serverIdle = false
    private var mediaUpdatePending = false
    private func updatePausedMediaKeys() {
        guard !playing, mediaKeys != nil, !mediaUpdatePending else { return }
        mediaUpdatePending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.mediaUpdatePending = false
            self.mediaKeys?.update(self)
        }
    }

    func updatePlaybackTimer() {
        let legacyPush = remoteLAN?.receivingAudio == true && remoteLAN?.managed == false
        guard monitor != nil, playing || legacyPush else {
            tick = nil
            return
        }
        guard tick == nil else { return }
        nextRateRead = .distantPast
        tick = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }
            self.updateClock()
            self.mediaKeys?.update(self)
        }
    }
    private var mediaKeys: MediaKeys?
    private var routeUID: String?, endObserver: NSObjectProtocol?, failedObserver: NSObjectProtocol?
    private var forcePCM = false
    private var restoreOnScan = true
    private struct SavedQueue: Codable {
        var current: String?, upcoming: [String], history: [String], seconds: Double
        var playlist: [String]?
        var idlePlaylistStart: Int?
        var shuffleAnchor: ShuffleAnchor?
        var peer: String?
        var remoteSongs: [Song]?
    }

    init(preferences: UserDefaults = .standard, directory: URL = MusicLibrary.folder, activate: Bool = true,
         playbackActivity: PlaybackActivity = PlaybackActivity(),
         deviceProvider: @escaping () -> [MuseDevice] = AudioOutputs.list,
         readSharedRoute: @escaping @MainActor (MuseModel) throws -> SharedRoute? = { try $0.liveSharedRoute() }) {
        self.preferences = preferences; self.directory = directory
        fixedUSBOutputs = Set(preferences.stringArray(forKey: "fixedUSBOutputs") ?? [])
        playCounts = preferences.dictionary(forKey: "localPlayCounts") as? [String: Int] ?? [:]
        self.playbackActivity = playbackActivity
        self.deviceProvider = deviceProvider
        self.readSharedRoute = readSharedRoute
        allowNetworkDSDConversion = preferences.bool(forKey: "allowNetworkDSDConversion")
        adaptiveNetworkPlayback = preferences.object(forKey: "adaptiveNetworkPlayback") as? Bool ?? true
        playbackMode = preferences.string(forKey: "playbackMode").flatMap(PlaybackMode.init(rawValue:)) ?? .sequential
        do { volume = try MuseVolumeScale.savedGain(in: preferences, key: "volume") ?? 0.7 }
        catch { volume = 0; noticeMessage = .literal(error.localizedDescription) }
        replayGainMode = preferences.string(forKey: "replayGainMode").flatMap(ReplayGainMode.init(rawValue:)) ?? .off
        selectedUID = preferences.string(forKey: "outputUID") ?? ""
        strictFLAC = preferences.bool(forKey: "strictFLAC")
        matchUSBRate = preferences.object(forKey: "matchUSBRate") as? Bool ?? true
        preferDSDPCMRate = preferences.object(forKey: "preferDSDPCMRate") as? Bool ?? true
        let legacyExclusive = preferences.object(forKey: "preferExclusivePCM") as? Bool ?? true
        preferExclusiveUSB = preferences.object(forKey: "preferExclusiveUSB") as? Bool ?? legacyExclusive
        preferExclusiveHeadphones = preferences.object(forKey: "preferExclusiveHeadphones") as? Bool ?? legacyExclusive
        preferExclusiveSpeakers = preferences.bool(forKey: "preferExclusiveSpeakers")
        manageSpeakerVolume = preferences.bool(forKey: "manageSpeakerVolume")
        manageHeadphoneVolume = preferences.bool(forKey: "manageHeadphoneVolume")
        roots = (preferences.stringArray(forKey: "roots") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        do { eqPresets = try HeadphonePresets.load(from: directory) }
        catch { eqLoadError = error.localizedDescription; noticeMessage = .literal(error.localizedDescription) }
        guard activate else { return }
        monitor = OutputMonitor { [weak self] in Task { @MainActor in self?.deviceChanged() } }
        refreshDevices()
        let center = NotificationCenter.default
        endObserver = center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            guard let item = n.object as? AVPlayerItem else { return }
            Task { @MainActor in self?.didEnd(item) }
        }
        failedObserver = center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] n in
            guard let item = n.object as? AVPlayerItem else { return }
            let message = (n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor in
                if self?.playingItem === item { self?.fail(message.map(L10n.Message.literal) ?? .key("status.failedAudio")) }
            }
        }
        watchLibraryFolders()
        rescan()
    }
    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failedObserver { NotificationCenter.default.removeObserver(failedObserver) }
    }
    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        panel.prompt = L10n.text("folder.addPrompt")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls where !roots.contains(url.standardizedFileURL) { roots.append(url.standardizedFileURL) }
        saveRoots()
    }
    func removeFolder(_ url: URL) { roots.removeAll { $0 == url }; saveRoots() }
    private func saveRoots() {
        preferences.set(roots.map(\.path), forKey: "roots")
        if directoryWatcher != nil { watchLibraryFolders() }
        rescan()
    }
    func setServerIdle(_ idle: Bool) {
        serverIdle = idle
        directoryWatcher?.setIdle(idle && !playing)
    }
    func watchLibraryFolders() {
        guard !scansStopped else { return }
        directoryWatcher?.stop()
        directoryWatcher = LibraryDirectoryWatcher(roots: roots, directory: directory, idle: serverIdle && !playing) { [weak self] in self?.libraryDidChange($0) }
    }
    func libraryDidChange(_ reason: LibraryDirectoryWatcher.Reason = .change) {
        guard !scansStopped, !roots.isEmpty else { return }
        if scanTask != nil {
            // A slow NAS scan already serves a periodic check; only actual changes require a follow-up.
            if reason == .change { scanDirty = true }
            return
        }
        // Fixed window from the first event so a continuous import cannot postpone the scan.
        guard scanDelay == nil else { return }
        scanDelay = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.rescan()
        }
    }
    func rescan() {
        guard !scansStopped else { return }
        scanDelay?.cancel(); scanDelay = nil; scanDirty = false
        scanTask?.cancel()
        let id = UUID(); scanID = id
        let roots = roots, directory = directory
        let cache = directory.appendingPathComponent("library-v1.json")
        busyMessage = .key("scan.reading")
        scanTask = Task { [weak self] in
            defer {
                if let self, self.scanID == id {
                    self.scanTask = nil
                    if self.scanDirty { self.libraryDidChange() }
                }
            }
            var displayed = Set(self?.tracks.map(\.id) ?? [])
            let publish: @MainActor @Sendable (MusicLibrary.ScanBatch) -> Void = { [weak self] batch in
                guard let self, self.scanID == id, !Task.isCancelled else { return }
                let added = batch.songs.filter { displayed.insert($0.id).inserted }
                if !added.isEmpty { self.tracks.append(contentsOf: added) }
                self.busyMessage = .key("scan.progress", .literal("\(batch.filesScanned)"))
            }
            let worker = Task.detached(priority: .utility) { [weak self] in
                var previous: MusicLibrary.Index = [:]
                if FileManager.default.fileExists(atPath: cache.path) {
                    do { previous = try JSONDecoder().decode(MusicLibrary.Index.self, from: Data(contentsOf: cache)) }
                    catch {
                        await MainActor.run { [weak self] in
                            if self?.scanID == id { self?.noticeMessage = .key("scan.cacheError", .literal(error.localizedDescription)) }
                        }
                    }
                }
                let result = try await MusicLibrary.scan(roots: roots, old: previous, directory: directory, progress: publish)
                let songs = result.visible.values.flatMap(\.songs).sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
                try Task.checkCancellation()
                var cacheError: String?
                do { try await MusicLibrary.cacheWriter.save(result.cache, to: cache) }
                catch is CancellationError { throw CancellationError() }
                catch { cacheError = error.localizedDescription }
                return (result, songs, cacheError)
            }
            do {
                let (result, songs, cacheError) = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                                                       onCancel: { worker.cancel() })
                guard let self, self.scanID == id, !Task.isCancelled else { return }
                self.tracks = songs
                if self.restoreOnScan, self.current == nil, self.upcoming.isEmpty, self.history.isEmpty,
                   let data = self.preferences.data(forKey: "lastQueue") {
                    let saved: SavedQueue
                    do { saved = try JSONDecoder().decode(SavedQueue.self, from: data) }
                    catch { throw MuseError.message(L10n.text("queue.restoreFailed", error.localizedDescription)) }
                    var byID = Dictionary(self.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    // Offline roots are hidden from browsing, but their cached songs still belong to the saved queue.
                    for (path, entry) in result.cache where result.visible[path] == nil {
                        for song in entry.songs where song.url.isFileURL && byID[song.id] == nil { byID[song.id] = song }
                    }
                    let trusted = self.preferences.dictionary(forKey: "lanTrustedDevices")
                    for var song in saved.remoteSongs ?? [] where song.url.scheme == "muse-peer" {
                        let savedID = song.id
                        // Older queues stored one peer for the whole queue.
                        guard let peer = song.sourcePeer ?? saved.peer, trusted?[peer] != nil else { continue }
                        song.sourcePeer = peer
                        byID[savedID] = song
                    }
                    self.current = saved.current.flatMap { byID[$0] }
                    self.playbackClock.duration = self.current?.duration ?? 0
                    self.upcoming = saved.upcoming.compactMap { byID[$0] }
                    self.history = saved.history.compactMap { byID[$0] }
                    self.playlist = saved.playlist?.compactMap { byID[$0] } ??
                        (self.history + [self.current].compactMap { $0 } + self.upcoming)
                    if let anchor = saved.shuffleAnchor {
                        let rows = saved.history + [saved.current].compactMap { $0 } + saved.upcoming
                        if rows.indices.contains(anchor.historyRow), rows[anchor.historyRow] == anchor.songID {
                            let row = rows.prefix(anchor.historyRow).filter { byID[$0] != nil }.count
                            if let song = byID[anchor.songID] {
                                self.shuffleAnchor = ShuffleAnchor(songID: song.id, historyRow: row, occurrence: anchor.occurrence)
                            }
                        }
                    }
                    if let start = saved.idlePlaylistStart, let list = saved.playlist {
                        self.idlePlaylistStart = list.prefix(max(0, start)).filter { byID[$0] != nil }.count
                    } else if self.current == nil, !self.history.isEmpty {
                        self.idlePlaylistStart = max(0, self.playlist.count - self.upcoming.count)
                    }
                    if self.current != nil { self.position = saved.seconds; self.signalMessage = .key("status.paused") }
                }
                self.restoreOnScan = false
                self.busyMessage = nil
                if let first = result.problems.first {
                    self.noticeMessage = .key("scan.issues", .literal("\(result.problems.count)"), .literal(first.message))
                    self.scanProblems = result.problems
                } else if !self.scanProblems.isEmpty {
                    self.noticeMessage = nil
                }
                if let cacheError { self.noticeMessage = .key("scan.cacheWriteError", .literal(cacheError)) }
            } catch {
                guard self?.scanID == id, !Task.isCancelled else { return }
                self?.busyMessage = nil; self?.noticeMessage = .literal(error.localizedDescription)
            }
        }
    }

    var effectiveDevice: MuseDevice? {
        if selectedUID.isEmpty, let pcmLease, let pcmDevice {
            return pcmLease.resolveDefault(in: devices, device: pcmDevice, defaultUID: AudioOutputs.defaultUID())
        }
        let uid = selectedUID.isEmpty ? AudioOutputs.defaultUID() : outputSelectionUID
        return devices.first { $0.uid == uid }
    }
    private func observeOutputRate(_ device: MuseDevice?) {
        monitor?.observeRate(device?.id) { [weak self] in
            Task { @MainActor in
                guard let self, self.monitor != nil else { return }
                self.refreshOutputRate(self.effectiveDevice)
                if self.networkInputRate != nil { self.refreshNetworkDetail() }
            }
        }
        refreshOutputRate(device)
    }
    func refreshDevices() {
        devices = deviceProvider()
        let device = effectiveDevice
        observeOutputRate(device)
        let uid = device?.uid
        if uid != eqOutputUID {
            eqOutputUID = uid
            restoreHeadphoneEQ()
        }
        confirmedMultiplier = effectiveDevice.map(dopLimit(for:)) ?? 0
        remoteLAN?.updateCapabilities()
    }
    static let dopMultipliers = [64, 128, 256, 512]
    func dopLimit(for device: MuseDevice) -> Int {
        guard let stored = preferences.object(forKey: "confirmed.\(device.uid)") else { return 0 }
        guard let number = stored as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let value = Int(exactly: number.doubleValue), value == 0 || Self.dopMultipliers.contains(value) else {
            NSLog("Muse: ignoring invalid saved DoP confirmation for %@", device.uid)
            return 0
        }
        return value
    }
    func chooseDevice(_ uid: String) {
        if uid == selectedUID && queueAirPlayUID == nil { return }
        syncPendingDoPBoundary()
        if !playing, remoteLAN?.holdingPCM == true { stopTransport() }
        queueAirPlayUID = nil
        selectedUID = uid; preferences.set(uid, forKey: "outputUID")
        refreshDevices()
        remoteLAN?.updateCapabilities(resetSelection: true)
        if playing, let current, !pauseForFixedOutputChange() { begin(current, at: position) }
    }
    func confirmDoP(_ multiplier: Int) {
        guard multiplier == 0 || Self.dopMultipliers.contains(multiplier), let device = effectiveDevice else { return }
        syncPendingDoPBoundary()
        preferences.set(multiplier, forKey: "confirmed.\(device.uid)")
        confirmedMultiplier = multiplier
        remoteLAN?.updateCapabilities(resetSelection: true)
        if playing, let current, current.isDSD { begin(current, at: position) }
    }
    func setFixedUSBVolume(_ enabled: Bool, for device: MuseDevice) {
        guard !device.uid.isEmpty, effectiveDevice?.uid == device.uid, effectiveDevice?.id == device.id,
              HAL.uid(device.id) == device.uid, HAL.usb(device.id), HAL.alive(device.id) else {
            noticeMessage = .key("output.usbChanged"); return
        }
        guard enabled != fixedUSBVolume else { return }
        if !isDoP, integerPCM == nil, playing || remoteLAN?.holdingPCM == true { pauseAndReleaseOutput() }
        if let remoteLAN, !remoteLAN.managed, remoteLAN.pcmOutputVolume != nil { remoteLAN.stopAudio() }
        if enabled { fixedUSBOutputs.insert(device.uid) } else { fixedUSBOutputs.remove(device.uid) }
        preferences.set(fixedUSBOutputs.sorted(), forKey: "fixedUSBOutputs")
    }
    func setMatchUSBRate(_ enabled: Bool) {
        guard enabled != matchUSBRate else { return }
        matchUSBRate = enabled
        preferences.set(enabled, forKey: "matchUSBRate")
        if !playing, remoteLAN?.holdingPCM == true,
           let device = effectiveDevice, HAL.usb(device.id) { stopTransport() }
        if playing, let current, !requiresIntegerOutput(current), !current.isDSD || (remoteLAN?.managed == true && !isDoP),
           let device = effectiveDevice, HAL.usb(device.id) {
            begin(current, at: position)
        }
    }
    func setPreferDSDPCMRate(_ enabled: Bool) {
        guard enabled != preferDSDPCMRate else { return }
        preferDSDPCMRate = enabled
        preferences.set(enabled, forKey: "preferDSDPCMRate")
        if playing, !isDoP, let current, current.isDSD, current.url.isFileURL,
           let device = effectiveDevice, HAL.usb(device.id) {
            begin(current, at: position, pcmOnly: forcePCM)
        }
    }
    private func requiresIntegerOutput(_ song: Song) -> Bool {
        strictFLAC && song.url.isFileURL && song.url.pathExtension.lowercased() == "flac"
    }

    private func isLocalPCMFile(_ song: Song) -> Bool {
        song.url.isFileURL && !song.isDSD && !requiresIntegerOutput(song)
    }

    func setStrictFLAC(_ enabled: Bool) {
        guard strictFLAC != enabled else { return }
        strictFLAC = enabled
        preferences.set(enabled, forKey: "strictFLAC")
        if playing, current?.url.isFileURL == true,
           current?.url.pathExtension.lowercased() == "flac" || prepared.map({ requiresIntegerOutput($0.song) }) == true ||
            (enabled && exclusiveFile?.queuedURLs.contains { $0.pathExtension.lowercased() == "flac" } == true) {
            stopTransport()
            signalMessage = .key("status.paused")
            detailMessage = .key("status.resumeCheck")
        } else { prepareNext() }
    }

    func prefersExclusivePCM(builtIn: HAL.BuiltInOutput?, usb: Bool) -> Bool {
        switch builtIn {
        case .speaker: return preferExclusiveSpeakers
        case .headphones: return preferExclusiveHeadphones
        case nil: return usb && preferExclusiveUSB
        }
    }

    func setPreferExclusiveSpeakers(_ enabled: Bool) {
        guard enabled != preferExclusiveSpeakers else { return }
        preferExclusiveSpeakers = enabled
        preferences.set(enabled, forKey: "preferExclusiveSpeakers")
        restartLocalPCM(on: .speaker)
    }

    func setPreferExclusiveHeadphones(_ enabled: Bool) {
        guard enabled != preferExclusiveHeadphones else { return }
        preferExclusiveHeadphones = enabled
        preferences.set(enabled, forKey: "preferExclusiveHeadphones")
        restartLocalPCM(on: .headphones)
    }

    private func restartLocalPCM(on output: HAL.BuiltInOutput) {
        if playing, !hardwareVolume, let current, current.url.isFileURL,
           let device = effectiveDevice, HAL.builtInOutput(device.id) == output {
            begin(current, at: position, pcmOnly: forcePCM)
        }
    }

    func setPreferExclusiveUSB(_ enabled: Bool) {
        guard enabled != preferExclusiveUSB else { return }
        preferExclusiveUSB = enabled
        preferences.set(enabled, forKey: "preferExclusiveUSB")
        if !playing, remoteLAN?.holdingPCM == true, let device = effectiveDevice, HAL.usb(device.id) {
            stopTransport(); return
        }
        if playing, !hardwareVolume, let current, let device = effectiveDevice, HAL.usb(device.id) {
            begin(current, at: position, pcmOnly: forcePCM)
        }
    }
    private func configurePCMAccess(_ device: MuseDevice, sharedReason: L10n.Message?) -> Bool {
        preparingHardwareVolume = false
        pcmDevice = device
        if let expectedJack, !isCurrentJack(expectedJack) { pauseForOutputChange(); return false }
        if let sharedReason { accessNote = .key("status.sharedReason", sharedReason); return true }
        guard prefersExclusivePCM(builtIn: HAL.builtInOutput(device.id), usb: HAL.usb(device.id)) else {
            if preparingManagedJack { pauseForOutputChange(); return false }
            return true
        }
        if let pcmLease {
            if pcmLease.held { accessNote = .key("status.exclusive"); return true }
            if pcmLease.isHeadphoneJack { pauseForOutputChange(); return false }
        }
        do {
            let managingJack = preparingManagedJack
            let combined = managingJack ? try JackVolume.saved(in: preferences, key: "jackCombinedLevel.\(device.uid)")
                ?? JackVolume.saved(in: preferences, key: "jackOutputLevel.\(device.uid)", hardwareOnly: true) : nil
            let legacy = managingJack && combined == nil
                ? try JackVolume.saved(in: preferences, key: "headphoneLevel.\(device.uid)", hardwareOnly: true) : nil
            pcmLease = try PCMExclusiveLease(device: device, manageSpeakerVolume: manageSpeakerVolume,
                                             manageHeadphoneVolume: managingJack,
                                             savedHeadphoneLevel: combined?.scalar, legacyHeadphoneLevel: legacy?.scalar,
                                             softwareVolume: volume, expectingHeadphoneJack: expectedJack != nil)
            if case .software(let db) = combined { jackSoftwareDB = db } else { jackSoftwareDB = nil }
            accessNote = .key("status.exclusive")
            preparingManagedJack = false
        } catch PCMExclusiveLease.RouteError.sourceChanged {
            pauseForOutputChange(); return false
        } catch {
            if let expectedJack, !isCurrentJack(expectedJack) { pauseForOutputChange(); return false }
            if preparingManagedJack {
                fail(.key("exclusive.startFailed", .literal(error.localizedDescription))); return false
            }
            accessNote = .key("status.exclusiveFailed", .literal(error.localizedDescription))
        }
        return true
    }
    private func deviceChanged() {
        syncPendingDoPBoundary()
        refreshDevices()
        if playing, pcmLease?.headphoneRouteIsValid == false || expectedJack.map({ !isCurrentJack($0) }) == true {
            pauseForOutputChange(); return
        }
        guard playing, let song = current, let routeUID, routeUID != effectiveDevice?.uid else { return }
        if pauseForFixedOutputChange() { return }
        if effectiveDevice == nil || networkPCM != nil || requiresIntegerOutput(song) || (remoteLAN?.managed == true && song.isDSD) {
            // Do not redirect any frames from the old exclusive stream.
            pauseForOutputChange()
        } else { begin(song, at: position, pcmOnly: true) }
    }
    private func pauseForFixedOutputChange() -> Bool {
        guard let routeUID, routeUID != effectiveDevice?.uid, fixedUSBOutputs.contains(routeUID) || fixedUSBVolume else {
            return false
        }
        stopTransport()
        signalMessage = .key("status.paused")
        detailMessage = .key("volume.fixed.routeChanged")
        noticeMessage = detailMessage
        return true
    }
    private func pauseForOutputChange() {
        stopTransport()
        signalMessage = .key("status.disconnected"); detailMessage = .key("status.chooseOutput"); noticeMessage = detailMessage
    }
    func play(_ songs: [Song], from song: Song) {
        guard let i = songs.firstIndex(where: { $0.id == song.id }) else { return }
        play(songs, at: i)
    }
    func play(_ songs: [Song], at i: Int) {
        guard songs.indices.contains(i) else { return }
        let song = songs[i]
        queueSession &+= 1
        history.removeAll(); playlist = songs
        shuffleAnchor = nil
        if playbackMode == .shuffle {
            rememberShuffleOccurrence(at: i)
            upcoming = Self.unplayed(songs, excluding: [song]).shuffled()
        } else { upcoming = Array(songs.dropFirst(i + 1)) }
        beginQueued(song)
    }
    func playRemote(_ songs: [Song], from song: Song, lan: LANAudio) {
        remoteLAN = lan
        play(songs, from: song)
    }
    func attachRemoteTransport(_ lan: LANAudio) { remoteLAN = lan }

    func remotePreparing(dop: Bool) { preparingHardwareVolume = dop }

    func prepareNetworkPCM(deviceID: AudioDeviceID, isUSB: Bool, acquire: () throws -> PCMExclusiveLease) {
        guard isUSB, preferExclusiveUSB else { return }
        do {
            networkPCM = (deviceID, try acquire(), starting: true)
            accessNote = .key("status.exclusive")
        } catch {
            accessNote = .key("status.exclusiveFailed", .literal(error.localizedDescription))
        }
    }

    func releaseNetworkPCM() {
        networkPCM?.lease.release()
        networkPCM = nil
        networkInputRate = nil
        accessNote = .key("status.shared")
    }

    func validateNetworkPCM(outputDevice: @autoclosure () -> AudioDeviceID?, allowStartup: Bool = false) throws {
        guard let networkPCM else { return }
        let output = outputDevice()
        guard networkPCM.lease.held, effectiveDevice?.id == networkPCM.deviceID,
              output == networkPCM.deviceID || (allowStartup && networkPCM.starting && output == nil) else {
            throw MuseError.message(L10n.text("exclusive.lost"))
        }
    }

    func remoteReady(_ path: String, dop: Bool, inputRate: Double? = nil, matching: Bool = false, note: String? = nil) {
        isDoP = dop
        preparingHardwareVolume = false
        signalMessage = .literal(path)
        networkPCM?.starting = false
        networkInputRate = inputRate
        matchingThisRoute = matching
        rateNote = note
        refreshOutputRate(effectiveDevice)
        refreshNetworkDetail()
    }
    private func refreshNetworkDetail() {
        let route = L10n.Message.literal([remotePeer.map { remoteLAN?.name($0) ?? $0 }, effectiveDevice?.name].compactMap { $0 }.joined(separator: " → "))
        var lines = [route, accessNote]
        if let input = networkInputRate {
            if let current, let server = PCMRateMatch.serverDetail(source: current.rate, dsd: current.isDSD, input: input,
                                                                  directDSD: remoteLAN?.directDSDConversion == true) {
                lines.append(server)
            }
            let output = remoteLAN?.managedPCMOutput.flatMap { HAL.value($0, kAudioDevicePropertyNominalSampleRate, zero: Double(0)) }
            if output == input { rateNote = nil }
            if let detail = PCMRateMatch.networkDetail(input: input, output: output, matching: matchingThisRoute, note: rateNote) {
                lines.append(detail)
            }
        }
        let detail = isDoP ? route : L10n.Message.lines(lines)
        if detailMessage != detail { detailMessage = detail }
    }
    func remoteFailure(_ text: String) { fail(.literal(text)) }
    private static func unplayed(_ candidates: [Song], excluding played: [Song]) -> [Song] {
        var seen = Set(played.map(\.id))
        return candidates.filter { seen.insert($0.id).inserted }
    }

    private func rememberShuffleOccurrence(at index: Int) {
        let id = playlist[index].id
        let occurrence = playlist[..<index].lazy.filter { $0.id == id }.count
        shuffleAnchor = ShuffleAnchor(songID: id, historyRow: history.count, occurrence: occurrence)
    }

    private var currentPlaylistIndex: Int? {
        guard let current else { return nil }
        let matches = playlist.indices.filter { playlist[$0].id == current.id }
        guard !matches.isEmpty else { return nil }
        if let anchor = shuffleAnchor, anchor.songID == current.id, anchor.historyRow == history.count,
           matches.indices.contains(anchor.occurrence) {
            return matches[anchor.occurrence]
        }
        let played = history.lazy.filter { $0.id == current.id }.count
        return matches[min(played, matches.count - 1)]
    }

    func setPlaybackMode(_ mode: PlaybackMode) {
        guard playbackMode != mode else { return }
        syncPendingDoPBoundary()
        let wasShuffled = playbackMode == .shuffle
        playbackMode = mode
        preferences.set(mode.rawValue, forKey: "playbackMode")
        if current == nil {
            let pending = Array(playlist.dropFirst(idlePlaylistStart))
            if mode == .shuffle { upcoming = Self.unplayed(pending, excluding: []).shuffled() }
            else if wasShuffled { upcoming = pending }
        } else if mode == .shuffle {
            let index = playlist.count - upcoming.count - 1
            if playlist.indices.contains(index), playlist[index].id == current?.id {
                rememberShuffleOccurrence(at: index)
            }
            upcoming = Self.unplayed(playlist, excluding: history + [current].compactMap { $0 }).shuffled()
        } else if wasShuffled {
            if let i = currentPlaylistIndex {
                upcoming = Array(playlist.dropFirst(i + 1))
            } else { upcoming = playlist }
        }
        if mode != .shuffle { shuffleAnchor = nil }
        prepareNext()
    }
    func enqueue(_ songs: [Song], next: Bool) {
        syncPendingDoPBoundary()
        let additions = playbackMode == .shuffle
            ? Self.unplayed(songs, excluding: (current == nil ? [] : history) + [current].compactMap { $0 } + upcoming) : songs
        if next {
            let index: Int
            let position = playlist.count - upcoming.count - 1
            if playbackMode != .shuffle, playlist.indices.contains(position), playlist[position].id == current?.id {
                // Upcoming is the unplayed suffix, even when the current song occurs twice.
                index = position + 1
            } else {
                index = currentPlaylistIndex.map { $0 + 1 } ?? idlePlaylistStart
            }
            playlist.insert(contentsOf: songs, at: index)
            upcoming.insert(contentsOf: additions, at: 0)
        } else {
            playlist += songs
            upcoming += playbackMode == .shuffle ? additions.shuffled() : additions
        }
        prepareNext()
    }
    var queueRows: [Song] { history + [current].compactMap { $0 } + upcoming }

    // Queue rows are in playback order; the playlist retains the original order and may
    // include skipped tracks or duplicates hidden by shuffle. Match individual occurrences.
    private func playlistSlots(for rows: [Song]) -> [Int?] {
        var slots = Array<Int?>(repeating: nil, count: rows.count)
        func match(_ visible: Range<Int>, against canonical: Range<Int>, reserving reserved: Int? = nil, shuffled: Bool = false) {
            var occurrences: [String: [Int]] = [:]
            if shuffled {
                // unplayed(_:excluding:) keeps the first occurrence of each unplayed song.
                for i in canonical.reversed() where i != reserved { occurrences[playlist[i].id, default: []].append(i) }
                for row in visible where slots[row] == nil { slots[row] = occurrences[rows[row].id]?.popLast() }
            } else {
                for i in canonical where i != reserved { occurrences[playlist[i].id, default: []].append(i) }
                for row in visible.reversed() where slots[row] == nil { slots[row] = occurrences[rows[row].id]?.popLast() }
            }
        }
        if let current {
            let suffixIndex = playlist.count - upcoming.count - 1
            let slot = playbackMode != .shuffle && playlist.indices.contains(suffixIndex) && playlist[suffixIndex].id == current.id
                ? suffixIndex : currentPlaylistIndex
            slots[history.count] = slot
            match(rows.indices, against: playlist.indices, reserving: slot, shuffled: playbackMode == .shuffle)
        } else {
            match(0..<history.count, against: 0..<idlePlaylistStart)
            match(history.count..<rows.count, against: idlePlaylistStart..<playlist.count, shuffled: playbackMode == .shuffle)
        }
        return slots
    }

    private func editQueue(at offsets: IndexSet, destination: Int? = nil, revision: UInt64?) {
        syncPendingDoPBoundary()
        let rows = queueRows
        guard revision == nil || revision == queueRevision,
              let first = offsets.first, let last = offsets.last, rows.indices.contains(first), rows.indices.contains(last),
              destination.map({ (0...rows.count).contains($0) }) ?? true else {
            if noticeMessage == nil { noticeMessage = .key("queue.changed") }
            else { NSLog("Muse: %@", L10n.text("queue.changed")) }
            return
        }
        // Move occurrences, not song IDs: a playlist may contain the same recording twice.
        var order = Array(rows.indices)
        if let destination { order.move(fromOffsets: offsets, toOffset: destination) }
        else { order.remove(atOffsets: offsets) }
        guard !order.elementsEqual(rows.indices) else { return }
        restoreOnScan = false
        let cursor = history.count
        let removedCurrent = current != nil && destination == nil && offsets.contains(cursor)
        let newCursor: Int
        if current == nil { newCursor = destination == nil ? order.prefix { $0 < cursor }.count : cursor }
        else if let index = order.firstIndex(of: cursor) { newCursor = index }
        else { newCursor = order.prefix { $0 < cursor }.count }

        let slots = playlistSlots(for: rows)
        let moved = offsets.compactMap { slots[$0] }
        let affected = Set(moved)
        var canonical = playlist.indices.filter { !affected.contains($0) }
        if let destination, let landing = order.firstIndex(of: first) {
            let before = order[..<landing].reversed().lazy.compactMap { slots[$0] }.first
            let after = order.dropFirst(landing + offsets.count).lazy.compactMap { slots[$0] }.first
            let left = before.flatMap { canonical.firstIndex(of: $0) }.map { $0 + 1 }
            let right = after.flatMap { canonical.firstIndex(of: $0) }
            canonical.insert(contentsOf: moved, at: (destination > first ? left ?? right : right ?? left) ?? canonical.count)
        }
        if order.isEmpty { canonical.removeAll() }
        let edited = order.map { rows[$0] }
        history = Array(edited.prefix(newCursor))
        shuffleAnchor = nil
        if current == nil {
            let pastSlots = Set(order.prefix(newCursor).compactMap { slots[$0] })
            let visible = Set(slots.compactMap { $0 })
            let past = Set(canonical.filter { pastSlots.contains($0) || (!visible.contains($0) && $0 < idlePlaylistStart) })
            playlist = (canonical.filter { past.contains($0) } + canonical.filter { !past.contains($0) }).map { playlist[$0] }
            idlePlaylistStart = past.count
            upcoming = Array(edited.dropFirst(newCursor))
            return
        }
        playlist = canonical.map { playlist[$0] }
        upcoming = Array(edited.dropFirst(newCursor + 1))
        if playbackMode == .shuffle, newCursor < order.count, let slot = slots[order[newCursor]],
           let index = canonical.firstIndex(of: slot) { rememberShuffleOccurrence(at: index) }
        if removedCurrent {
            guard newCursor < edited.count else { finishQueue(); return }
            let nextSong = edited[newCursor]
            if playing { beginQueued(nextSong) }
            else {
                stopTransport(); current = nextSong; position = 0; playbackClock.duration = nextSong.duration
                signalMessage = .key("status.paused"); detailMessage = .key("status.resumeCheck")
            }
            return
        }
        prepareNext()
    }
    func removeQueued(at offsets: IndexSet, revision: UInt64? = nil) {
        editQueue(at: offsets, revision: revision)
    }
    func moveQueued(from source: IndexSet, to dest: Int, revision: UInt64? = nil) {
        editQueue(at: source, destination: dest, revision: revision)
    }
    private func recordCompletion() {
        guard let current, current.url.isFileURL else { return }
        playCounts[current.id, default: 0] += 1
        playCountRevision &+= 1
        preferences.set(playCounts, forKey: "localPlayCounts")
    }

    private func liveSharedRoute() throws -> SharedRoute? {
        if native != nil {
            // At EOF AVQueuePlayer may already have released its output.
            if let device = try AudioOutputs.processOutputDevice() {
                lastNativeRoute = try SharedRoute(device: device)
            }
            return lastNativeRoute
        }
        let deviceID: AudioDeviceID?
        if let engine = exclusiveFile?.engine ?? streamed?.engine, !engine.isInManualRenderingMode {
            deviceID = engine.outputNode.withAUAudioUnit { $0.deviceID }
        } else { deviceID = remoteLAN?.managedPCMOutput }
        guard let deviceID else { return nil }
        return try SharedRoute(device: AudioHardwareDevice(id: deviceID))
    }

    static func sharedOutputRoute(lease: PCMExclusiveLease?, integerOutput: Bool, probe: () throws -> SharedRoute?) rethrows -> SharedRoute? {
        // Even a lost lease belongs to the exclusive recovery path, not shared routing.
        guard lease == nil, !integerOutput else { return nil }
        return try probe()
    }

    private func sharedQueueRoute() throws -> SharedRoute? {
        try Self.sharedOutputRoute(lease: pcmLease ?? networkPCM?.lease, integerOutput: hardwareVolume) { try readSharedRoute(self) }
    }

    private func rememberQueueOutput() throws {
        try validateNetworkPCM(outputDevice: remoteLAN?.managedPCMOutput, allowStartup: true)
        guard !selectedUID.isEmpty, current != nil, let route = try sharedQueueRoute() else { return }
        switch route {
        case .airPlay(let uid): queueAirPlayUID = uid == selectedUID ? nil : uid
        case .other: queueAirPlayUID = nil
        }
    }

    private func beginQueued(_ song: Song, at seconds: Double = 0, pcmOnly: Bool = false) {
        do { try rememberQueueOutput() }
        catch {
            current = song; playbackClock.duration = song.duration; position = seconds
            fail(.literal(error.localizedDescription)); return
        }
        begin(song, at: seconds, pcmOnly: pcmOnly)
    }

    func trackFinished() {
        syncPendingDoPBoundary()
        recordCompletion()
        if playbackMode == .repeatOne, let current { beginQueued(current); return }
        next()
    }
    func next() {
        syncPendingDoPBoundary()
        if upcoming.isEmpty, playbackMode == .repeatAll, !playlist.isEmpty {
            upcoming = playlist
            history = []
        } else if let current { history.append(current) }
        guard !upcoming.isEmpty else { finishQueue(); return }
        beginQueued(upcoming.removeFirst())
    }
    private func finishQueue() {
        queueAirPlayUID = nil
        stopTransport(); idlePlaylistStart = playlist.count; current = nil; position = 0; playbackClock.duration = 0
        signalMessage = .key("status.idle"); detailMessage = .key("status.queueEnd")
    }
    func playFromQueue(at index: Int, revision: UInt64) {
        syncPendingDoPBoundary()
        let rows = queueRows
        guard queueRevision == revision, rows.indices.contains(index) else {
            noticeMessage = .key("queue.changed")
            return
        }
        history = Array(rows.prefix(index))
        upcoming = Array(rows.dropFirst(index + 1))
        beginQueued(rows[index])
    }
    func previous() {
        syncPendingDoPBoundary()
        if position > 3 { seek(0); return }
        guard let previous = history.popLast() else { seek(0); return }
        if let current { upcoming.insert(current, at: 0) }
        beginQueued(previous)
    }
    func toggle() {
        if playing {
            updateClock()
            guard playing else { return }
            do { try rememberQueueOutput() }
            catch { fail(.literal(error.localizedDescription)); return }
            if remoteLAN?.pausePCM(at: position) == true { playing = false; return }
            stopTransport(); signalMessage = .key("status.paused"); detailMessage = .key("status.resumeCheck")
        }
        else if let remoteLAN, remoteLAN.holdingPCM, !checkNetworkPCM() { return }
        else if let remoteLAN, remoteLAN.holdingPCM, let device = effectiveDevice,
                remoteLAN.managedPCMOutput == device.id, HAL.alive(device.id), HAL.uid(device.id) == device.uid {
            routeUID = device.uid
            playing = true; remoteLAN.resumePCM()
        }
        else if let current { begin(current, at: playbackClock.duration > 0 && position >= playbackClock.duration ? 0 : position) }
        else if !upcoming.isEmpty { next() }
    }
    func seekLyric(_ seconds: Double, songID: String, play: Bool) {
        syncPendingDoPBoundary()
        guard current?.id == songID, seconds.isFinite, seconds >= 0,
              playbackClock.duration <= 0 || seconds < playbackClock.duration else { return }
        let wasPaused = !playing
        seekCurrent(seconds)
        if play, wasPaused, current?.id == songID { toggle() }
    }

    func seek(_ seconds: Double) {
        syncPendingDoPBoundary()
        seekCurrent(seconds)
    }

    private func seekCurrent(_ seconds: Double) {
        guard let current, seconds.isFinite else { return }
        let duration = playbackClock.duration
        let t = max(0, duration > 0 ? min(seconds, duration) : seconds)
        if duration > 0, t == duration {
            guard releasePausedTransport() else { return }
            position = t
        } else if playing, exclusiveFile != nil || (native != nil && playingItem != nil && native?.currentItem === playingItem) {
            finishScrub(beginScrub(), at: t)
        } else if playing { beginQueued(current, at: t, pcmOnly: forcePCM) } else {
            if remoteLAN?.holdingPCM == true && t != position { stopTransport() }
            position = t
        }
    }

    struct Scrub {
        fileprivate let token: UUID
        fileprivate let resume: Bool
        fileprivate let nativeID: UUID?
        fileprivate var releasedJack: MuseDevice?
    }
    func beginScrub() -> Scrub {
        syncPendingDoPBoundary()
        let resume = playing
        if resume, let exclusiveFile {
            let id = UUID()
            nativeScrubID = id
            exclusiveFile.pauseForSeek()
            return Scrub(token: generation, resume: true, nativeID: id)
        }
        if resume, let native, let playingItem, native.currentItem === playingItem {
            let id = UUID()
            nativeScrubID = id
            native.pause()
            playingItem.cancelPendingSeeks()
            if let prepared { native.remove(prepared.item); self.prepared = nil }
            return Scrub(token: generation, resume: true, nativeID: id)
        }
        // Invalidate queued end callbacks before the drag, without polling for natural completion.
        let jack = expectedJack
        let oldGeneration = generation
        if resume, !releasePausedTransport() { return Scrub(token: oldGeneration, resume: false, nativeID: nil) }
        return Scrub(token: generation, resume: resume, nativeID: nil, releasedJack: jack)
    }
    func cancelScrub(_ scrub: Scrub) {
        if scrub.resume { finishScrub(scrub, at: position) }
    }

    func finishScrub(_ scrub: Scrub, at seconds: Double) {
        guard generation == scrub.token, let current, seconds.isFinite else { return }
        if pcmLease?.headphoneRouteIsValid == false || scrub.releasedJack.map({ !isCurrentJack($0) }) == true {
            pauseForOutputChange(); return
        }
        if let id = scrub.nativeID {
            guard nativeScrubID == id else { return }
            let duration = playbackClock.duration
            let target = max(0, duration > 0 ? min(seconds, duration) : seconds)
            if duration > 0, target == duration { seek(target); return }
            position = target
            if let file = exclusiveFile {
                nativeScrubID = nil
                do { try file.seek(target, gain: gain(for: current)); prepareNext(resumeFile: true) } catch { fail(.literal(error.localizedDescription)) }
                return
            }
            guard let native, let item = playingItem else { return }
            item.seek(to: CMTime(seconds: target, preferredTimescale: 44100), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                Task { @MainActor in
                    guard let self, self.nativeScrubID == id, self.playingItem === item else { return }
                    self.nativeScrubID = nil
                    guard finished, native.currentItem === item else { self.fail(.key("player.seekFailed")); return }
                    self.prepareNext()
                    native.play()
                }
            }
            return
        }
        seek(seconds)
        if scrub.resume, playbackClock.duration <= 0 || position < playbackClock.duration {
            begin(current, at: position, pcmOnly: forcePCM)
        }
    }

    private func stopTransport(keepPCMLease: Bool = false, keepVolumeLock: Bool = false) {
        dopBoundaries = []; dopTrackStart = 0; localDoPOffset = 0
        preparingHardwareVolume = keepVolumeLock
        preparingManagedJack = false
        if remoteLAN?.managed == true { remoteLAN?.stopAudio() }
        if networkPCM != nil { releaseNetworkPCM() }
        cancelHead()
        nativeScrubID = nil
        preparingItem?.task.cancel(); preparingItem = nil
        generation = UUID()
        transportTask?.cancel(); transportTask = nil
        native?.pause(); native?.removeAllItems(); native = nil; prepared = nil; playingItem = nil
        lastNativeRoute = nil
        matchingThisRoute = false; rateNote = nil
        if !keepPCMLease { pcmDevice = nil }
        streamed?.stop(); streamed = nil; dop?.stop(); dop = nil
        integerPCM?.stop(); integerPCM = nil
        exclusiveFile?.stop(); exclusiveFile = nil
        sacdAsset = nil
        if !keepPCMLease { pcmLease?.release(); pcmLease = nil; accessNote = .key("status.shared") }
        playing = false; isDoP = false; routeUID = nil; expectedJack = nil
    }
    func connectMediaKeys() {
        if mediaKeys == nil { mediaKeys = MediaKeys(model: self) }
    }

    var canReleaseOutput: Bool { playing || remoteLAN?.holdingPCM == true }
    var outputIsExclusive: Bool { isDoP || integerPCM != nil || pcmLease?.held == true || networkPCM?.lease.held == true }

    func pauseAndReleaseOutput() {
        if playing {
            updateClock()
            guard playing else { return }
        } else if !checkNetworkPCM() { return }
        _ = releasePausedTransport()
    }

    private func releasePausedTransport() -> Bool {
        do { try rememberQueueOutput() }
        catch { fail(.literal(error.localizedDescription)); return false }
        stopTransport()
        if current != nil { signalMessage = .key("status.paused"); detailMessage = .key("status.resumeCheck") }
        return true
    }

    func shutdown() {
        tick = nil; monitor = nil
        if let remoteLAN, remoteLAN.managed { syncDoPPosition(remoteLAN.position) }
        else if let dop { syncDoPPosition(localDoPOffset + dop.position) }
        mediaKeys?.stop(); mediaKeys = nil
        scansStopped = true
        directoryWatcher?.stop(); directoryWatcher = nil
        scanDelay?.cancel(); scanDelay = nil; scanDirty = false
        scanTask?.cancel(); scanTask = nil; scanID = UUID()
        if !restoreOnScan || current != nil || !upcoming.isEmpty || !history.isEmpty {
            var saved = SavedQueue(current: current?.id, upcoming: upcoming.map(\.id),
                                   history: history.map(\.id), seconds: position, playlist: playlist.map(\.id),
                                   idlePlaylistStart: current == nil ? idlePlaylistStart : nil, shuffleAnchor: shuffleAnchor)
            var seen = Set<String>()
            let trusted = preferences.dictionary(forKey: "lanTrustedDevices")
            let songs = (playlist + upcoming + history + [current].compactMap { $0 }).filter { song in
                guard let peer = song.sourcePeer, trusted?[peer] != nil else { return false }
                return seen.insert(song.id).inserted
            }
            if !songs.isEmpty { saved.remoteSongs = songs }
            do { preferences.set(try JSONEncoder().encode(saved), forKey: "lastQueue") }
            catch { NSLog("Muse: could not save playback queue: %@", error.localizedDescription) }
        }
        stopTransport()
    }
    private func pcmDetail(_ song: Song, _ device: MuseDevice?) -> L10n.Message {
        let output = device.flatMap { HAL.value($0.id, kAudioDevicePropertyNominalSampleRate, zero: Double(0)) }
        let rate = output.map { L10n.Message.literal("\($0 / 1000) kHz") } ?? .key("rate.unknown")
        let path = L10n.Message.key("signal.pcmPath", .literal("\(song.rate / 1000)"),
                                    device.map { .literal($0.name) } ?? .key("output.unknownDevice"), rate, accessNote)
        if let output, output == song.rate { return path }
        let reason = rateNote.map(L10n.Message.literal) ?? .key(matchingThisRoute ? "rate.changed" : "rate.current")
        return .lines([path, reason])
    }
    private func fail(_ message: L10n.Message) {
        stopTransport(); signalMessage = .key("status.failed"); detailMessage = message; noticeMessage = message
    }
    private func isCurrentJack(_ device: MuseDevice) -> Bool {
        guard let current = effectiveDevice, current.id == device.id, current.uid == device.uid,
              HAL.uid(device.id) == device.uid, HAL.alive(device.id) else { return false }
        return HAL.builtInOutput(device.id) == .headphones
    }
    func restartRemotePlayback(_ lan: LANAudio, at seconds: Double) {
        guard remoteLAN === lan, lan.managed, playing, current?.url.isFileURL == false else { return }
        syncDoPPosition(seconds)
        if let current { begin(current, at: position) }
    }

    func dopSuccessors(after song: Song) -> [Song] {
        guard current == song, song.isDSD, playbackMode != .repeatOne else { return [] }
        return Array(upcoming.prefix(DSDAlbumSource.maximumSuccessors).prefix { next in
            next.isDSD && next.sourcePeer == song.sourcePeer && next.url.isFileURL == song.url.isFileURL && next.url.host == song.url.host &&
            (next.rate == 0 || song.rate == 0 || next.rate == song.rate) &&
            (next.channels == 0 || next.channels == 2) && (next.sacd == nil || next.sacd?.area == "stereo")
        })
    }

    @discardableResult
    func acceptDoPContinuation(_ successors: [Song], frameCounts: [UInt64], carrier: Double, start: Double) -> Bool {
        guard carrier.isFinite, carrier > 0, start.isFinite, start >= 0,
              frameCounts.count == successors.count + 1, frameCounts.allSatisfy({ $0 > 0 && $0 <= UInt64(Int64.max) }),
              let current, dopSuccessors(after: current).starts(with: successors) else { return false }
        var frames = frameCounts[0]
        var boundaries = [DoPBoundary]()
        for (song, count) in zip(successors, frameCounts.dropFirst()) {
            boundaries.append(DoPBoundary(song: song, time: start + Double(frames) / carrier,
                                          duration: Double(count) / carrier))
            let (total, overflow) = frames.addingReportingOverflow(count)
            guard !overflow, total <= UInt64(Int64.max) else { return false }
            frames = total
        }
        playbackClock.duration = start + Double(frameCounts[0]) / carrier
        dopTrackStart = 0; dopBoundaries = boundaries[...]
        return true
    }

    func syncDoPPosition(_ streamSeconds: Double) {
        while let next = dopBoundaries.first, streamSeconds >= next.time, upcoming.first == next.song {
            recordCompletion()
            if let current { history.append(current) }
            current = upcoming.removeFirst()
            if !next.song.url.isFileURL { remoteLAN?.requestTrackLyrics(next.song, peer: remotePeer, refresh: false) }
            dopTrackStart = next.time
            playbackClock.duration = next.duration
            dopBoundaries.removeFirst()
        }
        position = max(0, streamSeconds - dopTrackStart)
    }

    private func syncPendingDoPBoundary() {
        guard !dopBoundaries.isEmpty else { return }
        if let dop { syncDoPPosition(localDoPOffset + dop.position) }
        else if let remoteLAN, remoteLAN.managed { syncDoPPosition(remoteLAN.position) }
    }
    private func begin(_ song: Song, at seconds: Double = 0, pcmOnly: Bool = false, sharedReason: L10n.Message? = nil) {
        idlePlaylistStart = 0
        if song.url.isFileURL { networkStatus = "" }
        if noticeMessage == .key("volume.fixed.routeChanged") ||
            (current?.url.isFileURL == false && signalMessage == .key("status.failed") && noticeMessage == detailMessage) {
            noticeMessage = nil
        }
        let head = seconds == 0 && headSongID == song.id ? nextHead : nil
        let previousDevice = pcmDevice
        let previousJack = expectedJack
        let continuingOnJack = previousJack != nil && (selectedUID.isEmpty || selectedUID == previousJack?.uid)
        if continuingOnJack, let sharedReason, headphoneDeviceLevel != nil { fail(sharedReason); return }
        let lostJack = continuingOnJack && pcmLease?.headphoneRouteIsValid == false
        // A DSD track decoded to PCM needs the same jack lease as a native PCM track.
        // Releasing it here can briefly expose the speakers as the system default.
        let jackDSDToPCM = continuingOnJack && song.url.isFileURL && song.isDSD
            && (pcmOnly || previousDevice.map(dopLimit(for:)) == 0)
        let samePCMRoute = (isLocalPCMFile(song) || jackDSDToPCM) && sharedReason == nil
            && pcmLease?.held == true && previousDevice?.uid == effectiveDevice?.uid
            && previousDevice.map { prefersExclusivePCM(builtIn: HAL.builtInOutput($0.id), usb: HAL.usb($0.id)) } == true
        // Keep the previous lock until the next route's volume policy is known.
        stopTransport(keepPCMLease: samePCMRoute, keepVolumeLock: hardwareVolume)
        let token = generation
        if current?.id != song.id { playbackClock.duration = song.duration }
        forcePCM = pcmOnly; position = seconds; current = song; playing = true
        if lostJack { pauseForOutputChange(); return }
        signalMessage = .key("status.preparing"); detailMessage = .key(song.sacd == nil ? "status.opening" : "status.readSACD")
        refreshDevices()
        guard let device = effectiveDevice else { fail(.key("output.unavailable")); return }
        if continuingOnJack, let previousJack, !isCurrentJack(previousJack) {
            pauseForOutputChange(); return
        }
        if samePCMRoute, previousDevice?.id != device.id || previousDevice?.uid != device.uid {
            pcmLease?.release(); pcmLease = nil; accessNote = .key("status.shared")
        }
        routeUID = device.uid
        if song.url.isFileURL {
            preparingHardwareVolume = requiresIntegerOutput(song) || (song.isDSD && !pcmOnly && confirmedMultiplier > 0)
        } else if !song.isDSD {
            preparingHardwareVolume = false
        }
        expectedJack = song.url.isFileURL && HAL.builtInOutput(device.id) == .headphones ? device : nil
        preparingManagedJack = expectedJack != nil && pcmLease == nil && preferExclusiveHeadphones && manageHeadphoneVolume
            && sharedReason == nil && !requiresIntegerOutput(song)
        transportTask = Task { [weak self] in
            do {
                await ExclusiveAudioControl.drain()
                try Task.checkCancellation()
                guard self?.generation == token else { return }
                if !song.url.isFileURL {
                    guard let self, let remoteLAN = self.remoteLAN else { throw MuseError.message(L10n.text("lan.offline")) }
                    try await remoteLAN.request(song, peer: self.remotePeer, at: seconds)
                    return
                }
                let url: URL
                if let track = song.sacd {
                    let asset = try await SACD.materialize(track, from: song.url)
                    try Task.checkCancellation()
                    guard self?.generation == token else { return }
                    self?.sacdAsset = asset; url = asset.url
                }
                else { url = song.url }
                try Task.checkCancellation()
                guard let self, self.generation == token else { return }
                if self.expectedJack != nil, !self.isCurrentJack(device) { self.pauseForOutputChange(); return }
                if self.requiresIntegerOutput(song) {
                    do {
                        let session = try await ExclusiveIntegerSession(flac: url, device: device, start: seconds)
                        try await session.start()
                        guard !Task.isCancelled, self.generation == token else { session.stop(); return }
                        self.integerPCM = session
                        self.preparingHardwareVolume = false
                        self.signalMessage = .key("integer.signal")
                        self.detailMessage = .key("integer.path", .literal(device.name), .literal("\(session.sampleRate / 1000)"))
                    } catch {
                        guard !Task.isCancelled, self.generation == token else { return }
                        self.fail(.key("integer.failed", .literal(ExclusiveIntegerSession.pcmError(error))))
                    }
                    return
                }
                let makeStream = { [self] in
                    try PCMStream(url: url, device: device, start: seconds, volume: self.localRenderVolume,
                                  gain: self.gain(for: song), eq: self.headphoneEQ(forOutput: device.uid), head: head,
                                  requireDevice: self.fixedUSBOutputs.contains(device.uid),
                                  directBuiltIn: self.pcmLease != nil && HAL.builtInOutput(device.id) != nil) { [weak self] message in
                        guard let self, self.generation == token else { return }
                        if let message { self.fail(.literal(message)) } else { self.trackFinished() }
                    }
                }
                if !song.isDSD {
                    guard self.configurePCMAccess(device, sharedReason: sharedReason) else { return }
                    self.matchingThisRoute = self.matchUSBRate && HAL.usb(device.id)
                    if self.matchingThisRoute {
                        self.detailMessage = .key("rate.matching")
                        let note = try await PCMRateMatch.configure(device, rate: song.rate)
                        try Task.checkCancellation()
                        guard self.generation == token else { return }
                        guard self.effectiveDevice?.id == device.id, HAL.uid(device.id) == device.uid, HAL.alive(device.id) else {
                            throw MuseError.message(L10n.text("output.usbChanged"))
                        }
                        self.rateNote = note
                    }
                    if song.isOgg {
                        self.streamed = try makeStream()
                        self.signalMessage = .literal("\(song.museFileType) → PCM")
                        self.detailMessage = self.pcmDetail(song, device)
                        self.prepareNext()
                        return
                    }
                    let fixed = self.fixedUSBOutputs.contains(device.uid)
                    if fixed || self.pcmLease != nil || (sharedReason == nil && ExclusiveFilePlayer.isLocalCandidate(url)) {
                        do {
                            let file = try ExclusiveFilePlayer(url: url, device: device, start: seconds, volume: self.localRenderVolume, gain: self.gain(for: song),
                                                               directBuiltIn: self.pcmLease != nil && HAL.builtInOutput(device.id) != nil) { [weak self] promoted in
                                guard let self, self.generation == token, self.exclusiveFile != nil else { return }
                                self.fileFinished(promoted: promoted)
                            }
                            self.exclusiveFile = file; self.playbackClock.duration = file.duration
                            file.setEQ(self.headphoneEQ(forOutput: device.uid))
                            self.signalMessage = .literal("\(url.pathExtension.uppercased()) · PCM")
                            self.detailMessage = self.pcmDetail(song, device)
                            self.prepareNext()
                            try file.play(requiredOutputUID: fixed ? device.uid : nil)
                            return
                        } catch {
                            self.exclusiveFile?.stop(); self.exclusiveFile = nil
                            if fixed || self.pcmLease != nil { throw error }
                        }
                    }
                    let item = try await PCMPlaybackItem.load(song), player = AVQueuePlayer()
                    try Task.checkCancellation()
                    guard self.generation == token else { return }
                    item.setGain(self.gain(for: song))
                    item.setEQ(self.headphoneEQ(forOutput: device.uid))
                    player.audioOutputDeviceUniqueID = device.uid; player.volume = Float(self.localRenderVolume)
                    player.insert(item, after: nil); self.native = player; self.playingItem = item
                    if seconds > 0 { await player.seek(to: CMTime(seconds: seconds, preferredTimescale: 44100),
                                                       toleranceBefore: .zero, toleranceAfter: .zero) }
                    guard self.generation == token else { return }
                    self.signalMessage = .literal("\(url.pathExtension.uppercased()) · PCM")
                    self.detailMessage = self.pcmDetail(song, device)
                    self.prepareNext(); player.play(); return
                }
                let label = Song.dsdLabel(rate: song.rate)
                var reason = L10n.Message.key("dop.pcmReason")
                if pcmOnly { reason = .key("dop.routeChanged") }
                else if self.confirmedMultiplier > 0 {
                    do {
                        let confirmed = self.confirmedMultiplier
                        let candidates = self.dopSuccessors(after: song)
                        let first = try await ExclusiveAudioControl.prepare { try DSDSource(url: url) }
                        try AudioOutputs.authorize(device, rate: first.carrier, confirmed: confirmed)
                        let origin = try first.seekFrame(seconds)
                        let album = try await DSDAlbumSource.prepare(first: first, start: origin, successors: candidates)
                        try Task.checkCancellation()
                        guard self.generation == token else { return }
                        let tail = Array(candidates.prefix(album.trackFrames.count - 1))
                        let session = try ExclusiveIntegerSession(album: album, device: device, confirmedMultiplier: confirmed)
                        self.localDoPOffset = Double(origin) / first.carrier
                        if !tail.isEmpty, !self.acceptDoPContinuation(tail, frameCounts: album.trackFrames,
                                                                        carrier: first.carrier, start: self.localDoPOffset) {
                            self.begin(song, at: seconds); return
                        }
                        try await session.start()
                        guard !Task.isCancelled, self.generation == token else { session.stop(); return }
                        self.dop = session; self.isDoP = true; self.signalMessage = .literal("\(label) · DoP")
                        self.preparingHardwareVolume = false
                        self.detailMessage = .key("signal.dop", .literal(label), .literal("\(song.rate / 16000)"), .literal(device.name))
                        return
                    } catch {
                        guard !Task.isCancelled, self.generation == token else { return }
                        self.dopBoundaries = []; self.localDoPOffset = 0
                        reason = .literal(error.localizedDescription)
                    }
                }
                guard self.configurePCMAccess(device, sharedReason: sharedReason) else { return }
                if self.preferDSDPCMRate, HAL.usb(device.id) {
                    self.detailMessage = .key("rate.choosing")
                    let failures = try await PCMRateMatch.preferDSDConversionRates { rate in
                        try await PCMRateMatch.configure(device, rate: rate)
                    }
                    try Task.checkCancellation()
                    guard self.generation == token else { return }
                    guard self.effectiveDevice?.uid == device.uid, HAL.uid(device.id) == device.uid else {
                        throw MuseError.message(L10n.text("output.usbChanged"))
                    }
                    if !failures.isEmpty { reason = .lines([reason] + failures.map(L10n.Message.literal)) }
                }
                let stream = try makeStream()
                self.streamed = stream; self.signalMessage = .literal("\(label) → PCM")
                self.detailMessage = .key("signal.converted", .literal(label), .literal("\(stream.sampleRate / 1000)"),
                                          .literal(device.name), self.accessNote, reason)
                self.prepareNext()
            } catch {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                if self.pcmLease != nil, !self.fixedUSBOutputs.contains(device.uid) {
                    self.begin(song, at: seconds, pcmOnly: song.isDSD, sharedReason: .key("exclusive.startFailed", .literal(error.localizedDescription)))
                } else { self.fail(.key("common.errorPair", self.accessNote, .literal(error.localizedDescription))) }
            }
        }
    }
    private func cancelHead() {
        headTask?.cancel(); headTask = nil; headSongID = nil; nextHead = nil
    }

    private func preparePCMHead() {
        guard playbackMode != .repeatOne, playing, !isDoP, streamed != nil || exclusiveFile != nil || native != nil,
              let song = upcoming.first, song.url.isFileURL, song.isDSD,
              confirmedMultiplier == 0 || forcePCM else { cancelHead(); return }
        guard headSongID != song.id else { return }
        cancelHead()
        guard let device = effectiveDevice, let executable = PCMStream.decoder else { return }
        let predicted = streamed?.sampleRate ?? (preferDSDPCMRate && HAL.usb(device.id) ? 176400 :
            HAL.value(device.id, kAudioDevicePropertyNominalSampleRate, zero: Double(0)) ?? 0)
        guard (8000...768000).contains(predicted) else { return }
        let rate = Int(predicted.rounded())
        headSongID = song.id
        headTask = Task(priority: .utility) { [weak self] in
            do {
                let url: URL
                let asset: SACDAsset?
                if let track = song.sacd {
                    let prepared = try await SACD.materialize(track, from: song.url)
                    asset = prepared; url = prepared.url
                }
                else { url = song.url; asset = nil }
                let head = try await PCMHead.decode(url, rate: rate, executable: executable, asset: asset)
                try Task.checkCancellation()
                if self?.headSongID == song.id { self?.nextHead = head }
            } catch {
                if !Task.isCancelled { NSLog("Muse: next-track PCM preparation failed: %@", error.localizedDescription) }
            }
        }
    }


    private func fileSuccessor(_ index: Int) -> Song? {
        if playbackMode == .repeatOne { return current }
        if upcoming.indices.contains(index) { return upcoming[index] }
        guard playbackMode == .repeatAll, !playlist.isEmpty else { return nil }
        return playlist[(index - upcoming.count) % playlist.count]
    }

    private func fileFinished(promoted: URL?) {
        guard let promoted, let song = fileSuccessor(0), song.url == promoted, let file = exclusiveFile else {
            trackFinished(); return
        }
        recordCompletion()
        if playbackMode != .repeatOne {
            if upcoming.isEmpty { upcoming = playlist; history = [] }
            else if let current { history.append(current) }
            upcoming.removeFirst()
        }
        current = song; playbackClock.duration = file.duration; position = file.position
        signalMessage = .literal("\(song.url.pathExtension.uppercased()) · PCM")
        detailMessage = pcmDetail(song, pcmDevice)
        prepareNext()
    }

    private func prepareNext(resumeFile: Bool = false) {
        if !dopBoundaries.isEmpty, let current, !dopSuccessors(after: current).starts(with: dopBoundaries.map(\.song)) {
            let elapsed = dop.map { localDoPOffset + $0.position } ?? (remoteLAN?.managed == true ? remoteLAN?.position : nil)
            begin(current, at: elapsed.map { min(playbackClock.duration, max(0, $0 - dopTrackStart)) } ?? position)
            return
        }
        preparePCMHead()
        if let file = exclusiveFile, nativeScrubID == nil {
            func candidate(_ index: Int) -> Song? {
                guard let song = fileSuccessor(index), let current, !song.isDSD, !requiresIntegerOutput(song), ExclusiveFilePlayer.isLocalCandidate(song.url),
                      PCMRateMatch.canPrequeue(current: current.rate, next: song.rate, matching: matchingThisRoute)
                else { return nil }
                return song
            }
            let queued = file.queuedURLs
            let changedTail = queued.indices.contains(where: { candidate($0)?.url != queued[$0] })
            let changedGain = !file.gainsMatch(current: gain(for: current), queued: queued.indices.map { gain(for: fileSuccessor($0)) })
            if changedTail || changedGain {
                // AVAudioPlayerNode cannot remove just its tail. Rebuild from the current frame on edits.
                let frame = file.currentFrame
                guard frame < file.frameCount else {
                    if changedTail { trackFinished() }
                    return
                }
                do { try file.reschedule(frame: frame, gain: gain(for: current)) } catch { fail(.literal(error.localizedDescription)); return }
            }
            var index = file.queuedURLs.count
            while index < 16, file.needsLookahead, let song = candidate(index), file.append(song.url, gain: gain(for: song)) {
                index += 1
            }
            if resumeFile || changedTail || changedGain {
                do { try file.node.playAudio() } catch { fail(.literal(error.localizedDescription)) }
            }
            return
        }
        guard nativeScrubID == nil, let native, let playingItem, native.currentItem === playingItem else { return }
        if playbackMode != .repeatOne, let prepared, prepared.song.id == upcoming.first?.id { return }
        if let prepared { native.remove(prepared.item); self.prepared = nil }
        if let preparingItem {
            if playbackMode != .repeatOne, preparingItem.songID == upcoming.first?.id { return }
            preparingItem.task.cancel(); self.preparingItem = nil
        }
        guard playbackMode != .repeatOne, let song = upcoming.first, song.url.isFileURL, !song.isDSD, !song.isOgg, !requiresIntegerOutput(song),
              !ExclusiveFilePlayer.isLocalCandidate(song.url), let current,
              PCMRateMatch.canPrequeue(current: current.rate, next: song.rate, matching: matchingThisRoute) else { return }
        preparingItem = (song.id, Task { [weak self] in
            let item = try? await PCMPlaybackItem.load(song)
            guard let self, !Task.isCancelled else { return }
            self.preparingItem = nil
            guard let item, self.nativeScrubID == nil, native.currentItem === playingItem,
                  self.upcoming.first?.id == song.id, self.playbackMode != .repeatOne,
                  native.canInsert(item, after: playingItem) else { return }
            item.setGain(self.gain(for: song))
            item.setEQ(self.headphoneEQ(forOutput: self.routeUID))
            native.insert(item, after: playingItem); self.prepared = (song, item)
        })
    }
    private func didEnd(_ item: AVPlayerItem) {
        guard nativeScrubID == nil, playingItem === item else { return }
        if playbackMode != .repeatOne, let prepared, prepared.song.id == upcoming.first?.id {
            recordCompletion()
            if let current { history.append(current) }
            current = upcoming.removeFirst(); self.prepared = nil
            playbackClock.duration = prepared.song.duration
            playingItem = prepared.item; position = 0
            signalMessage = .literal("\(prepared.song.url.pathExtension.uppercased()) · PCM")
            detailMessage = pcmDetail(prepared.song, effectiveDevice)
            prepareNext()
        } else { trackFinished() }
    }
    private func checkNetworkPCM() -> Bool {
        guard remoteLAN?.checkFixedOutput() != false else { return false }
        do { try validateNetworkPCM(outputDevice: remoteLAN?.managedPCMOutput, allowStartup: true); return true }
        catch { fail(.literal(error.localizedDescription)); return false }
    }
    private func updateClock() {
        guard checkNetworkPCM() else { return }
        let readRate = Date() >= nextRateRead
        if readRate {
            nextRateRead = Date().addingTimeInterval(1)
            refreshOutputRate(effectiveDevice)
            if networkInputRate != nil { refreshNetworkDetail() }
            if native != nil, playing, !selectedUID.isEmpty {
                do { _ = try sharedQueueRoute() }
                catch { NSLog("Muse: could not read playback output: %@", error.localizedDescription) }
            }
        }
        if playing, pcmLease?.headphoneRouteIsValid == false { pauseForOutputChange(); return }
        if playing, let routeUID, fixedUSBOutputs.contains(routeUID),
           let engine = exclusiveFile?.engine ?? streamed?.engine,
           HAL.uid(engine.outputNode.withAUAudioUnit { $0.deviceID }) != routeUID {
            pauseForOutputChange(); return
        }
        guard playing, nativeScrubID == nil else { return }
        if let remoteLAN, remoteLAN.managed { syncDoPPosition(remoteLAN.position); return }
        if let integerPCM {
            position = integerPCM.position
            if let failure = integerPCM.failure { fail(.key("integer.failed", .literal(failure))) }
            else if integerPCM.finished { trackFinished() }
            return
        }
        if let pcmLease, !pcmLease.held, let current {
            begin(current, at: position, pcmOnly: current.isDSD, sharedReason: .key("exclusive.lost"))
            return
        }
        if readRate, let current, exclusiveFile != nil || native != nil || (streamed != nil && current.isOgg) {
            let detail = pcmDetail(current, pcmDevice)
            if detail != detailMessage { detailMessage = detail }
        }
        if let exclusiveFile {
            if let error = exclusiveFile.failure { fail(.literal(error.localizedDescription)); return }
            position = exclusiveFile.position
            if exclusiveFile.startTimedOut(at: position), let current {
                guard let device = effectiveDevice, device.uid == routeUID else {
                    fail(.key("output.usbChanged")); return
                }
                guard !fixedUSBOutputs.contains(device.uid) else {
                    fail(.key("pcm.openFailed")); return
                }
                NSLog("Muse: file render clock did not advance on %@; retrying shared player", device.name)
                begin(current, at: position, sharedReason: .key("exclusive.noRender"))
            }
            return
        }
        if let dop {
            syncDoPPosition(localDoPOffset + dop.position)
            if let failure = dop.failure {
                let seconds = position
                if let song = current, effectiveDevice != nil {
                    noticeMessage = .key("dop.interrupted", .literal(failure))
                    begin(song, at: seconds, pcmOnly: true)
                } else { fail(.literal(failure)) }
            } else if dop.finished { trackFinished() }
        } else if let streamed { position = streamed.position }
        else if let native {
            if let item = playingItem, item.status == .failed {
                fail(item.error.map { .literal($0.localizedDescription) } ?? .key("audio.decodeFailed")); return
            }
            guard let item = playingItem, native.currentItem === item else { return }
            let duration = item.duration.seconds
            if duration.isFinite, duration > 0, duration != playbackClock.duration {
                playbackClock.duration = duration
            }
            let t = item.currentTime().seconds
            if t.isFinite { position = t }
            prepareNext()
        }
    }
}
