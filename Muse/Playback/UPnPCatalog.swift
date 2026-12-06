import Foundation

struct UPnPCatalog {
    struct Object {
        let id, parent, title: String
        let kind: String
        let song: Song?
        var reference: String?
        func field(_ key: String) -> String? {
            switch key {
            case "dc:title": return title
            case "upnp:class": return kind
            case "upnp:artist": return song?.artist
            case "upnp:album": return song?.album
            default: return nil
            }
        }
    }
    var objects: [String: Object] = [:]
    var children: [String: [String]] = [:]
    static let fields = ["dc:title", "upnp:artist", "upnp:album", "upnp:class"]
    static let mimes = ["audio/flac", "audio/x-flac", "audio/wav", "audio/x-wav", "audio/x-aiff",
                        "audio/mpeg", "audio/mp4", "audio/x-dsf", "audio/dsf", "audio/x-dff", "audio/dff"]
    static var protocols: String { mimes.map(UPnP.protocolInfo).joined(separator: ",") }
    static func id(_ song: Song) -> String { "t-" + RemoteLibrary.id(song.id).uuidString.lowercased() }
    static func mime(_ song: Song) -> String? { song.sacd == nil ? UPnP.mime(song.url) : "audio/x-dsf" }
    static func aliases(_ song: Song) -> [String] {
        guard let mime = mime(song) else { return [] }
        switch mime {
        case "audio/flac": return [mime, "audio/x-flac"]
        case "audio/wav": return [mime, "audio/x-wav"]
        case "audio/x-dsf": return [mime, "audio/dsf"]
        case "audio/x-dff": return [mime, "audio/dff"]
        default: return [mime]
        }
    }

    private mutating func add(_ object: Object) {
        objects[object.id] = object
        children[object.parent, default: []].append(object.id)
    }
    init() {
        add(Object(id: "0", parent: "-1", title: "Muse", kind: "object.container", song: nil))
        for (id, title) in [("tracks", "Tracks"), ("albums", "Albums"), ("artists", "Artists")] {
            add(Object(id: id, parent: "0", title: title, kind: "object.container", song: nil))
        }
    }
    init(songs: [Song]) throws {
        self.init()
        for (index, song) in songs.enumerated() {
            if index % 256 == 0 { try Task.checkCancellation() }
            guard song.url.isFileURL, Self.mime(song) != nil else { continue }
            let id = Self.id(song)
            guard objects[id] == nil else { continue }
            let item = Object(id: id, parent: "tracks", title: String(song.title.prefix(512)),
                              kind: "object.item.audioItem.musicTrack", song: song)
            add(item)
            let album = "a-" + RemoteLibrary.id(song.albumID).uuidString.lowercased()
            let artist = "p-" + RemoteLibrary.id(song.albumArtist.isEmpty ? song.artist : song.albumArtist).uuidString.lowercased()
            for (parent, group, title, kind) in [(album, "albums", song.album, "object.container.album.musicAlbum"),
                (artist, "artists", song.albumArtist.isEmpty ? song.artist : song.albumArtist, "object.container.person.musicArtist")] {
                if objects[parent] == nil {
                    add(Object(id: parent, parent: group, title: String(title.prefix(512)), kind: kind, song: nil))
                }
                add(Object(id: "\(parent)/\(id)", parent: parent, title: item.title, kind: item.kind, song: song, reference: id))
            }
        }
        for key in children.keys {
            try Task.checkCancellation()
            children[key]?.sort { lhs, rhs in
                guard let a = objects[lhs], let b = objects[rhs] else { return lhs < rhs }
                if let x = a.song, let y = b.song, key.hasPrefix("a-"), (x.albumDisc, x.number) != (y.albumDisc, y.number) {
                    return (x.albumDisc, x.number) < (y.albumDisc, y.number)
                }
                return (a.title.lowercased(), lhs) < (b.title.lowercased(), rhs)
            }
        }
    }

