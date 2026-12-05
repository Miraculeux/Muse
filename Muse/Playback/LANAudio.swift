import AVFoundation
import CryptoKit
import os
@preconcurrency import MultipeerConnectivity
import SwiftUI

struct LANTrack: Codable, Identifiable {
    let id: UUID
    let title: String
    let artist: String
    var metadata: RemoteMetadata?
}

enum LANMessage: Codable {
    case requestCover(UUID), cover(UUID, Data)
    case requestPlayback(UUID, track: UUID, seconds: Double, allowPCM: Bool? = nil, nativeFLAC: Bool? = nil, windowedFLAC: Bool? = nil, directTCPFLAC: Bool? = nil, directTCPDSD: Bool? = nil)
    case dsdWindow(UUID, Int)
    case beginFLAC(UUID, String, LANFLACFormat), flac(UUID, LANFLACBatch), flacWindow(UUID, Int)
    case offerPCM(UUID, reason: String)
    case playbackPCM(UUID, String, Double, Int, maxCredits: Int? = nil), playbackDSD(UUID, String, Int, UInt64, maxCredits: Int? = nil, endpoint: LANAudioTCPEndpoint? = nil), playbackFailure(UUID, String)
    case library([LANTrack]), requestTrack(UUID), begin(UUID, String, Double, Int, maxCredits: Int? = nil)
    case beginDSD(UUID, String, Int, UInt64, canConvert: Bool? = nil, maxCredits: Int? = nil), dsd(UUID, UInt64, Data), convertDSD(UUID)
    case credit(UUID), samples(UUID, Int, Data), end(UUID), stop, failure(String)
}

final class LANMessageCodec: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Muse.LAN.messages", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false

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
        submit({
            let bytes = try PropertyListEncoder().encode(message)
            return try channel?.seal(bytes) ?? bytes
        }, completion: completion)
    }

    func decode(_ bytes: Data, channel: LANPairing.Channel?,
                completion: @escaping @MainActor (Result<LANMessage, Error>) -> Void) {
        submit({
            try PropertyListDecoder().decode(LANMessage.self, from: channel?.open(bytes) ?? bytes)
        }, completion: completion)
    }
}

// Audio reads are serialized on queue; the format is immutable once opened.
protocol LANPacketReader: AnyObject, Sendable {
    var id: UUID { get }
    var queue: DispatchQueue { get }
    func next() throws -> LANMessage
}

