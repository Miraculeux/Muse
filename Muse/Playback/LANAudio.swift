import AVFoundation
@preconcurrency import MultipeerConnectivity
import SwiftUI

struct LANTrack: Codable, Identifiable {
    let id: UUID
    let title: String
    let artist: String
}

enum LANMessage: Codable {
    case library([LANTrack]), requestTrack(UUID), begin(UUID, String, Double, Int)
    case credit(UUID), samples(UUID, Int, Data), end(UUID), stop, failure(String)
}

// Audio reads are serialized on queue; the format is immutable once opened.
final class LANReader: @unchecked Sendable {
    let file: AVAudioFile
    let id = UUID()
    let queue = DispatchQueue(label: "Muse.LANReader", qos: .userInitiated)
    init(_ url: URL) throws {
        file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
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

@MainActor
final class LANAudio: NSObject, ObservableObject {
    private static let service = "muse-audio"
    private let identity: MCPeerID
    private var session: MCSession?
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
    private var reader: LANReader?
    private var pendingReads = 0
    private var streamID: UUID?
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var queued = 0
    private var atEnd = false
    private weak var model: MuseModel?

    init(displayName: String = Host.current().localizedName ?? "Muse") {
        var name = displayName
        while name.utf8.count > 63 { name.removeLast() }
        identity = MCPeerID(displayName: name.isEmpty ? "Muse" : name)
        super.init()
    }

    func start(_ model: MuseModel) {
        guard !enabled else { return }
        self.model = model
        let session = MCSession(peer: identity, securityIdentity: nil, encryptionPreference: .required)
        session.delegate = self
        self.session = session
        let advertiser = MCNearbyServiceAdvertiser(peer: identity, discoveryInfo: ["protocol": "1"], serviceType: Self.service)
        let browser = MCNearbyServiceBrowser(peer: identity, serviceType: Self.service)
        self.advertiser = advertiser; self.browser = browser
        advertiser.delegate = self; browser.delegate = self
        enabled = true; error = nil
        advertiser.startAdvertisingPeer(); browser.startBrowsingForPeers()
    }
    func disable() {
        accept(false)
        advertiser?.stopAdvertisingPeer(); browser?.stopBrowsingForPeers()
        advertiser = nil; browser = nil; session?.disconnect(); session = nil
        clearPeer(); peers = []; enabled = false
    }
    func invite(_ peer: MCPeerID) {
        guard let session, connected == nil, connecting == nil, pending == nil else { return }
        connecting = peer; error = nil
        browser?.invitePeer(peer, to: session, withContext: Data([1]), timeout: 20)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(21))
            if self?.session === session && self?.connecting == peer {
                self?.connecting = nil; self?.error = L10n.text("lan.timeout")
            }
        }
    }
    func accept(_ yes: Bool) {
        if yes { connecting = pending }
        invitation?(yes, yes ? session : nil); invitation = nil; pending = nil
    }
    private func clearPeer() {
        connected = nil; connecting = nil; remoteTracks = []; files = [:]; resetAudio()
    }
    private func resetAudio() {
        streamID = nil; reader = nil; pendingReads = 0; player?.stop(); engine?.stop()
        player = nil; engine = nil; format = nil; queued = 0; atEnd = false; title = ""
    }
    func stopAudio() { resetAudio(); send(.stop) }
    static func supported(_ song: Song) -> Bool {
        ["flac", "mp3", "wav", "aiff", "aif", "m4a"].contains(song.url.pathExtension.lowercased()) && song.sacd == nil
    }
    private func shareLibrary() {
        files.removeAll()
        let tracks = (model?.tracks ?? []).filter(Self.supported).map { song -> LANTrack in
            let id = UUID(); files[id] = song
            return LANTrack(id: id, title: song.museTitle, artist: song.museArtist)
        }
        send(.library(tracks))
    }
    func refreshLibrary() { if connected != nil { shareLibrary() } }
    func pull(_ track: LANTrack) { stopAudio(); send(.requestTrack(track.id)) }
    func push(_ song: Song) {
        guard connected != nil else { return }
        stopAudio(); error = nil
        do {
            let source = try LANReader(song.url)
            let f = source.file.processingFormat
            guard (1...2).contains(f.channelCount), (8000...384000).contains(f.sampleRate) else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            model?.pauseForLAN()
            reader = source; title = song.museTitle
            send(.begin(source.id, song.museTitle, f.sampleRate, Int(f.channelCount)))
        } catch { report(error) }
    }
    private func send(_ message: LANMessage) {
        guard let connected, let session else { return }
        do {
            try session.send(PropertyListEncoder().encode(message), toPeers: [connected], with: .reliable)
        } catch { self.error = error.localizedDescription; resetAudio() }
    }
    private func report(_ e: Error) {
        resetAudio(); error = e.localizedDescription; send(.failure(e.localizedDescription))
    }
    private func read(_ id: UUID) {
        guard let source = reader, source.id == id else { return }
        guard pendingReads < 4 else { report(MuseError.message(L10n.text("lan.format"))); return }
        pendingReads += 1
        source.queue.async {
            let result = Result { try source.next() }
            DispatchQueue.main.async {
                guard self.reader === source else { return }
                self.pendingReads -= 1
                switch result {
                case .success(let packet):
                    self.send(packet)
                    if case .end = packet { self.reader = nil }
                case .failure(let error): self.report(error)
                }
            }
        }
    }
    private func receive(_ message: LANMessage) throws {
        switch message {
        case .library(let tracks): remoteTracks = tracks
        case .requestTrack(let id):
            guard let song = files[id], model?.tracks.contains(where: { $0.id == song.id }) == true else {
                throw MuseError.message(L10n.text("lan.missing"))
            }
            push(song)
        case let .begin(id, name, rate, channels):
            resetAudio()
            guard (8000...384000).contains(rate), (1...2).contains(channels),
                  let f = AVAudioFormat(standardFormatWithSampleRate: rate, channels: UInt32(channels)) else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            model?.pauseForLAN()
            let e = AVAudioEngine(), p = AVAudioPlayerNode()
            e.attach(p); e.connect(p, to: e.mainMixerNode, format: f); try e.start()
            engine = e; player = p; format = f; streamID = id; title = name; error = nil
            for _ in 0..<4 { send(.credit(id)) }
        case .credit(let id): read(id)
        case let .samples(id, n, bytes):
            guard id == streamID, let format, let player else { return }
            guard (1...8192).contains(n), bytes.count == n * 4 * Int(format.channelCount), queued < 4,
                  let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(n)),
                  let planes = b.floatChannelData else { throw MuseError.message(L10n.text("lan.format")) }
            b.frameLength = UInt32(n)
            for c in 0..<Int(format.channelCount) {
                _ = bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: planes[c], count: n * 4),
                                    from: c*n*4..<(c+1)*n*4)
            }
            queued += 1
            player.scheduleBuffer(b, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.streamID == id else { return }
                    self.queued -= 1
                    if !self.atEnd { self.send(.credit(id)) }
                    else if self.queued == 0 { self.stopAudio() }
                }
            }
            if !player.isPlaying && queued >= 2 { player.play() }
        case .end(let id):
            guard streamID == id else { return }
            atEnd = true
            if queued == 0 { stopAudio() } else if player?.isPlaying == false { player?.play() }
        case .stop: resetAudio()
        case .failure(let text): resetAudio(); error = text
        }
    }
}