    func resource(_ song: Song, base: URL, mime: String? = nil) -> URL {
        let ext = song.sacd == nil ? song.url.pathExtension.lowercased() : "dsf"
        let url = base.appendingPathComponent("upnp/media/\(Self.id(song)).\(ext)")
        guard let mime else { return url }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "mime", value: mime)]
        return components.url!
    }

    func didl(_ items: [Object], base: URL, filter: String = "*", mime: String? = nil) -> String {
        let fields = Set(filter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        func wants(_ key: String) -> Bool {
            fields.contains("*") || fields.contains(key) || fields.contains(String(key.split(separator: ":").first ?? "") + ":*")
        }
        func element(_ name: String, _ value: String) -> String { "<\(name)>\(UPnP.escape(String(value.prefix(512))))</\(name)>" }
        let content = items.map { item -> String in
            let common = "id=\"\(UPnP.escape(item.id))\" parentID=\"\(UPnP.escape(item.parent))\" restricted=\"1\""
            let title = element("dc:title", item.title) + element("upnp:class", item.kind)
            guard let song = item.song else {
                let searchable = wants("@searchable") || wants("container@searchable") ? " searchable=\"1\"" : ""
                let count = wants("@childCount") || wants("container@childCount") ? " childCount=\"\(children[item.id]?.count ?? 0)\"" : ""
                return "<container \(common)\(searchable)\(count)>\(title)</container>"
            }
            var content = title
            for (key, value) in [("upnp:artist", song.artist), ("upnp:album", song.album), ("dc:creator", song.albumArtist),
                                 ("upnp:originalTrackNumber", "\(song.number)")] where wants(key) {
                content += element(key, value)
            }
            if song.cover != nil && wants("upnp:albumArtURI") {
                content += element("upnp:albumArtURI", base.appendingPathComponent("upnp/art/\(Self.id(song)).png").absoluteString)
            }
            if wants("res") || fields.contains(where: { $0.hasPrefix("res@") }) {
                for type in mime.map({ [$0] }) ?? Self.aliases(song) {
                    var attributes = "protocolInfo=\"\(UPnP.protocolInfo(type))\""
                    let rate = song.rate.isFinite ? UInt32(max(0, min(Double(UInt32.max), song.rate))) : 0
                    var values = [("duration", UPnP.time(song.duration)), ("sampleFrequency", "\(rate)"),
                                  ("nrAudioChannels", "\(song.channels)")]
                    if song.bitDepth > 0 { values.append(("bitsPerSample", "\(song.bitDepth)")) }
                    for (key, value) in values where wants("res") || wants("res@" + key) { attributes += " \(key)=\"\(value)\"" }
                    content += "<res \(attributes)>\(UPnP.escape(resource(song, base: base, mime: type).absoluteString))</res>"
                }
            }
            let reference = item.reference.map { " refID=\"\(UPnP.escape($0))\"" } ?? ""
            return "<item \(common)\(reference)>\(content)</item>"
        }.joined()
        return "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\">\(content)</DIDL-Lite>"
    }

    func browse(_ arguments: UPnPXML.Node, base: URL, search: Bool) throws -> [(String, String)] {
        let id = arguments.value(search ? "ContainerID" : "ObjectID")
        guard let object = objects[id] else { throw UPnP.Fault(code: 701, text: "No such object") }
        guard let start = UInt32(arguments.value("StartingIndex")), let count = UInt32(arguments.value("RequestedCount")) else {
            throw UPnP.Fault(code: 402, text: "Invalid pagination")
        }
        var items: [Object]
        if search {
            guard object.song == nil else { throw UPnP.Fault(code: 710, text: "No such container") }
            let predicate = try UPnPSearch(arguments.value("SearchCriteria")).parse()
            var ids = children[id] ?? [], i = 0
            while i < ids.count { ids.append(contentsOf: children[ids[i]] ?? []); i += 1 }
            items = ids.compactMap { objects[$0] }.filter { predicate.matches($0) }
        } else {
            switch arguments.value("BrowseFlag") {
            case "BrowseMetadata":
                guard start == 0 else { throw UPnP.Fault(code: 402, text: "Metadata StartingIndex must be zero") }
                items = [object]
            case "BrowseDirectChildren":
                guard object.song == nil else { throw UPnP.Fault(code: 710, text: "No such container") }
                items = (children[id] ?? []).compactMap { objects[$0] }
            default: throw UPnP.Fault(code: 402, text: "Invalid BrowseFlag")
            }
        }
        let sort = arguments.value("SortCriteria")
        if !sort.isEmpty {
            let keys = sort.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard keys.allSatisfy({ ["+", "-"].contains(String($0.prefix(1))) && Self.fields.contains(String($0.dropFirst())) }) else {
                throw UPnP.Fault(code: 709, text: "Unsupported sort criteria")
            }
            items.sort { a, b in
                for key in keys {
                    let left = (a.field(String(key.dropFirst())) ?? "").lowercased(), right = (b.field(String(key.dropFirst())) ?? "").lowercased()
                    if left != right { return key.first == "-" ? left > right : left < right }
                }
                return a.id < b.id
            }
        }
        let total = items.count
        let page = Array(items.dropFirst(Int(start)).prefix(count == 0 ? 256 : min(Int(count), 256)))
        return [("Result", didl(page, base: base, filter: arguments.value("Filter"))),
                ("NumberReturned", "\(page.count)"), ("TotalMatches", "\(total)")]
    }
}

