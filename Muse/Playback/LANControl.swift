import Foundation
import Network

struct LANPeer: Hashable {
    let id: String
    let displayName: String
    let role: LANRole
    let endpoint: NWEndpoint

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct LANHello: Codable {
    let version: Int
    let id: String
    let name: String
    let role: String
    var capabilitiesVersion: Int?

    func validate() throws -> LANRole {
        guard version == 2, let key = Data(base64Encoded: id), key.count == 32,
              key.base64EncodedString() == id, (1...63).contains(name.utf8.count),
              let role = LANRole(rawValue: role), role != .off else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        return role
    }

    func peer(at endpoint: NWEndpoint) throws -> LANPeer {
        LANPeer(id: id, displayName: name, role: try validate(), endpoint: endpoint)
    }

    var txt: NWTXTRecord {
        NWTXTRecord(["protocol": "\(version)", "pair": id, "name": name, "role": role])
    }

    static func discovered(_ record: NWTXTRecord, at endpoint: NWEndpoint) throws -> LANPeer {
        guard record["protocol"] == "2", let id = record["pair"], let name = record["name"],
              let role = record["role"] else { throw MuseError.message(L10n.text("lan.format")) }
        return try LANHello(version: 2, id: id, name: name, role: role).peer(at: endpoint)
    }
}

@MainActor final class LANDiscovery {
    static let service = "_muse-control._tcp"
    private let hello: LANHello
    private let includePeerToPeer: Bool
    private let peers: (LANDiscovery, [LANPeer]) -> Void
    private let invitation: (LANDiscovery, NWConnection) -> Void
    private let failure: (LANDiscovery, Error) -> Void
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var stopped = false

    init(hello: LANHello, includePeerToPeer: Bool = false, peers: @escaping (LANDiscovery, [LANPeer]) -> Void,
         invitation: @escaping (LANDiscovery, NWConnection) -> Void,
         failure: @escaping (LANDiscovery, Error) -> Void) {
        self.includePeerToPeer = includePeerToPeer
        self.hello = hello; self.peers = peers; self.invitation = invitation; self.failure = failure
    }

    func start() throws {
        let role = try hello.validate()
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = includePeerToPeer
        if role.shares {
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.service = NWListener.Service(name: hello.id, type: Self.service, txtRecord: hello.txt)
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    if case .failed(let error) = state { self.failure(self, error) }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { connection.cancel(); return }
                    self.invitation(self, connection)
                }
            }
            listener.start(queue: .main)
        }
        if role.browses {
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: nil), using: parameters)
            self.browser = browser
            browser.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    switch state {
                    case .failed(let error), .waiting(let error): self.failure(self, error)
                    default: break
                    }
                }
            }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                MainActor.assumeIsolated {
                    guard let self, !self.stopped else { return }
                    var found: [String: LANPeer] = [:]
                    for result in results {
                        guard case .bonjour(let txt) = result.metadata else { continue }
                        do {
                            let peer = try LANHello.discovered(txt, at: result.endpoint)
                            if peer.id != self.hello.id, peer.role.shares { found[peer.id] = peer }
                        } catch { NSLog("Muse: ignored invalid LAN advertisement: %@", error.localizedDescription) }
                    }
                    self.peers(self, found.values.sorted { $0.id < $1.id })
                }
            }
            browser.start(queue: .main)
        }
    }

    func stop() {
        stopped = true
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
    }

    deinit { listener?.cancel(); browser?.cancel() }
}

// One bounded, length-prefixed record at a time; the consumer releases receive backpressure.
@MainActor final class LANControlConnection {
    static let maximumRecord = 64 * 1024 * 1024
    private let connection: NWConnection
    private let failure: (LANControlConnection, Error) -> Void
    private var handler: ((Data, @escaping () -> Void) throws -> Void)?
    private var timeout: Task<Void, Never>?
    private var stopped = false
    private(set) var authenticated = false
    var endpoint: NWEndpoint { connection.endpoint }

    init(_ connection: NWConnection, failure: @escaping (LANControlConnection, Error) -> Void) {
        self.connection = connection; self.failure = failure
    }

    func start(ready: @escaping () throws -> Void,
               receive: @escaping (Data, @escaping () -> Void) throws -> Void) {
        handler = receive
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            self?.fail(MuseError.message(L10n.text("lan.timeout")))
        }
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    do { try ready(); self.readRecord() } catch { self.fail(error) }
                case .failed(let error), .waiting(let error): self.fail(error)
                default: break
                }
            }
        }
        connection.start(queue: .main)
    }

    func authorize() {
        authenticated = true
        timeout?.cancel(); timeout = nil
    }

    func send(_ data: Data) throws {
        guard !stopped else { throw MuseError.message(L10n.text("lan.offline")) }
        guard (1...Self.maximumRecord).contains(data.count) else { throw MuseError.message(L10n.text("lan.format")) }
        var size = UInt32(data.count).bigEndian
        let header = withUnsafeBytes(of: &size) { Data($0) }
        connection.batch {
            connection.send(content: header, isComplete: false, completion: .idempotent)
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                MainActor.assumeIsolated {
                    if let error { self?.fail(error) }
                }
            })
        }
    }

    private func exact(_ size: Int, done: @escaping (Data) throws -> Void) {
        guard !stopped else { return }
        connection.receive(minimumIncompleteLength: size, maximumLength: size) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                do {
                    if let error { throw error }
                    guard let data, data.count == size else { throw MuseError.message(L10n.text("lan.disconnected")) }
                    try done(data)
                } catch { self.fail(error) }
            }
        }
    }

    private func readRecord() {
        exact(4) { [weak self] header in
            guard let self else { return }
            let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            guard (1...(self.authenticated ? Self.maximumRecord : 4096)).contains(size) else {
                throw MuseError.message(L10n.text("lan.format"))
            }
            self.exact(size) { [weak self] data in
                guard let self else { return }
                try self.handler?(data) { [weak self] in self?.readRecord() }
            }
        }
    }

    private func fail(_ error: Error) {
        guard !stopped else { return }
        stop(); failure(self, error)
    }

    func stop() {
        stopped = true
        timeout?.cancel(); timeout = nil
        handler = nil
        connection.cancel()
    }

    deinit { timeout?.cancel(); connection.cancel() }
}
