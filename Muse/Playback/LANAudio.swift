import AVFoundation
import CryptoKit
import os
import Network
import SwiftUI

struct LANTrack: Codable, Identifiable {
    let id: UUID
    let title: String
    let artist: String
    var metadata: RemoteMetadata?
}

enum LANMessage: Codable {
    case requestCover(UUID), cover(UUID, Data)
    case requestLyrics(UUID, track: UUID), lyrics(UUID, Data?), lyricsUnavailable(UUID)
    case requestPlayback(UUID, track: UUID, seconds: Double, allowPCM: Bool? = nil, nativeFLAC: Bool? = nil, windowedFLAC: Bool? = nil, directTCPFLAC: Bool? = nil, directTCPDSD: Bool? = nil)
    case dsdWindow(UUID, Int)
    case beginFLAC(UUID, String, LANCompressedFormat), flac(UUID, LANCompressedBatch), flacWindow(UUID, Int)
    case capabilities(LANCapabilities)
    case requestStream(UUID, track: UUID, seconds: Double, settings: LANStreamRequest)
    case beginAAC(UUID, String, LANCompressedFormat), aac(UUID, LANCompressedBatch)
    case streamFallback(UUID, LANStreamProfile), offerTrack(LANTrack)
    case bandwidthProbe(UUID, Int), bandwidthResult(UUID, Data)
    case offerPCM(UUID, reason: String)
    case playbackPCM(UUID, String, Double, Int, maxCredits: Int? = nil, endpoint: LANAudioTCPEndpoint? = nil)
    case playbackDSD(UUID, String, Int, UInt64, maxCredits: Int? = nil, endpoint: LANAudioTCPEndpoint? = nil, parts: [LANDSDPart]? = nil)
    case playbackFailure(UUID, String)
    case library([LANTrack]), requestTrack(UUID), begin(UUID, String, Double, Int, maxCredits: Int? = nil)
    case beginDSD(UUID, String, Int, UInt64, canConvert: Bool? = nil, maxCredits: Int? = nil), dsd(UUID, UInt64, Data), convertDSD(UUID)
    case credit(UUID), samples(UUID, Int, Data), end(UUID), stop, failure(String)
}

final class LANMessageCodec: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Muse.LAN.messages", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false
    private var sendSequence: UInt64 = 0, receiveSequence: UInt64 = 0
    private static func prefix(_ sequence: UInt64) -> Data {
        var sequence = sequence.bigEndian
        return Data("Muse control v2:".utf8) + withUnsafeBytes(of: &sequence) { Data($0) }
    }

    func cancel() { lock.withLock { cancelled = true } }

    private func submit<T>(_ work: @escaping () throws -> T,
                           completion: @escaping @MainActor (Result<T, Error>) -> Void) {
        queue.async { [self] in
            guard !lock.withLock({ cancelled }) else { return }
            let result = Result { try work() }
            DispatchQueue.main.async { [self] in
                guard !lock.withLock({ cancelled }) else { return }
                completion(result)
            }
        }
    }

    func encode(_ message: LANMessage, channel: LANPairing.Channel?,
                completion: @escaping @MainActor (Result<Data, Error>) -> Void) {
        submit({ [self] in
            let bytes = try PropertyListEncoder().encode(message)
            guard let channel else { return bytes }
            guard sendSequence < .max else { throw MuseError.message(L10n.text("lan.format")) }
            let sealed = try channel.seal(Self.prefix(sendSequence) + bytes)
            sendSequence += 1
            return sealed
        }, completion: completion)
    }

    func decode(_ bytes: Data, channel: LANPairing.Channel?,
                completion: @escaping @MainActor (Result<LANMessage, Error>) -> Void) {
        submit({ [self] in
            guard let channel else { return try PropertyListDecoder().decode(LANMessage.self, from: bytes) }
            let opened = try channel.open(bytes), prefix = Self.prefix(receiveSequence)
            guard opened.starts(with: prefix), receiveSequence < .max else {
                throw MuseError.message(L10n.text("lan.identityError"))
            }
            let message = try PropertyListDecoder().decode(LANMessage.self, from: opened.dropFirst(prefix.count))
            receiveSequence += 1
            return message
        }, completion: completion)
    }
}

// Audio reads are serialized on queue; the format is immutable once opened.
protocol LANPacketReader: AnyObject, Sendable {
    var id: UUID { get }
    var queue: DispatchQueue { get }
    func next() throws -> LANMessage
    func cancel()
}

extension LANPacketReader { func cancel() {} }

final class LANDSDReader: LANPacketReader, @unchecked Sendable {
    let id: UUID
    let queue = DispatchQueue(label: "Muse.LANDSDReader", qos: .userInitiated)
    let source: DSDSource
    private var frame: UInt64 = 0
    let origin: UInt64
    private(set) var album: DSDAlbumSource
    init(_ url: URL, id: UUID = UUID(), start: Double = 0) throws {
        self.id = id
        source = try DSDSource(url: url)
        origin = try source.seekFrame(start)
        album = DSDAlbumSource(first: source, start: origin)
    }

    // Called only during negotiation, before publishing the reader to the packet queue.
    func prepare(_ successors: [Song]) async throws {
        album = try await DSDAlbumSource.prepare(first: source, start: origin, successors: successors)
    }
    func next() throws -> LANMessage {
        guard frame < album.frames else { return .end(id) }
        let start = frame
        var bytes = Data()
        while bytes.count < 8192*4 && frame < album.frames {
            let part = try album.rawFrames(frame: frame, limit: 8192-bytes.count/4)
            guard !part.isEmpty else { throw DoPError.io(L10n.text("dop.unexpectedEOF")) }
            bytes.append(part); frame += UInt64(part.count/4)
        }
        return .dsd(id, start, bytes)
    }
}

// Only decoded stereo floats enter the PCM wire format, never DoP carrier words.
final class LANDSDPCMReader: LANPacketReader, @unchecked Sendable {
    let id: UUID
    let queue = DispatchQueue(label: "Muse.LANDSDPCMReader", qos: .userInitiated)
    static let rate = 88200
    private let process = Process()
    private let output = Pipe()
    private var emittedSamples = false

    init(id: UUID, url: URL, decoder: URL, start: Double = 0, rate: Int = LANDSDPCMReader.rate) throws {
        self.id = id
        process.executableURL = decoder
        process.arguments = PCMHead.arguments(url, rate: rate, start: start)
        process.standardOutput = output
        try process.run()
    }

    func next() throws -> LANMessage {
        var buffer = Data()
        while buffer.count < 8192*8 {
            guard let part = try output.fileHandleForReading.read(upToCount: 8192*8-buffer.count), !part.isEmpty else {
                process.waitUntilExit()
                guard process.terminationStatus == 0, buffer.count.isMultiple(of: 8),
                      emittedSamples || !buffer.isEmpty else {
                    throw MuseError.message(L10n.text("decoder.incomplete"))
                }
                break
            }
            buffer.append(part)
        }
        let frames = buffer.count/8
        guard frames > 0 else { return .end(id) }
        emittedSamples = true
        var planes = Data(count: buffer.count)
        planes.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            buffer.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                for i in 0..<frames {
                    for c in 0..<2 {
                        out.storeBytes(of: input.loadUnaligned(fromByteOffset: 8*i+4*c, as: UInt32.self),
                                       toByteOffset: (frames*c+i)*4, as: UInt32.self)
                    }
                }
            }
        }
        return .samples(id, frames, planes)
    }
    func cancel() { if process.isRunning { process.terminate() } }
    deinit { cancel() }
}

final class LANReader: LANPacketReader, @unchecked Sendable {
    let file: AVAudioFile
    let id: UUID
    let queue = DispatchQueue(label: "Muse.LANReader", qos: .userInitiated)
    init(_ url: URL, id: UUID = UUID(), start: Double = 0) throws {
        self.id = id
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        if start > 0 { file.framePosition = Int64(min(Double(file.length), start * file.processingFormat.sampleRate)) }
    }

    func next() throws -> LANMessage {
        let remaining = file.length - file.framePosition
        guard remaining > 0 else { return .end(id) }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        try file.read(into: buffer, frameCount: UInt32(min(8192, remaining)))
        let n = Int(buffer.frameLength)
        if n == 0 { return .end(id) }
        guard let planes = buffer.floatChannelData else { throw MuseError.message(L10n.text("lan.format")) }
        var data = Data()
        for channel in 0..<Int(buffer.format.channelCount) {
            data.append(contentsOf: UnsafeRawBufferPointer(start: planes[channel], count: n * MemoryLayout<Float>.size))
        }
        return .samples(id, n, data)
    }
}

struct LANBufferWindow {
    static let pcmCreditLimit = 48
    static let dsdCreditLimit = 173 // One second at the highest supported DoP carrier (1,411,200 Hz).
    let capacity: Int
    let creditLimit: Int
    init(rate: Double, maxCredits: Int? = nil, bufferSeconds: Int = PCMHead.seconds) {
        // Cover up to one second of request/response latency, without raising
        // the total scheduled + in-flight frame budget or the startup threshold.
        creditLimit = min(max(1, maxCredits ?? 4), max(4, Int(ceil(rate / 8192))))
        capacity = Int(ceil(rate * Double(bufferSeconds))) + 4*8192
    }
    func canRequest(buffered: Int, outstanding: Int) -> Bool {
        outstanding < creditLimit && buffered + (outstanding+1)*8192 <= capacity
    }

    func grant(buffered: Int, outstanding: Int) -> Int {
        let available = min(creditLimit, (capacity-buffered)/8192) - outstanding
        return available >= max(1, creditLimit/2) ? available : 0
    }
}

enum LANRole: String, CaseIterable {
    case off, server, client, both
    var shares: Bool { self == .server || self == .both }
    var browses: Bool { self == .client || self == .both }
}

struct LANPCMRecovery {
    private(set) var waiting = false
    private(set) var underruns = 0
    private var initial = true
    var startupSeconds = 0.0
    var recoverySeconds = 0.5

    mutating func drained() {
        waiting = true
        underruns += 1
    }

    mutating func ready(frames: Int, rate: Double, atEnd: Bool) -> Bool {
        let threshold = waiting ? recoverySeconds : (initial ? startupSeconds : 0)
        guard frames > 0, atEnd || frames >= Int(ceil(rate * threshold)) else { return false }
        waiting = false; initial = false
        return true
    }
}