private final class UPnPSearch {
    indirect enum Expression {
        case all, term(String, String, String), and(Expression, Expression), or(Expression, Expression)
        func matches(_ object: UPnPCatalog.Object) -> Bool {
            switch self {
            case .all: return true
            case let .and(a, b): return a.matches(object) && b.matches(object)
            case let .or(a, b): return a.matches(object) || b.matches(object)
            case let .term(key, operation, value):
                let field = object.field(key)?.lowercased(), value = value.lowercased()
                if operation == "exists" { return (field != nil) == (value == "true") }
                guard let field else { return false }
                switch operation {
                case "=": return field == value
                case "!=": return field != value
                case "<": return field < value
                case "<=": return field <= value
                case ">": return field > value
                case ">=": return field >= value
                case "contains": return field.contains(value)
                case "doesNotContain": return !field.contains(value)
                case "derivedfrom": return field == value || field.hasPrefix(value + ".")
                default: return false
                }
            }
        }
    }
    private let text: [Character]
    private var index = 0
    private var depth = 0
    private var nodes = 0
    init(_ text: String) { self.text = Array(text) }
    private func invalid() -> UPnP.Fault { UPnP.Fault(code: 708, text: "Unsupported or invalid search criteria") }
    private func space() { while index < text.count && text[index].isWhitespace { index += 1 } }
    private func token() -> String {
        space(); let start = index
        while index < text.count && !text[index].isWhitespace && !["(", ")", "\""].contains(text[index]) { index += 1 }
        return String(text[start..<index])
    }
    func parse() throws -> Expression {
        guard text.count <= 4096 else { throw invalid() }
        space()
        if index < text.count, text[index] == "*" {
            index += 1; space(); guard index == text.count else { throw invalid() }; return .all
        }
        let result = try expression()
        space(); guard index == text.count else { throw invalid() }
        return result
    }
    private func expression() throws -> Expression {
        var result = try conjunction()
        while true {
            let saved = index
            if token() != "or" { index = saved; return result }
            result = .or(result, try conjunction())
        }
    }
    private func conjunction() throws -> Expression {
        var result = try term()
        while true {
            let saved = index
            if token() != "and" { index = saved; return result }
            result = .and(result, try term())
        }
    }
    private func term() throws -> Expression {
        space(); depth += 1; nodes += 1
        defer { depth -= 1 }
        guard depth <= 16, nodes <= 128, index < text.count else { throw invalid() }
        if text[index] == "(" {
            index += 1; let result = try expression(); space()
            guard index < text.count, text[index] == ")" else { throw invalid() }
            index += 1; return result
        }
        let field = token(), operation = token()
        guard UPnPCatalog.fields.contains(field),
              ["=", "!=", "<", "<=", ">", ">=", "contains", "doesNotContain", "derivedfrom", "exists"].contains(operation) else { throw invalid() }
        if operation == "exists" {
            let value = token()
            guard ["true", "false"].contains(value) else { throw invalid() }
            return .term(field, operation, value)
        }
        space(); guard index < text.count, text[index] == "\"" else { throw invalid() }
        index += 1; var value = ""
        while index < text.count && text[index] != "\"" {
            if text[index] == "\\" {
                index += 1
                guard index < text.count, ["\"", "\\"].contains(text[index]) else { throw invalid() }
            }
            value.append(text[index]); index += 1
        }
        guard index < text.count else { throw invalid() }
        index += 1
        return .term(field, operation, value)
    }
}

