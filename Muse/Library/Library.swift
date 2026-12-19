import Foundation
import AppKit
import Combine
import CoreServices
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

private final class LibraryEventStream {
    private final class Sink {
        let notify: (Bool) -> Void
        let excluded: [String]
        init(excluded: [String], notify: @escaping (Bool) -> Void) { self.excluded = excluded; self.notify = notify }
    }
    private let stream: FSEventStreamRef
    private static let deliveryQueue = DispatchQueue(label: "Muse.LibraryEvents", qos: .utility)

    init?(path: String, excluding: [String], since: FSEventStreamEventId, notify: @escaping (Bool) -> Void) {
        let sink = Sink(excluded: excluding, notify: notify)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
                                           retain: { UnsafeRawPointer(Unmanaged<Sink>.fromOpaque($0!).retain().toOpaque()) },
                                           release: { Unmanaged<Sink>.fromOpaque($0!).release() }, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            var changed = false, rearm = false
            for index in 0..<count {
                let flag = Int(flags[index])
                if flag & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
                           kFSEventStreamEventFlagKernelDropped) != 0 {
                    changed = true
                }
                guard let path = paths[index] as? String,
                      !sink.excluded.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { continue }
                if flag & (kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount | kFSEventStreamEventFlagMount) != 0 {
                    rearm = true
                }
                if flag & kFSEventStreamEventFlagItemIsDir != 0 ||
                    MusicLibrary.supportedExtensions.contains((path as NSString).pathExtension.lowercased()) {
                    changed = true
                }
            }
            if changed || rearm { sink.notify(rearm) }
        }
        guard let stream = withExtendedLifetime(sink, {
            FSEventStreamCreate(nil, callback, &context, [path] as CFArray,
                                since, 0.5, FSEventStreamCreateFlags(flags))
        }) else { return nil }
        // Filtering in the callback also handles volumes that reject stream exclusions.
        if !excluding.isEmpty { _ = FSEventStreamSetExclusionPaths(stream, excluding as CFArray) }
        FSEventStreamSetDispatchQueue(stream, Self.deliveryQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream); FSEventStreamRelease(stream); return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

@MainActor
final class LibraryDirectoryWatcher {
    enum Availability { case local, remoteOrUnknown, offline }
    enum Reason { case change, periodicCheck }
    private actor Subscription {
        let root: URL
        let directory: URL
        let notify: @Sendable (Reason) async -> Void
        var stream: LibraryEventStream?

        init(root: URL, directory: URL, notify: @escaping @Sendable (Reason) async -> Void) {
            self.root = root; self.directory = directory; self.notify = notify
        }

        private func attach(_ path: String, since: FSEventStreamEventId) {
            stream = LibraryEventStream(path: path, excluding: MusicLibrary.excludedPaths(in: path, directory: directory), since: since) { [weak self] rearm in
                Task { await self?.event(rearm: rearm) }
            }
        }

        private func event(rearm: Bool) async {
            guard stream != nil else { return }
            if rearm { attach(MusicLibrary.physicalPath(root), since: FSEventsGetCurrentEventId()) }
            await notify(.change)
        }

        func watch(start: FSEventStreamEventId, checks: AsyncStream<Int>, reconciliation: Duration, probe: @Sendable (URL) -> Availability) async {
            defer { stream = nil }
            var previous: Availability?, previousPath: String?
            var deadline = ContinuousClock.now.advanced(by: reconciliation)
            var lastResume = 0
            for await resume in checks {
                guard !Task.isCancelled else { return }
                let since = previous == nil ? start : FSEventsGetCurrentEventId()
                let state = probe(root)
                let path = state == .offline ? nil : MusicLibrary.physicalPath(root)
                guard !Task.isCancelled else { return }
                let due = resume != lastResume || ContinuousClock.now >= deadline
                lastResume = resume
                if previous != state || previousPath != path {
                    stream = nil
                    if let path { attach(path, since: since) }
                    if previous != nil { await notify(.change) }
                    else if due, path != nil, state == .remoteOrUnknown || stream == nil { await notify(.periodicCheck) }
                } else if due, let path, state == .remoteOrUnknown || stream == nil {
                    if stream == nil { attach(path, since: since) }
                    await notify(.periodicCheck)
                }
                if due { deadline = .now.advanced(by: reconciliation) }
                previous = state; previousPath = path
            }
        }
    }
    private var tasks: [Task<Void, Never>] = []
    private var checks: [AsyncStream<Int>.Continuation] = []
    // Coalesce checks behind slow probes without losing a request to reconcile on resume.
    private var resumeGeneration = 0
    private func requestCheck() { checks.forEach { $0.yield(resumeGeneration) } }
    private var polling: Task<Void, Never>?
    private var pendingIdle: Bool?
    private var volumeChanges: AnyCancellable?
    private let interval: Duration

