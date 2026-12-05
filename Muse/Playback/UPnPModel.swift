import AppKit
import Combine
import Network

@MainActor
final class UPnPModel: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var ready = false
    @Published private(set) var renderers: [UPnPRenderer] = []
    @Published private(set) var error: String?
    @Published private(set) var panelRequest: UInt64 = 0
    let controller = UPnPController()
    private let defaults: UserDefaults
    private let udn: String
    private var songs: [Song] = []
    private var http: UPnPHTTP?
    private var discovery: UPnPDiscovery?
    private var server: UPnPServer?
    private var monitor: NWPathMonitor?
    private var pathSignature: [UPnP.Interface]?
    private var subscriptions: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private var lifecycle: Task<Void, Never>?
    private var libraryTask: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var loading: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var pendingLoads: Set<String> = []
    private var loadedLocations: [String: URL] = [:]
    private var advertised: [String: (URL, Date, String)] = [:]
    private var epoch: UInt64 = 0
    private var asleep = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: "upnpEnabled")
        let identity = defaults.string(forKey: "upnpDeviceID").flatMap(UUID.init(uuidString:)) ?? UUID()
        defaults.set(identity.uuidString, forKey: "upnpDeviceID")
        udn = "uuid:" + identity.uuidString.lowercased()
    }
    func start(_ model: MuseModel) {
        guard subscriptions.isEmpty else { return }
        songs = model.tracks
        model.$tracks.debounce(for: .milliseconds(400), scheduler: DispatchQueue.main).sink { [weak self] songs in
            guard let self else { return }
            self.songs = songs
            self.libraryTask?.cancel()
            if let server = self.server { self.libraryTask = Task { await server.update(songs) } }
        }.store(in: &subscriptions)
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.asleep = true; self?.restart() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.asleep = false; self?.restart() }
        })
        restart()
    }
    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled; defaults.set(enabled, forKey: "upnpEnabled"); restart()
    }
    func refresh() { discovery?.refresh() }
    func retry() { restart() }
    func cast(_ songs: [Song], on renderer: UPnPRenderer) {
        panelRequest &+= 1
        guard ready else { error = L10n.text("upnp.notReady"); return }
        controller.play(songs, on: renderer)
    }

    private func closeSockets() {
        ready = false
        discovery?.stop(); discovery = nil
        http?.stop(); http = nil
        monitor?.cancel(); monitor = nil; pathSignature = nil
        expiry?.cancel(); expiry = nil
        loading.values.forEach { $0.task.cancel() }; loading.removeAll(); loadedLocations.removeAll()
        pendingLoads.removeAll()
        advertised.removeAll(); renderers.removeAll()
        libraryTask?.cancel(); libraryTask = nil
    }
    private func restart() {
        epoch &+= 1; let token = epoch
        closeSockets(); error = nil
        let old = server; server = nil
        let previous = lifecycle; previous?.cancel()
        lifecycle = Task { [self] in
            await previous?.value
            await controller.shutdown()
            await old?.stop()
            guard token == epoch, !Task.isCancelled, enabled, !asleep else { return }
            do {
                try watchPath(token: token)
                let server = UPnPServer(udn: udn, name: "Muse · \(Host.current().localizedName ?? "Mac")")
                self.server = server
                await server.update(songs)
                guard token == epoch, !Task.isCancelled else { await server.stop(); return }
                let http = UPnPHTTP()
                self.http = http
                try http.start(handler: { [weak self] request in
                    if request.path.hasPrefix("/upnp/callback/") {
                        guard let self else { return UPnPResponse(status: 503) }
                        return await self.controller.event(request)
                    }
                    return await server.handle(request)
                }, ready: { [weak self] port in
                    Task { @MainActor in await self?.listening(port, server: server, token: token) }
                }, failure: { [weak self] error in
                    Task { @MainActor in
                        guard let self, self.epoch == token else { return }
                        self.error = error.localizedDescription; self.ready = false
                    }
                })
            } catch { if token == epoch { self.error = error.localizedDescription } }
        }
    }
    private func listening(_ port: UInt16, server: UPnPServer, token: UInt64) async {
        guard token == epoch else { return }
        error = nil
        await server.setPort(port)
        guard token == epoch else { return }
        controller.configure(server: server, port: port)
        do {
            let discovery = UPnPDiscovery()
            self.discovery = discovery
            try discovery.start(port: port, udn: udn, receive: { [weak self] advertisement in
                Task { @MainActor in
                    guard let self, self.epoch == token else { return }
                    self.remember(advertisement)
                }
            }, failure: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.epoch == token else { return }
                    self.error = error.localizedDescription
                }
            })
            ready = true
            expiry = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self else { return }
                    for (id, entry) in self.advertised where entry.1 <= Date() { self.remove(id) }
                }
            }
        } catch { self.error = error.localizedDescription }
    }
    private func watchPath(token: UInt64) throws {
        pathSignature = try UPnP.interfaces()
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.epoch == token else { return }
                do {
                    let signature = try UPnP.interfaces()
                    if self.pathSignature != signature { self.restart() }
                } catch { self.error = error.localizedDescription }
            }
        }
        monitor.start(queue: DispatchQueue(label: "Muse.UPnP.Path"))
    }
    private func remove(_ id: String) {
        advertised[id] = nil; loading.removeValue(forKey: id)?.task.cancel(); loadedLocations[id] = nil
        pendingLoads.remove(id)
        renderers.removeAll { $0.id == id }; controller.disconnected(id)
        loadPending()
    }
    private func loadPending() {
        while loading.count < 4, let id = pendingLoads.first {
            pendingLoads.remove(id)
            guard let (location, expires, peer) = advertised[id], expires > Date() else { continue }
            remember(.init(id: id, location: location, peer: peer, maxAge: expires.timeIntervalSinceNow, removed: false))
        }
    }
    func remember(_ advertisement: UPnPDiscovery.Advertisement) {
        if advertisement.removed {
            if advertised[advertisement.id]?.2 == advertisement.peer { remove(advertisement.id) }
            return
        }
        guard let location = advertisement.location else { return }
        let old = advertised[advertisement.id]
        guard old != nil || advertised.count < 64 else { return }
        advertised[advertisement.id] = (location, Date().addingTimeInterval(advertisement.maxAge), advertisement.peer)
        if loadedLocations[advertisement.id] == location { return }
        if loadedLocations.removeValue(forKey: advertisement.id) != nil {
            renderers.removeAll { $0.id == advertisement.id }
            controller.disconnected(advertisement.id)
        }
        if let old, old.0 != location { loading.removeValue(forKey: advertisement.id)?.task.cancel() }
        guard loading[advertisement.id] == nil else { return }
        guard loading.count < 4 else { pendingLoads.insert(advertisement.id); return }
        pendingLoads.remove(advertisement.id)
        let token = epoch, loadID = UUID()
        let task = Task {
            defer {
                if loading[advertisement.id]?.id == loadID {
                    loading[advertisement.id] = nil
                    loadPending()
                }
            }
            do {
                let renderer = try await UPnPRenderer.load(advertisement)
                try Task.checkCancellation()
                guard epoch == token, loading[advertisement.id]?.id == loadID,
                      advertised[advertisement.id]?.0 == location else { return }
                loadedLocations[advertisement.id] = location
                controller.rediscovered(renderer)
                renderers.removeAll { $0.id == renderer.id }; renderers.append(renderer)
                renderers.sort { ($0.name, $0.id) < ($1.name, $1.id) }
                error = nil
            } catch is CancellationError {
            } catch {
                if epoch == token && loading[advertisement.id]?.id == loadID && !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
        loading[advertisement.id] = (loadID, task)
    }
    func shutdown() async {
        epoch &+= 1; closeSockets()
        lifecycle?.cancel(); await lifecycle?.value; lifecycle = nil
        await controller.shutdown()
        await server?.stop(); server = nil
        subscriptions.removeAll()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
    }
}
