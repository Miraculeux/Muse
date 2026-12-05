import Foundation
import Combine

struct UPnPRenderer: Identifiable {
    struct Service: Equatable {
        let type: String
        let control, event: URL
        let actions: Set<String>
        var volumeRange: ClosedRange<Double> = 0...100
        var volumeStep = 1.0
        var volumeDBRange: ClosedRange<Double>?
        var volumeDBStep = 1.0 / 256
        var volumeDBWarning: String?
    }
    let id, name, host: String
    let transport: Service
    let rendering: Service?
    let sink: [String]

    static func load(_ advertisement: UPnPDiscovery.Advertisement) async throws -> Self {
        guard let location = advertisement.location else { throw URLError(.badURL) }
        let (data, response) = try await UPnPClient.request(URLRequest(url: location))
        guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
        let root = try UPnPXML.parse(data)
        guard let device = root.descendants("device").first(where: {
            $0.value("UDN") == advertisement.id && $0.value("deviceType").hasPrefix("urn:schemas-upnp-org:device:MediaRenderer:")
        }) else { throw UPnP.Fault(code: 402, text: "Renderer identity mismatch") }
        let base = root.value("URLBase").isEmpty ? location : try UPnP.url(root.value("URLBase"), host: advertisement.peer)
        var services: [String: Service] = [:]
        for node in device.child("serviceList")?.children ?? [] {
            let type = node.value("serviceType")
            guard let family = ["AVTransport", "RenderingControl", "ConnectionManager"].first(where: {
                type.hasPrefix("urn:schemas-upnp-org:service:\($0):")
            }), services[family] == nil else { continue }
            let control = try UPnP.url(node.value("controlURL"), relativeTo: base, host: advertisement.peer)
            let event = try UPnP.url(node.value("eventSubURL"), relativeTo: base, host: advertisement.peer)
            let scpd = try UPnP.url(node.value("SCPDURL"), relativeTo: base, host: advertisement.peer)
            let (description, reply) = try await UPnPClient.request(URLRequest(url: scpd))
            guard reply.statusCode == 200 else { throw URLError(.badServerResponse) }
            let xml = try UPnPXML.parse(description)
            var service = Service(type: type, control: control, event: event,
                                  actions: Set(xml.descendants("action").map { $0.value("name") }))
            if let volume = xml.descendants("stateVariable").first(where: { $0.value("name") == "Volume" }),
               let range = volume.child("allowedValueRange") {
                guard let min = Double(range.value("minimum")), let max = Double(range.value("maximum")),
                      min.isFinite, max.isFinite, min >= 0, min < max, max <= 65535 else {
                    throw UPnP.Fault(code: 402, text: "Invalid volume range")
                }
                service.volumeRange = min...max
                if let step = Double(range.value("step")), step.isFinite, step > 0 { service.volumeStep = step }
            }
            if family == "RenderingControl",
               Set(["GetVolumeDB", "SetVolumeDB", "GetVolumeDBRange"]).isSubset(of: service.actions) {
                do {
                    let values = try await UPnPClient.action("GetVolumeDBRange", service: type, url: control,
                                                            arguments: [("InstanceID", "0"), ("Channel", "Master")])
                    let lower = try UPnP.volumeDB(values.value("MinValue"))
                    let upper = try UPnP.volumeDB(values.value("MaxValue"))
                    guard lower < upper else { throw UPnP.Fault(code: 402, text: "Invalid VolumeDB range") }
                    if let variable = xml.descendants("stateVariable").first(where: { $0.value("name") == "VolumeDB" }),
                       let range = variable.child("allowedValueRange"), !range.value("step").isEmpty {
                        guard let step = Int(range.value("step")), (1...65535).contains(step) else {
                            throw UPnP.Fault(code: 402, text: "Invalid VolumeDB step")
                        }
                        service.volumeDBStep = Double(step) / 256
                    }
                    service.volumeDBRange = lower...upper
                } catch {
                    try Task.checkCancellation()
                    service.volumeDBWarning = error.localizedDescription
                    NSLog("Muse UPnP VolumeDB: %@", error.localizedDescription)
                }
            }
            services[family] = service
        }
        guard let transport = services["AVTransport"], let connection = services["ConnectionManager"],
              Set(["SetAVTransportURI", "Play", "Stop", "GetTransportInfo", "GetPositionInfo"]).isSubset(of: transport.actions) else {
            throw UPnP.Fault(code: 401, text: "Required renderer services are missing")
        }
        let protocolInfo = try await UPnPClient.action("GetProtocolInfo", service: connection.type, url: connection.control)
        let sink = protocolInfo.value("Sink").split(separator: ",", maxSplits: 1024).map(String.init)
        guard sink.count <= 1024 else { throw UPnP.Fault(code: 402, text: "Too many protocol entries") }
        return Self(id: advertisement.id, name: String(device.value("friendlyName").prefix(256)), host: advertisement.peer,
                    transport: transport, rendering: services["RenderingControl"],
                    sink: sink)
    }