    init(roots: [URL], directory: URL, idle: Bool = false, probeInterval: Duration = .seconds(30), reconciliationInterval: Duration = .seconds(300),
         probe: @escaping @Sendable (URL) -> Availability = { LibraryDirectoryWatcher.availability($0) },
         changed: @escaping (Reason) -> Void) {
        interval = probeInterval
        guard !roots.isEmpty else { return }
        let start = FSEventsGetCurrentEventId()
        tasks = Set(roots).map { root in
            let (events, continuation) = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
            checks.append(continuation)
            continuation.yield(0)
            let subscription = Subscription(root: root, directory: directory) { @MainActor [weak self] reason in
                guard self?.tasks.isEmpty == false else { return }
                changed(reason)
            }
            return Task.detached(priority: .utility) {
                await subscription.watch(start: start, checks: events, reconciliation: reconciliationInterval, probe: probe)
            }
        }
        let center = NSWorkspace.shared.notificationCenter
        volumeChanges = center.publisher(for: NSWorkspace.didMountNotification)
            .merge(with: center.publisher(for: NSWorkspace.didUnmountNotification))
            .sink { [weak self] _ in
                Task { @MainActor in self?.requestCheck() }
            }
        if !idle { startPolling() }
    }

    func setIdle(_ idle: Bool) {
        guard !checks.isEmpty else { return }
        // Track changes and LAN restarts pass through a transient stopped state.
        let scheduled = pendingIdle != nil
        pendingIdle = idle
        guard !scheduled else { return }
        Task { @MainActor [weak self] in self?.applyIdle() }
    }

    private func applyIdle() {
        guard let idle = pendingIdle else { return }
        pendingIdle = nil
        if idle {
            polling?.cancel(); polling = nil
        } else if polling == nil {
            resumeGeneration += 1
            requestCheck()
            startPolling()
        }
    }

    private func startPolling() {
        polling = Task { [weak self, interval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                self?.requestCheck()
            }
        }
    }

