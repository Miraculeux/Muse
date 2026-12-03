import Darwin
import Foundation
import Combine

struct RAATEndpoint: Identifiable {
    let id: String
    let name: String
    let address: String
    let port: UInt16
}

enum RAATDiscovery {
    static let service = "d7634b85-8190-470f-aa51-6cb5538dc1b9"
    static let announcementService = "5e2042ad-9bc5-4508-be92-ff68f19bdc93"

    static func query(_ tid: String, serviceID: String = announcementService) -> [UInt8] {
        var bytes = Array("SOOD\u{2}Q".utf8)
        for (key, value) in [("_tid", tid), ("service_id", serviceID)] {
            bytes += [UInt8(key.utf8.count)] + key.utf8 + [0, UInt8(value.utf8.count)] + value.utf8
        }
        return bytes
    }

    static func endpoint(_ bytes: ArraySlice<UInt8>, tid: String?, address: String) -> RAATEndpoint? {
        let isReply = bytes.starts(with: "SOOD\u{2}R".utf8)
        guard isReply || (tid == nil && bytes.starts(with: "SOOD\u{2}Q".utf8)) else { return nil }
        var rest = bytes.dropFirst(6)
        var fields: [String: String] = [:]
        while let length = rest.popFirst() {
            let n = Int(length)
            guard n > 0, rest.count >= n + 2, let key = String(bytes: rest.prefix(n), encoding: .utf8) else { return nil }
            rest = rest.dropFirst(n)
            let size = Int(rest[rest.startIndex]) * 256 + Int(rest[rest.startIndex + 1])
            rest = rest.dropFirst(2)
            if size == 65535 { continue }
            guard rest.count >= size, let value = String(bytes: rest.prefix(size), encoding: .utf8),
                  fields.updateValue(value, forKey: key) == nil else { return nil }
            rest = rest.dropFirst(size)
        }
        guard let port = fields["tcp_port"].flatMap(UInt16.init), port > 0 else { return nil }
        let id: String
        if let tid {
            guard fields["_tid"]?.lowercased() == tid.lowercased(),
                  [service, announcementService].contains(fields["service_id"]?.lowercased() ?? ""),
                  let uid = fields["unique_id"], !uid.isEmpty else { return nil }
            id = uid
        } else {
            guard fields["service_id"]?.lowercased() == announcementService,
                  fields["model"]?.isEmpty == false else { return nil }
            if isReply && fields["unique_id"]?.isEmpty != false { return nil }
            id = fields["unique_id"].flatMap { $0.isEmpty ? nil : $0 } ?? "ip:\(address)"
        }
        let label = [fields["vendor"], fields["model"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return RAATEndpoint(id: id, name: label.isEmpty ? fields["machine_name"] ?? address : label,
                            address: address, port: port)
    }

    private static func withAddress<T>(_ address: inout sockaddr_in,
                                       _ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
        withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body) }
    }

