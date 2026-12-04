import Foundation
import Network
import SystemConfiguration

struct LANFLACTCPEndpoint: Codable {
    let localName: String
    let port: UInt16

    func destination() throws -> NWEndpoint {
        let label = localName.utf8
        guard (1...63).contains(label.count), label.first != 45, label.last != 45,
              label.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              port != 0, let port = NWEndpoint.Port(rawValue: port) else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        return .hostPort(host: .init("\(localName).local."), port: port)
    }
}

@MainActor
final class LANFLACTCP {
    private let id: UUID
    private let channel: LANPairing.Channel
    private let failure: (Error) -> Void
    private var listener: NWListener?
    private var connection: NWConnection?
    private var timeout: Task<Void, Never>?
    private var sequence: UInt64 = 0
    private var stopped = false
    private let prefix: Data
    private let limit = 640*1024

    init(id: UUID, channel: LANPairing.Channel, failure: @escaping (Error) -> Void) {
        self.id = id; self.channel = channel; self.failure = failure
        prefix = Data("Muse FLAC TCP v1:\(id.uuidString):".utf8)
    }

    func stop() {
        stopped = true
        timeout?.cancel(); timeout = nil
        listener?.cancel(); listener = nil
        connection?.cancel(); connection = nil
    }

    private func startTimeout() {
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.fail(MuseError.message(L10n.text("lan.timeout")))
        }
    }

    private func fail(_ error: Error) {
        guard !stopped else { return }
        stop(); failure(error)
    }

    func listen(ready: @escaping (LANFLACTCPEndpoint) -> Void) throws {
        guard let localName = SCDynamicStoreCopyLocalHostName(nil) as String? else {
            throw MuseError.message(L10n.text("lan.format"))
        }
        let l = try NWListener(using: .tcp)
        listener = l
        l.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                guard let port = self.listener?.port else { self.fail(FlacError.truncated); return }
                let endpoint = LANFLACTCPEndpoint(localName: localName, port: port.rawValue)
                do { _ = try endpoint.destination(); ready(endpoint) } catch { self.fail(error) }
            case .failed(let error): self.fail(error)
            default: break
            }
            }
        }
        l.newConnectionHandler = { [weak self] c in
            MainActor.assumeIsolated {
            guard let self, !self.stopped, self.connection == nil else { c.cancel(); return }
            self.connection = c
            c.start(queue: .main)
            self.receiveRecord { proof in
                guard proof == self.prefix + Data("client".utf8) else { throw FlacError.notFlac }
                self.listener?.cancel(); self.listener = nil
                self.timeout?.cancel()
                try self.writeRecord(self.prefix + Data("server".utf8), done: {})
            }
            }
        }
        startTimeout(); l.start(queue: .main)
    }

    func connect(to endpoint: LANFLACTCPEndpoint, ready: @escaping () -> Void) throws {
        let c = NWConnection(to: try endpoint.destination(), using: .tcp)
        connection = c
        c.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                do {
                    try self.writeRecord(self.prefix + Data("client".utf8)) {
                        self.receiveRecord { proof in
                            guard proof == self.prefix + Data("server".utf8) else { throw FlacError.notFlac }
                            self.timeout?.cancel(); ready()
                        }
                    }
                } catch { self.fail(error) }
            case .failed(let error): self.fail(error)
            default: break
            }
            }
        }
        startTimeout(); c.start(queue: .main)
    }

    private func writeRecord(_ data: Data, done: @escaping () -> Void) throws {
        guard let connection else { throw FlacError.truncated }
        let sealed = try channel.seal(data)
        guard sealed.count <= limit else { throw FlacError.truncated }
        var length = UInt32(sealed.count).bigEndian
        let frame = withUnsafeBytes(of: &length) { Data($0) } + sealed
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            MainActor.assumeIsolated {
            guard let self, !self.stopped else { return }
            if let error { self.fail(error) } else { done() }
            }
        })
    }

    private func exact(_ n: Int, done: @escaping (Data) throws -> Void) {
        connection?.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] data, _, _, error in
            MainActor.assumeIsolated {
            guard let self, !self.stopped else { return }
            do {
                if let error { throw error }
                guard let data, data.count == n else { throw FlacError.truncated }
                try done(data)
            } catch { self.fail(error) }
            }
        }
    }

    private func receiveRecord(_ done: @escaping (Data) throws -> Void) {
        exact(4) { header in
            let size = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian })
            guard (28...self.limit).contains(size) else { throw FlacError.truncated }
            self.exact(size) { try done(self.channel.open($0)) }
        }
    }

    private func recordPrefix() -> Data {
        var index = sequence.bigEndian
        return prefix + withUnsafeBytes(of: &index) { Data($0) }
    }

    func send(_ message: LANMessage, done: @escaping () -> Void) throws {
        let packet = try PropertyListEncoder().encode(message)
        try writeRecord(recordPrefix() + packet, done: done)
        sequence += 1
    }

    func receive(_ handle: @escaping (LANMessage) throws -> Void) {
        receiveRecord { record in
            let tag = self.recordPrefix()
            guard record.starts(with: tag) else { throw FlacError.truncated }
            let message = try PropertyListDecoder().decode(LANMessage.self, from: Data(record.dropFirst(tag.count)))
            switch message {
            case .flac(let id, _) where id == self.id, .end(let id) where id == self.id: break
            default: throw FlacError.truncated
            }
            self.sequence += 1
            try handle(message)
            if case .flac = message, !self.stopped { self.receive(handle) }
        }
    }
}
