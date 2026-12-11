import Foundation
import Network

struct UPnPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    let peer: String
}

struct UPnPResponse {
    var status = 200
    var headers: [String: String] = [:]
    var body = Data()
    var file: URL?
    var offset: UInt64 = 0
    var length: UInt64?
    var asset: SACDAsset?
    var afterSend: (@Sendable () -> Void)?

    static func xml(_ data: Data, status: Int = 200) -> Self {
        Self(status: status, headers: ["Content-Type": "text/xml; charset=\"utf-8\""], body: data)
    }

    static func media(_ url: URL, mime: String, request: UPnPRequest) throws -> Self {
        var resource = url
        resource.removeAllCachedResourceValues()
        let attributes: URLResourceValues
        do {
            attributes = try resource.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            throw UPnP.Fault(code: 404, text: "File unavailable")
        }
        guard attributes.isRegularFile == true, let size = attributes.fileSize, size >= 0 else {
            throw UPnP.Fault(code: 404, text: "File unavailable")
        }
        let total = UInt64(size)
        var result = Self(headers: ["Content-Type": mime, "Accept-Ranges": "bytes",
            "contentFeatures.dlna.org": UPnP.features, "transferMode.dlna.org": "Streaming"],
                          file: url, length: total)
        if let modified = attributes.contentModificationDate {
            let etag = "\"\(String(total, radix: 16))-\(String(modified.timeIntervalSince1970.bitPattern, radix: 16))\""
            result.headers["ETag"] = etag
            result.headers["Last-Modified"] = UPnP.httpDate(modified)
            if let condition = request.headers["if-none-match"],
               condition == "*" || condition.split(separator: ",").contains(where: {
                   let tag = $0.trimmingCharacters(in: .whitespaces)
                   return tag == etag || tag == "W/\(etag)"
               }) {
                return Self(status: 304, headers: ["ETag": etag])
            }
            if let condition = request.headers["if-range"], condition != etag {
                guard let date = UPnP.parseHTTPDate(condition), floor(modified.timeIntervalSince1970) == date.timeIntervalSince1970 else {
                    return result
                }
            }
        } else if request.headers["if-range"] != nil { return result }
        if request.method == "GET", let range = request.headers["range"] {
            guard range.prefix(6).lowercased() == "bytes=", !range.contains(",") else { return result }
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2, total > 0 else { return unsatisfied(total) }
            let start: UInt64, end: UInt64
            if parts[0].isEmpty {
                guard let suffix = UInt64(parts[1]), suffix > 0 else { return unsatisfied(total) }
                start = total - min(total, suffix); end = total - 1
            } else {
                guard let value = UInt64(parts[0]), value < total else { return unsatisfied(total) }
                start = value
                if parts[1].isEmpty { end = total - 1 }
                else {
                    guard let value = UInt64(parts[1]), value >= start else { return unsatisfied(total) }
                    end = min(value, total - 1)
                }
            }
            result.status = 206; result.offset = start; result.length = end - start + 1
            result.headers["Content-Range"] = "bytes \(start)-\(end)/\(total)"
        }
        return result
    }
    private static func unsatisfied(_ total: UInt64) -> Self {
        Self(status: 416, headers: ["Content-Range": "bytes */\(total)"])
    }
}

final class UPnPHTTP: @unchecked Sendable {
    typealias Handler = @Sendable (UPnPRequest) async -> UPnPResponse
    private let queue = DispatchQueue(label: "Muse.UPnP.HTTP", qos: .utility)
    private var listener: NWListener?
    private var clients: [UUID: Client] = [:]
    private var stopped = false

    func start(handler: @escaping Handler, ready: @escaping @Sendable (UInt16) -> Void,
               failure: @escaping @Sendable (Error) -> Void) throws {
        let listener = try NWListener(using: .tcp)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !self.stopped else { return }
            switch state {
            case .ready:
                if let port = listener?.port { ready(port.rawValue) }
            case .waiting(let error), .failed(let error): failure(error)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped, self.clients.count < 32,
                  case .hostPort(let host, _) = connection.endpoint else { connection.cancel(); return }
            do {
                let peer = "\(host)"
                guard UPnP.localAddress(for: peer, interfaces: try UPnP.interfaces()) != nil else {
                    connection.cancel(); return
                }
                let id = UUID()
                let client = Client(connection, peer: peer, queue: self.queue, handler: handler) { [weak self] in
                    self?.clients[id] = nil
                }
                self.clients[id] = client; client.start()
            } catch { connection.cancel(); failure(error) }
        }
        listener.start(queue: queue)
    }

    func stop() {
        queue.async { [self] in
            stopped = true; listener?.cancel(); listener = nil
            let active = Array(clients.values)
            active.forEach { $0.stop() }; clients.removeAll()
        }
    }

    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        let peer: String
        let queue: DispatchQueue
        let handler: Handler
        let done: () -> Void
        var bytes = Data()
        var parsed: (String, String, [String: String], Int)?
        var task: Task<Void, Never>?
        var timer: DispatchSourceTimer?
        var file: FileHandle?
        var asset: SACDAsset?
        var remaining: UInt64 = 0
        var activity: NSObjectProtocol?
        var stopped = false

