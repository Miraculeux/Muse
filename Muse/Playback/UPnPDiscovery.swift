import Foundation
import Darwin

final class UPnPDiscovery: @unchecked Sendable {
    struct Advertisement {
        let id: String
        let location: URL?
        let peer: String
        let maxAge: TimeInterval
        let removed: Bool
    }
    private let queue = DispatchQueue(label: "Muse.UPnP.SSDP", qos: .utility)
    private var source: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var fd: Int32 = -1
    private var interfaces: [UPnP.Interface] = []
    private var port: UInt16 = 0
    private var udn = ""
    private var ticks = 0
    private var replies = 0
    private var replyWindow = Date.distantPast
    private var receive: ((Advertisement) -> Void)?
    private var failure: ((Error) -> Void)?

    private var targets: [String] { ["upnp:rootdevice", udn, UPnP.server, UPnP.content, UPnP.connection] }
    private func usn(_ target: String) -> String { target == udn ? udn : "\(udn)::\(target)" }
    private func location(_ ip: String) -> String { "http://\(ip):\(port)/upnp/device.xml" }
    private static func address<T>(_ value: inout sockaddr_in, _ body: (UnsafeMutablePointer<sockaddr>) -> T) -> T {
        withUnsafeMutablePointer(to: &value) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body) }
    }
    private func error() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    func start(port: UInt16, udn: String, receive: @escaping (Advertisement) -> Void, failure: @escaping (Error) -> Void) throws {
        self.port = port; self.udn = udn; self.receive = receive; self.failure = failure
        interfaces = try UPnP.interfaces().filter { !$0.address.hasPrefix("127.") }
        guard !interfaces.isEmpty else { throw POSIXError(.ENETUNREACH) }
        let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard socketFD >= 0 else { throw error() }
        fd = socketFD
        do {
            var one: Int32 = 1
            for option in [SO_REUSEADDR, SO_REUSEPORT] {
                guard setsockopt(fd, SOL_SOCKET, option, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else { throw error() }
            }
            var ttl: UInt8 = 2
            guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1) == 0 else { throw error() }
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); local.sin_family = sa_family_t(AF_INET)
            local.sin_port = UInt16(1900).bigEndian
            guard Self.address(&local, { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }) == 0 else { throw error() }
            var joined: [UPnP.Interface] = []
            for interface in interfaces {
                var group = ip_mreq(imr_multiaddr: in_addr(s_addr: inet_addr("239.255.255.250")),
                                    imr_interface: in_addr(s_addr: interface.bits))
                if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &group, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
                    joined.append(interface)
                } else { failure(error()) }
            }
            guard !joined.isEmpty else { throw POSIXError(.ENETUNREACH) }
            interfaces = joined
        } catch { close(fd); fd = -1; throw error }
        let source = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        self.source = source
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { close(socketFD) }
        source.resume()
        queue.async { [self] in
            announce(alive: true); search()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.schedule(deadline: .now() + 60, repeating: 60)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.search(); self.ticks += 1
                if self.ticks % 10 == 0 { self.announce(alive: true) }
            }
            timer.resume()
        }
    }

    func refresh() { queue.async { [weak self] in self?.search() } }
    func stop() {
        queue.async { [self] in
            if fd >= 0 { announce(alive: false) }
            timer?.cancel(); timer = nil; source?.cancel(); source = nil; fd = -1
            receive = nil; failure = nil
        }
    }

    private func send(_ text: String, to ip: String = "239.255.255.250", port: UInt16 = 1900) {
        guard fd >= 0 else { return }
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = port.bigEndian; destination.sin_addr.s_addr = inet_addr(ip)
        let bytes = Array(text.utf8)
        let count = Self.address(&destination) { sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        if count != bytes.count { failure?(error()) }
    }

    private func multicast(_ make: (String) -> String) {
        guard fd >= 0 else { return }
        for interface in interfaces {
            var ip = in_addr(s_addr: interface.bits)
            guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ip, socklen_t(MemoryLayout<in_addr>.size)) == 0 else {
                failure?(error()); continue
            }
            send(make(interface.address))
        }
    }
    private func search() {
        multicast { _ in
            "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(UPnP.renderer)\r\n\r\n"
        }
    }
    private func announce(alive: Bool) {
        for target in targets {
            multicast { ip in
                "NOTIFY * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nNT: \(target)\r\nNTS: ssdp:\(alive ? "alive" : "byebye")\r\nUSN: \(usn(target))\r\n" +
                (alive ? "CACHE-CONTROL: max-age=1800\r\nLOCATION: \(location(ip))\r\nSERVER: \(UPnP.agent)\r\n" : "") + "\r\n"
            }
        }
    }

    static func advertisement(_ line: String, fields: [String: String], peer: String) throws -> Advertisement? {
        guard line == "HTTP/1.1 200 OK" || line == "NOTIFY * HTTP/1.1",
              let usn = fields["usn"], usn.hasPrefix("uuid:"), usn.count < 256 else { return nil }
        let id = String(usn.components(separatedBy: "::")[0])
        if fields["nts"] == "ssdp:byebye" { return Advertisement(id: id, location: nil, peer: peer, maxAge: 0, removed: true) }
        let target = fields["nt"] ?? fields["st"] ?? ""
        guard target.hasPrefix("urn:schemas-upnp-org:device:MediaRenderer:"),
              let location = fields["location"],
              let control = fields["cache-control"]?.lowercased(),
              let part = control.split(separator: ",").first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("max-age=") }),
              let age = TimeInterval(part.split(separator: "=").last?.trimmingCharacters(in: .whitespaces) ?? ""), age > 0 else { return nil }
        return Advertisement(id: id, location: try UPnP.url(location, host: peer), peer: peer,
                             maxAge: min(age, 1800), removed: false)
    }

    private func read() {
        var buffer = [UInt8](repeating: 0, count: 8192), peer = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = Self.address(&peer) { recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &length) }
        guard count > 0, count < buffer.count else {
            if count < 0 && errno != EAGAIN && errno != EINTR { failure?(error()) }
            return
        }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &peer.sin_addr, &text, socklen_t(text.count)) != nil else { return }
        let ip = String(cString: text)
        guard let local = UPnP.localAddress(for: ip, interfaces: interfaces),
              let packet = String(bytes: buffer.prefix(count), encoding: .utf8) else { return }
        do {
            let (line, fields) = try UPnP.headers(packet)
            if line == "M-SEARCH * HTTP/1.1", fields["man"] == "\"ssdp:discover\"",
               let target = fields["st"], let mx = fields["mx"].flatMap(Int.init), mx > 0 {
                // Bound multicast amplification and delayed work independently of sender input.
                if Date().timeIntervalSince(replyWindow) > 1 { replyWindow = Date(); replies = 0 }
                guard replies < 20 else { return }
                replies += 1
                let matching = target == "ssdp:all" ? targets : targets.filter { $0 == target }
                let replyPort = UInt16(bigEndian: peer.sin_port)
                queue.asyncAfter(deadline: .now() + Double.random(in: 0...Double(min(mx, 5)))) { [weak self] in
                    guard let self, self.fd >= 0 else { return }
                    for target in matching {
                        self.send("HTTP/1.1 200 OK\r\nCACHE-CONTROL: max-age=1800\r\nDATE: \(UPnP.httpDate())\r\nEXT:\r\nLOCATION: \(self.location(local))\r\nSERVER: \(UPnP.agent)\r\nST: \(target)\r\nUSN: \(self.usn(target))\r\n\r\n", to: ip, port: replyPort)
                    }
                }
            } else if let advertisement = try Self.advertisement(line, fields: fields, peer: ip) {
                receive?(advertisement)
            }
        } catch { NSLog("Muse UPnP SSDP: %@", error.localizedDescription) }
    }
}