final class LANDSDReader: LANPacketReader, @unchecked Sendable {
    let id: UUID
    let queue = DispatchQueue(label: "Muse.LANDSDReader", qos: .userInitiated)
    let source: DSDSource
    private var frame: UInt64
    let origin: UInt64
    init(_ url: URL, id: UUID = UUID(), start: Double = 0) throws {
        self.id = id
        source = try DSDSource(url: url)
        origin = try source.seekFrame(start); frame = origin
    }
    func next() throws -> LANMessage {
        guard frame < source.frames else { return .end(id) }
        let start = frame
        var bytes = Data()
        while bytes.count < 8192*4 && frame < source.frames {
            let part = try source.rawFrames(frame: frame, limit: 8192-bytes.count/4)
            guard !part.isEmpty else { throw DoPError.io(L10n.text("dop.unexpectedEOF")) }
            bytes.append(part); frame += UInt64(part.count/4)
        }
        return .dsd(id, start-origin, bytes)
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

    init(id: UUID, url: URL, decoder: URL, start: Double = 0) throws {
        self.id = id
        process.executableURL = decoder
        process.arguments = PCMHead.arguments(url, rate: Self.rate, start: start)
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
    init(rate: Double, maxCredits: Int? = nil) {
        // Cover up to one second of request/response latency, without raising
        // the total scheduled + in-flight frame budget or the startup threshold.
        creditLimit = min(max(1, maxCredits ?? 4), max(4, Int(ceil(rate / 8192))))
        capacity = Int(ceil(rate * Double(PCMHead.seconds))) + 4*8192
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

    mutating func drained() {
        waiting = true
        underruns += 1
    }

    mutating func ready(frames: Int, rate: Double, atEnd: Bool) -> Bool {
        guard frames > 0, !waiting || atEnd || frames >= Int(ceil(rate * 0.5)) else { return false }
        waiting = false
        return true
    }
}

@MainActor
final class LANAudio: NSObject, ObservableObject {
    private static let service = "muse-audio"
    private static let pcmLog = Logger(subsystem: "app.muse.local-player", category: "LAN.PCM")
    private static let connectionLog = Logger(subsystem: "app.muse.local-player", category: "LAN.Connection")
    private let identity: MCPeerID
    private let preferences: UserDefaults
    @Published private(set) var role: LANRole
    private var serverOnly = Set<MCPeerID>()
    private var appliedLaunchPreference = false
    private var pairing: LANPairing?
    private var discoveredIDs: [MCPeerID: String] = [:]
    private var pairingID: String?
    private var localNonce: Data?
    private var channel: LANPairing.Channel?
    @Published private(set) var trusted: [String: String]
    var canRememberInvitation: Bool { pairingID != nil }
    private var session: MCSession?
    private var outgoing = LANMessageCodec(), incoming = LANMessageCodec()
    private var browser: MCNearbyServiceBrowser?
    private var advertiser: MCNearbyServiceAdvertiser?
    @Published private(set) var peers: [MCPeerID] = []
    @Published private(set) var connected: MCPeerID?
    @Published private(set) var pending: MCPeerID?
    @Published private(set) var connecting: MCPeerID?
    @Published private(set) var enabled = false
    @Published private(set) var remoteTracks: [LANTrack] = []
    @Published private(set) var title = ""
    @Published private(set) var error: String?
    private var invitation: ((Bool, MCSession?) -> Void)?
    private var files: [UUID: Song] = [:]
    private var coverFiles: [UUID: URL] = [:]
    private var missingCovers: [UUID] = []
    private var requestedCover: UUID?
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
                releaseActivity = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(PCMHead.seconds + 10)) } catch { return }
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
    private var dsdPeers = Set<MCPeerID>()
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
    private var streamID: UUID?
    var receivingAudio: Bool { streamID != nil }
    private var requestID: UUID?
    private var servingID: UUID?
    private var legacyRequest = false
    private var startOffset: Double = 0
    var managed: Bool { requestID != nil }
    private var pausedPCMPosition: Double?
    var holdingPCM: Bool { pausedPCMPosition != nil }
    var position: Double {
        if let pausedPCMPosition { return pausedPCMPosition }
        if let dop { return startOffset + dop.position }
        guard let t = player?.lastRenderTime, let pt = player?.playerTime(forNodeTime: t), pt.sampleRate > 0 else { return startOffset }
        return startOffset + max(0, Double(pt.sampleTime) / pt.sampleRate)
    }
    func setVolume(_ value: Double) { player?.volume = Float(value) }
    func pausePCM(at position: Double) -> Bool {
        guard managed, player != nil || conversionTarget != nil || model?.current?.isDSD == false else { return false }
        pausedPCMPosition = position
        player?.pause()
        return true
    }

    func resumePCM() {
        pausedPCMPosition = nil
        if atEnd && queuedFrames == 0 { finishedTrack() } else { startPCMIfReady() }
    }
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var pcmWindow: LANBufferWindow?
    private var flacDecoder: LANFLACDecoder?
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
         pairing: LANPairing? = nil) {
        self.preferences = preferences; self.pairing = pairing
        role = preferences.string(forKey: "lanRole").flatMap(LANRole.init(rawValue:))
            ?? (preferences.bool(forKey: "lanDiscoverOnLaunch") ? .both : .off)
        aliases = preferences.dictionary(forKey: "lanLibraryNames") as? [String: String] ?? [:]
        trusted = preferences.dictionary(forKey: "lanTrustedDevices") as? [String: String] ?? [:]
        var name = displayName
        while name.utf8.count > 63 { name.removeLast() }
        identity = MCPeerID(displayName: name.isEmpty ? "Muse" : name)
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
        session = makeSession()
        enabled = true; error = nil
        if role.shares {
            let advertiser = MCNearbyServiceAdvertiser(peer: identity, discoveryInfo: ["protocol": "1", "dsd": "1", "pair": pairing.id, "role": role.rawValue], serviceType: Self.service)
            self.advertiser = advertiser; advertiser.delegate = self; advertiser.startAdvertisingPeer()
        }
        if role.browses {
            let browser = MCNearbyServiceBrowser(peer: identity, serviceType: Self.service)
            self.browser = browser; browser.delegate = self; browser.startBrowsingForPeers()
        }
    }
    func disable() {
        accept(false)
        advertiser?.stopAdvertisingPeer(); browser?.stopBrowsingForPeers()
        advertiser = nil; browser = nil; session?.disconnect(); session = nil
        clearPeer(); peers = []; dsdPeers = []; serverOnly = []; discoveredIDs = [:]; enabled = false
    }