enum UPnPDescription {
    struct Variable {
        let name, type: String
        var event = false
        var values: [String] = []
    }
    struct Action {
        let name: String
        let input: [(String, String)]
        let output: [(String, String)]
    }
    static func scpd(content: Bool) -> Data {
        let actions: [Action], variables: [Variable]
        if content {
            let page = [("Filter", "Filter"), ("StartingIndex", "Index"), ("RequestedCount", "Count"), ("SortCriteria", "SortCriteria")]
            let result = [("Result", "Result"), ("NumberReturned", "Count"), ("TotalMatches", "Count"), ("UpdateID", "UpdateID")]
            actions = [
                Action(name: "GetSearchCapabilities", input: [], output: [("SearchCaps", "SearchCapabilities")]),
                Action(name: "GetSortCapabilities", input: [], output: [("SortCaps", "SortCapabilities")]),
                Action(name: "GetSystemUpdateID", input: [], output: [("Id", "SystemUpdateID")]),
                Action(name: "Browse", input: [("ObjectID", "ObjectID"), ("BrowseFlag", "BrowseFlag")] + page, output: result),
                Action(name: "Search", input: [("ContainerID", "ObjectID"), ("SearchCriteria", "SearchCriteria")] + page, output: result)
            ]
            variables = [
                Variable(name: "SearchCapabilities", type: "string"), Variable(name: "SortCapabilities", type: "string"),
                Variable(name: "SystemUpdateID", type: "ui4", event: true),
                Variable(name: "ObjectID", type: "string"),
                Variable(name: "BrowseFlag", type: "string", values: ["BrowseMetadata", "BrowseDirectChildren"]),
                Variable(name: "Filter", type: "string"), Variable(name: "Index", type: "ui4"), Variable(name: "Count", type: "ui4"),
                Variable(name: "SortCriteria", type: "string"), Variable(name: "Result", type: "string"),
                Variable(name: "SearchCriteria", type: "string"), Variable(name: "UpdateID", type: "ui4")
            ]
        } else {
            actions = [
                Action(name: "GetProtocolInfo", input: [], output: [("Source", "SourceProtocolInfo"), ("Sink", "SinkProtocolInfo")]),
                Action(name: "GetCurrentConnectionIDs", input: [], output: [("ConnectionIDs", "CurrentConnectionIDs")]),
                Action(name: "GetCurrentConnectionInfo", input: [("ConnectionID", "ConnectionID")],
                       output: [("RcsID", "RcsID"), ("AVTransportID", "AVTransportID"), ("ProtocolInfo", "ProtocolInfo"),
                                ("PeerConnectionManager", "ConnectionManager"), ("PeerConnectionID", "ConnectionID"),
                                ("Direction", "Direction"), ("Status", "ConnectionStatus")])
            ]
            variables = [
                Variable(name: "SourceProtocolInfo", type: "string", event: true),
                Variable(name: "SinkProtocolInfo", type: "string", event: true),
                Variable(name: "CurrentConnectionIDs", type: "string", event: true),
                Variable(name: "ConnectionID", type: "i4"), Variable(name: "RcsID", type: "i4"),
                Variable(name: "AVTransportID", type: "i4"), Variable(name: "ProtocolInfo", type: "string"),
                Variable(name: "ConnectionManager", type: "string"),
                Variable(name: "Direction", type: "string", values: ["Input", "Output"]),
                Variable(name: "ConnectionStatus", type: "string", values: ["OK", "ContentFormatMismatch", "InsufficientBandwidth", "UnreliableChannel", "Unknown"])
            ]
        }
        let ordinary: Set<String> = ["SearchCapabilities", "SortCapabilities", "SystemUpdateID", "SourceProtocolInfo", "SinkProtocolInfo", "CurrentConnectionIDs"]
        func variable(_ name: String) -> String { ordinary.contains(name) ? name : "A_ARG_TYPE_" + name }
        let actionXML = actions.map { action -> String in
            let arguments = [("in", action.input), ("out", action.output)].flatMap { direction, fields in
                fields.map { name, state in
                    "<argument><name>\(name)</name><direction>\(direction)</direction><relatedStateVariable>\(variable(state))</relatedStateVariable></argument>"
                }
            }.joined()
            return "<action><name>\(action.name)</name><argumentList>\(arguments)</argumentList></action>"
        }.joined()
        let stateXML = variables.map { state in
            "<stateVariable sendEvents=\"\(state.event ? "yes" : "no")\"><name>\(variable(state.name))</name><dataType>\(state.type)</dataType>" +
            (state.values.isEmpty ? "" : "<allowedValueList>" + state.values.map { "<allowedValue>\($0)</allowedValue>" }.joined() + "</allowedValueList>") + "</stateVariable>"
        }.joined()
        return Data(("<?xml version=\"1.0\"?><scpd xmlns=\"urn:schemas-upnp-org:service-1-0\"><specVersion><major>1</major><minor>0</minor></specVersion><actionList>\(actionXML)</actionList><serviceStateTable>\(stateXML)</serviceStateTable></scpd>").utf8)
    }

    static func device(udn: String, name: String) -> Data {
        let services = [("content", UPnP.content, "ContentDirectory"), ("connection", UPnP.connection, "ConnectionManager")]
            .map { path, type, id in
                "<service><serviceType>\(type)</serviceType><serviceId>urn:upnp-org:serviceId:\(id)</serviceId><SCPDURL>/upnp/\(path).xml</SCPDURL><controlURL>/upnp/\(path)/control</controlURL><eventSubURL>/upnp/\(path)/event</eventSubURL></service>"
            }.joined()
        return Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0"><specVersion><major>1</major><minor>0</minor></specVersion><device><deviceType>\(UPnP.server)</deviceType><friendlyName>\(UPnP.escape(name))</friendlyName><manufacturer>Muse</manufacturer><modelName>Muse Audio Server</modelName><UDN>\(UPnP.escape(udn))</UDN><serviceList>\(services)</serviceList></device></root>
        """.utf8)
    }
}