    func mime(for song: Song) throws -> String {
        let candidates = UPnPCatalog.aliases(song)
        for candidate in candidates {
            if sink.contains(where: { info in
                let fields = info.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                guard fields.count == 4, fields[0].lowercased() == "http-get" else { return false }
                let mime = fields[2].lowercased()
                return mime == candidate || (!song.isDSD && (mime == "*" || mime == "audio/*"))
            }) { return candidate }
        }
        throw UPnP.Fault(code: 714, text: L10n.text("upnp.unsupported", song.title))
    }
}

@MainActor
final class UPnPController: ObservableObject {
    @Published private(set) var renderer: UPnPRenderer?
    @Published private(set) var queue: [Song] = []
    @Published private(set) var index = 0
    @Published private(set) var state = "STOPPED"
    @Published private(set) var position = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var volume = 0.0
    @Published private(set) var volumeDecibels: Double?
    @Published private(set) var volumeDBError: String?
    @Published private(set) var muted = false
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var eventWarning: String?
    var current: Song? { queue.indices.contains(index) ? queue[index] : nil }
    var playing: Bool { ["PLAYING", "TRANSITIONING"].contains(state) }
    var canPause: Bool { renderer?.transport.actions.contains("Pause") == true }
    var canSeek: Bool { renderer?.transport.actions.contains("Seek") == true && ownedURI != nil }
    var canVolume: Bool { renderer?.rendering?.actions.contains("SetVolume") == true }
    var volumeDBRange: ClosedRange<Double>? { volumeDBError == nil ? renderer?.rendering?.volumeDBRange : nil }
    var canMute: Bool { renderer?.rendering?.actions.contains("SetMute") == true }

    private var server: UPnPServer?
    private var port: UInt16 = 0
    private var command: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var eventMonitor: Task<Void, Never>?
    private var renderingMonitor: Task<Void, Never>?
    private var eventGeneration: UInt64 = 0
    private var volumeRevision: UInt64 = 0
    private var muteRevision: UInt64 = 0
    private var transportRevision: UInt64 = 0
    private var generation: UInt64 = 0
    private var ownedURI: URL?
    private var observedPlaying = false
    private var previousPosition = 0.0
    private var lastPoll = Date()
    private var failures = 0
    private static let remoteStates: Set<String> = ["PLAYING", "STOPPED", "PAUSED_PLAYBACK", "TRANSITIONING", "NO_MEDIA_PRESENT"]
    private let activity: PlaybackActivity
    private struct Subscription {
        let service: UPnPRenderer.Service
        let peer: String
        var sid: String?
        var sequence: UInt32?
        var renew = Date.distantPast
        var warning: String?
    }
    private var subscriptions: [String: Subscription] = [:]

    init(activity: PlaybackActivity = PlaybackActivity(begin: {
        ProcessInfo.processInfo.beginActivity(options: $0, reason: "Controlling UPnP playback")
    })) {
        self.activity = activity
    }

    func configure(server: UPnPServer, port: UInt16) { self.server = server; self.port = port }