@MainActor
final class LANAudio: NSObject, ObservableObject {
    private static let pcmLog = Logger(subsystem: "app.muse.local-player", category: "LAN.PCM")
    private static let connectionLog = Logger(subsystem: "app.muse.local-player", category: "LAN.Connection")
    private let displayName: String
    private let preferences: UserDefaults
    private let deliveryDelay: (@Sendable (Int) -> Void)?
    private let capabilitiesVersion: Int?
    @Published private(set) var role: LANRole
    private var appliedLaunchPreference = false
    private var pairing: LANPairing?
    private var pairingID: String?
    private var localNonce: Data?
    private var channel: LANPairing.Channel?
    private var peerCapabilitiesVersion: Int?
    private var peerCapabilities: LANCapabilities?
    private var sentCapabilities: LANCapabilities?
    private var requestedStream: LANStreamRequest? {
        didSet { if requestedStream?.dsdSuccessors == nil { requestedDSDSongs = [] } }
    }
    private var requestedDSDSongs: [Song] = []
    private var adaptivePlayback: LANAdaptivePlayback?
    private var negotiatedChoices: [LANStreamProfile] = []
    private var networkMeter = LANNetworkMeter()
    private var networkTask: Task<Void, Never>?
    private var pendingProbe: (id: UUID, bytes: Int, start: Double)?
    private var lastProbe = -Double.infinity, lastIncomingProbe = -Double.infinity
    @Published private(set) var networkStatus = "" {
        didSet { model?.remoteNetworkStatus(networkStatus) }
    }
    @Published private(set) var trusted: [String: String]
    var canRememberInvitation: Bool { pairingID != nil }
    private var session: LANControlConnection?
    private var outgoing = LANMessageCodec(), incoming = LANMessageCodec()
    private var discovery: LANDiscovery?
    @Published private(set) var peers: [LANPeer] = []
    @Published private(set) var connected: LANPeer? {
        didSet { updateServerIdle() }
    }
    @Published private(set) var pending: LANPeer?
    @Published private(set) var connecting: LANPeer?
    @Published private(set) var enabled = false {
        didSet { updateServerIdle() }
    }
    private func updateServerIdle() {
        model?.setServerIdle(enabled && role.shares && connected == nil)
    }
    @Published private(set) var remoteTracks: [LANTrack] = []
    @Published private(set) var title = ""
    @Published private(set) var error: String?
    private var invitation: ((Bool) -> Void)?
    private var files: [UUID: Song] = [:]
    private var coverFiles: [UUID: URL] = [:]
    private var missingCovers: [UUID] = []
    private var requestedCover: UUID?
    private var lyricRequest: (token: UUID, peer: String, url: URL)?
    private var servingLyrics: Task<Void, Never>?
    private var decodingLyrics: Task<Void, Never>?
    @Published private var remoteLyrics: TimedLyrics?

