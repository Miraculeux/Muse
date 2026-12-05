import CryptoKit
import Darwin
import Foundation

struct SACDTrack: Codable, Hashable, Sendable {
    let number: Int
    let title: String
    let album: String
    let artist: String
    let area: String
    let duration: Double
}

enum SACD {
    static func tracks(in url: URL) async throws -> [SACDTrack] {
        try await service().tracks(in: url)
    }

    static func materialize(_ track: SACDTrack, from url: URL) async throws -> SACDAsset {
        try await service().materialize(track, from: url)
    }

    private static func service() throws -> SACDService {
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "sacd_extract"),
              FileManager.default.isExecutableFile(atPath: helper.path)
        else { throw SACDError.noHelper }
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        return SACDService(helper: helper, cache: caches.appendingPathComponent("Muse/SACD-v1"))
    }
}

final class SACDAsset: Sendable {
    let url: URL
    private let cache: SACDCache

    fileprivate init(url: URL, cache: SACDCache) {
        self.url = url; self.cache = cache
    }

    deinit {
        let url = url, cache = cache
        Task { await cache.release(url) }
    }
}

actor SACDCache {
    static let shared = SACDCache()
    static let defaultLimit: Int64 = 10_000_000_000
    private var pins: [URL: Int] = [:]
    private var limits: [URL: Int64] = [:]

    func acquire(_ url: URL, limit: Int64) -> SACDAsset {
        pins[url, default: 0] += 1
        limits[url.deletingLastPathComponent()] = limit
        return SACDAsset(url: url, cache: self)
    }

    func didUse(_ asset: SACDAsset) throws {
        var url = asset.url, values = URLResourceValues()
        values.contentAccessDate = Date()
        try url.setResourceValues(values)
        try trim(in: asset.url.deletingLastPathComponent())
    }

    fileprivate func release(_ url: URL) {
        if let count = pins[url], count > 1 { pins[url] = count - 1 } else { pins[url] = nil }
        do { try trim(in: url.deletingLastPathComponent()) }
        catch { NSLog("Muse: SACD cache cleanup failed: %@", error.localizedDescription) }
    }

    func trim(in directory: URL) throws {
        let fm = FileManager.default
        guard let limit = limits[directory], fm.fileExists(atPath: directory.path) else { return }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        var entries: [(url: URL, size: Int64, used: Date)] = []
        for file in files where file.pathExtension == "dsf" {
            let values = try file.resourceValues(forKeys: keys)
            if values.isRegularFile == true, let size = values.fileSize {
                entries.append((file, Int64(size), values.contentAccessDate ?? values.contentModificationDate ?? .distantPast))
            }
        }
        var bytes = entries.reduce(Int64(0)) { $0 + $1.size }
        for entry in entries.sorted(by: { $0.used < $1.used }) where bytes > limit && pins[entry.url] == nil {
            try fm.removeItem(at: entry.url)
            bytes -= entry.size
        }
    }
}

private enum SACDError: LocalizedError {
    case noHelper, invalidSource, changed, invalidTrack, decode, damaged
    var errorDescription: String? {
        switch self {
        case .noHelper: return L10n.text("sacd.missing")
        case .invalidSource: return L10n.text("sacd.invalid")
        case .changed: return L10n.text("sacd.changed")
        case .invalidTrack: return L10n.text("sacd.area")
        case .decode: return L10n.text("sacd.decode")
        case .damaged: return L10n.text("sacd.damaged")
        }
    }
}

struct SACDService: Sendable {
    let helper: URL
    let cache: URL
    var cacheLimit = SACDCache.defaultLimit
    private var fm: FileManager { .default }

    func tracks(in url: URL) async throws -> [SACDTrack] {
        try await withSource(url) { file, work, _ in
            try await run(["list"], file, work)
            let json = work.appendingPathComponent("catalog.json")
            guard try json.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= 8_388_608
            else { throw SACDError.decode }
            return try JSONDecoder().decode([SACDTrack].self, from: Data(contentsOf: json))
        }
    }

    func materialize(_ track: SACDTrack, from url: URL) async throws -> SACDAsset {
        guard ["stereo", "multichannel"].contains(track.area), (1...255).contains(track.number)
        else { throw SACDError.invalidTrack }
        return try await withSource(url) { file, work, fingerprint in
            let dest = cache.appendingPathComponent("\(fingerprint)-\(track.area)-\(track.number).dsf")
            let asset = await SACDCache.shared.acquire(dest, limit: cacheLimit)
            try await SACDCache.shared.trim(in: cache)
            if validDSF(dest) {
                try await SACDCache.shared.didUse(asset)
                return asset
            }
            try await run(["extract", track.area, String(track.number)], file, work)
            let staged = work.appendingPathComponent("track.dsf")
            guard validDSF(staged) else { throw SACDError.damaged }
            try Task.checkCancellation()
            guard try self.fingerprint(file, url) == fingerprint else { throw SACDError.changed }
            // Same filesystem, atomic even when another caller extracts this track.
            guard rename(staged.path, dest.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            try await SACDCache.shared.didUse(asset)
            return asset
        }
    }

    private func withSource<T>(_ url: URL, _ body: (FileHandle, URL, String) async throws -> T) async throws -> T {
        try Task.checkCancellation()
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              !url.path.utf8.contains(0) else { throw SACDError.invalidSource }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        // O_NONBLOCK prevents waiting forever on a FIFO masquerading as an image.
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let before = try fingerprint(file, url)
        let work = cache.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let result = try await body(file, work, before)
        try Task.checkCancellation()
        guard try fingerprint(file, url) == before else { throw SACDError.changed }
        return result
    }

    private func fingerprint(_ file: FileHandle, _ url: URL) throws -> String {
        var s = stat(), path = stat()
        guard fstat(file.fileDescriptor, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG
        else { throw SACDError.invalidSource }
        guard stat(url.path, &path) == 0, path.st_dev == s.st_dev, path.st_ino == s.st_ino
        else { throw SACDError.changed }
        let key = "\(s.st_dev):\(s.st_ino):\(s.st_size):\(s.st_mtimespec.tv_sec):\(s.st_mtimespec.tv_nsec):\(s.st_ctimespec.tv_sec):\(s.st_ctimespec.tv_nsec):\(url.standardizedFileURL.path)"
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func run(_ arguments: [String], _ file: FileHandle, _ directory: URL) async throws {
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardInput = file
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try Task.checkCancellation()
        try process.run()
        do {
            while process.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        try Task.checkCancellation()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { throw SACDError.decode }
    }

    private func validDSF(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? file.close() }
        guard let h = try? file.read(upToCount: 92), h.count == 92,
              h.prefix(4) == Data("DSD ".utf8), h[28..<32] == Data("fmt ".utf8),
              h[80..<84] == Data("data".utf8), let size = try? file.seekToEnd()
        else { return false }
        func le64(_ offset: Int) -> UInt64 {
            h[offset..<offset + 8].reversed().reduce(0) { ($0 << 8) | UInt64($1) }
        }
        return size > 92 && le64(4) == 28 && le64(12) == size && le64(32) == 52 &&
               le64(64) > 0 && le64(84) > 12 && le64(84) <= size - 80
    }
}