        init(_ connection: NWConnection, peer: String, queue: DispatchQueue, handler: @escaping Handler, done: @escaping () -> Void) {
            self.connection = connection; self.peer = peer; self.queue = queue; self.handler = handler; self.done = done
        }
        func start() {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            self.timer = timer
            timer.setEventHandler { [weak self] in self?.stop() }
            timer.schedule(deadline: .now() + 15); timer.resume()
            connection.start(queue: queue); read()
        }
        func stop() {
            guard !stopped else { return }
            stopped = true; task?.cancel(); task = nil
            timer?.cancel(); timer = nil
            if let file {
                do { try file.close() } catch { NSLog("Muse UPnP: %@", error.localizedDescription) }
                self.file = nil
            }
            if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
            asset = nil
            connection.cancel(); done()
        }
        func read() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, complete, error in
                guard let self, !self.stopped else { return }
                guard error == nil, let data, !data.isEmpty else { self.stop(); return }
                self.bytes.append(data)
                do {
                    if self.parsed == nil {
                        guard let end = self.bytes.range(of: Data("\r\n\r\n".utf8)) else {
                            guard self.bytes.count <= 16384, !complete else { throw UPnP.Fault(code: 400, text: "Headers too large") }
                            self.read(); return
                        }
                        guard end.upperBound <= 16384, let text = String(data: self.bytes[..<end.lowerBound], encoding: .utf8) else {
                            throw UPnP.Fault(code: 400, text: "Invalid headers")
                        }
                        let (line, fields) = try UPnP.headers(text)
                        let parts = line.split(separator: " ")
                        guard parts.count == 3, ["HTTP/1.0", "HTTP/1.1"].contains(String(parts[2])),
                              parts[1].hasPrefix("/"), !parts[1].contains("#"), fields["transfer-encoding"] == nil,
                              let length = Int(fields["content-length"] ?? "0"), (0...262144).contains(length) else {
                            throw UPnP.Fault(code: 400, text: "Invalid request")
                        }
                        self.parsed = (String(parts[0]), String(parts[1]), fields, length)
                        self.bytes.removeSubrange(..<end.upperBound)
                    }
                    guard let (method, path, fields, length) = self.parsed else { return }
                    if self.bytes.count < length {
                        guard !complete else { throw UPnP.Fault(code: 400, text: "Truncated request") }
                        self.read(); return
                    }
                    guard self.bytes.count == length else { throw UPnP.Fault(code: 400, text: "Pipelining not supported") }
                    let request = UPnPRequest(method: method, path: path, headers: fields, body: self.bytes, peer: self.peer)
                    self.timer?.schedule(deadline: .now() + 300)
                    self.task = Task { [weak self] in
                        guard let self else { return }
                        let response = await self.handler(request)
                        guard !Task.isCancelled else { return }
                        self.queue.async { [weak self] in self?.respond(response, head: method == "HEAD") }
                    }
                } catch {
                    NSLog("Muse UPnP HTTP: %@", error.localizedDescription)
                    self.respond(UPnPResponse(status: 400), head: false)
                }
            }
        }
        func respond(_ response: UPnPResponse, head: Bool) {
            guard !stopped else { return }
            var response = response
            if let url = response.file, !head {
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    self.file = handle
                    asset = response.asset
                    try handle.seek(toOffset: response.offset)
                    remaining = response.length ?? 0
                    activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Serving UPnP audio")
                } catch {
                    NSLog("Muse UPnP file: %@", error.localizedDescription)
                    response = UPnPResponse(status: 404)
                    if let file { do { try file.close() } catch { NSLog("Muse UPnP close: %@", error.localizedDescription) } }
                    file = nil
                }
            }
            if response.status != 304 { response.headers["Content-Length"] = "\(response.length ?? UInt64(response.body.count))" }
            response.headers["Connection"] = "close"
            response.headers["Server"] = UPnP.agent
            response.headers["Date"] = UPnP.httpDate()
            response.headers["EXT"] = ""
            let reasons = [200: "OK", 206: "Partial Content", 304: "Not Modified", 400: "Bad Request", 404: "Not Found", 406: "Not Acceptable",
                           405: "Method Not Allowed", 412: "Precondition Failed", 416: "Range Not Satisfiable",
                           500: "Internal Server Error", 503: "Service Unavailable"]
            let header = "HTTP/1.1 \(response.status) \(reasons[response.status] ?? "Error")\r\n" +
                response.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
            let first = Data(header.utf8) + (head ? Data() : response.body)
            let afterSend = response.afterSend
            send(first) { [weak self] in
                guard let self else { return }
                afterSend?()
                if head || self.file == nil { self.stop() } else { self.sendFile() }
            }
        }
        func send(_ data: Data, next: @escaping () -> Void) {
            timer?.schedule(deadline: .now() + 30)
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self, !self.stopped else { return }
                if let error { NSLog("Muse UPnP send: %@", error.localizedDescription); self.stop() }
                else { next() }
            })
        }
        func sendFile() {
            guard remaining > 0, let file else { stop(); return }
            do {
                guard let data = try file.read(upToCount: Int(min(remaining, 65536))), !data.isEmpty else {
                    throw UPnP.Fault(code: 500, text: "File truncated during transfer")
                }
                remaining -= UInt64(data.count)
                send(data) { [weak self] in self?.sendFile() }
            } catch { NSLog("Muse UPnP read: %@", error.localizedDescription); stop() }
        }
    }
}