    func lyrics(for url: URL?, peer: String?) -> TimedLyrics? {
        guard let lyricRequest, lyricRequest.peer == peer, lyricRequest.url == url else { return nil }
        return remoteLyrics
    }
    private var catalogTask: Task<Void, Never>?
    private var publishingTask: Task<Void, Never>?
    private var indexes: [String: RemoteLibrary.Index] = [:]
    @Published private(set) var catalogRevision = 0
    @Published private(set) var aliases: [String: String]
    var activeLibrary: String? { role.browses ? connected.map { pairingID ?? "temporary:\($0.displayName)" } : nil }
    func name(_ id: String) -> String { aliases[id] ?? trusted[id] ?? connected?.displayName ?? id }
    func rename(_ id: String, _ text: String) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        aliases[id] = value.isEmpty ? nil : value
        preferences.set(aliases, forKey: "lanLibraryNames")
    }
    func index(_ id: String) -> RemoteLibrary.Index? { indexes[id] }
    private var loadTasks: [String: Task<Void, Never>] = [:]
    func loadCached(_ id: String) {
        guard trusted[id] != nil, indexes[id] == nil, loadTasks[id] == nil else { return }
        loadTasks[id] = Task {
            let url = RemoteLibrary.directory(id).appendingPathComponent("catalog.json")
            do {
                let index = try await Task.detached(priority: .utility) {
                    try RemoteLibrary.Index(JSONDecoder().decode([LANTrack].self, from: Data(contentsOf: url)), peer: id)
                }.value
                if !Task.isCancelled, indexes[id] == nil { indexes[id] = index; catalogRevision += 1 }
            } catch let e as CocoaError where e.code == .fileReadNoSuchFile { /* First connection. */ }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            loadTasks[id] = nil
        }
    }
    private var reader: (any LANPacketReader)? {
        didSet {
            if reader != nil {
                releaseActivity?.cancel(); releaseActivity = nil
                if sendingActivity == nil {
                    sendingActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Serving LAN audio")
                }
            } else if oldValue != nil {
                // EOF can precede audible completion by the full lookahead. A stop
                // message can also be followed immediately by the next track request.
                let delay = (peerCapabilities?.maximumBufferSeconds ?? PCMHead.seconds) + 10
                releaseActivity = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    self?.endSendingActivity()
                }
            }
        }
    }
    private var releaseActivity: Task<Void, Never>?
    private var sendingActivity: NSObjectProtocol?
    private func endSendingActivity() {
        releaseActivity?.cancel(); releaseActivity = nil
        if let sendingActivity { ProcessInfo.processInfo.endActivity(sendingActivity); self.sendingActivity = nil }
    }
    private var remainingGrant = 0
    private var tcpAudio: LANAudioTCP?
    @Published private(set) var supportsDSD = false
    private var preparation: Task<Void, Never>?
    private var sacdAsset: SACDAsset?
    private var networkDSD: NetworkDSDSource?
    private var conversionSource: (id: UUID, url: URL, name: String, start: Double)?
    private var conversionTarget: (id: UUID, device: MuseDevice)?
    private var dop: ExclusiveIntegerSession?
    private var outstanding = 0
    private var lastPacket = Date()
    private var pump: Task<Void, Never>?
    private var pendingReads = 0
    private let playbackActivity: PlaybackActivity
    private var streamID: UUID? {
        // Managed playback is protected by MuseModel; legacy pushes have no model playback state.
        didSet {
            playbackActivity.setActive(streamID != nil && !managed)
            model?.updatePlaybackTimer()
        }
    }
    var receivingAudio: Bool { streamID != nil }
    private var requestID: UUID?
    private var requestedGain: ReplayGain?
    private var servingID: UUID?
    private var legacyRequest = false
    private var startOffset: Double = 0
    var managed: Bool { requestID != nil }
    var directDSDConversion: Bool { requestedStream != nil && peerCapabilities?.dacRates != nil }
    private var pausedPCMPosition: Double?
    var holdingPCM: Bool { pausedPCMPosition != nil }
    var position: Double {
        if let pausedPCMPosition { return pausedPCMPosition }
        if let dop { return startOffset + (dop.finished ? networkDSD?.duration ?? dop.position : dop.position) }
        guard let t = player?.lastRenderTime, let pt = player?.playerTime(forNodeTime: t), pt.sampleRate > 0 else { return startOffset }
        return startOffset + max(0, Double(pt.sampleTime) / pt.sampleRate)
    }
    private var pcmReplayGain: ReplayGain?
    private var pcmGainStage: PCMOutputGain?
    var pcmOutputVolume: Float? { pcmGainStage?.multiplier }
    private var pcmOutputUID: String?
    private func validateFixedOutput() throws {
        guard let model, let engine, let pcmOutputUID else { return }
        try model.validateFixedOutput(expected: pcmOutputUID, actual: HAL.uid(engine.outputNode.withAUAudioUnit { $0.deviceID }))
    }
    func checkFixedOutput() -> Bool {
        do {
            try validateFixedOutput()
            return true
        } catch {
            report(error)
            return false
        }
    }
    func refreshHeadphoneEQ() {
        pcmGainStage?.setEQ(model?.headphoneEQ(forOutput: pcmOutputUID))
    }
    func refreshVolume() {
        guard let model, let pcmGainStage else { return }
        let levels = model.pcmLevels(forOutput: pcmOutputUID, replayGain: pcmReplayGain)
        pcmGainStage.set(volume: levels.volume, gain: levels.gain)
    }
    func pausePCM(at position: Double) -> Bool {
        guard managed, player != nil || conversionTarget != nil || model?.current?.isDSD == false else { return false }
        pausedPCMPosition = position
        player?.pause()
        return true
    }

    func resumePCM() {
        pausedPCMPosition = nil
        if atEnd && queuedFrames == 0 { finishedTrack() }
        else {
            do { try startPCMIfReady() } catch { report(error) }
        }
    }
    private var engine: AVAudioEngine?
    private var managedPCMAccessPrepared = false
    var managedPCMOutput: AudioDeviceID? {
        managed ? engine?.outputNode.withAUAudioUnit { $0.deviceID } : nil
    }
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var pcmWindow: LANBufferWindow?
    private var flacDecoder: LANCompressedDecoder?
    private var decodingFLAC = 0
    private var flacEndPending = false
    private var audioPayloadBytes: Int64 = 0
    private(set) var queuedFrames = 0
    private var queuedPackets = 0
    private var recovery = LANPCMRecovery()
    private var lastPCMPacket: TimeInterval?
    private var maxPacketGap: TimeInterval = 0
    private var maxHandlingDelay: TimeInterval = 0
    private var underrunAt: TimeInterval?
    private var pcmRateTask: Task<Void, Never>?
    private var pcmTotalFrames: Int64 = 0
    private var controlCount = 0
    private var audioPacketCount = 0
    private var audioGeneration = UUID()
    private var pcmReadSeconds = 0.0
    private var atEnd = false
    private weak var model: MuseModel?

    init(displayName: String = Host.current().localizedName ?? "Muse", preferences: UserDefaults = .standard,
         pairing: LANPairing? = nil, negotiateCapabilities: Bool = true,
         deliveryDelay: (@Sendable (Int) -> Void)? = nil, playbackActivity: PlaybackActivity = PlaybackActivity()) {
        self.preferences = preferences; self.pairing = pairing
        self.playbackActivity = playbackActivity
        self.deliveryDelay = deliveryDelay
        capabilitiesVersion = negotiateCapabilities ? 1 : nil
        role = preferences.string(forKey: "lanRole").flatMap(LANRole.init(rawValue:))
            ?? (preferences.bool(forKey: "lanDiscoverOnLaunch") ? .both : .off)
        aliases = preferences.dictionary(forKey: "lanLibraryNames") as? [String: String] ?? [:]
        trusted = preferences.dictionary(forKey: "lanTrustedDevices") as? [String: String] ?? [:]
        var name = displayName
        while name.utf8.count > 63 { name.removeLast() }
        self.displayName = name.isEmpty ? "Muse" : name
        super.init()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(restartAfterWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
    }

    func startOnLaunch(_ model: MuseModel) {
        guard !appliedLaunchPreference else { return }
        appliedLaunchPreference = true
        model.attachRemoteTransport(self)
        start(model)
    }

    func setRole(_ value: LANRole, model: MuseModel) {
        if enabled && role == value { return }
        disable()
        role = value; preferences.set(value.rawValue, forKey: "lanRole")
        error = nil
        start(model)
    }

    private func start(_ model: MuseModel) {
        guard role != .off, !enabled else { return }
        do {
            if pairing == nil { pairing = try LANPairing.load(service: "app.muse.local-player.lan-identity") }
        } catch { self.error = error.localizedDescription; return }
        guard let pairing else { return }
        self.model = model
        let discovery = LANDiscovery(hello: LANHello(version: 2, id: pairing.id, name: displayName, role: role.rawValue, capabilitiesVersion: capabilitiesVersion),
            includePeerToPeer: preferences.bool(forKey: "lanPeerToPeer"),
            peers: { [weak self] discovery, peers in
                guard let self, self.discovery === discovery else { return }
                self.peers = peers; self.autoConnect()
            }, invitation: { [weak self] discovery, connection in
                guard let self, self.discovery === discovery else { connection.cancel(); return }
                self.acceptConnection(connection)
            }, failure: { [weak self] discovery, error in
                guard let self, self.discovery === discovery else { return }
                self.disable(); self.error = error.localizedDescription
            })
        self.discovery = discovery; enabled = true; error = nil
        do { try discovery.start() }
        catch {
            disable(); self.error = error.localizedDescription
        }
    }
    func disable() {
        accept(false)
        discovery?.stop(); discovery = nil
        session?.stop(); session = nil
        clearPeer(); peers = []; enabled = false
    }

    @objc func restartAfterWake() {
        guard enabled, let model else { return }
        Self.connectionLog.notice("Rebuilding LAN session and discovery after system wake")
        disable()
        start(model)
    }

    private func replaceDisconnectedSession() {
        session?.stop(); session = nil
        clearPeer()
    }
    func invite(_ peer: LANPeer) {
        guard enabled, role.browses, session == nil, let pairing, peer.id != pairing.id else { return }
        connecting = peer; error = nil
        supportsDSD = true; pairingID = peer.id
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = preferences.bool(forKey: "lanPeerToPeer")
        let transport = makeConnection(NWConnection(to: peer.endpoint, using: parameters))
        session = transport
        var receivedHello = false
        transport.start(ready: { [weak self, weak transport] in
            guard let self, let transport, self.session === transport else { return }
            try self.sendHello(transport)
        }, receive: { [weak self, weak transport] data, next in
            guard let self, let transport, self.session === transport else { return }
            if !receivedHello {
                let hello = try PropertyListDecoder().decode(LANHello.self, from: data)
                let remote = try hello.peer(at: transport.endpoint)
                guard remote.id == peer.id, remote.role.shares else { throw MuseError.message(L10n.text("lan.identityError")) }
                receivedHello = true
                self.peerCapabilitiesVersion = self.capabilitiesVersion == 1 ? hello.capabilitiesVersion : nil
                try self.startHandshake(transport)
                next()
            } else { try self.receiveControl(data, peer: peer, session: transport, next: next) }
        })
    }
    func accept(_ yes: Bool) {
        guard let invitation else { return }
        self.invitation = nil
        if yes { connecting = pending }
        else { pairingID = nil }
        pending = nil
        invitation(yes)
    }
    private func clearPeer() {
        servingLyrics?.cancel(); decodingLyrics?.cancel(); lyricRequest = nil; remoteLyrics = nil
        outgoing.cancel(); incoming.cancel()
        outgoing = LANMessageCodec(); incoming = LANMessageCodec()
        if managed { audioFailed(L10n.text("lan.disconnected")) }
        catalogTask?.cancel(); publishingTask?.cancel(); missingCovers = []; requestedCover = nil; coverFiles = [:]
        pairingID = nil; localNonce = nil; channel = nil
        peerCapabilitiesVersion = nil; peerCapabilities = nil; sentCapabilities = nil; adaptivePlayback = nil
        requestedStream = nil; networkStatus = ""
        pending = nil; invitation = nil
        connected = nil; connecting = nil; supportsDSD = false; remoteTracks = []; files = [:]; resetAudio()
        endSendingActivity()
    }

    func forget(_ id: String) {
        trusted.removeValue(forKey: id); preferences.set(trusted, forKey: "lanTrustedDevices")
        if pairingID == id, let model { disable(); start(model) }
        loadTasks[id]?.cancel(); indexes[id] = nil; rename(id, ""); catalogRevision += 1
        let dir = RemoteLibrary.directory(id)
        if FileManager.default.fileExists(atPath: dir.path) {
            do { try FileManager.default.removeItem(at: dir) } catch { self.error = error.localizedDescription }
        }
    }

    private func autoConnect() {
        guard let id = pairing?.id, enabled, connected == nil, connecting == nil, pending == nil else { return }
        // Only one side initiates, including when both see Bonjour updates simultaneously.
        if let peer = peers.first(where: { peer in
            trusted[peer.id] != nil && (role == .client || peer.role == .server || id < peer.id)
        }) { invite(peer) }
    }

    private func authorize(_ peer: LANPeer) {
        if let id = pairingID {
            trusted[id] = peer.displayName; preferences.set(trusted, forKey: "lanTrustedDevices")
        }
        session?.authorize()
        connecting = nil; connected = peer; error = nil
        updateCapabilities()
        shareLibrary()
    }

    private func handshake(_ data: Data, peer: LANPeer, session: LANControlConnection) throws {
        guard let pairing, let pairingID, let localNonce, connecting == peer else {
            throw MuseError.message(L10n.text("lan.identityError"))
        }
        if channel == nil, data.count == 33, data.first == 1 {
            let keys = try pairing.channel(peerID: pairingID, localNonce: localNonce, remoteNonce: Data(data.dropFirst()))
            channel = keys
            try session.send(Data([2]) + keys.seal(Data("Muse paired".utf8)))
        } else if let channel, data.first == 2, data.count < 128,
                  try channel.open(Data(data.dropFirst())) == Data("Muse paired".utf8) {
            authorize(peer)
        } else { throw MuseError.message(L10n.text("lan.identityError")) }
    }
    private func resetAudio() {
        audioGeneration = UUID()
        networkTask?.cancel(); networkTask = nil; networkMeter = LANNetworkMeter()
        pendingProbe = nil; lastProbe = ProcessInfo.processInfo.systemUptime
        tcpAudio?.stop(); tcpAudio = nil
        pcmRateTask?.cancel(); pcmRateTask = nil
        flacDecoder = nil; decodingFLAC = 0; flacEndPending = false; audioPayloadBytes = 0
        pcmTotalFrames = 0; pcmReadSeconds = 0; controlCount = 0; audioPacketCount = 0
        servingID = nil
        reader?.cancel()
        conversionSource = nil; conversionTarget = nil
        preparation?.cancel(); preparation = nil
        pump?.cancel(); pump = nil; dop?.stop(); dop = nil; networkDSD = nil; outstanding = 0
        streamID = nil; reader = nil; pendingReads = 0; remainingGrant = 0; player?.stop(); engine?.stop()
        if managedPCMAccessPrepared { model?.releaseNetworkPCM() }
        managedPCMAccessPrepared = false
        sacdAsset = nil
        player = nil; engine = nil; format = nil; queuedFrames = 0; queuedPackets = 0; atEnd = false; title = ""
        pcmReplayGain = nil; pcmGainStage = nil; pcmOutputUID = nil
        pcmWindow = nil; pausedPCMPosition = nil; recovery = LANPCMRecovery(); lastPCMPacket = nil; maxPacketGap = 0
        maxHandlingDelay = 0; underrunAt = nil
    }
    func stopAudio() { requestID = nil; requestedStream = nil; legacyRequest = false; resetAudio(); send(.stop) }
    private func finishedTrack() {
        if managed {
            do { try model?.validateNetworkPCM(outputDevice: managedPCMOutput) }
            catch { report(error); return }
            if networkDSD != nil { model?.syncDoPPosition(position) }
            model?.trackFinished()
        } else { stopAudio() }
    }
    func supported(_ song: Song) -> Bool {
        if song.isDSD {
            return supportsDSD && song.channels == 2 && (song.sacd?.area == "stereo" || ["dsf","dff"].contains(song.url.pathExtension.lowercased()))
        }
        return ["flac", "mp3", "wav", "aiff", "aif", "m4a"].contains(song.url.pathExtension.lowercased()) && song.sacd == nil
    }
    private func shareLibrary() {
        guard role.shares, let model, model.busy == nil else { return }
        publishingTask?.cancel()
        let songs = model.tracks.filter(supported)
        publishingTask = Task {
            let (catalog, tracksByID, artwork) = await Task.detached(priority: .utility) {
                Self.makeCatalog(songs)
            }.value
            guard !Task.isCancelled else { return }
            files = tracksByID; coverFiles = artwork; send(.library(catalog))
        }
    }

    nonisolated static func makeCatalog(_ songs: [Song]) -> ([LANTrack], [UUID: Song], [UUID: URL]) {
        var files: [UUID: Song] = [:], coverFiles: [UUID: URL] = [:]
        var covers: [URL: UUID] = [:]
        let tracks = songs.map { song -> LANTrack in
            let id = RemoteLibrary.id(song.id); files[id] = song
            let art = song.cover.map { url -> UUID in
                if let key = covers[url] { return key }
                let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                let key = RemoteLibrary.id("display-png-v2|\(url.absoluteString)|\(date?.timeIntervalSince1970 ?? 0)")
                covers[url] = key; coverFiles[key] = url; return key
            }
            return LANTrack(id: id, title: song.museTitle, artist: song.artist,
                            metadata: RemoteMetadata(albumID: RemoteLibrary.id(song.albumID), album: song.album, albumArtist: song.albumArtist,
                                                     fileType: song.url.pathExtension.lowercased(), disc: song.albumDisc, number: song.number,
                                                     channels: song.channels, bits: song.bitDepth, rate: song.rate, duration: song.duration,
                                                     coverID: art, area: song.area, directoryName: song.albumDirectory.lastPathComponent,
                                                     transportControls: true, replayGain: song.replayGain, taggedMQA: song.taggedMQA,
                                                     mqaOriginalRate: song.mqaOriginalRate, oggCodec: song.oggCodec))
        }
        return (tracks, files, coverFiles)
    }
    func refreshLibrary() { if connected != nil { shareLibrary() } }
    func pull(_ track: LANTrack) { stopAudio(); send(.requestTrack(track.id)) }
    func play(_ songs: [Song], starting song: Song, from peer: String) {
        guard activeLibrary == peer else {
            error = L10n.text("lan.offline"); return
        }
        model?.playRemote(songs, from: song, lan: self)
    }
    func request(_ song: Song, peer: String?, at seconds: Double) async throws {
        guard activeLibrary != nil, activeLibrary == peer else { throw MuseError.message(L10n.text("lan.offline")) }
        guard let id = UUID(uuidString: song.url.deletingPathExtension().lastPathComponent),
              let track = remoteTracks.first(where: { $0.id == id }) else { throw MuseError.message(L10n.text("lan.missing")) }
        legacyRequest = track.metadata?.transportControls != true
        guard !legacyRequest || seconds == 0 else { throw MuseError.message(L10n.text("lan.upgradeControls")) }
        let token = UUID()
        requestedGain = track.metadata?.replayGain
        requestID = token; startOffset = seconds; error = nil
        if peerCapabilitiesVersion == 1, !legacyRequest {
            let connection = session
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while peerCapabilities == nil {
                try Task.checkCancellation()
                guard session === connection, connected != nil else { throw MuseError.message(L10n.text("lan.disconnected")) }
                guard ContinuousClock.now < deadline else { throw MuseError.message(L10n.text("lan.timeout")) }
                try await Task.sleep(for: .milliseconds(10))
            }
            try Task.checkCancellation()
            guard requestID == token, let peerCapabilities else { throw CancellationError() }
            var local = capabilities()
            guard song.rate.isFinite, (1...22579200).contains(song.rate) else { throw MuseError.message(L10n.text("lan.format")) }
            if let model, model.matchUSBRate, let device = model.effectiveDevice {
                local.dacRates = PCMRateMatch.networkRates(for: device, source: song.isDSD ? LANDSDPCMReader.rate : Int(song.rate))
            }
            let choices = try local.profiles(rate: Int(song.rate), channels: song.channels, dsd: song.isDSD,
                flac: song.url.pathExtension.lowercased() == "flac" && !preferences.bool(forKey: "lanForcePCMForFLAC"),
                peer: peerCapabilities)
            if adaptivePlayback?.songID != song.id || negotiatedChoices != choices {
                adaptivePlayback = LANAdaptivePlayback(songID: song.id, choices: choices)
                negotiatedChoices = choices
            }
            guard let selected = adaptivePlayback else { throw MuseError.message(L10n.text("lan.noCompatibleFormat")) }
            adaptivePlayback?.restart()
            var settings = LANStreamRequest(profile: selected.profile, capabilities: local,
                bufferSeconds: min(selected.bufferSeconds, local.maximumBufferSeconds),
                directTCP: !preferences.bool(forKey: song.isDSD ? "lanDSDUseMultipeer" : "lanFLACUseMultipeer"),
                windowed: !preferences.bool(forKey: "lanLegacyFLACCredits"),
                pcmTCP: local.pcmTCP == true && peerCapabilities.pcmTCP == true)
            if selected.profile.encoding == .dsd, local.continuousDSD == true, peerCapabilities.continuousDSD == true {
                var ids: [UUID] = [], songs = [song]
                for next in (model?.dopSuccessors(after: song) ?? []).prefix(LANDSDPart.maximumSuccessors) {
                    guard next.url.scheme == "muse-peer",
                          let id = UUID(uuidString: next.url.deletingPathExtension().lastPathComponent) else { break }
                    ids.append(id); songs.append(next)
                }
                if !ids.isEmpty { settings.dsdSuccessors = ids; requestedDSDSongs = songs }
            }
            requestedStream = settings
            model?.remotePreparing(dop: settings.profile.encoding == .dsd)
            networkStatus = L10n.text(local.adaptive ? "lan.adaptive.active" : "lan.adaptive.original", "\(settings.bufferSeconds)")
            send(.requestStream(token, track: id, seconds: seconds, settings: settings))
            requestTrackLyrics(song, peer: peer, refresh: seconds == 0)
            return
        }
        requestedStream = nil; adaptivePlayback = nil
        model?.remotePreparing(dop: song.isDSD)
        networkStatus = L10n.text("lan.adaptive.legacy")
        send(legacyRequest ? .requestTrack(id) : .requestPlayback(token, track: id, seconds: seconds,
                                                                  allowPCM: song.isDSD && model?.allowNetworkDSDConversion == true,
                                                                  nativeFLAC: song.url.pathExtension.lowercased() == "flac" && !preferences.bool(forKey: "lanForcePCMForFLAC"),
                                                                  windowedFLAC: channel != nil && !preferences.bool(forKey: "lanLegacyFLACCredits"),
                                                                  directTCPFLAC: channel != nil && !preferences.bool(forKey: "lanFLACUseMultipeer"),
                                                                  directTCPDSD: song.isDSD && channel != nil && !preferences.bool(forKey: "lanDSDUseMultipeer")))
    }
    func requestTrackLyrics(_ song: Song, peer: String?, refresh: Bool) {
        guard peerCapabilities?.lrc == true, let peer, peer == activeLibrary, song.sacd == nil,
              refresh || lyricRequest?.peer != peer || lyricRequest?.url != song.url,
              let id = UUID(uuidString: song.url.deletingPathExtension().lastPathComponent) else { return }
        decodingLyrics?.cancel()
        let token = UUID()
        lyricRequest = (token, peer, song.url); remoteLyrics = nil
        send(.requestLyrics(token, track: id))
    }

    func push(_ song: Song, token: UUID? = nil, start: Double = 0, allowPCM: Bool = false, nativeFLAC: Bool = false, windowedFLAC: Bool = false, tcpFLAC: Bool = false, tcpDSD: Bool = false) {
        guard connected != nil, role.shares else { return }
        if token == nil, peerCapabilitiesVersion == 1 {
            let (tracks, files, _) = Self.makeCatalog([song])
            self.files.merge(files) { _, new in new }
            if let track = tracks.first { send(.offerTrack(track)) }
            return
        }
        if managed { audioFailed(L10n.text("status.paused")) }
        if token == nil { stopAudio() } else { resetAudio() }
        servingID = token
        error = nil
        if song.isDSD {
            guard supported(song) else { report(MuseError.message(L10n.text("lan.format"))); return }
            preparation = Task {
                do {
                    let url: URL
                    if let track = song.sacd {
                        let asset = try await SACD.materialize(track, from: song.url)
                        try Task.checkCancellation()
                        sacdAsset = asset; url = asset.url
                    }
                    else { url = song.url }
                    try Task.checkCancellation()
                    let id = token ?? UUID()
                    conversionSource = (id, url, song.museTitle, start)
                    let source: LANDSDReader
                    do { source = try LANDSDReader(url, id: id, start: start) }
                    catch {
                        guard allowPCM, token != nil else { throw error }
                        send(.offerPCM(id, reason: error.localizedDescription)); return
                    }
                    guard source.origin < source.source.frames else { throw MuseError.message(L10n.text("player.seekFailed")) }
                    reader = source; title = "\(song.museTitle) · DSD → DoP"
                    let frames = source.source.frames-source.origin
                    if token != nil {
                        offerTransport(for: source, payload: .dsd, tcp: tcpDSD) { endpoint in
                            .playbackDSD(id, song.museTitle, source.source.sampleRate, frames, maxCredits: LANBufferWindow.dsdCreditLimit, endpoint: endpoint)
                        }
                    } else {
                        send(.beginDSD(id, song.museTitle, source.source.sampleRate, frames, canConvert: true, maxCredits: LANBufferWindow.dsdCreditLimit))
                    }
                } catch { if !Task.isCancelled { report(error) } }
            }
            return
        }
        if nativeFLAC, let token, song.url.pathExtension.lowercased() == "flac" {
            do {
                let source = try LANFLACReader(song.url, id: token, start: start, windowed: windowedFLAC && channel != nil)
                reader = source; title = song.museTitle
                startPCMRateLog(token, rate: source.format.rate, sending: true)
                offerTransport(for: source, payload: .flac, tcp: tcpFLAC && source.format.windowed == true) { endpoint in
                    var format = source.format; format.endpoint = endpoint
                    return .beginFLAC(token, song.museTitle, format)
                }
                return
            } catch {
                Self.pcmLog.notice("FLAC packet reader unavailable; using PCM: \(error.localizedDescription)")
            }
        }
        do {
            let source = try LANReader(song.url, id: token ?? UUID(), start: start)
            let f = source.file.processingFormat
            guard (1...2).contains(f.channelCount), (8000...384000).contains(f.sampleRate) else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            reader = source; title = song.museTitle
            startPCMRateLog(source.id, rate: f.sampleRate, sending: true)
            send(token != nil ? .playbackPCM(source.id, song.museTitle, f.sampleRate, Int(f.channelCount), maxCredits: 1)
                 : .begin(source.id, song.museTitle, f.sampleRate, Int(f.channelCount), maxCredits: 1))
        } catch { report(error) }
    }
    private func offerTransport(for source: LANPacketReader, payload: LANAudioTCP.Payload, tcp: Bool,
                                offer: @escaping (LANAudioTCPEndpoint?) -> LANMessage) {
        guard tcp, let channel else { send(offer(nil)); return }
        let transport = LANAudioTCP(id: source.id, payload: payload, channel: channel) { [weak self] in self?.report($0) }
        tcpAudio = transport
        do {
            try transport.listen { [weak self] endpoint in
                guard let self, self.reader === source else { return }
                self.send(offer(endpoint))
            }
        } catch {
            transport.stop(); tcpAudio = nil
            Self.pcmLog.notice("TCP listener unavailable; using paired messages: \(error.localizedDescription)")
            send(offer(nil))
        }
    }

    private func send(_ message: LANMessage) {
        guard let connected, let session else { return }
        let generation = audioGeneration
        outgoing.encode(message, channel: channel) { [weak self] result in
            guard let self, self.session === session, self.connected == connected else { return }
            do {
                try session.send(try result.get())
                guard self.audioGeneration == generation else { return }
                if case .samples(_, let frames, let payload) = message {
                    self.pcmTotalFrames += Int64(frames); self.audioPayloadBytes += Int64(payload.count)
                }
                switch message {
                case .flac(_, let batch), .aac(_, let batch):
                    self.pcmTotalFrames += Int64(batch.frames); self.audioPayloadBytes += Int64(batch.bytes.count); self.audioPacketCount += 1
                default: break
                }
            } catch { self.connectionFailed(session, error: error) }
        }
    }
    private func audioFailed(_ text: String) {
        let notify = managed
        requestID = nil; requestedStream = nil; resetAudio(); error = text
        if notify { model?.remoteFailure(text) }
    }
    private func report(_ e: Error) {
        let id = servingID ?? (legacyRequest ? nil : requestID)
        if servingID != nil { resetAudio() } else { audioFailed(e.localizedDescription) }
        send(id.map { .playbackFailure($0, e.localizedDescription) } ?? .failure(e.localizedDescription))
    }
    private func read(_ id: UUID) {
        guard let source = reader, source.id == id else { return }
        let limit = source is LANDSDReader ? LANBufferWindow.dsdCreditLimit : LANBufferWindow.pcmCreditLimit
        guard pendingReads < limit else { report(MuseError.message(L10n.text("lan.format"))); return }
        pendingReads += 1
        let deliveryDelay = deliveryDelay
        source.queue.async {
            let start = ProcessInfo.processInfo.systemUptime
            let result = Result { try source.next() }
            if case .success(let message) = result, let deliveryDelay {
                switch message {
                case .samples(_, _, let bytes), .dsd(_, _, let bytes): deliveryDelay(bytes.count)
                case .flac(_, let batch), .aac(_, let batch): deliveryDelay(batch.bytes.count)
                default: break
                }
            }
            let readSeconds = ProcessInfo.processInfo.systemUptime - start
            DispatchQueue.main.async {
                guard self.reader === source else { return }
                switch result {
                case .success(let packet):
                    if case .samples = packet { self.pcmReadSeconds += readSeconds }
                    if case .flac = packet { self.pcmReadSeconds += readSeconds }
                    if case .aac = packet { self.pcmReadSeconds += readSeconds }
                    let advance = {
                        guard self.reader === source else { return }
                        self.pendingReads -= 1
                        if case .end = packet { self.reader = nil }
                        else if self.remainingGrant > 0 {
                            self.remainingGrant -= 1
                            self.read(id)
                        }
                    }
                    if let tcp = self.tcpAudio {
                        do {
                            try tcp.send(packet) {
                                guard self.reader === source else { return }
                                if case .samples(_, let frames, let bytes) = packet {
                                    self.pcmTotalFrames += Int64(frames)
                                    self.audioPayloadBytes += Int64(bytes.count)
                                }
                                switch packet {
                                case .flac(_, let batch), .aac(_, let batch):
                                    self.pcmTotalFrames += Int64(batch.frames)
                                    self.audioPayloadBytes += Int64(batch.bytes.count)
                                    self.audioPacketCount += 1
                                default: break
                                }
                                advance()
                            }
                        } catch { self.report(error) }
                    } else {
                        self.send(packet); advance()
                    }
                case .failure(let error): self.report(error)
                }
            }
        }
    }
    private func receive(_ message: LANMessage, arrivedAt: TimeInterval? = nil, decoder: LANCompressedDecoder? = nil,
                         pcmEndpoint: LANAudioTCPEndpoint? = nil,
                         dsdEndpoint: LANAudioTCPEndpoint? = nil, dsdParts: [LANDSDPart]? = nil) throws {
        switch message {
        case let .bandwidthProbe(id, bytes):
            let now = ProcessInfo.processInfo.systemUptime
            guard peerCapabilitiesVersion == 1, (8192...131072).contains(bytes), now - lastIncomingProbe >= 5 else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            lastIncomingProbe = now
            let connection = session, delay = deliveryDelay
            Task {
                await Task.detached(priority: .utility) { delay?(bytes) }.value
                if session === connection { send(.bandwidthResult(id, Data(count: bytes))) }
            }
        case let .bandwidthResult(id, bytes):
            guard let probe = pendingProbe, probe.id == id else { return }
            guard bytes.count == probe.bytes else { throw MuseError.message(L10n.text("lan.format")) }
            networkMeter.probe(bytes: bytes.count, elapsed: ProcessInfo.processInfo.systemUptime - probe.start)
            pendingProbe = nil
        case .offerTrack(let track):
            guard peerCapabilitiesVersion == 1, role.browses, let peer = activeLibrary,
                  track.metadata?.transportControls == true else { throw MuseError.message(L10n.text("lan.format")) }
            let index = RemoteLibrary.Index([track], peer: peer)
            guard let song = index.albums.first?.songs.first else { throw MuseError.message(L10n.text("lan.format")) }
            if let index = remoteTracks.firstIndex(where: { $0.id == track.id }) { remoteTracks[index] = track }
            else { remoteTracks.append(track) }
            model?.playRemote([song], from: song, lan: self)
        case let .streamFallback(id, profile):
            guard requestID == id, let requested = requestedStream, let peerCapabilities else { return }
            let original = requested.profile
            let fallbackRate = peerCapabilities.dacRates == nil ? LANDSDPCMReader.rate :
                negotiatedChoices.first { $0.encoding == .pcm }?.rate
            guard profile.encoding == .pcm, profile.channels == original.channels,
                  (original.encoding == .flac && profile.rate == original.rate)
                    || (original.encoding == .dsd && profile.rate == fallbackRate && model?.allowNetworkDSDConversion == true),
                  capabilities().accepts(profile, from: peerCapabilities) else { throw MuseError.message(L10n.text("lan.format")) }
            adaptivePlayback?.fallback(profile); requestedStream?.profile = profile
            requestedStream?.dsdSuccessors = nil
        case .capabilities(let capabilities):
            guard peerCapabilitiesVersion == 1 else { throw MuseError.message(L10n.text("lan.format")) }
            try capabilities.validate()
            peerCapabilities = capabilities
            if let settings = requestedStream, !self.capabilities().accepts(settings.profile, from: capabilities) {
                model?.restartRemotePlayback(self, at: position)
            }
        case let .requestStream(id, track, seconds, settings):
            guard peerCapabilitiesVersion == 1, seconds.isFinite, seconds >= 0,
                  let song = files[track], model?.tracks.contains(where: { $0.id == song.id }) == true else {
                send(.playbackFailure(id, L10n.text("lan.missing"))); return
            }
            do { try pushNegotiated(song, track: track, id: id, start: seconds, settings: settings) }
            catch { send(.playbackFailure(id, error.localizedDescription)) }
        case let .beginAAC(id, name, format):
            guard requestID == id else { return }
            guard requestedStream?.profile.encoding == .aac, format.encoding == .aac,
                  (format.endpoint == nil || requestedStream?.pcmTCP == true),
                  format.windowed != true else { throw MuseError.message(L10n.text("lan.format")) }
            let decoder = try LANCompressedDecoder(format)
            try receive(.begin(id, name, format.rate, Int(format.channels), maxCredits: LANBufferWindow.pcmCreditLimit), decoder: decoder)
        case .library(let tracks):
            guard let peer = activeLibrary else { return }
            remoteTracks = tracks
            catalogTask?.cancel()
            catalogTask = Task {
                let dir = RemoteLibrary.directory(peer)
                do {
                    let persist = trusted[peer] != nil
                    let (index, missing, encoded) = try await Task.detached(priority: .utility) {
                        let missing = Set(tracks.compactMap { $0.metadata?.coverID }).filter {
                            !FileManager.default.fileExists(atPath: RemoteLibrary.art($0, in: dir).path)
                        }
                        return (RemoteLibrary.Index(tracks, peer: peer), Array(missing), persist ? try JSONEncoder().encode(tracks) : nil)
                    }.value
                    guard !Task.isCancelled, activeLibrary == peer else { return }
                    indexes[peer] = index; catalogRevision += 1
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    if let encoded {
                        try encoded.write(to: dir.appendingPathComponent("catalog.json"), options: .atomic)
                    }
                    missingCovers = missing; requestNextCover()
                } catch { self.error = error.localizedDescription }
            }
        case let .requestLyrics(token, track):
            guard channel != nil, peerCapabilities?.lrc == true else { return }
            servingLyrics?.cancel()
            guard role.shares, let song = files[track], song.sacd == nil,
                  model?.tracks.contains(where: { $0.id == song.id }) == true else {
                send(.lyricsUnavailable(token)); return
            }
            servingLyrics = Task {
                do {
                    let bytes = try await MuseLibraryWork.run { try TimedLyrics.sidecarData(for: song.url, sharing: true) }
                    try Task.checkCancellation()
                    guard files[track]?.id == song.id, model?.tracks.contains(where: { $0.id == song.id }) == true else {
                        send(.lyricsUnavailable(token)); return
                    }
                    send(.lyrics(token, bytes))
                } catch {
                    guard !Task.isCancelled else { return }
                    NSLog("Muse: could not serve lyrics: %@", error.localizedDescription)
                    send(.lyricsUnavailable(token))
                }
            }
        case let .lyrics(token, bytes):
            guard lyricRequest?.token == token, let bytes else { return }
            decodingLyrics?.cancel()
            decodingLyrics = Task {
                do {
                    let parsed = try await MuseLibraryWork.run { try TimedLyrics.decode(bytes) }
                    guard !Task.isCancelled, lyricRequest?.token == token else { return }
                    remoteLyrics = parsed
                } catch {
                    guard !Task.isCancelled, lyricRequest?.token == token else { return }
                    lyricRequest = nil
                    NSLog("Muse: could not decode remote lyrics: %@", error.localizedDescription)
                }
            }
        case .lyricsUnavailable(let token):
            if lyricRequest?.token == token {
                lyricRequest = nil
                NSLog("Muse: remote library could not read lyrics")
            }
        case .requestCover(let id):
            let url = coverFiles[id], current = session
            Task {
                do {
                    let bytes = try await Task.detached(priority: .utility) { try url.map(RemoteLibrary.thumbnail) ?? Data() }.value
                    if session === current { send(.cover(id, bytes)) }
                } catch { if session === current { self.error = error.localizedDescription; send(.cover(id, Data())) } }
            }
        case .cover(let id, let bytes):
            guard requestedCover == id, let peer = activeLibrary else { return }
            if !bytes.isEmpty {
                guard bytes.count <= 4*1024*1024 else { throw CocoaError(.fileReadTooLarge) }
                try bytes.write(to: RemoteLibrary.art(id, in: RemoteLibrary.directory(peer)), options: .atomic)
            }
            requestedCover = nil; requestNextCover()
            if requestedCover == nil || missingCovers.count.isMultiple(of: 32) { catalogRevision += 1 }
        case .requestTrack(let id):
            guard let song = files[id], model?.tracks.contains(where: { $0.id == song.id }) == true else {
                throw MuseError.message(L10n.text("lan.missing"))
            }
            push(song)
        case .requestPlayback(let token, let id, let seconds, let allowPCM, let nativeFLAC, let windowedFLAC, let tcpFLAC, let tcpDSD):
            guard seconds.isFinite, seconds >= 0, let song = files[id],
                  model?.tracks.contains(where: { $0.id == song.id }) == true else {
                send(.playbackFailure(token, L10n.text("lan.missing"))); return
            }
            push(song, token: token, start: seconds, allowPCM: allowPCM == true, nativeFLAC: nativeFLAC == true, windowedFLAC: windowedFLAC == true, tcpFLAC: tcpFLAC == true, tcpDSD: tcpDSD == true)
        case .beginFLAC(let id, let name, let format):
            guard requestID == id else { return }
            guard format.encoding == nil || format.encoding == .flac else { throw MuseError.message(L10n.text("lan.format")) }
            let decoder = try LANCompressedDecoder(format)
            let begin = LANMessage.begin(id, name, format.rate, Int(format.channels), maxCredits: LANBufferWindow.pcmCreditLimit)
            if format.endpoint != nil {
                guard channel != nil, format.windowed == true else { throw MuseError.message(L10n.text("lan.format")) }
            }
            try receive(begin, decoder: decoder)
            Self.pcmLog.notice("nativeFLAC stream=\(id.uuidString, privacy: .public) blockFrames=\(format.block) windowed=\(format.windowed == true) tcp=\(format.tcp)")
        case .offerPCM(let id, let reason):
            guard requestID == id else { return }
            guard model?.allowNetworkDSDConversion == true else { throw MuseError.message(reason) }
            guard let device = model?.effectiveDevice else { throw MuseError.message(L10n.text("output.unavailable")) }
            requestConversion(id, device: device)
        case let .playbackPCM(id, name, rate, channels, maxCredits, endpoint):
            if requestID == id {
                guard endpoint == nil || requestedStream?.pcmTCP == true else { throw MuseError.message(L10n.text("lan.format")) }
                try receive(.begin(id, name, rate, channels, maxCredits: maxCredits), pcmEndpoint: endpoint)
            }
        case let .playbackDSD(id, name, rate, frames, maxCredits, endpoint, parts):
            guard requestID == id else { return }
            if let parts {
                guard let successors = requestedStream?.dsdSuccessors,
                      let first = requestedDSDSongs.first,
                      let track = UUID(uuidString: first.url.deletingPathExtension().lastPathComponent) else {
                    throw MuseError.message(L10n.text("lan.format"))
                }
                try LANDSDPart.validate(parts, requested: [track] + successors, total: frames)
            }
            try receive(.beginDSD(id, name, rate, frames, canConvert: true, maxCredits: maxCredits),
                        dsdEndpoint: endpoint, dsdParts: parts)
        case .playbackFailure(let id, let text):
            if requestID == id { audioFailed(text) }
            else if servingID == id { resetAudio() }
        case let .begin(id, name, rate, channels, maxCredits):
            guard role.browses else { throw MuseError.message(L10n.text("lan.serverOnly")) }
            if let requestedStream {
                let encoding = decoder.map { $0.format.encoding ?? .flac } ?? .pcm
                guard requestID == id, requestedStream.profile.encoding == encoding,
                      rate == Double(requestedStream.profile.rate), channels == requestedStream.profile.channels,
                      model?.current?.isDSD != true || model?.allowNetworkDSDConversion == true else {
                    throw MuseError.message(L10n.text("lan.format"))
                }
            }
            let target = conversionTarget
            let heldPosition = managed ? pausedPCMPosition : nil
            resetAudio()
            conversionTarget = target
            pausedPCMPosition = heldPosition
            guard (8000...384000).contains(rate), (1...2).contains(channels),
                  let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: UInt32(channels)) else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            if !managed { model?.pauseAndReleaseOutput() }
            let generation = audioGeneration
            preparation = Task { [weak self] in
                await ExclusiveAudioControl.drain()
                guard let self, !Task.isCancelled, self.audioGeneration == generation else { return }
                do {
                    if let target {
                        guard model?.allowNetworkDSDConversion == true, target.id == id, model?.effectiveDevice?.uid == target.device.uid,
                              HAL.uid(target.device.id) == target.device.uid, HAL.alive(target.device.id),
                              rate == Double(LANDSDPCMReader.rate), channels == 2 else {
                            throw DoPError.unsafeRoute(L10n.text("dop.lostDevice"))
                        }
                    }
                    guard let model, let device = target?.device ?? model.effectiveDevice,
                          HAL.uid(device.id) == device.uid, HAL.alive(device.id) else {
                        throw MuseError.message(L10n.text("output.unavailable"))
                    }
                    let usb = HAL.usb(device.id)
                    let matchRate = managed && usb && model.matchUSBRate
                    var rateNote: String?
                    if managed {
                        managedPCMAccessPrepared = true
                        model.prepareNetworkPCM(deviceID: device.id, isUSB: usb) {
                            try PCMExclusiveLease(device: device, expectingHeadphoneJack: false)
                        }
                        if matchRate {
                            rateNote = try await PCMRateMatch.configure(device, rate: rate)
                            guard !Task.isCancelled, audioGeneration == generation else { return }
                            guard model.effectiveDevice?.id == device.id, model.effectiveDevice?.uid == device.uid,
                                  HAL.uid(device.id) == device.uid, HAL.alive(device.id) else {
                                throw MuseError.message(L10n.text("output.usbChanged"))
                            }
                        }
                    }
                    let e = AVAudioEngine(), p = AVAudioPlayerNode()
                    if target != nil || !model.selectedUID.isEmpty || model.fixedUSBVolume || matchRate || (managed && usb && model.preferExclusiveUSB) {
                        var deviceID = device.id
                        try e.outputNode.withAudioUnit { unit in
                            guard let unit else { throw MuseError.message(L10n.text("pcm.openFailed")) }
                            let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                              &deviceID, UInt32(MemoryLayout.size(ofValue: deviceID)))
                            guard status == noErr else { throw MuseError.message(L10n.text("pcm.deviceFailed", "\(status)")) }
                        }
                    }
                    // Unsolicited legacy pushes carry no trustworthy track identity.
                    pcmReplayGain = requestID == id ? requestedGain : nil
                    e.attach(p)
                    pcmGainStage = try PCMOutputGain(engine: e, node: p, format: f)
                    try e.start()
                    engine = e; player = p
                    pcmOutputUID = HAL.uid(e.outputNode.withAUAudioUnit { $0.deviceID })
                    try model.validateFixedOutput(expected: device.uid, actual: pcmOutputUID)
                    refreshVolume()
                    refreshHeadphoneEQ()
                    if managed { try model.validateNetworkPCM(outputDevice: managedPCMOutput) }
                    format = f; streamID = id; title = name; error = nil
                    conversionTarget = nil
                    flacDecoder = decoder
                    if managed {
                        let path = decoder?.format.encoding == .aac
                            ? "AAC-LC \((requestedStream?.profile.bitRate ?? 0) / 1000) kbps → PCM"
                            : (decoder?.format.tcp == true ? "TCP · FLAC → PCM" : (decoder == nil ? "PCM" : "FLAC → PCM"))
                        model.remoteReady("LAN · \(path) · \(rate/1000) kHz", dop: false, inputRate: rate,
                                          matching: matchRate, note: rateNote)
                    }
                    let endpoint = decoder?.format.endpoint ?? pcmEndpoint
                    // Control records cannot be withdrawn after sending. Keep at most one
                    // audio record in flight there; independent audio sockets retain the full window.
                    let window = LANBufferWindow(rate: rate, maxCredits: endpoint == nil ? 1 : maxCredits,
                                                 bufferSeconds: requestedStream?.bufferSeconds ?? 5)
                    pcmWindow = window
                    if requestedStream?.capabilities.adaptive == true { recovery.startupSeconds = 0.5 }
                    startNetworkAdaptation(id)
                    startPCMRateLog(id, rate: rate, sending: false)
                    Self.pcmLog.notice("start stream=\(id.uuidString, privacy: .public) rateHz=\(rate) channels=\(channels) credits=\(window.creditLimit) legacy=\(maxCredits == nil) capacityFrames=\(window.capacity)")
                    if let endpoint {
                        guard let channel else { throw MuseError.message(L10n.text("lan.identityError")) }
                        let payload: LANAudioTCP.Payload = decoder == nil ? .pcm : (decoder?.format.encoding == .aac ? .aac : .flac)
                        let tcp = LANAudioTCP(id: id, payload: payload, channel: channel) { [weak self] error in self?.report(error) }
                        tcpAudio = tcp
                        try tcp.connect(to: endpoint) { [weak self, weak tcp] in
                            guard let self, let tcp, self.tcpAudio === tcp else { return }
                            tcp.receive { [weak self] packet, next in try self?.receive(packet); next() }
                            self.requestAudio(id, window: window, buffered: self.queuedFrames)
                        }
                    } else { requestAudio(id, window: window, buffered: queuedFrames) }
                } catch {
                    guard !Task.isCancelled, audioGeneration == generation else { return }
                    report(error)
                }
            }
        case .convertDSD(let id):
            guard let original = conversionSource, original.id == id else { throw MuseError.message(L10n.text("lan.format")) }
            guard let decoder = PCMStream.decoder else { throw MuseError.message(L10n.text("decoder.missing")) }
            let token = servingID
            let asset = sacdAsset
            resetAudio(); servingID = token
            sacdAsset = asset
            reader = try LANDSDPCMReader(id: id, url: original.url, decoder: decoder, start: original.start)
            startPCMRateLog(id, rate: Double(LANDSDPCMReader.rate), sending: true)
            title = "\(original.name) · DSD → PCM (88.2 kHz)"
            send(token != nil ? .playbackPCM(id, title, Double(LANDSDPCMReader.rate), 2, maxCredits: 1)
                 : .begin(id, title, Double(LANDSDPCMReader.rate), 2, maxCredits: 1))
        case let .beginDSD(id, name, rate, frames, canConvert, maxCredits):
            guard role.browses else { throw MuseError.message(L10n.text("lan.serverOnly")) }
            if let requestedStream {
                guard requestID == id, requestedStream.profile == LANStreamProfile(encoding: .dsd, rate: rate, channels: 2),
                      capabilities().receive.contains(where: { $0.supports(requestedStream.profile) }) else {
                    throw MuseError.message(L10n.text("lan.format"))
                }
            }
            resetAudio()
            guard supportsDSD, let model, let device = model.effectiveDevice else {
                throw DoPError.unsafeRoute(L10n.text("dop.noCarrier"))
            }
            let source = try NetworkDSDSource(rate: rate, frames: frames, maxCredits: dsdEndpoint == nil ? 1 : maxCredits,
                bufferSeconds: requestedStream?.bufferSeconds ?? 5,
                startupSeconds: requestedStream?.capabilities.adaptive == true ? 0.5 : 0.016)
            if let parts = dsdParts {
                let successors = Array(requestedDSDSongs.prefix(parts.count).dropFirst())
                guard model.current == requestedDSDSongs.first,
                      model.acceptDoPContinuation(successors, frameCounts: parts.map(\.frames),
                                                     carrier: source.carrier, start: startOffset) else {
                    model.restartRemotePlayback(self, at: startOffset); return
                }
            }
            let session: ExclusiveIntegerSession
            do {
                guard HAL.usb(device.id) else { throw DoPError.unsafeRoute(L10n.text("dop.noCarrier")) }
                session = try ExclusiveIntegerSession(networkDSD: source, device: device, confirmedMultiplier: model.dopLimit(for: device))
            } catch {
                guard model.allowNetworkDSDConversion, canConvert == true else { throw error }
                requestConversion(id, device: device); return
            }
            if !managed { model.pauseAndReleaseOutput() }
            networkDSD = source; dop = session; streamID = id
            startNetworkAdaptation(id)
            let dsdLabel = Song.dsdLabel(rate: Double(rate))
            title = "\(name) · \(dsdLabel) → DoP · \(device.name)"; error = nil
            if let endpoint = dsdEndpoint {
                guard let channel else { throw MuseError.message(L10n.text("lan.identityError")) }
                let tcp = LANAudioTCP(id: id, payload: .dsd, channel: channel) { [weak self] in self?.report($0) }
                tcpAudio = tcp
                try tcp.connect(to: endpoint) { [weak self, weak tcp] in
                    guard let self, let tcp, self.tcpAudio === tcp else { return }
                    self.lastPacket = Date()
                    Self.pcmLog.notice("nativeDSD stream=\(id.uuidString, privacy: .public) rateHz=\(rate) frames=\(frames) tcp=true")
                    tcp.receive { [weak self] packet, next in try self?.receive(packet); next() }
                    self.requestAudio(id, window: source.window, buffered: source.buffered)
                }
            }
            if managed { model.remotePreparing(dop: true) }
            lastPacket = Date()
            pump = Task { [weak self] in
                var started = false
                while !Task.isCancelled {
                    guard let self, self.streamID == id else { return }
                    do {
                        guard model.effectiveDevice?.uid == device.uid, model.dopLimit(for: device) >= rate/44100 else {
                            throw DoPError.unsafeRoute(L10n.text("dop.lostDevice"))
                        }
                        // Snapshot the error first so a newly published failure cannot follow an older healthy flag.
                        if try Self.handleDSDFailure(failure: session.failure, networkUnderrun: session.networkUnderrun,
                                                    adapt: { self.adaptNetwork(urgent: true) }) { return }
                        if session.finished && self.atEnd { self.finishedTrack(); return }
                        if self.tcpAudio?.authenticated != false && !self.atEnd && Date().timeIntervalSince(self.lastPacket) > 10 {
                            throw DoPError.io(L10n.text("dop.stalled"))
                        }
                        if !started && source.readyForOutput {
                            do {
                                try await session.start()
                                guard !Task.isCancelled, self.streamID == id, self.dop === session else { session.stop(); return }
                                started = true
                                if self.managed { model.remoteReady("LAN · \(dsdEndpoint == nil ? "" : "TCP · ")\(dsdLabel) → DoP", dop: true) }
                            }
                            catch {
                                guard !Task.isCancelled, self.streamID == id, self.dop === session else { return }
                                guard model.allowNetworkDSDConversion, canConvert == true,
                                      model.effectiveDevice?.uid == device.uid, HAL.alive(device.id) else { throw error }
                                self.requestConversion(id, device: device); return
                            }
                        }
                        self.requestAudio(id, window: source.window, buffered: source.buffered)
                        try await Task.sleep(for: .milliseconds(10))
                    } catch { if !Task.isCancelled { self.report(error) }; return }
                }
            }
        case let .dsd(id, frame, bytes):
            guard streamID == id, let networkDSD else { return }
            guard outstanding > 0 else { throw MuseError.message(L10n.text("lan.format")) }
            outstanding -= 1
            try networkDSD.append(bytes, at: frame); lastPacket = Date()
            networkMeter.received(bytes: bytes.count, frames: bytes.count / 4, rate: networkDSD.carrier)
            requestAudio(id, window: networkDSD.window, buffered: networkDSD.buffered)
        case .flacWindow(let id, let count), .dsdWindow(let id, let count):
            guard reader?.id == id else { return }
            let limit: Int
            if case .dsdWindow = message, reader is LANDSDReader, tcpAudio?.payload == .dsd {
                limit = LANBufferWindow.dsdCreditLimit
            } else if case .flacWindow = message, (reader as? LANFLACReader)?.format.windowed == true {
                limit = LANBufferWindow.pcmCreditLimit
            } else { throw MuseError.message(L10n.text("lan.format")) }
            guard (1...limit).contains(count), pendingReads + remainingGrant + count <= limit else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            remainingGrant += count
            controlCount += 1
            if pendingReads == 0 { remainingGrant -= 1; read(id) }
        case .credit(let id):
            guard reader?.id == id else { return }
            guard tcpAudio == nil || tcpAudio?.payload == .pcm || tcpAudio?.payload == .aac,
                  (reader as? LANFLACReader)?.format.windowed != true else { throw MuseError.message(L10n.text("lan.format")) }
            controlCount += 1
            read(id)
        case .flac(let id, let batch), .aac(let id, let batch):
            guard id == streamID else { return }
            guard let decoder = flacDecoder, !flacEndPending, !atEnd, outstanding > decodingFLAC,
                  batch.bytes.count <= 524288, batch.sizes.count <= 8192 else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            let isAAC: Bool
            if case .aac = message { isAAC = true } else { isAAC = false }
            guard isAAC == (decoder.format.encoding == .aac) else { throw MuseError.message(L10n.text("lan.format")) }
            decodingFLAC += 1
            decoder.queue.async {
                let result = Result { try decoder.decode(batch) }
                DispatchQueue.main.async {
                    guard self.flacDecoder === decoder, let player = self.player, let window = self.pcmWindow else { return }
                    self.decodingFLAC -= 1
                    do {
                        self.networkMeter.received(bytes: batch.bytes.count, frames: batch.frames, rate: decoder.output.sampleRate)
                        try self.schedulePCM(result.get(), id: id, player: player, window: window, arrivedAt: arrivedAt)
                        self.audioPayloadBytes += Int64(batch.bytes.count)
                        self.audioPacketCount += 1
                        if self.flacEndPending && self.decodingFLAC == 0 { try self.receive(.end(id)) }
                    } catch { self.report(error) }
                }
            }
        case let .samples(id, n, bytes):
            guard id == streamID, let format, let player, let window = pcmWindow else { return }
            guard flacDecoder == nil, outstanding > 0, (1...8192).contains(n), bytes.count == n * 4 * Int(format.channelCount),
                  let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)),
                  let planes = b.floatChannelData else { throw MuseError.message(L10n.text("lan.format")) }
            b.frameLength = UInt32(n)
            for c in 0..<Int(format.channelCount) {
                _ = bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: planes[c], count: n * 4),
                                    from: c*n*4..<(c+1)*n*4)
            }
            networkMeter.received(bytes: bytes.count, frames: n, rate: format.sampleRate)
            try schedulePCM(b, id: id, player: player, window: window, arrivedAt: arrivedAt)
            audioPayloadBytes += Int64(bytes.count)
        case .end(let id):
            guard streamID == id else { return }
            if decodingFLAC > 0 { flacEndPending = true; return }
            if let networkDSD {
                guard networkDSD.complete else { throw DoPError.io(L10n.text("dop.unexpectedEOF")) }
                Self.pcmLog.notice("nativeDSD stream=\(id.uuidString, privacy: .public) frames=\(networkDSD.frames) tcp=\(self.tcpAudio != nil) eof=true")
                atEnd = true; return
            }
            atEnd = true
            if !holdingPCM {
                if queuedFrames == 0 { finishedTrack() } else { try startPCMIfReady() }
            }
        case .stop:
            if managed && !legacyRequest { audioFailed(L10n.text("status.paused")) } else { resetAudio() }
        case .failure(let text): audioFailed(text)
        }
    }

    static func handleDSDFailure(failure: String?, networkUnderrun: Bool, adapt: () -> Bool) throws -> Bool {
        // The ring fault is latched; a late network refill cannot restart the failed DoP session.
        if networkUnderrun, adapt() { return true }
        if let failure { throw MuseError.message(failure) }
        return false
    }

    private func restartNegotiatedPlayback() {
        guard let model else { return }
        let continuing = networkDSD != nil && requestedDSDSongs.count > 1
        model.restartRemotePlayback(self, at: position)
        // The model synchronized the album clock before restarting. Apply the
        // chosen fallback to that audible track, not just the first album track.
        if continuing, let current = model.current { adaptivePlayback?.songID = current.id }
    }

    private func requestConversion(_ id: UUID, device: MuseDevice) {
        if requestedStream != nil {
            guard model?.allowNetworkDSDConversion == true,
                  adaptivePlayback?.fallbackFromDSD() == true else {
                report(MuseError.message(L10n.text("lan.noCompatibleFormat"))); return
            }
            restartNegotiatedPlayback()
            return
        }
        resetAudio()
        conversionTarget = (id, device)
        send(.convertDSD(id))
    }

    private func schedulePCM(_ b: AVAudioPCMBuffer, id: UUID, player: AVAudioPlayerNode, window: LANBufferWindow,
                             arrivedAt: TimeInterval?) throws {
        let n = Int(b.frameLength), batchFrames = flacDecoder?.format.packetFrames ?? 8192
        guard queuedFrames+n <= window.capacity, queuedPackets < window.capacity/batchFrames+3 else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        outstanding -= 1
        queuedFrames += n; queuedPackets += 1
        let now = ProcessInfo.processInfo.systemUptime
        let arrival = arrivedAt ?? now
        if let lastPCMPacket { maxPacketGap = max(maxPacketGap, arrival - lastPCMPacket) }
        lastPCMPacket = arrival
        maxHandlingDelay = max(maxHandlingDelay, now - arrival)
        player.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.streamID == id else { return }
                self.queuedFrames -= n; self.queuedPackets -= 1
                if !self.atEnd {
                    if self.queuedFrames == 0 && !self.holdingPCM {
                        self.player?.pause()
                        self.recovery.drained()
                        let drainedAt = ProcessInfo.processInfo.systemUptime
                        self.underrunAt = drainedAt
                        let age = drainedAt - (self.lastPCMPacket ?? arrival)
                        Self.pcmLog.notice("underrun stream=\(id.uuidString, privacy: .public) count=\(self.recovery.underruns) queuedFrames=0 sincePacketMs=\(Int(age*1000)) maxGapMs=\(Int(self.maxPacketGap*1000)) maxHandlingMs=\(Int(self.maxHandlingDelay*1000)) outstanding=\(self.outstanding)")
                    }
                    self.requestAudio(id, window: window, buffered: self.queuedFrames)
                } else if self.queuedFrames == 0 && !self.holdingPCM { self.finishedTrack() }
            }
        }
        pcmTotalFrames += Int64(n)
        try startPCMIfReady()
        requestAudio(id, window: window, buffered: queuedFrames)
    }

    private func startPCMRateLog(_ id: UUID, rate: Double, sending: Bool) {
        let start = ProcessInfo.processInfo.systemUptime
        pcmRateTask = Task { [weak self] in
            var previous = start, frames: Int64 = 0, bytes: Int64 = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                let now = ProcessInfo.processInfo.systemUptime, interval = now - previous
                let total = self.pcmTotalFrames, delta = total - frames
                let fps = Int(Double(delta)/interval)
                let bytesPerSecond = Int(Double(self.audioPayloadBytes-bytes)/interval)
                bytes = self.audioPayloadBytes
                if self.flacDecoder != nil || self.reader is LANFLACReader || (self.reader as? LANTranscodedReader)?.compressedFormat != nil {
                    Self.pcmLog.notice("flow stream=\(id.uuidString, privacy: .public) sending=\(sending) controls=\(self.controlCount) packets=\(self.audioPacketCount)")
                }
                self.controlCount = 0; self.audioPacketCount = 0
                if sending {
                    Self.pcmLog.notice("tx stream=\(id.uuidString, privacy: .public) targetFps=\(Int(rate)) fps=\(fps) frames=\(delta) totalFrames=\(total) payloadBps=\(bytesPerSecond) intervalMs=\(Int(interval*1000)) readMs=\(Int(self.pcmReadSeconds*1000)) pendingReads=\(self.pendingReads) eof=\(self.reader == nil)")
                } else {
                    Self.pcmLog.notice("rx stream=\(id.uuidString, privacy: .public) targetFps=\(Int(rate)) fps=\(fps) frames=\(delta) totalFrames=\(total) payloadBps=\(bytesPerSecond) intervalMs=\(Int(interval*1000)) queuedMs=\(Int(Double(self.queuedFrames)*1000/rate)) outstanding=\(self.outstanding) held=\(self.holdingPCM) recovering=\(self.recovery.waiting) eof=\(self.atEnd)")
                }
                previous = now; frames = total; self.pcmReadSeconds = 0
            }
        }
    }

    private func startPCMIfReady() throws {
        guard !holdingPCM, let player, !player.isPlaying, let format else { return }
        let recovering = recovery.waiting
        guard recovery.ready(frames: queuedFrames, rate: format.sampleRate, atEnd: atEnd) else { return }
        try validateFixedOutput()
        if managed { try model?.validateNetworkPCM(outputDevice: managedPCMOutput) }
        try player.playAudio()
        if recovering, let underrunAt, let streamID {
            let elapsed = ProcessInfo.processInfo.systemUptime - underrunAt
            Self.pcmLog.notice("resumed stream=\(streamID.uuidString, privacy: .public) count=\(self.recovery.underruns) elapsedMs=\(Int(elapsed*1000)) queuedMs=\(Int(Double(self.queuedFrames)*1000/format.sampleRate)) maxGapMs=\(Int(self.maxPacketGap*1000)) maxHandlingMs=\(Int(self.maxHandlingDelay*1000)) outstanding=\(self.outstanding) eof=\(self.atEnd)")
            self.underrunAt = nil; maxPacketGap = 0; maxHandlingDelay = 0
        }
    }

    private func requestNextCover() {
        guard requestedCover == nil, let id = missingCovers.popLast() else { return }
        requestedCover = id; send(.requestCover(id))
    }

    private func requestAudio(_ id: UUID, window: LANBufferWindow, buffered: Int) {
        let window = networkDSD?.window ?? pcmWindow ?? window
        defer { networkMeter.requests(outstanding, now: ProcessInfo.processInfo.systemUptime) }
        if flacDecoder?.format.windowed == true || tcpAudio?.payload == .dsd {
            guard streamID == id, !atEnd, !flacEndPending, tcpAudio?.authenticated != false else { return }
            var count = window.grant(buffered: buffered, outstanding: outstanding)
            if let networkDSD { count = min(count, networkDSD.remainingCredits(outstanding: outstanding)) }
            if count > 0 {
                outstanding += count; controlCount += 1
                send(networkDSD == nil ? .flacWindow(id, count) : .dsdWindow(id, count))
            }
            return
        }
        while streamID == id && !atEnd && !flacEndPending && window.canRequest(buffered: buffered, outstanding: outstanding) {
            if let networkDSD, !networkDSD.needsCredit(outstanding: outstanding) { break }
            outstanding += 1; controlCount += 1; send(.credit(id))
        }
    }
}

