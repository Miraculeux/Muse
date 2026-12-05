import Foundation
import Darwin

enum UPnP {
    static let server = "urn:schemas-upnp-org:device:MediaServer:1"
    static let renderer = "urn:schemas-upnp-org:device:MediaRenderer:1"
    static let content = "urn:schemas-upnp-org:service:ContentDirectory:1"
    static let connection = "urn:schemas-upnp-org:service:ConnectionManager:1"
    static let transport = "urn:schemas-upnp-org:service:AVTransport:1"
    static let rendering = "urn:schemas-upnp-org:service:RenderingControl:1"
    static let agent = "macOS/27 UPnP/1.0 Muse/1.0"
    private static let dateFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter
    }()
    static func httpDate(_ date: Date = Date()) -> String { dateFormat.string(from: date) }
    static func parseHTTPDate(_ text: String) -> Date? { dateFormat.date(from: text) }

    struct Fault: LocalizedError {
        let code: Int
        let text: String
        var errorDescription: String? { "UPnP \(code): \(text)" }
    }

    static func escape(_ text: String) -> String {
        let valid = text.unicodeScalars.filter {
            [0x9, 0xa, 0xd].contains($0.value) || (0x20...0xd7ff).contains($0.value) ||
                (0xe000...0xfffd).contains($0.value) || (0x10000...0x10ffff).contains($0.value)
        }
        return String(String.UnicodeScalarView(valid)).replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func envelope(_ body: String) -> Data {
        Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>\(body)</s:Body></s:Envelope>
        """.utf8)
    }

    static func response(_ action: String, service: String, values: [(String, String)]) -> Data {
        envelope("<u:\(action)Response xmlns:u=\"\(service)\">" +
                 values.map { "<\($0.0)>\(escape($0.1))</\($0.0)>" }.joined() + "</u:\(action)Response>")
    }

    static func fault(_ fault: Fault) -> Data {
        envelope("""
        <s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring><detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0"><errorCode>\(fault.code)</errorCode><errorDescription>\(escape(fault.text))</errorDescription></UPnPError></detail></s:Fault>
        """)
    }

    static func time(_ seconds: Double) -> String {
        let n = seconds.isFinite ? Int(max(0, min(seconds, Double(Int32.max)))) : 0
        return String(format: "%d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }

    static func seconds(_ text: String) -> Double? {
        let parts = text.split(separator: ":")
        guard parts.count == 3, let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
              h.isFinite, m.isFinite, s.isFinite, h >= 0, (0..<60).contains(m), (0..<60).contains(s) else { return nil }
        let seconds = h * 3600 + m * 60 + s
        return seconds.isFinite ? seconds : nil
    }

    static func boolean(_ text: String) throws -> Bool {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "1", "true", "yes": return true
        case "0", "false", "no": return false
        default: throw Fault(code: 402, text: "Invalid boolean value")
        }
    }

    static func volumeDB(_ text: String) throws -> Double {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              (-32767...32767).contains(value) else {
            throw Fault(code: 402, text: "Invalid VolumeDB value")
        }
        return Double(value) / 256
    }

    static func mime(_ url: URL) -> String? {
        switch url.pathExtension.lowercased() {
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "aif", "aiff": return "audio/x-aiff"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "dsf": return "audio/x-dsf"
        case "dff": return "audio/x-dff"
        default: return nil
        }
    }

    static let features = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
    static func protocolInfo(_ mime: String) -> String { "http-get:*:\(mime):\(features)" }

    static func headers(_ text: String) throws -> (String, [String: String]) {
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first, !first.isEmpty else { throw Fault(code: 400, text: "Invalid headers") }
        var fields: [String: String] = [:]
        let punctuation = Set("!#$%&'*+-.^_`|~".utf8)
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":"), line.first != " ", line.first != "\t" else {
                throw Fault(code: 400, text: "Invalid header")
            }
            let key = String(line[..<colon]).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.utf8.allSatisfy({
                (97...122).contains($0) || (48...57).contains($0) || punctuation.contains($0)
            }), value.utf8.allSatisfy({ $0 == 9 || $0 >= 32 && $0 != 127 }) else {
                throw Fault(code: 400, text: "Invalid header")
            }
            guard fields.updateValue(value, forKey: key) == nil else { throw Fault(code: 400, text: "Duplicate header") }
        }
        return (first, fields)
    }

    struct Interface: Equatable {
        let address: String
        let bits: UInt32
        let mask: UInt32
    }

    static func interfaces() throws -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { throw POSIXError(.ENETDOWN) }
        defer { freeifaddrs(list) }
        var result: [Interface] = [], entry = list
        while let p = entry {
            let item = p.pointee; entry = item.ifa_next
            guard Int32(item.ifa_flags) & IFF_UP != 0, let addr = item.ifa_addr, let mask = item.ifa_netmask,
                  addr.pointee.sa_family == AF_INET else { continue }
            let a = UnsafeRawPointer(addr).load(as: sockaddr_in.self).sin_addr
            var address = a, text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address, &text, socklen_t(text.count)) != nil else { continue }
            result.append(Interface(address: String(cString: text), bits: a.s_addr,
                mask: UnsafeRawPointer(mask).load(as: sockaddr_in.self).sin_addr.s_addr))
        }
        return result
    }

    static func localAddress(for peer: String, interfaces: [Interface]) -> String? {
        var address = in_addr()
        guard inet_pton(AF_INET, peer, &address) == 1 else { return nil }
        let host = UInt32(bigEndian: address.s_addr)
        guard host != 0, host < 0xe0000000, host != 0xffffffff else { return nil }
        return interfaces.first { address.s_addr & $0.mask == $0.bits & $0.mask }?.address
    }

    static func url(_ text: String, relativeTo base: URL? = nil, host: String) throws -> URL {
        guard let url = URL(string: text, relativeTo: base)?.absoluteURL,
              url.scheme == "http", url.host == host, url.user == nil, url.password == nil,
              url.fragment == nil, (1...65535).contains(url.port ?? 80) else {
            throw Fault(code: 402, text: "Non-local or invalid resource URL")
        }
        return url
    }
}

final class UPnPXML: NSObject, XMLParserDelegate {
    final class Node {
        let name: String
        let attributes: [String: String]
        var text = ""
        var children: [Node] = []
        init(_ name: String, _ attributes: [String: String]) { self.name = name; self.attributes = attributes }
        func child(_ name: String) -> Node? { children.first { $0.name == name } }
        func value(_ name: String) -> String { child(name)?.text ?? "" }
        func descendants(_ name: String) -> [Node] {
            (self.name == name ? [self] : []) + children.flatMap { $0.descendants(name) }
        }
    }
    private var stack: [Node] = []
    private var root: Node?
    private var count = 0
    static func parse(_ data: Data) throws -> Node {
        guard data.count <= 2 * 1024 * 1024,
              let text = String(data: data, encoding: .utf8),
              !text.localizedCaseInsensitiveContains("<!DOCTYPE"),
              !text.localizedCaseInsensitiveContains("<!ENTITY") else {
            throw UPnP.Fault(code: 402, text: "Invalid XML")
        }
        let delegate = UPnPXML(), parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else { throw UPnP.Fault(code: 402, text: "Invalid XML") }
        return root
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String]) {
        count += 1
        guard count <= 50000, stack.count < 32 else { parser.abortParsing(); return }
        let node = Node(String(elementName.split(separator: ":").last ?? ""), attributeDict)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        stack.last?.text += String(decoding: CDATABlock, as: UTF8.self)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
}

private final class UPnPRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum UPnPClient {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.urlCache = nil; configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: UPnPRedirects(), delegateQueue: nil)
    }()

    static func request(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in stream {
            guard data.count < 2 * 1024 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (data, response)
    }

    static func action(_ name: String, service: String, url: URL, arguments: [(String, String)] = []) async throws -> UPnPXML.Node {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(name)\"", forHTTPHeaderField: "SOAPAction")
        request.httpBody = UPnP.envelope("<u:\(name) xmlns:u=\"\(service)\">" +
            arguments.map { "<\($0.0)>\(UPnP.escape($0.1))</\($0.0)>" }.joined() + "</u:\(name)>")
        let (data, response) = try await self.request(request)
        let xml = try UPnPXML.parse(data)
        if let fault = xml.descendants("UPnPError").first {
            throw UPnP.Fault(code: Int(fault.value("errorCode")) ?? 501, text: fault.value("errorDescription"))
        }
        guard response.statusCode == 200, let result = xml.descendants(name + "Response").first else {
            throw UPnP.Fault(code: response.statusCode, text: "Invalid SOAP response")
        }
        return result
    }
}