    nonisolated private static func availability(_ root: URL) -> Availability {
        // Recreate the URL so a previous mount's resource-value cache cannot mask reconnection.
        let url = URL(fileURLWithPath: root.path, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
              FileManager.default.isReadableFile(atPath: url.path) else { return .offline }
        return (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true ? .local : .remoteOrUnknown
    }

    func stop() {
        pendingIdle = nil
        polling?.cancel(); polling = nil
        volumeChanges = nil
        checks.removeAll()
        tasks.forEach { $0.cancel() }; tasks.removeAll()
    }

    deinit { polling?.cancel(); tasks.forEach { $0.cancel() } }
}

enum MuseSourceFormat: String, CaseIterable {
    case hiRes = "Hi-Res", dsd = "DSD", mqa = "MQA"
}

struct Song: Identifiable, Hashable, Codable {
    let url: URL
    let title, artist, album, albumArtist: String
    let disc, number: Int
    let duration, rate: Double
    let channels: Int
    let cover: URL?
    let sacd: SACDTrack?
    // Keep the original cache key for source bit depth. Zero means unknown.
    var flacBits: Int?
    var replayGain: ReplayGain?
    var addedAt: Date?
    var taggedMQA: Bool?
    // For MQA tracks, nil means not indexed yet; zero means no usable tag.
    var mqaOriginalRate: Int?
    var oggCodec: String?
    var sourcePeer: String?
    var bitDepth: Int { isDSD ? 1 : flacBits ?? 0 }

    static func dsdLabel(rate: Double) -> String {
        for multiple in [64, 128, 256, 512, 1024] where rate == Double(44100 * multiple) || rate == Double(48000 * multiple) {
            return "DSD\(multiple)"
        }
        return "DSD"
    }

    var sourceFormat: MuseSourceFormat? {
        if isDSD { return .dsd }
        let ext = url.pathExtension.lowercased()
        if ext == "flac", taggedMQA == true { return .mqa }
        guard MusicLibrary.depthIndexedExtensions.contains(ext),
              bitDepth >= 24, rate.isFinite, rate >= 88200 else { return nil }
        return .hiRes
    }

    var formatBadge: String? {
        let format = sourceFormat
        return format == .dsd ? Self.dsdLabel(rate: rate) : format?.rawValue
    }

    var area: String? { sacd?.area }
    var id: String {
        let track = url.absoluteString + (sacd.map { "#\($0.area)/\($0.number)" } ?? "")
        return sourcePeer.map { "\($0)|\(track)" } ?? track
    }
    var albumID: String {
        if sacd != nil { return url.absoluteString }
        return albumDirectory.absoluteString + "\u{1f}" + album.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    var albumDirectory: URL {
        let parent = url.deletingLastPathComponent()
        return sacd == nil && Self.folderDisc(parent) != nil ? parent.deletingLastPathComponent() : parent
    }
    var albumDisc: Int { disc > 0 ? disc : Self.folderDisc(url.deletingLastPathComponent()) ?? 0 }

    private static func folderDisc(_ directory: URL) -> Int? {
        let name = directory.lastPathComponent.lowercased()
        guard let prefix = ["cd", "disc", "disk"].first(where: { name.hasPrefix($0) }) else { return nil }
        let digits = name.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let number = Int(digits), number > 0 else { return nil }
        return number
    }
    var isOgg: Bool { OggAudio.extensions.contains(url.pathExtension.lowercased()) }
    var isDSD: Bool { ["dsf", "dff", "iso"].contains(url.pathExtension.lowercased()) }
}

enum MuseError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}

enum MusicLibrary {
    private static let waveAIFFAndM4A: Set<String> = ["wav", "aiff", "aif", "m4a"]
    // Recording DFF's bit depth also refreshes old entries without DST frame timing.
    fileprivate static let depthIndexedExtensions = waveAIFFAndM4A.union(["flac", "dff"])
    static let supportedExtensions = waveAIFFAndM4A.union(OggAudio.extensions).union(["flac", "mp3", "dsf", "dff", "iso"])

    actor CacheWriter {
        func save(_ index: Index, to url: URL) throws {
            try Task.checkCancellation()
            let data = try JSONEncoder().encode(index)
            try Task.checkCancellation()
            try data.write(to: url, options: .atomic)
        }
    }
    static let cacheWriter = CacheWriter()

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Muse", isDirectory: true)
    }
    static func physicalPath(_ url: URL) -> String {
        // FSEvents and directory enumeration use physical paths (e.g. /private/tmp).
        // standardizedFileURL and resolvingSymlinksInPath can both return /tmp instead.
        if let path = url.withUnsafeFileSystemRepresentation({ realpath($0, nil) }) {
            defer { free(path) }
            return FileManager.default.string(withFileSystemRepresentation: path, length: strlen(path))
        }
        // The cache or an offline root may not have been created/mounted yet.
        let parent = url.deletingLastPathComponent()
        guard !url.lastPathComponent.isEmpty, parent.path != url.path else { return url.path }
        return (physicalPath(parent) as NSString).appendingPathComponent(url.lastPathComponent)
    }

    static func excludedPaths(in root: URL, directory: URL) -> [String] {
        excludedPaths(in: physicalPath(root), directory: directory)
    }
    fileprivate static func excludedPaths(in path: String, directory: URL) -> [String] {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Muse", isDirectory: true)
        let prefix = path == "/" ? "/" : path + "/"
        let data = physicalPath(directory)
        return [data == path ? (data as NSString).appendingPathComponent("Artwork") : data, physicalPath(caches)]
            .filter { $0 != path && $0.hasPrefix(prefix) }
    }
    struct Entry: Codable {
        let modified: Date
        let bytes: Int
        let songs: [Song]
        var rootPaths: Set<String>?
    }
    typealias Index = [String: Entry]
    struct ScanProblem {
        let url: URL
        let message: String
    }
    struct ScanResult {
        let visible: Index
        let cache: Index
        let problems: [ScanProblem]
    }

    struct ScanBatch {
        let filesScanned: Int
        let songs: [Song]
    }

    static func scan(roots: [URL], old: Index, directory: URL,
                     progress: @escaping @Sendable (ScanBatch) async -> Void) async throws -> ScanResult {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var index: Index = [:], offline: Index = [:], problems: [ScanProblem] = []
        var pending: [Song] = []
        var lastDelivery: ContinuousClock.Instant?
        let scanDate = Date()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        func retainUnavailable(_ root: URL, physical: String, failed: Set<String>? = nil) {
            let prefix = physical.hasSuffix("/") ? physical : physical + "/"
            for (path, entry) in old {
                guard entry.rootPaths?.contains(root.path) ?? path.hasPrefix(prefix) else { continue }
                if let failed {
                    var component = path
                    while !failed.contains(component), component.hasPrefix(prefix), component != "/" {
                        component = (component as NSString).deletingLastPathComponent
                    }
                    guard failed.contains(component) else { continue }
                }
                if offline[path] == nil {
                    var retained = entry
                    retained.rootPaths = [root.path]
                    offline[path] = retained
                } else { offline[path]?.rootPaths?.insert(root.path) }
            }
        }
        for root in roots {
            try Task.checkCancellation()
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  fm.isReadableFile(atPath: root.path) else {
                problems.append(ScanProblem(url: root, message: L10n.text("scan.offline", "\(root.lastPathComponent)")))
                retainUnavailable(root, physical: physicalPath(root))
                continue
            }
            let physicalRoot = URL(fileURLWithPath: physicalPath(root), isDirectory: true)
            var failed: Set<String> = []
            guard let walker = fm.enumerator(at: physicalRoot, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { url, error in
                    failed.insert(url.path)
                    problems.append(ScanProblem(url: url, message: L10n.text("common.errorPair", "\(url.lastPathComponent)", "\(error.localizedDescription)"))); return true
                }) else {
                    problems.append(ScanProblem(url: root, message: L10n.text("scan.readFailed", "\(root.path)")))
                    retainUnavailable(root, physical: physicalRoot.path)
                    continue
                }
            let excluded = Set(excludedPaths(in: root, directory: directory))
            while let file = walker.nextObject() as? URL {
                try Task.checkCancellation()
                if excluded.contains(file.path) { walker.skipDescendants(); continue }
                let ext = file.pathExtension.lowercased()
                guard supportedExtensions.contains(ext) else { continue }
                if index[file.path] != nil {
                    index[file.path]?.rootPaths?.insert(root.path)
                    continue
                }
                do {
                    let v = try file.resourceValues(forKeys: Set(keys))
                    guard v.isRegularFile == true, let date = v.contentModificationDate, let size = v.fileSize else { continue }
                    let entry: Entry
                    if var cached = old[file.path], cached.modified == date, cached.bytes == size,
                       ext == "iso" || cached.songs.allSatisfy({ $0.replayGain != nil }),
                       !OggAudio.extensions.contains(ext) || cached.songs.allSatisfy({ $0.oggCodec != nil }),
                       ext != "flac" || cached.songs.allSatisfy({ $0.taggedMQA == false || ($0.taggedMQA == true && $0.mqaOriginalRate != nil) }),
                       !depthIndexedExtensions.contains(ext) || cached.songs.allSatisfy({ $0.flacBits != nil }) {
                        cached.rootPaths = [root.path]
                        entry = cached
                    } else {
                        var songs = try await read(url: file, directory: directory)
                        let previous = Dictionary((old[file.path]?.songs ?? []).map { ($0.id, $0) },
                                                  uniquingKeysWith: { first, _ in first })
                        for i in songs.indices {
                            let id = songs[i].id
                            // A pre-upgrade track has an unknown date, not today's date.
                            if let oldSong = previous[id] { songs[i].addedAt = oldSong.addedAt }
                            else { songs[i].addedAt = scanDate }
                        }
                        entry = Entry(modified: date, bytes: size, songs: songs, rootPaths: [root.path])
                    }
                    index[file.path] = entry
                    pending.append(contentsOf: entry.songs)
                    if lastDelivery.map({ $0.duration(to: .now) >= .milliseconds(350) }) ?? true {
                        await progress(ScanBatch(filesScanned: index.count, songs: pending))
                        pending.removeAll(keepingCapacity: true)
                        lastDelivery = .now
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    failed.insert(file.path)
                    problems.append(ScanProblem(url: file, message: L10n.text("common.errorPair", "\(file.lastPathComponent)", "\(error.localizedDescription)")))
                }
            }
            if !failed.isEmpty { retainUnavailable(root, physical: physicalRoot.path, failed: failed) }
        }
        try Task.checkCancellation()
        if !pending.isEmpty { await progress(ScanBatch(filesScanned: index.count, songs: pending)) }
        let cache = index.merging(offline) { online, unavailable in
            var entry = online
            entry.rootPaths?.formUnion(unavailable.rootPaths ?? [])
            return entry
        }
        return ScanResult(visible: index, cache: cache, problems: problems)
    }

    static func read(url: URL, directory: URL) async throws -> [Song] {
        let parent = url.deletingLastPathComponent()
        let sidecar = ["cover.jpg", "folder.jpg", "cover.png", "folder.png", "front.jpg"]
            .map { parent.appendingPathComponent($0) }.first { FileManager.default.isReadableFile(atPath: $0.path) }
        let ext = url.pathExtension.lowercased()
        if ext == "iso" {
            return try await SACD.tracks(in: url).map { track in
                Song(url: url, title: track.title, artist: track.artist,
                     album: track.album, albumArtist: track.artist, disc: 1, number: track.number,
                     duration: track.duration, rate: 2_822_400,
                     channels: track.area == "stereo" ? 2 : 0, cover: sidecar, sacd: track)
            }
        }
        let (md, info) = try await MetadataService().readAll(url)
        if waveAIFFAndM4A.contains(ext), info.sampleRate == nil || info.channels == nil {
            throw CocoaError(.fileReadCorruptFile)
        }
        let cover = try md.coverArt.flatMap { try thumbnail($0, directory: directory) } ?? sidecar
        func number(_ string: String?) -> Int { Int(string?.split(separator: "/").first?.trimmingCharacters(in: .whitespaces) ?? "") ?? 0 }
        let taggedMQA = ext == "flac" ? md.hasMQATag : nil
        return [Song(url: url, title: md.title ?? url.deletingPathExtension().lastPathComponent,
                     artist: md.artist ?? "", album: md.album ?? parent.lastPathComponent,
                     albumArtist: md.first("ALBUMARTIST") ?? md.artist ?? "",
                     disc: number(md.discNumber), number: number(md.trackNumber),
                     duration: info.durationSeconds ?? 0, rate: info.sampleRate ?? 0,
                     channels: info.channels ?? 0, cover: cover, sacd: nil,
                     flacBits: depthIndexedExtensions.contains(ext) ? info.bitsPerSample ?? 0 : nil,
                     replayGain: ReplayGain(metadata: md), taggedMQA: taggedMQA,
                     mqaOriginalRate: taggedMQA == true ? md.originalSampleRate ?? 0 : nil,
                     oggCodec: OggAudio.extensions.contains(ext) ? info.codec : nil)]
    }

    private static func thumbnail(_ data: Data, directory: URL) throws -> URL? {
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + ".jpg"
        let folder = directory.appendingPathComponent("Artwork", isDirectory: true)
        let url = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 600
              ] as CFDictionary) else { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let result = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        try (result as Data).write(to: url, options: .atomic)
        return url
    }
}