    func rediscovered(_ device: UPnPRenderer) {
        guard let previous = renderer, previous.id == device.id else { return }
        if previous.host != device.host || previous.transport != device.transport || previous.rendering != device.rendering {
            disconnected(device.id)
        }
        renderer = device
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        let previous = command
        previous?.cancel(); generation &+= 1
        let token = generation
        busy = true; error = nil
        command = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            do { try await work() }
            catch is CancellationError {
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                    activity.setActive(ownedURI != nil && playing)
                }
            }
            if generation == token { busy = false; command = nil }
        }
    }

    func play(_ songs: [Song], on device: UPnPRenderer) {
        run { [self] in
            guard server != nil, port != 0, !songs.isEmpty else { throw UPnP.Fault(code: 701, text: L10n.text("upnp.notReady")) }
            for song in songs { _ = try device.mime(for: song) }
            if let old = renderer, ownedURI != nil { _ = try await action("Stop", service: old.transport) }
            try Task.checkCancellation()
            await unsubscribe()
            try Task.checkCancellation()
            renderer = device; volumeDecibels = nil; volumeDBError = nil; queue = songs; index = 0
            try await startTrack()
        }
    }

    func append(_ songs: [Song]) {
        do {
            guard !busy else { throw UPnP.Fault(code: 701, text: L10n.text("upnp.queueBusy")) }
            guard let renderer else { throw UPnP.Fault(code: 701, text: L10n.text("upnp.selectDevice")) }
            for song in songs { _ = try renderer.mime(for: song) }
            queue.append(contentsOf: songs)
        } catch { self.error = error.localizedDescription }
    }
    func toggle() {
        run { [self] in
            guard let renderer else { throw UPnP.Fault(code: 701, text: L10n.text("upnp.selectDevice")) }
            if playing {
                _ = try await action("Pause", service: renderer.transport)
                state = "PAUSED_PLAYBACK"; activity.setActive(false)
                observedPlaying = false
            } else if state == "PAUSED_PLAYBACK", ownedURI != nil {
                _ = try await action("Play", service: renderer.transport, arguments: [("Speed", "1")])
                state = "PLAYING"; activity.setActive(true)
                observedPlaying = true; previousPosition = position; lastPoll = Date()
                startMonitor()
            } else {
                try await startTrack()
            }
        }
    }
    func stop() {
        run { [self] in
            guard let renderer else { return }
            _ = try await action("Stop", service: renderer.transport)
            state = "STOPPED"; ownedURI = nil; observedPlaying = false; activity.setActive(false)
        }
    }
    func skip(_ delta: Int) {
        run { [self] in
            guard let renderer, queue.indices.contains(index + delta) else { return }
            if state != "STOPPED" { _ = try await action("Stop", service: renderer.transport) }
            index += delta
            try await startTrack()
        }
    }
    func seek(_ seconds: Double) {
        run { [self] in
            guard let renderer, ownedURI != nil, seconds.isFinite, seconds >= 0 else {
                throw UPnP.Fault(code: 402, text: "Invalid seek target or no active stream")
            }
            _ = try await action("Seek", service: renderer.transport, arguments: [("Unit", "REL_TIME"), ("Target", UPnP.time(seconds))])
            position = max(0, seconds); previousPosition = position; lastPoll = Date()
        }
    }
    func setVolume(_ normalized: Double) {
        run { [self] in
            guard let service = renderer?.rendering, normalized.isFinite else {
                throw UPnP.Fault(code: 402, text: "Invalid volume or no rendering service")
            }
            let range = service.volumeRange
            let raw = range.lowerBound + min(1, max(0, normalized)) * (range.upperBound - range.lowerBound)
            let value = min(range.upperBound, max(range.lowerBound,
                range.lowerBound + ((raw - range.lowerBound) / service.volumeStep).rounded() * service.volumeStep))
            let revision = volumeRevision
            _ = try await action("SetVolume", service: service, arguments: [("Channel", "Master"), ("DesiredVolume", "\(Int(value))")])
            if revision == volumeRevision {
                volume = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
                volumeDecibels = nil
            }
        }
    }
    func setVolumeDecibels(_ decibels: Double) {
        run { [self] in
            guard let service = renderer?.rendering, let range = volumeDBRange, decibels.isFinite else {
                throw UPnP.Fault(code: 402, text: L10n.text("volume.invalid"))
            }
            let bounded = min(range.upperBound, max(range.lowerBound, decibels))
            let value = min(range.upperBound, max(range.lowerBound, range.lowerBound +
                ((bounded - range.lowerBound) / service.volumeDBStep).rounded() * service.volumeDBStep))
            volumeDecibels = nil
            do {
                _ = try await action("SetVolumeDB", service: service,
                                     arguments: [("Channel", "Master"), ("DesiredVolume", "\(Int((value * 256).rounded()))")])
                let revision = volumeRevision
                let result = try await action("GetVolumeDB", service: service, arguments: [("Channel", "Master")])
                if revision == volumeRevision { volumeDecibels = try UPnP.volumeDB(result.value("CurrentVolume")) }
            } catch {
                try Task.checkCancellation()
                volumeDBError = error.localizedDescription
                throw error
            }
        }
    }
    func toggleMute() {
        run { [self] in
            guard let service = renderer?.rendering else { return }
            let desired = !muted
            let revision = muteRevision
            _ = try await action("SetMute", service: service, arguments: [("Channel", "Master"), ("DesiredMute", desired ? "1" : "0")])
            if revision == muteRevision { muted = desired }
        }
    }
    func remove(at index: Int) {
        guard !busy else { error = L10n.text("upnp.queueBusy"); return }
        guard queue.indices.contains(index), index > self.index else { return }
        queue.remove(at: index)
    }

    private func action(_ name: String, service: UPnPRenderer.Service, arguments: [(String, String)] = []) async throws -> UPnPXML.Node {
        guard service.actions.contains(name) else { throw UPnP.Fault(code: 401, text: L10n.text("upnp.actionUnsupported", name)) }
        try Task.checkCancellation()
        let result = try await UPnPClient.action(name, service: service.type, url: service.control,
                                               arguments: [("InstanceID", "0")] + arguments)
        try Task.checkCancellation()
        return result
    }

    private func baseURL(for device: UPnPRenderer) throws -> URL {
        guard port != 0, let ip = UPnP.localAddress(for: device.host, interfaces: try UPnP.interfaces()),
              let url = URL(string: "http://\(ip):\(port)/") else { throw URLError(.notConnectedToInternet) }
        return url
    }

    private func startTrack() async throws {
        guard let server, let renderer, let current else { throw UPnP.Fault(code: 701, text: L10n.text("upnp.notReady")) }
        ownedURI = nil; observedPlaying = false
        state = "TRANSITIONING"; activity.setActive(true)
        do {
            let (uri, metadata) = try await server.metadata(current, base: baseURL(for: renderer), mime: renderer.mime(for: current))
            try Task.checkCancellation()
            ownedURI = uri
            _ = try await action("SetAVTransportURI", service: renderer.transport,
                                 arguments: [("CurrentURI", uri.absoluteString), ("CurrentURIMetaData", metadata)])
            _ = try await action("Play", service: renderer.transport, arguments: [("Speed", "1")])
            ownedURI = uri; state = "PLAYING"; position = 0; duration = current.duration
            observedPlaying = true
            previousPosition = 0; lastPoll = Date(); failures = 0
            startMonitor()
        } catch {
            try Task.checkCancellation()
            self.error = error.localizedDescription
            if ownedURI != nil {
                do { _ = try await action("Stop", service: renderer.transport) }
                catch { NSLog("Muse UPnP failed-start cleanup: %@", error.localizedDescription) }
            }
            try Task.checkCancellation()
            ownedURI = nil; state = "ERROR"; activity.setActive(false)
            throw error
        }
    }

    private func startMonitor() {
        if monitor == nil {
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if !self.busy { await self.poll() }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
        if eventMonitor == nil {
            eventMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.maintainSubscriptions()
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
        if renderingMonitor == nil {
            renderingMonitor = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    if !self.busy { await self.pollRenderingControl() }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    private func stopMonitors() {
        monitor?.cancel(); monitor = nil
        renderingMonitor?.cancel(); renderingMonitor = nil
        eventMonitor?.cancel(); eventMonitor = nil; eventGeneration &+= 1
    }

    private func poll() async {
        guard let renderer, !busy else { return }
        let token = generation, revision = transportRevision
        do {
            let info = try await action("GetTransportInfo", service: renderer.transport)
            let clock = try await action("GetPositionInfo", service: renderer.transport)
            guard token == generation, !Task.isCancelled else { return }
            let newerEvent = revision != transportRevision
            if !newerEvent, info.value("CurrentTransportStatus") == "ERROR_OCCURRED" {
                throw UPnP.Fault(code: 701, text: "Renderer playback failed")
            }
            let nextState = newerEvent ? state : info.value("CurrentTransportState")
            guard Self.remoteStates.contains(nextState) else {
                throw UPnP.Fault(code: 402, text: "Invalid playback state")
            }
            let remoteURI = clock.value("TrackURI")
            if let ownedURI, !remoteURI.isEmpty, remoteURI != ownedURI.absoluteString {
                self.ownedURI = nil; observedPlaying = false; activity.setActive(false)
                error = L10n.text("upnp.takenOver")
            }
            let nextPosition = UPnP.seconds(clock.value("RelTime")) ?? position
            let reportedDuration = UPnP.seconds(clock.value("TrackDuration")) ?? 0
            let nextDuration = reportedDuration > 0 ? reportedDuration : current?.duration ?? 0
            let elapsed = min(3, max(0, Date().timeIntervalSince(lastPoll)))
            let stopped = ownedURI != nil && observedPlaying && nextState == "STOPPED"
            let ended = stopped && nextDuration > 0 &&
                max(nextPosition, previousPosition + elapsed) >= max(0, nextDuration - 1)
            position = nextPosition; duration = nextDuration; lastPoll = Date()
            previousPosition = nextPosition; state = nextState; failures = 0
            if nextState == "PLAYING", ownedURI != nil { observedPlaying = true }
            if ["PAUSED_PLAYBACK", "STOPPED", "NO_MEDIA_PRESENT"].contains(nextState) { observedPlaying = false }
            if nextState == "NO_MEDIA_PRESENT" { ownedURI = nil }
            activity.setActive(ownedURI != nil && playing)
            if ended {
                observedPlaying = false
                if queue.indices.contains(index + 1) { skip(1) }
                else { ownedURI = nil; activity.setActive(false) }
                return
            }
            if stopped, nextDuration <= 0 {
                error = L10n.text("upnp.unknownEnd"); ownedURI = nil; observedPlaying = false
            }
        } catch is CancellationError {
        } catch {
            guard token == generation, !Task.isCancelled else { return }
            failures += 1
            if failures >= 3 { disconnected(renderer.id); self.error = error.localizedDescription }
            else { NSLog("Muse UPnP controller: %@", error.localizedDescription) }
        }
    }

    private func pollRenderingControl() async {
        guard let service = renderer?.rendering, !busy else { return }
        let token = generation
        let useDecibels = volumeDBRange != nil
        if useDecibels || service.actions.contains("GetVolume") {
            let revision = volumeRevision
            do {
                let result = try await action(useDecibels ? "GetVolumeDB" : "GetVolume", service: service, arguments: [("Channel", "Master")])
                guard token == generation else { return }
                if revision == volumeRevision {
                    if useDecibels {
                        volumeDecibels = try UPnP.volumeDB(result.value("CurrentVolume"))
                    } else {
                        guard let value = Double(result.value("CurrentVolume")), value.isFinite else { throw URLError(.badServerResponse) }
                        volume = min(1, max(0, (value - service.volumeRange.lowerBound) /
                            (service.volumeRange.upperBound - service.volumeRange.lowerBound)))
                    }
                }
            } catch is CancellationError { return }
            catch {
                guard token == generation, !Task.isCancelled else { return }
                if useDecibels { volumeDBError = error.localizedDescription; volumeDecibels = nil }
                self.error = error.localizedDescription
            }
        }
        if service.actions.contains("GetMute") {
            let revision = muteRevision
            do {
                let result = try await action("GetMute", service: service, arguments: [("Channel", "Master")])
                guard token == generation else { return }
                if revision == muteRevision { muted = try UPnP.boolean(result.value("CurrentMute")) }
            } catch is CancellationError { return }
            catch {
                guard token == generation, !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func updateEventWarning() {
        let warnings = Set(subscriptions.values.compactMap(\.warning)).sorted()
        eventWarning = warnings.isEmpty ? nil : warnings.joined(separator: "\n")
    }

    private func maintainSubscriptions() async {
        guard let renderer else { return }
        if subscriptions.isEmpty {
            for service in [renderer.transport, renderer.rendering].compactMap({ $0 }) {
                subscriptions[UUID().uuidString.lowercased()] = Subscription(service: service, peer: renderer.host)
            }
        }
        let token = eventGeneration
        for key in Array(subscriptions.keys) {
            guard var subscription = subscriptions[key], subscription.renew <= Date() else { continue }
            do {
                var request = URLRequest(url: subscription.service.event)
                request.httpMethod = "SUBSCRIBE"
                request.setValue("Second-300", forHTTPHeaderField: "TIMEOUT")
                if let sid = subscription.sid { request.setValue(sid, forHTTPHeaderField: "SID") }
                else {
                    let callback = try baseURL(for: renderer).appendingPathComponent("upnp/callback/\(key)")
                    request.setValue("<\(callback.absoluteString)>", forHTTPHeaderField: "CALLBACK")
                    request.setValue("upnp:event", forHTTPHeaderField: "NT")
                }
                let (_, response) = try await UPnPClient.request(request)
                guard token == eventGeneration, !Task.isCancelled else { return }
                if response.statusCode == 412, subscription.sid != nil {
                    subscription.sid = nil; subscription.sequence = nil; subscription.renew = .distantPast
                    subscriptions[key] = nil
                    subscriptions[UUID().uuidString.lowercased()] = subscription
                    continue
                }
                guard response.statusCode == 200, let sid = response.value(forHTTPHeaderField: "SID"),
                      sid.hasPrefix("uuid:"), sid.count < 256 else { throw UPnP.Fault(code: response.statusCode, text: "Subscription failed") }
                if let observedSID = subscriptions[key]?.sid, observedSID != sid {
                    throw UPnP.Fault(code: 402, text: "Subscription identity changed")
                }
                guard let timeout = response.value(forHTTPHeaderField: "TIMEOUT") else {
                    throw UPnP.Fault(code: 402, text: "Missing subscription timeout")
                }
                let seconds: Int
                if timeout == "Second-infinite" { seconds = 1800 }
                else {
                    guard timeout.hasPrefix("Second-"), let value = Int(timeout.dropFirst(7)), value > 0 else {
                        throw UPnP.Fault(code: 402, text: "Invalid subscription timeout")
                    }
                    seconds = min(1800, value)
                }
                subscription.sequence = subscriptions[key]?.sequence
                subscription.sid = sid; subscription.renew = Date().addingTimeInterval(Double(seconds) * 0.5)
                subscription.warning = nil
                subscriptions[key] = subscription
                updateEventWarning()
            } catch is CancellationError { return }
            catch {
                guard token == eventGeneration, !Task.isCancelled else { return }
                subscription.sequence = subscriptions[key]?.sequence
                subscription.renew = Date().addingTimeInterval(30)
                subscription.warning = L10n.text("upnp.pollFallback", error.localizedDescription)
                if subscription.sid == nil {
                    subscription.sequence = nil
                    subscriptions[key] = nil
                    subscriptions[UUID().uuidString.lowercased()] = subscription
                } else {
                    subscriptions[key] = subscription
                }
                updateEventWarning()
            }
        }
    }

    func event(_ request: UPnPRequest) -> UPnPResponse {
        let key = String(request.path.split(separator: "/").last ?? "")
        guard server != nil, request.method == "NOTIFY", request.headers["nt"] == "upnp:event", request.headers["nts"] == "upnp:propchange",
              var subscription = subscriptions[key], request.peer == subscription.peer,
              let sid = request.headers["sid"], sid.hasPrefix("uuid:"), sid.count < 256,
              subscription.sid == nil || subscription.sid == sid,
              let sequence = request.headers["seq"].flatMap(UInt32.init) else { return UPnPResponse(status: 412) }
        if let last = subscription.sequence {
            let distance = sequence &- last
            if distance == 0 || distance > UInt32.max / 2 { return UPnPResponse() }
        }
        do {
            let xml = try UPnPXML.parse(request.body)
            guard xml.name == "propertyset" else { return UPnPResponse(status: 400) }
            if let change = xml.descendants("LastChange").first {
                let inner = try UPnPXML.parse(Data(change.text.utf8))
                if let instance = inner.descendants("InstanceID").first(where: { $0.attributes["val"] == "0" }) {
                    var nextState: String?
                    if let node = instance.child("TransportState") {
                        guard let value = node.attributes["val"], Self.remoteStates.contains(value) else {
                            throw URLError(.badServerResponse)
                        }
                        nextState = value
                    }
                    var nextMute: Bool?
                    var nextVolume: Double?
                    var nextVolumeDB: Double?
                    for node in instance.children where node.attributes["channel"] == "Master" {
                        if node.name == "Mute" { nextMute = try UPnP.boolean(node.attributes["val"] ?? "") }
                        if node.name == "Volume" {
                            guard let value = node.attributes["val"].flatMap(Double.init), value.isFinite else {
                                throw URLError(.badServerResponse)
                            }
                            nextVolume = value
                        }
                        if node.name == "VolumeDB" { nextVolumeDB = try UPnP.volumeDB(node.attributes["val"] ?? "") }
                    }
                    if let state = nextState, !busy {
                        transportRevision &+= 1
                        self.state = state
                        if state == "PLAYING", ownedURI != nil { observedPlaying = true }
                        if ["PAUSED_PLAYBACK", "NO_MEDIA_PRESENT"].contains(state) { observedPlaying = false }
                        if state == "NO_MEDIA_PRESENT" { ownedURI = nil }
                        activity.setActive(ownedURI != nil && playing)
                    }
                    if let nextMute {
                        muted = nextMute; muteRevision &+= 1
                    }
                    if let nextVolume, let range = renderer?.rendering?.volumeRange {
                        volume = min(1, max(0, (nextVolume - range.lowerBound) / (range.upperBound - range.lowerBound)))
                    }
                    if nextVolume != nil || nextVolumeDB != nil {
                        volumeDecibels = nextVolumeDB; volumeRevision &+= 1
                    }
                }
            }
            subscription.sid = sid; subscription.sequence = sequence
            subscriptions[key] = subscription
            return UPnPResponse()
        } catch { NSLog("Muse UPnP event XML: %@", error.localizedDescription); return UPnPResponse(status: 400) }
    }

    private func unsubscribe() async {
        stopMonitors()
        let previous = subscriptions
        subscriptions.removeAll(); eventWarning = nil
        for subscription in previous.values {
            guard let sid = subscription.sid else { continue }
            var request = URLRequest(url: subscription.service.event)
            request.httpMethod = "UNSUBSCRIBE"; request.setValue(sid, forHTTPHeaderField: "SID")
            do {
                let (_, response) = try await UPnPClient.request(request)
                guard [200, 412].contains(response.statusCode) else { throw URLError(.badServerResponse) }
            } catch { NSLog("Muse UPnP unsubscribe: %@", error.localizedDescription) }
        }
    }

    func disconnected(_ id: String) {
        guard renderer?.id == id else { return }
        command?.cancel(); generation &+= 1; command = nil; busy = false
        stopMonitors(); ownedURI = nil; observedPlaying = false; volumeDecibels = nil; volumeDBError = nil
        state = "OFFLINE"; activity.setActive(false)
        error = L10n.text("upnp.disconnected")
        subscriptions.removeAll(); eventWarning = nil
    }

    func shutdown() async {
        let device = renderer, shouldStop = ownedURI != nil
        command?.cancel(); generation &+= 1
        let previous = command; command = nil
        stopMonitors(); busy = false
        server = nil; port = 0; ownedURI = nil; observedPlaying = false
        state = "STOPPED"; activity.setActive(false)
        await previous?.value
        if let device, shouldStop {
            do { _ = try await UPnPClient.action("Stop", service: device.transport.type, url: device.transport.control, arguments: [("InstanceID", "0")]) }
            catch { NSLog("Muse UPnP stop: %@", error.localizedDescription) }
        }
        await unsubscribe()
    }
}