    @objc func restartAfterWake() {
        guard enabled, let model else { return }
        Self.connectionLog.notice("Rebuilding LAN session and discovery after system wake")
        disable()
        start(model)
    }

    private func makeSession() -> MCSession {
        let fresh = MCSession(peer: identity, securityIdentity: nil, encryptionPreference: .required)
        fresh.delegate = self
        return fresh
    }

    private func replaceDisconnectedSession() {
        session?.disconnect()
        clearPeer()
        session = makeSession()
    }
    func invite(_ peer: MCPeerID) {
        guard let session, let browser, connected == nil, connecting == nil, pending == nil else { return }
        connecting = peer; error = nil
        supportsDSD = dsdPeers.contains(peer)
        pairingID = discoveredIDs[peer]
        var context = supportsDSD ? Data([1,1]) : Data([1])
        if pairingID != nil, let pairing { context = Data([2]) + pairing.key.publicKey.rawRepresentation }
        browser.invitePeer(peer, to: session, withContext: context, timeout: 20)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(21))
            if let self, self.session === session && self.connecting == peer, let model = self.model {
                self.disable(); self.start(model); self.error = L10n.text("lan.timeout")
            }
        }
    }
    func accept(_ yes: Bool) {
        if yes { connecting = pending }
        else { pairingID = nil }
        invitation?(yes, yes ? session : nil); invitation = nil; pending = nil
    }
    private func clearPeer() {
        outgoing.cancel(); incoming.cancel()
        outgoing = LANMessageCodec(); incoming = LANMessageCodec()
        if managed { audioFailed(L10n.text("lan.disconnected")) }
        catalogTask?.cancel(); publishingTask?.cancel(); missingCovers = []; requestedCover = nil; coverFiles = [:]
        pairingID = nil; localNonce = nil; channel = nil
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
            guard let other = discoveredIDs[peer] else { return false }
            return trusted[other] != nil && (role == .client || serverOnly.contains(peer) || id < other)
        }) { invite(peer) }
    }

    private func authorize(_ peer: MCPeerID) {
        if let id = pairingID {
            trusted[id] = peer.displayName; preferences.set(trusted, forKey: "lanTrustedDevices")
        }
        connecting = nil; connected = peer; error = nil; shareLibrary()
    }

    private func handshake(_ data: Data, peer: MCPeerID, session: MCSession) throws {
        guard let pairing, let pairingID, let localNonce, connecting == peer else {
            throw MuseError.message(L10n.text("lan.identityError"))
        }
        if channel == nil, data.count == 33, data.first == 1 {
            let keys = try pairing.channel(peerID: pairingID, localNonce: localNonce, remoteNonce: Data(data.dropFirst()))
            channel = keys
            try session.send(Data([2]) + keys.seal(Data("Muse paired".utf8)), toPeers: [peer], with: .reliable)
        } else if let channel, data.first == 2, data.count < 128,
                  try channel.open(Data(data.dropFirst())) == Data("Muse paired".utf8) {
            authorize(peer)
        } else { throw MuseError.message(L10n.text("lan.identityError")) }
    }
    private func resetAudio() {
        audioGeneration = UUID()
        tcpAudio?.stop(); tcpAudio = nil
        pcmRateTask?.cancel(); pcmRateTask = nil
        flacDecoder = nil; decodingFLAC = 0; flacEndPending = false; audioPayloadBytes = 0
        pcmTotalFrames = 0; pcmReadSeconds = 0; controlCount = 0; audioPacketCount = 0
        servingID = nil
        (reader as? LANDSDPCMReader)?.cancel()
        conversionSource = nil; conversionTarget = nil
        preparation?.cancel(); preparation = nil
        pump?.cancel(); pump = nil; dop?.stop(); dop = nil; networkDSD = nil; outstanding = 0
        streamID = nil; reader = nil; pendingReads = 0; remainingGrant = 0; player?.stop(); engine?.stop()
        sacdAsset = nil
        player = nil; engine = nil; format = nil; queuedFrames = 0; queuedPackets = 0; atEnd = false; title = ""
        pcmWindow = nil; pausedPCMPosition = nil; recovery = LANPCMRecovery(); lastPCMPacket = nil; maxPacketGap = 0
        maxHandlingDelay = 0; underrunAt = nil
    }
    func stopAudio() { requestID = nil; legacyRequest = false; resetAudio(); send(.stop) }
    private func finishedTrack() {
        if managed { model?.trackFinished() } else { stopAudio() }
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

    nonisolated private static func makeCatalog(_ songs: [Song]) -> ([LANTrack], [UUID: Song], [UUID: URL]) {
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
                                                     transportControls: true))
        }
        return (tracks, files, coverFiles)
    }
    func refreshLibrary() { if connected != nil { shareLibrary() } }
    func pull(_ track: LANTrack) { stopAudio(); send(.requestTrack(track.id)) }
    func play(_ songs: [Song], starting song: Song, from peer: String) {
        guard activeLibrary == peer else {
            error = L10n.text("lan.offline"); return
        }
        model?.playRemote(songs, from: song, peer: peer, lan: self)
    }
    func request(_ song: Song, peer: String?, at seconds: Double) throws {
        guard activeLibrary != nil, activeLibrary == peer else { throw MuseError.message(L10n.text("lan.offline")) }
        guard let id = UUID(uuidString: song.url.deletingPathExtension().lastPathComponent),
              let track = remoteTracks.first(where: { $0.id == id }) else { throw MuseError.message(L10n.text("lan.missing")) }
        legacyRequest = track.metadata?.transportControls != true
        guard !legacyRequest || seconds == 0 else { throw MuseError.message(L10n.text("lan.upgradeControls")) }
        let token = UUID()
        requestID = token; startOffset = seconds; error = nil
        send(legacyRequest ? .requestTrack(id) : .requestPlayback(token, track: id, seconds: seconds,
                                                                  allowPCM: song.isDSD && model?.allowNetworkDSDConversion == true,
                                                                  nativeFLAC: song.url.pathExtension.lowercased() == "flac" && !preferences.bool(forKey: "lanForcePCMForFLAC"),
                                                                  windowedFLAC: channel != nil && !preferences.bool(forKey: "lanLegacyFLACCredits"),
                                                                  directTCPFLAC: channel != nil && !preferences.bool(forKey: "lanFLACUseMultipeer"),
                                                                  directTCPDSD: song.isDSD && channel != nil && !preferences.bool(forKey: "lanDSDUseMultipeer")))
    }
    func push(_ song: Song, token: UUID? = nil, start: Double = 0, allowPCM: Bool = false, nativeFLAC: Bool = false, windowedFLAC: Bool = false, tcpFLAC: Bool = false, tcpDSD: Bool = false) {
        guard connected != nil, role.shares else { return }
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
            send(token != nil ? .playbackPCM(source.id, song.museTitle, f.sampleRate, Int(f.channelCount), maxCredits: LANBufferWindow.pcmCreditLimit)
                 : .begin(source.id, song.museTitle, f.sampleRate, Int(f.channelCount), maxCredits: LANBufferWindow.pcmCreditLimit))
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
                try session.send(try result.get(), toPeers: [connected], with: .reliable)
                guard self.audioGeneration == generation else { return }
                if case .samples(_, let frames, let payload) = message {
                    self.pcmTotalFrames += Int64(frames); self.audioPayloadBytes += Int64(payload.count)
                }
                if case .flac(_, let batch) = message {
                    self.pcmTotalFrames += Int64(batch.frames); self.audioPayloadBytes += Int64(batch.bytes.count); self.audioPacketCount += 1
                }
            } catch { self.audioFailed(error.localizedDescription) }
        }
    }
    private func audioFailed(_ text: String) {
        let notify = managed
        requestID = nil; resetAudio(); error = text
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
        source.queue.async {
            let start = ProcessInfo.processInfo.systemUptime
            let result = Result { try source.next() }
            let readSeconds = ProcessInfo.processInfo.systemUptime - start
            DispatchQueue.main.async {
                guard self.reader === source else { return }
                switch result {
                case .success(let packet):
                    if case .samples = packet { self.pcmReadSeconds += readSeconds }
                    if case .flac = packet { self.pcmReadSeconds += readSeconds }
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
                                if case .flac(_, let batch) = packet {
                                    self.pcmTotalFrames += Int64(batch.frames)
                                    self.audioPayloadBytes += Int64(batch.bytes.count)
                                    self.audioPacketCount += 1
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
    private func receive(_ message: LANMessage, arrivedAt: TimeInterval? = nil, decoder: LANFLACDecoder? = nil,
                         dsdEndpoint: LANAudioTCPEndpoint? = nil) throws {
        switch message {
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
            let decoder = try LANFLACDecoder(format)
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
        case let .playbackPCM(id, name, rate, channels, maxCredits):
            if requestID == id { try receive(.begin(id, name, rate, channels, maxCredits: maxCredits)) }
        case let .playbackDSD(id, name, rate, frames, maxCredits, endpoint):
            if requestID == id { try receive(.beginDSD(id, name, rate, frames, canConvert: true, maxCredits: maxCredits), dsdEndpoint: endpoint) }
        case .playbackFailure(let id, let text):
            if requestID == id { audioFailed(text) }
            else if servingID == id { resetAudio() }
        case let .begin(id, name, rate, channels, maxCredits):
            guard role.browses else { throw MuseError.message(L10n.text("lan.serverOnly")) }
            let target = conversionTarget
            let heldPosition = managed ? pausedPCMPosition : nil
            resetAudio()
            conversionTarget = target
            pausedPCMPosition = heldPosition
            guard (8000...384000).contains(rate), (1...2).contains(channels),
                  let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: UInt32(channels)) else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            if !managed { model?.pauseForLAN() }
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
                    let e = AVAudioEngine(), p = AVAudioPlayerNode()
                    if let device = target?.device ?? model?.effectiveDevice {
                        guard let unit = e.outputNode.audioUnit else { throw MuseError.message(L10n.text("pcm.openFailed")) }
                        var deviceID = device.id
                        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                          &deviceID, UInt32(MemoryLayout.size(ofValue: deviceID)))
                        guard status == noErr else { throw MuseError.message(L10n.text("pcm.deviceFailed", "\(status)")) }
                    }
                    p.volume = Float(model?.volume ?? 1)
                    e.attach(p); e.connect(p, to: e.mainMixerNode, format: f); try e.start()
                    engine = e; player = p; format = f; streamID = id; title = name; error = nil
                    conversionTarget = nil
                    flacDecoder = decoder
                    if managed {
                        let path = decoder?.format.tcp == true ? "TCP · FLAC → PCM" : (decoder == nil ? "PCM" : "FLAC → PCM")
                        model?.remoteReady("LAN · \(path) · \(rate/1000) kHz", dop: false)
                    }
                    let window = LANBufferWindow(rate: rate, maxCredits: maxCredits)
                    pcmWindow = window
                    startPCMRateLog(id, rate: rate, sending: false)
                    Self.pcmLog.notice("start stream=\(id.uuidString, privacy: .public) rateHz=\(rate) channels=\(channels) credits=\(window.creditLimit) legacy=\(maxCredits == nil) capacityFrames=\(window.capacity)")
                    if let endpoint = decoder?.format.endpoint {
                        guard let channel else { throw MuseError.message(L10n.text("lan.identityError")) }
                        let tcp = LANAudioTCP(id: id, payload: .flac, channel: channel) { [weak self] error in self?.report(error) }
                        tcpAudio = tcp
                        try tcp.connect(to: endpoint) { [weak self, weak tcp] in
                            guard let self, let tcp, self.tcpAudio === tcp else { return }
                            tcp.receive { [weak self] packet in try self?.receive(packet) }
                            self.requestAudio(id, window: window, buffered: self.queuedFrames)
                        }
                    } else { requestAudio(id, window: window, buffered: queuedFrames) }
                } catch { report(error) }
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
            send(token != nil ? .playbackPCM(id, title, Double(LANDSDPCMReader.rate), 2, maxCredits: LANBufferWindow.pcmCreditLimit)
                 : .begin(id, title, Double(LANDSDPCMReader.rate), 2, maxCredits: LANBufferWindow.pcmCreditLimit))
        case let .beginDSD(id, name, rate, frames, canConvert, maxCredits):
            guard role.browses else { throw MuseError.message(L10n.text("lan.serverOnly")) }
            resetAudio()
            guard supportsDSD, let model, let device = model.effectiveDevice else {
                throw DoPError.unsafeRoute(L10n.text("dop.noCarrier"))
            }
            let source = try NetworkDSDSource(rate: rate, frames: frames, maxCredits: maxCredits)
            let session: ExclusiveIntegerSession
            do {
                guard HAL.usb(device.id) else { throw DoPError.unsafeRoute(L10n.text("dop.noCarrier")) }
                session = try ExclusiveIntegerSession(networkDSD: source, device: device, confirmedMultiplier: model.dopLimit(for: device))
            } catch {
                guard model.allowNetworkDSDConversion, canConvert == true else { throw error }
                requestConversion(id, device: device); return
            }
            if !managed { model.pauseForLAN() }
            networkDSD = source; dop = session; streamID = id
            title = "\(name) · DSD\(rate/44100) → DoP · \(device.name)"; error = nil
            if let endpoint = dsdEndpoint {
                guard let channel else { throw MuseError.message(L10n.text("lan.identityError")) }
                let tcp = LANAudioTCP(id: id, payload: .dsd, channel: channel) { [weak self] in self?.report($0) }
                tcpAudio = tcp
                try tcp.connect(to: endpoint) { [weak self, weak tcp] in
                    guard let self, let tcp, self.tcpAudio === tcp else { return }
                    self.lastPacket = Date()
                    Self.pcmLog.notice("nativeDSD stream=\(id.uuidString, privacy: .public) rateHz=\(rate) frames=\(frames) tcp=true")
                    tcp.receive { [weak self] packet in try self?.receive(packet) }
                    self.requestAudio(id, window: source.window, buffered: source.buffered)
                }
            }
            if managed { model.remoteReady("LAN · \(dsdEndpoint == nil ? "" : "TCP · ")DSD\(rate/44100) → DoP", dop: true) }
            lastPacket = Date()
            pump = Task { [weak self] in
                var started = false
                while !Task.isCancelled {
                    guard let self, self.streamID == id else { return }
                    do {
                        guard model.effectiveDevice?.uid == device.uid, model.dopLimit(for: device) >= rate/44100 else {
                            throw DoPError.unsafeRoute(L10n.text("dop.lostDevice"))
                        }
                        if let failure = session.failure { throw MuseError.message(failure) }
                        if session.finished && self.atEnd { self.finishedTrack(); return }
                        if self.tcpAudio?.authenticated != false && !self.atEnd && Date().timeIntervalSince(self.lastPacket) > 10 {
                            throw DoPError.io(L10n.text("dop.stalled"))
                        }
                        if !started && source.readyForOutput {
                            do {
                                try await session.start()
                                guard !Task.isCancelled, self.streamID == id, self.dop === session else { session.stop(); return }
                                started = true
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
            guard tcpAudio == nil, (reader as? LANFLACReader)?.format.windowed != true else { throw MuseError.message(L10n.text("lan.format")) }
            controlCount += 1
            read(id)
        case .flac(let id, let batch):
            guard id == streamID else { return }
            guard let decoder = flacDecoder, !flacEndPending, !atEnd, outstanding > decodingFLAC,
                  batch.bytes.count <= 524288, batch.sizes.count <= 8192 else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            decodingFLAC += 1
            decoder.queue.async {
                let result = Result { try decoder.decode(batch) }
                DispatchQueue.main.async {
                    guard self.flacDecoder === decoder, let player = self.player, let window = self.pcmWindow else { return }
                    self.decodingFLAC -= 1
                    do {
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
                if queuedFrames == 0 { finishedTrack() } else { startPCMIfReady() }
            }
        case .stop:
            if managed && !legacyRequest { audioFailed(L10n.text("status.paused")) } else { resetAudio() }
        case .failure(let text): audioFailed(text)
        }
    }

    private func requestConversion(_ id: UUID, device: MuseDevice) {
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
        startPCMIfReady()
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
                if self.flacDecoder != nil || self.reader is LANFLACReader {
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

    private func startPCMIfReady() {
        guard !holdingPCM, let player, !player.isPlaying, let format else { return }
        let recovering = recovery.waiting
        guard recovery.ready(frames: queuedFrames, rate: format.sampleRate, atEnd: atEnd) else { return }
        player.play()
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

extension LANAudio: MCNearbyServiceBrowserDelegate, MCNearbyServiceAdvertiserDelegate, MCSessionDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peer: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            guard self.browser === browser else { return }
            if let id = info?["pair"], Data(base64Encoded: id)?.count == 32 { self.discoveredIDs[peer] = id }
            if info?["role"] == LANRole.server.rawValue { self.serverOnly.insert(peer) } else { self.serverOnly.remove(peer) }
            if self.browser === browser && info?["dsd"] == "1" { self.dsdPeers.insert(peer) }
            if self.browser === browser, info?["protocol"] == "1", peer != self.identity, !self.peers.contains(peer) { self.peers.append(peer) }
            self.autoConnect()
        }
    }
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peer: MCPeerID) {
        DispatchQueue.main.async { if self.browser === browser { self.peers.removeAll { $0 == peer }; self.dsdPeers.remove(peer); self.discoveredIDs.removeValue(forKey: peer) } }
    }
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { if self.browser === browser { self.disable(); self.error = error.localizedDescription } }
    }
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { if self.advertiser === advertiser { self.disable(); self.error = error.localizedDescription } }
    }
    nonisolated func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peer: MCPeerID,
                                withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        DispatchQueue.main.async {
            let key = context.flatMap { $0.count == 33 && $0.first == 2 ? Data($0.dropFirst()).base64EncodedString() : nil }
            guard self.advertiser === advertiser, key != nil || context == Data([1]) || context == Data([1,1]) else {
                invitationHandler(false, nil); return
            }
            if let connected = self.connected, let session = self.session, !session.connectedPeers.contains(connected) {
                Self.connectionLog.notice("Discarding disconnected session before handling invitation")
                self.replaceDisconnectedSession()
            }
            guard self.connected == nil, self.connecting == nil,
                  self.pending == nil else { invitationHandler(false, nil); return }
            self.supportsDSD = key != nil || context == Data([1,1]); self.pairingID = key
            self.pending = peer; self.invitation = invitationHandler
            if let key, self.trusted[key] != nil { self.accept(true) }
        }
    }
    nonisolated func session(_ session: MCSession, peer: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard self.session === session else { return }
            if state == .connected {
                guard self.connecting == peer else { return }
                if self.pairingID != nil {
                    let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                    self.localNonce = nonce
                    do { try session.send(Data([1]) + nonce, toPeers: [peer], with: .reliable) }
                    catch { self.disable(); self.error = error.localizedDescription }
                } else { self.authorize(peer) }
            } else if state == .notConnected && (self.connected == peer || self.connecting == peer) {
                self.replaceDisconnectedSession(); self.error = L10n.text("lan.disconnected")
                let retrySession = self.session
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if self.session === retrySession { self.autoConnect() }
                }
            }
        }
    }
    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peer: MCPeerID) {
        let arrival = ProcessInfo.processInfo.systemUptime
        DispatchQueue.main.async { [weak self] in
            guard let self, self.session === session else { return }
            if self.connected == nil, self.connecting == peer, self.pairingID != nil {
                do { try self.handshake(data, peer: peer, session: session) }
                catch { self.disable(); self.error = L10n.text("lan.identityError") }
                return
            }
            guard self.connected == peer else { return }
            self.incoming.decode(data, channel: self.channel) { [weak self] result in
                guard let self, self.session === session, self.connected == peer else { return }
                do { try self.receive(result.get(), arrivedAt: arrival) }
                catch { self.report(error) }
            }
        }
    }
    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName name: String, fromPeer peer: MCPeerID) { stream.close() }
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName name: String, fromPeer peer: MCPeerID, with progress: Progress) { progress.cancel() }
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName name: String, fromPeer peer: MCPeerID, at url: URL?, withError error: Error?) {}
}