    static func listen(onEndpoint: @escaping (RAATEndpoint) -> Void,
                       onError: @escaping (Error) -> Void) throws -> DispatchSourceRead {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        func failure() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard fd >= 0 else { throw failure() }
        do {
            var one: Int32 = 1
            for option in [SO_REUSEADDR, SO_REUSEPORT] {
                guard setsockopt(fd, SOL_SOCKET, option, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else { throw failure() }
            }
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = UInt16(9003).bigEndian
            guard withAddress(&local, { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }) == 0 else { throw failure() }
            var interfaces: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&interfaces) == 0 else { throw failure() }
            defer { freeifaddrs(interfaces) }
            var it = interfaces, joined = false
            var lastError = ENETUNREACH
            while let entry = it {
                let iface = entry.pointee
                it = iface.ifa_next
                let flags = Int32(iface.ifa_flags)
                guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_MULTICAST != 0,
                      let addr = iface.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
                var group = ip_mreq(imr_multiaddr: in_addr(s_addr: inet_addr("239.255.90.90")),
                                    imr_interface: UnsafeRawPointer(addr).load(as: sockaddr_in.self).sin_addr)
                if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &group, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
                    joined = true
                } else { lastError = errno }
            }
            guard joined else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(lastError)) }
        } catch { close(fd); throw error }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "Muse.SOOD", qos: .utility))
        var buffer = [UInt8](repeating: 0, count: 65536)
        source.setEventHandler {
            var peer = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withAddress(&peer) { recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &len) }
            if n < 0 {
                if errno != EINTR && errno != EAGAIN { onError(failure()); source.cancel() }
                return
            }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &peer.sin_addr, &text, socklen_t(text.count)) != nil,
                  let device = endpoint(buffer.prefix(n), tid: nil, address: String(cString: text)) else { return }
            onEndpoint(device)
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    // Each query uses an ephemeral reply port; Roon may already own port 9003.
    static func scan() throws -> [RAATEndpoint] {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { freeifaddrs(interfaces) }
        let tid = UUID().uuidString.lowercased()
        let packets = [query(tid), query(tid, serviceID: service)]
        var sockets: [pollfd] = []
        defer { for socket in sockets { close(socket.fd) } }
        var lastError = ENETUNREACH
        var it = interfaces
        while let entry = it {
            let iface = entry.pointee
            it = iface.ifa_next
            let flags = Int32(iface.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_BROADCAST != 0,
                  let addr = iface.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let broadcast = iface.ifa_dstaddr else { continue }
            var local = UnsafeRawPointer(addr).load(as: sockaddr_in.self)
            local.sin_port = 0
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { lastError = errno; continue }
            let len = socklen_t(MemoryLayout<sockaddr_in>.size)
            var one: Int32 = 1
            guard withAddress(&local, { bind(fd, $0, len) }) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
                  setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &local.sin_addr, socklen_t(MemoryLayout<in_addr>.size)) == 0 else {
                lastError = errno; close(fd); continue
            }

            var destination = local
            destination.sin_port = UInt16(9003).bigEndian
            var sent = false
            for ip in [inet_addr("239.255.90.90"), UnsafeRawPointer(broadcast).load(as: sockaddr_in.self).sin_addr.s_addr] {
                destination.sin_addr.s_addr = ip
                for packet in packets {
                    let count = withAddress(&destination) { sendto(fd, packet, packet.count, 0, $0, len) }
                    if count == packet.count { sent = true } else { lastError = errno }
                }
            }
            if sent { sockets.append(pollfd(fd: fd, events: Int16(POLLIN), revents: 0)) } else { close(fd) }
        }
        guard !sockets.isEmpty else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(lastError)) }
        var found: [String: RAATEndpoint] = [:], buffer = [UInt8](repeating: 0, count: 65536)
        let end = ProcessInfo.processInfo.systemUptime + 3
        while end > ProcessInfo.processInfo.systemUptime {
            let ms = Int32(max(0, end - ProcessInfo.processInfo.systemUptime) * 1000)
            let ready = poll(&sockets, nfds_t(sockets.count), ms)
            if ready == 0 { break }
            if ready < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            for socket in sockets where socket.revents != 0 {
                var peer = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withAddress(&peer) { recvfrom(socket.fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &len) }
                guard n >= 0 else {
                    if errno == EAGAIN || errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &peer.sin_addr, &text, socklen_t(text.count)) != nil else { continue }
                if let device = endpoint(buffer.prefix(n), tid: tid, address: String(cString: text)) { found[device.id] = device }
            }
        }
        return found.values.sorted { ($0.name, $0.address) < ($1.name, $1.address) }
    }
}

@MainActor
final class RAATMonitor: ObservableObject {
    @Published private(set) var endpoints: [RAATEndpoint] = []
    @Published private(set) var listenerError: String?
    @Published private(set) var discovering = false
    @Published private(set) var searched = false
    @Published private(set) var discoveryError: String?
    private var listener: DispatchSourceRead?

    func start() {
        guard listener == nil else { return }
        do {
            listener = try RAATDiscovery.listen { [weak self] device in
                Task { @MainActor [weak self] in self?.remember(device) }
            } onError: { [weak self] error in
                Task { @MainActor [weak self] in
                    self?.listenerError = error.localizedDescription
                    self?.listener = nil
                }
            }
            listenerError = nil
        } catch { listenerError = error.localizedDescription }
    }

    func refresh() {
        start()
        guard !discovering else { return }
        discovering = true
        discoveryError = nil
        searched = false
        Task {
            defer { discovering = false }
            do {
                let replies = try await Task.detached(priority: .utility) { try RAATDiscovery.scan() }.value
                replies.forEach { remember($0) }
                searched = true
            } catch { discoveryError = error.localizedDescription }
        }
    }

    func remember(_ device: RAATEndpoint) {
        endpoints.removeAll { $0.id == device.id || ($0.address == device.address && $0.name == device.name) }
        endpoints.append(device)
        endpoints.sort { ($0.name, $0.address) < ($1.name, $1.address) }
    }

    deinit { listener?.cancel() }
}