extension LANAudio {
    private func capabilities() -> LANCapabilities {
        let rates: [Int]
        if let model, let device = model.effectiveDevice {
            rates = device.rates.filter { $0 * 16 <= Double(model.dopLimit(for: device) * 44100) }.map { Int($0 * 16) }
        } else { rates = [] }
        return .mac(dopRates: rates, adaptive: model?.adaptiveNetworkPlayback ?? true,
                    allowDSDConversion: model?.allowNetworkDSDConversion == true)
    }

    func updateCapabilities(resetSelection: Bool = false) {
        if resetSelection { adaptivePlayback = nil }
        guard connected != nil, peerCapabilitiesVersion == 1 else { return }
        let value = capabilities()
        guard value != sentCapabilities else { return }
        sentCapabilities = value; send(.capabilities(value))
    }

    private func sharedDSDPrefix(_ ids: [UUID]) -> [Song] {
        guard let model else { return [] }
        let current = Set(model.tracks.map(\.id))
        var result: [Song] = []
        for id in ids {
            guard let song = files[id], current.contains(song.id), song.url.isFileURL,
                  song.isDSD, supported(song) else { break }
            result.append(song)
        }
        return result
    }

    private func pushNegotiated(_ song: Song, track: UUID, id: UUID, start: Double, settings: LANStreamRequest) throws {
        guard role.shares, connected != nil, song.rate.isFinite, (1...22579200).contains(song.rate) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        let local = capabilities()
        try settings.capabilities.validate()
        try settings.validateSuccessors(server: local)
        let profiles = try settings.capabilities.profiles(rate: Int(song.rate), channels: song.channels,
            dsd: song.isDSD, flac: song.url.pathExtension.lowercased() == "flac", peer: local)
        guard (5...settings.capabilities.maximumBufferSeconds).contains(settings.bufferSeconds),
              profiles.contains(settings.profile) else {
            throw MuseError.message(L10n.text("lan.noCompatibleFormat"))
        }
        peerCapabilities = settings.capabilities
        let requestedIDs = [track] + (settings.dsdSuccessors ?? [])
        let candidates = settings.profile.encoding == .dsd ? sharedDSDPrefix(requestedIDs) : []
        guard settings.profile.encoding != .dsd || candidates.first == song else {
            throw MuseError.message(L10n.text("lan.missing"))
        }
        if managed { audioFailed(L10n.text("status.paused")) }
        resetAudio(); servingID = id; error = nil
        let decoder = PCMStream.decoder
        preparation = Task {
            do {
                let url: URL
                if let track = song.sacd {
                    let asset = try await SACD.materialize(track, from: song.url)
                    try Task.checkCancellation()
                    sacdAsset = asset; url = asset.url
                } else { url = song.url }
                let cancellation = LANReaderCancellation()
                let opening = Task.detached(priority: .userInitiated) {
                    try LANNegotiatedSource.open(url: url, id: id, start: start, settings: settings,
                                                 isDSD: song.isDSD, decoder: decoder,
                                                 dsdFallbackRate: profiles.first { $0.encoding == .pcm }?.rate,
                                                 cancellation: cancellation)
                }
                let prepared = try await withTaskCancellationHandler {
                    try await opening.value
                } onCancel: { opening.cancel(); cancellation.cancel() }
                guard !Task.isCancelled, servingID == id else { prepared.reader.cancel(); return }
                if let reason = prepared.fallbackReason {
                    Self.pcmLog.notice("Negotiated source fallback: \(reason)")
                    send(.streamFallback(id, prepared.profile))
                }
                let name = song.isDSD && prepared.profile.encoding != .dsd ? "\(song.museTitle) · DSD → PCM" : song.museTitle
                if let source = prepared.reader as? LANDSDReader {
                    if candidates.count > 1 { try await source.prepare(Array(candidates.dropFirst())) }
                    try Task.checkCancellation()
                    guard servingID == id else { return }
                    let counts = source.album.trackFrames, ids = Array(requestedIDs.prefix(counts.count))
                    guard sharedDSDPrefix(ids) == Array(candidates.prefix(counts.count)) else {
                        throw MuseError.message(L10n.text("lan.missing"))
                    }
                    let parts = counts.count > 1 ? zip(ids, counts).map { LANDSDPart(id: $0, frames: $1) } : nil
                    reader = source; title = name
                    offerTransport(for: source, payload: .dsd, tcp: settings.directTCP) { endpoint in
                        .playbackDSD(id, song.museTitle, source.source.sampleRate, source.album.frames,
                                     maxCredits: LANBufferWindow.dsdCreditLimit, endpoint: endpoint, parts: parts)
                    }
                } else if let source = prepared.reader as? LANFLACReader {
                    reader = source; title = name
                    startPCMRateLog(id, rate: source.format.rate, sending: true)
                    offerTransport(for: source, payload: .flac, tcp: settings.directTCP && settings.windowed) { endpoint in
                        var format = source.format; format.endpoint = endpoint
                        return .beginFLAC(id, song.museTitle, format)
                    }
                } else if let source = prepared.reader as? LANTranscodedReader {
                    reader = source; title = name
                    startPCMRateLog(id, rate: Double(source.profile.rate), sending: true)
                    let payload: LANAudioTCP.Payload = source.compressedFormat == nil ? .pcm : .aac
                    offerTransport(for: source, payload: payload,
                                   tcp: settings.directTCP && settings.pcmTCP == true && settings.capabilities.pcmTCP == true) { endpoint in
                        if var format = source.compressedFormat {
                            format.endpoint = endpoint
                            return .beginAAC(id, name, format)
                        }
                        return .playbackPCM(id, name, Double(source.profile.rate), source.profile.channels,
                                            maxCredits: endpoint == nil ? 1 : LANBufferWindow.pcmCreditLimit, endpoint: endpoint)
                    }
                } else { throw MuseError.message(L10n.text("lan.format")) }
            } catch { if !Task.isCancelled { report(error) } }
        }
    }