extension LANAudio: MCNearbyServiceBrowserDelegate, MCNearbyServiceAdvertiserDelegate, MCSessionDelegate {
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, foundPeer peer: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        DispatchQueue.main.async {
            if self.browser === browser, info?["protocol"] == "1", peer != self.identity, !self.peers.contains(peer) { self.peers.append(peer) }
        }
    }
    nonisolated func browser(_ browser: MCNearbyServiceBrowser, lostPeer peer: MCPeerID) {
        DispatchQueue.main.async { if self.browser === browser { self.peers.removeAll { $0 == peer } } }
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
            guard self.advertiser === advertiser, context == Data([1]), self.connected == nil, self.connecting == nil,
                  self.pending == nil else { invitationHandler(false, nil); return }
            self.pending = peer; self.invitation = invitationHandler
        }
    }
    nonisolated func session(_ session: MCSession, peer: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            guard self.session === session else { return }
            if state == .connected {
                self.connecting = nil; self.connected = peer; self.shareLibrary()
            } else if state == .notConnected && (self.connected == peer || self.connecting == peer) {
                self.clearPeer(); self.error = L10n.text("lan.disconnected")
            }
        }
    }
    nonisolated func session(_ session: MCSession, didReceive data: Data, fromPeer peer: MCPeerID) {
        DispatchQueue.main.async {
            guard self.session === session, self.connected == peer else { return }
            do { try self.receive(PropertyListDecoder().decode(LANMessage.self, from: data)) }
            catch { self.report(error) }
        }
    }
    nonisolated func session(_ session: MCSession, didReceive stream: InputStream, withName name: String, fromPeer peer: MCPeerID) { stream.close() }
    nonisolated func session(_ session: MCSession, didStartReceivingResourceWithName name: String, fromPeer peer: MCPeerID, with progress: Progress) { progress.cancel() }
    nonisolated func session(_ session: MCSession, didFinishReceivingResourceWithName name: String, fromPeer peer: MCPeerID, at url: URL?, withError error: Error?) {}
}
