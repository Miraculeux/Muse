import Foundation

actor UPnPServer {
    let udn: String
    let name: String
    private(set) var catalog = UPnPCatalog()
    private(set) var updateID: UInt32 = 0
    private var revision: UInt64 = 0
    private var port: UInt16 = 0
    private var enabled = true
    private var subscriptions: [String: Subscription] = [:]
    private let artwork = NSCache<NSURL, NSData>()

    private struct Subscription {
        let callback: URL
        let peer, service: String
        var expires: Date
        var sequence: UInt32 = 0
        var pending: Task<Void, Never>?
        var ready = false
        var dirty = false
    }
    init(udn: String, name: String) {
        self.udn = udn; self.name = name
        artwork.countLimit = 64; artwork.totalCostLimit = 16 * 1024 * 1024
    }
    func setPort(_ port: UInt16) { self.port = port }
    func update(_ songs: [Song]) async {
        revision &+= 1; let token = revision
        let work = Task.detached(priority: .utility) { try UPnPCatalog(songs: songs) }
        let next: UPnPCatalog
        do {
            next = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } catch is CancellationError { return }
        catch { NSLog("Muse UPnP catalog: %@", error.localizedDescription); return }
        guard enabled, revision == token, !Task.isCancelled else { return }
        catalog = next; updateID &+= 1; artwork.removeAllObjects()
        for sid in Array(subscriptions.keys) where subscriptions[sid]?.service == "content" { notify(sid) }
    }
    func stop() {
        enabled = false; revision &+= 1
        subscriptions.values.forEach { $0.pending?.cancel() }; subscriptions.removeAll()
        catalog = UPnPCatalog(); artwork.removeAllObjects()
    }
    func metadata(_ song: Song, base: URL, mime: String) throws -> (URL, String) {
        guard enabled, let item = catalog.objects[UPnPCatalog.id(song)], item.song != nil,
              UPnPCatalog.aliases(song).contains(mime) else { throw UPnP.Fault(code: 701, text: "Track is not shared") }
        return (catalog.resource(song, base: base, mime: mime), catalog.didl([item], base: base, mime: mime))
    }

    func handle(_ request: UPnPRequest) async -> UPnPResponse {
        guard enabled, port != 0 else { return UPnPResponse(status: 503) }
        do {
            guard let components = URLComponents(string: request.path),
                  let ip = UPnP.localAddress(for: request.peer, interfaces: try UPnP.interfaces()),
                  let base = URL(string: "http://\(ip):\(port)/") else { return UPnPResponse(status: 400) }
            let path = components.path
            if request.method == "GET" || request.method == "HEAD" {
                switch path {
                case "/upnp/device.xml": return .xml(UPnPDescription.device(udn: udn, name: name))
                case "/upnp/content.xml": return .xml(UPnPDescription.scpd(content: true))
                case "/upnp/connection.xml": return .xml(UPnPDescription.scpd(content: false))
                default: break
                }
                let parts = path.split(separator: "/")
                guard parts.count == 3, parts[0] == "upnp", ["media", "art"].contains(parts[1]) else {
                    return UPnPResponse(status: 404)
                }
                let id = (String(parts[2]) as NSString).deletingPathExtension
                guard let song = catalog.objects[id]?.song, id == UPnPCatalog.id(song) else { return UPnPResponse(status: 404) }
                if parts[1] == "art" {
                    guard parts[2].hasSuffix(".png"), let cover = song.cover else { return UPnPResponse(status: 404) }
                    let data: Data
                    if let cached = artwork.object(forKey: cover as NSURL) { data = cached as Data }
                    else {
                        data = try RemoteLibrary.thumbnail(cover)
                        artwork.setObject(data as NSData, forKey: cover as NSURL, cost: data.count)
                    }
                    return UPnPResponse(headers: ["Content-Type": "image/png"], body: data)
                }
                let ext = song.sacd == nil ? song.url.pathExtension.lowercased() : "dsf"
                guard parts[2] == "\(id).\(ext)", let defaultMime = UPnPCatalog.mime(song) else { return UPnPResponse(status: 404) }
                let mime = components.queryItems?.first(where: { $0.name == "mime" })?.value ?? defaultMime
                guard UPnPCatalog.aliases(song).contains(mime) else { return UPnPResponse(status: 400) }
                if request.headers["timeseekrange.dlna.org"] != nil { return UPnPResponse(status: 406) }
                let activity = PlaybackActivity(begin: {
                    ProcessInfo.processInfo.beginActivity(options: $0, reason: "Preparing UPnP audio")
                })
                activity.setActive(true)
                defer { activity.setActive(false) }
                let asset: SACDAsset?
                if let track = song.sacd { asset = try await SACD.materialize(track, from: song.url) } else { asset = nil }
                try Task.checkCancellation()
                guard enabled, catalog.objects[id]?.song == song else { return UPnPResponse(status: 404) }
                var response = try UPnPResponse.media(asset?.url ?? song.url, mime: mime, request: request)
                response.asset = asset
                if let mode = request.headers["transfermode.dlna.org"] {
                    guard ["Streaming", "Interactive", "Background"].contains(mode) else { return UPnPResponse(status: 406) }
                    response.headers["transferMode.dlna.org"] = mode
                }
                return response
            }
            let parts = path.split(separator: "/")
            guard parts.count == 3, parts[0] == "upnp", ["content", "connection"].contains(parts[1]) else { return UPnPResponse(status: 404) }
            let service = String(parts[1])
            if parts[2] == "event" { return try subscription(request, service: service) }
            guard parts[2] == "control", request.method == "POST" else {
                return UPnPResponse(status: 405, headers: ["Allow": "GET, HEAD, POST, SUBSCRIBE, UNSUBSCRIBE"])
            }
            let type = service == "content" ? UPnP.content : UPnP.connection
            do {
                let xml = try UPnPXML.parse(request.body)
                guard let action = xml.child("Body")?.children.first,
                      request.headers["soapaction"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) == "\(type)#\(action.name)" else {
                    throw UPnP.Fault(code: 401, text: "Invalid action")
                }
                let values = try control(action, content: service == "content", base: base)
                return .xml(UPnP.response(action.name, service: type, values: values))
            } catch let fault as UPnP.Fault { return .xml(UPnP.fault(fault), status: 500) }
        } catch is CancellationError {
            return UPnPResponse(status: 503)
        } catch {
            NSLog("Muse UPnP server: %@", error.localizedDescription)
            return UPnPResponse(status: (error as? UPnP.Fault)?.code == 404 ? 404 : 500)
        }
    }

    private func control(_ action: UPnPXML.Node, content: Bool, base: URL) throws -> [(String, String)] {
        if content {
            switch action.name {
            case "GetSearchCapabilities": return [("SearchCaps", UPnPCatalog.fields.joined(separator: ","))]
            case "GetSortCapabilities": return [("SortCaps", UPnPCatalog.fields.joined(separator: ","))]
            case "GetSystemUpdateID": return [("Id", "\(updateID)")]
            case "Browse", "Search":
                return try catalog.browse(action, base: base, search: action.name == "Search") + [("UpdateID", "\(updateID)")]
            default: break
            }
        } else {
            switch action.name {
            case "GetProtocolInfo": return [("Source", UPnPCatalog.protocols), ("Sink", "")]
            case "GetCurrentConnectionIDs": return [("ConnectionIDs", "0")]
            case "GetCurrentConnectionInfo":
                guard action.value("ConnectionID") == "0" else { throw UPnP.Fault(code: 706, text: "Invalid connection reference") }
                return [("RcsID", "-1"), ("AVTransportID", "-1"), ("ProtocolInfo", ""), ("PeerConnectionManager", ""),
                        ("PeerConnectionID", "-1"), ("Direction", "Output"), ("Status", "OK")]
            default: break
            }
        }
        throw UPnP.Fault(code: 401, text: "Invalid action")
    }

    private func subscription(_ request: UPnPRequest, service: String) throws -> UPnPResponse {
        let expired = subscriptions.filter { $0.value.expires <= Date() }.map(\.key)
        for sid in expired { subscriptions.removeValue(forKey: sid)?.pending?.cancel() }
        let headers = request.headers
        if request.method == "UNSUBSCRIBE" {
            guard let sid = headers["sid"], headers["callback"] == nil, headers["nt"] == nil,
                  let current = subscriptions[sid], current.peer == request.peer, current.service == service else {
                return UPnPResponse(status: 412)
            }
            subscriptions.removeValue(forKey: sid)?.pending?.cancel()
            return UPnPResponse()
        }
        guard request.method == "SUBSCRIBE" else { return UPnPResponse(status: 405, headers: ["Allow": "SUBSCRIBE, UNSUBSCRIBE"]) }
        let timeout: Int
        if let text = headers["timeout"], text != "Second-infinite" {
            guard text.hasPrefix("Second-"), let seconds = Int(text.dropFirst(7)), seconds > 0 else { return UPnPResponse(status: 412) }
            timeout = min(1800, max(30, seconds))
        } else { timeout = 1800 }
        if let sid = headers["sid"] {
            guard headers["callback"] == nil, headers["nt"] == nil, var current = subscriptions[sid],
                  current.peer == request.peer, current.service == service else { return UPnPResponse(status: 412) }
            current.expires = Date().addingTimeInterval(Double(timeout)); subscriptions[sid] = current
            return UPnPResponse(headers: ["SID": sid, "TIMEOUT": "Second-\(timeout)"])
        }
        guard headers["nt"] == "upnp:event", let callback = headers["callback"],
              callback.first == "<", callback.last == ">", subscriptions.count < 32 else { return UPnPResponse(status: 412) }
        let url: URL
        do { url = try UPnP.url(String(callback.dropFirst().dropLast()), host: request.peer) }
        catch { NSLog("Muse UPnP callback: %@", error.localizedDescription); return UPnPResponse(status: 412) }
        let sid = "uuid:" + UUID().uuidString.lowercased()
        subscriptions[sid] = Subscription(callback: url, peer: request.peer, service: service, expires: Date().addingTimeInterval(Double(timeout)))
        return UPnPResponse(headers: ["SID": sid, "TIMEOUT": "Second-\(timeout)"],
                            afterSend: { Task { await self.beginEvents(sid) } })
    }

    private func beginEvents(_ sid: String) {
        guard subscriptions[sid] != nil else { return }
        subscriptions[sid]?.ready = true
        notify(sid)
    }
    private func notify(_ sid: String) {
        guard var subscription = subscriptions[sid] else { return }
        guard subscription.expires > Date() else { subscriptions.removeValue(forKey: sid)?.pending?.cancel(); return }
        guard subscription.ready, subscription.pending == nil else {
            subscription.dirty = true; subscriptions[sid] = subscription; return
        }
        let values = subscription.service == "content" ? [("SystemUpdateID", "\(updateID)")] :
            [("SourceProtocolInfo", UPnPCatalog.protocols), ("SinkProtocolInfo", ""), ("CurrentConnectionIDs", "0")]
        var request = URLRequest(url: subscription.callback)
        request.httpMethod = "NOTIFY"
        for (key, value) in [("Content-Type", "text/xml; charset=\"utf-8\""), ("NT", "upnp:event"), ("NTS", "upnp:propchange"),
                             ("SID", sid), ("SEQ", "\(subscription.sequence)")] { request.setValue(value, forHTTPHeaderField: key) }
        request.httpBody = Data(("<e:propertyset xmlns:e=\"urn:schemas-upnp-org:event-1-0\">" +
            values.map { "<e:property><\($0.0)>\(UPnP.escape($0.1))</\($0.0)></e:property>" }.joined() + "</e:propertyset>").utf8)
        subscription.sequence = subscription.sequence == .max ? 1 : subscription.sequence + 1
        subscription.dirty = false
        subscription.pending = Task {
            do {
                try Task.checkCancellation()
                let (_, response) = try await UPnPClient.request(request)
                guard response.statusCode == 200 else { throw UPnP.Fault(code: response.statusCode, text: "Event delivery failed") }
            } catch is CancellationError {
            } catch { NSLog("Muse UPnP event: %@", error.localizedDescription) }
            self.eventFinished(sid)
        }
        subscriptions[sid] = subscription
    }
    private func eventFinished(_ sid: String) {
        guard let subscription = subscriptions[sid] else { return }
        subscriptions[sid]?.pending = nil
        if subscription.dirty { notify(sid) }
    }
}