    private func startNetworkAdaptation(_ id: UUID) {
        guard requestedStream?.capabilities.adaptive == true else { return }
        networkTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled, self.streamID == id else { return }
                if self.adaptNetwork() { return }
            }
        }
    }

    @discardableResult
    private func adaptNetwork(urgent: Bool = false) -> Bool {
        guard let settings = requestedStream, model?.adaptiveNetworkPlayback == true,
              model?.playing == true, !holdingPCM, !atEnd, !flacEndPending,
              let current = model?.current else { return false }
        let end = networkDSD.map { startOffset + $0.duration } ?? current.duration
        guard end <= 0 || end - position > 1 else { return false }
        if current.isDSD && model?.allowNetworkDSDConversion != true {
            guard settings.profile.encoding == .dsd else {
                send(.stop); audioFailed(L10n.text("lan.noCompatibleFormat")); return true
            }
        }
        let rate = settings.profile.frameRate
        let buffered = Double(networkDSD?.buffered ?? queuedFrames) / rate
        let now = ProcessInfo.processInfo.systemUptime
        let sample = networkMeter.sample(now: now, bufferedSeconds: buffered,
                                        underruns: recovery.underruns + (urgent ? 1 : 0))
        if buffered >= 3, now - lastProbe >= 15, settings.profile != adaptivePlayback?.choices.first {
            let bytes = Int(min(131072, max(8192, (sample.bandwidth ?? 192000) / 80)))
            let id = UUID()
            pendingProbe = (id, bytes, now); lastProbe = now
            send(.bandwidthProbe(id, bytes))
        }
        guard let action = adaptivePlayback?.update(sample, now: now,
            maximumBuffer: settings.capabilities.maximumBufferSeconds, urgent: urgent) else { return false }
        switch action {
        case .buffer(let seconds):
            if let source = networkDSD { source.growBuffer(seconds: seconds) }
            if let old = pcmWindow {
                pcmWindow = LANBufferWindow(rate: rate, maxCredits: old.creditLimit, bufferSeconds: seconds)
                recovery.recoverySeconds = min(3, Double(seconds) / 5)
            }
            networkStatus = L10n.text("lan.adaptive.active", "\(seconds)")
        case .profile(let profile):
            guard !current.isDSD || profile.encoding == .dsd || model?.allowNetworkDSDConversion == true else {
                send(.stop); audioFailed(L10n.text("lan.noCompatibleFormat")); return true
            }
            Self.pcmLog.notice("Adapt LAN stream to \(profile.encoding.rawValue) \(profile.rate) Hz \(profile.bitRate) bps")
            restartNegotiatedPlayback()
            return true
        case .insufficient:
            send(.stop); audioFailed(L10n.text("lan.adaptive.insufficient")); return true
        }
        return false
    }

    private func connectionFailed(_ transport: LANControlConnection, error: Error) {
        guard session === transport else { return }
        replaceDisconnectedSession()
        self.error = error.localizedDescription
        let discovery = self.discovery
        Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.discovery === discovery else { return }
            self.autoConnect()
        }
    }

    private func makeConnection(_ connection: NWConnection) -> LANControlConnection {
        LANControlConnection(connection) { [weak self] transport, error in
            self?.connectionFailed(transport, error: error)
        }
    }

    private func sendHello(_ transport: LANControlConnection) throws {
        guard let pairing else { throw MuseError.message(L10n.text("lan.identityError")) }
        try transport.send(PropertyListEncoder().encode(LANHello(version: 2, id: pairing.id, name: displayName, role: role.rawValue, capabilitiesVersion: capabilitiesVersion)))
    }

    private func startHandshake(_ transport: LANControlConnection) throws {
        let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        localNonce = nonce
        try transport.send(Data([1]) + nonce)
    }

    private func acceptConnection(_ connection: NWConnection) {
        guard enabled, role.shares, session == nil else { connection.cancel(); return }
        let transport = makeConnection(connection)
        session = transport
        var peer: LANPeer?
        transport.start(ready: {}, receive: { [weak self, weak transport] data, next in
            guard let self, let transport, self.session === transport else { return }
            if let peer {
                try self.receiveControl(data, peer: peer, session: transport, next: next)
                return
            }
            let hello = try PropertyListDecoder().decode(LANHello.self, from: data)
            let candidate = try hello.peer(at: transport.endpoint)
            guard candidate.id != self.pairing?.id else { throw MuseError.message(L10n.text("lan.identityError")) }
            peer = candidate
            self.pairingID = candidate.id; self.supportsDSD = true
            self.peerCapabilitiesVersion = self.capabilitiesVersion == 1 ? hello.capabilitiesVersion : nil
            self.pending = candidate
            self.invitation = { [weak self, weak transport] accepted in
                guard let self, let transport, self.session === transport else { return }
                guard accepted else { self.replaceDisconnectedSession(); return }
                do {
                    try self.sendHello(transport)
                    try self.startHandshake(transport)
                    next()
                } catch { self.connectionFailed(transport, error: error) }
            }
            if self.trusted[candidate.id] != nil { self.accept(true) }
        })
    }

    private func receiveControl(_ data: Data, peer: LANPeer, session: LANControlConnection,
                                next: @escaping () -> Void) throws {
        if connected == nil, connecting == peer, pairingID != nil {
            try handshake(data, peer: peer, session: session)
            next()
            return
        }
        guard connected == peer, channel != nil else { throw MuseError.message(L10n.text("lan.identityError")) }
        let arrival = ProcessInfo.processInfo.systemUptime
        incoming.decode(data, channel: channel) { [weak self] result in
            guard let self, self.session === session, self.connected == peer else { return }
            switch result {
            case .success(let message):
                do { try self.receive(message, arrivedAt: arrival) } catch { self.report(error) }
                next()
            case .failure(let error): self.connectionFailed(session, error: error)
            }
        }
    }
}
