import XCTest
@testable import Muse

final class SACDTests: XCTestCase {
    func testCacheEvictsOldestFilesAndProtectsAllAssetOwners() async throws {
        let dir = try directory(), manager = SACDCache()
        let files = ["old", "recent", "active"].map { dir.appendingPathComponent($0 + ".dsf") }
        for (i, file) in files.enumerated() {
            try Data(repeating: 0, count: 100).write(to: file)
            var file = file, values = URLResourceValues()
            values.contentAccessDate = Date(timeIntervalSince1970: Double(i))
            try file.setResourceValues(values)
        }
        var first: SACDAsset? = await manager.acquire(files[2], limit: 200)
        try await manager.didUse(XCTUnwrap(first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[1].path))
        var second: SACDAsset? = await manager.acquire(files[2], limit: 50)
        try await manager.didUse(XCTUnwrap(second))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].path))
        first = nil
        try await Task.sleep(for: .milliseconds(30))
        withExtendedLifetime(second) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: files[2].path))
        }
        second = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while FileManager.default.fileExists(atPath: files[2].path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[2].path))
    }

    // Two one-frame stereo tracks and one arithmetic-coded six-channel DST track.
    private func image() -> Data {
        var image = Data(count: 580 * 2048)
        func put(_ sector: Int, _ offset: Int, _ bytes: [UInt8]) {
            let j = sector * 2048 + offset
            image.replaceSubrange(j ..< j + bytes.count, with: bytes)
        }
        func tag(_ sector: Int, _ text: String) { put(sector, 0, Array(text.utf8)) }
        func be(_ sector: Int, _ pos: Int, _ n: Int, _ width: Int) {
            put(sector, pos, (0..<width).reversed().map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) })
        }
        tag(510, "SACDMTOC")
        for i in 511...518 { tag(i, "SACDText") }
        tag(519, "SACD_Man")
        be(511, 16, 64, 2)
        put(511, 64, Array("Fixture Album".utf8))
        be(511, 18, 88, 2)
        put(511, 88, Array("Fixture Artist".utf8))
        for multichannel in [false, true] {
            let toc = multichannel ? 525 : 520, channels = multichannel ? 6 : 2
            let n = multichannel ? 1 : 2
            var sector = multichannel ? 550 : 535
            be(510, multichannel ? 72 : 64, toc, 4)
            be(510, multichannel ? 86 : 84, 4, 2)
            tag(toc, multichannel ? "MULCHTOC" : "TWOCHTOC")
            be(toc, 10, 4, 2)
            put(toc, 20, [4, multichannel ? 0 : 2])
            put(toc, 32, [UInt8(channels)])
            put(toc, 69, [UInt8(n)])
            be(toc, 72, sector, 4)
            tag(toc + 1, "SACDTRL1")
            tag(toc + 2, "SACDTRL2")
            tag(toc + 3, "SACDTTxt")
            for i in 0..<n {
                let first = sector
                // DST: shared segmentation and mapping, one zero FIR tap, two
                // probability entries of 1, all-zero arithmetic code (all-one residuals).
                let frame = multichannel
                    ? Data([0xfc, 0, 0, 0, 0x20]) + Data(repeating: 0, count: 159)
                    : Data(repeating: i == 0 ? 0x22 : 0x44, count: channels * 4704)
                let packetCount = (frame.count + 1999) / 2000
                for j in 0..<packetCount {
                    let start = 2000 * j, len = min(2000, frame.count - start)
                    let firstPacket = j == 0
                    put(sector, 0, [0x20 | (firstPacket ? 4 : 0) | (multichannel ? 1 : 0),
                                    (firstPacket ? 0x90 : 0x10) | UInt8(len >> 8), UInt8(truncatingIfNeeded: len)])
                    var offset = 3
                    if firstPacket {
                        put(sector, offset, [0, 0, UInt8(i)])
                        offset += 3
                        if multichannel { put(sector, offset, [UInt8(packetCount << 2) | 2]); offset += 1 }
                    }
                    put(sector, offset, Array(frame[start..<start + len]))
                    sector += 1
                }
                be(toc + 1, 8 + 4*i, first, 4)
                be(toc + 1, 1028 + 4*i, sector - first, 4)
                put(toc + 2, 8 + 4*i, [0, 0, UInt8(i)])
                put(toc + 2, 1028 + 4*i, [0, 0, 1])
                be(toc + 3, 8 + 2*i, 64 + 64*i, 2)
                put(toc + 3, 64 + 64*i, [1, 0, 0, 0, 1, 0x20] + Array("Title \(i+1)".utf8))
            }
            be(toc, 76, sector - 1, 4)
        }
        return image
    }

    private func directory() throws -> URL {
        let base = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("Muse-SACD-Test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testRealHelperBrowseExtractAndInvalidate() async throws {
        let dir = try directory()
        let url = dir.appendingPathComponent("odd.1.2.3:4 ; name.iso")
        try image().write(to: url)
        let helper = try Bundle.main.bundleURL.pathExtension == "app"
            ? XCTUnwrap(Bundle.main.url(forAuxiliaryExecutable: "sacd_extract"))
            : URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Helpers/sacd_extract")
        let service = SACDService(helper: helper, cache: dir.appendingPathComponent("cache"))
        let tracks = try await service.tracks(in: url)
        guard tracks.count == 3 else { return XCTFail("Expected three tracks, got \(tracks.count)") }
        XCTAssertEqual(tracks.map(\.area), ["stereo", "stereo", "multichannel"])
        XCTAssertEqual(tracks.map(\.number), [1, 2, 1])
        XCTAssertEqual(tracks[1].title, "Title 2")
        XCTAssertEqual(tracks[0].artist, "Fixture Artist")
        XCTAssertEqual(tracks[0].album, "Fixture Album")
        XCTAssertEqual(tracks[0].duration, 1/75.0)
        let stereo = try await service.materialize(tracks[1], from: url)
        let first = try await service.materialize(tracks[0], from: url)
        let album = try DSDAlbumSource(first: DSDSource(url: first.url), start: 0)
        let boundary = album.frames
        XCTAssertTrue(try album.append(DSDSource(url: stereo.url)))
        XCTAssertEqual(try album.rawFrames(frame: boundary-1, limit: 1), Data(repeating: 0x22, count: 4))
        XCTAssertEqual(try album.rawFrames(frame: boundary, limit: 1), Data(repeating: 0x44, count: 4))
        let surround = try await service.materialize(tracks[2], from: url)
        let a = try Data(contentsOf: stereo.url), b = try Data(contentsOf: surround.url)
        XCTAssertEqual(a[52], 2)
        XCTAssertEqual(b[52], 6)
        XCTAssertEqual(a[92], 0x22) // DSF stores each DSD byte bit-reversed.
        XCTAssertEqual(b[92..<92+4096], Data(repeating: 0xff, count: 4096))
        let modified = try stereo.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let hit = try await service.materialize(tracks[1], from: url)
        XCTAssertEqual(stereo.url, hit.url)
        XCTAssertEqual(try hit.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified,
                       "Cache usage must not invalidate a predecoded PCM head")
        try image().write(to: url, options: .atomic) // Same name and size, different inode.
        let replacement = try await service.materialize(tracks[1], from: url)
        XCTAssertNotEqual(stereo.url, replacement.url)
    }

    func testInvalidSourcesAndSelectors() async throws {
        let dir = try directory(), cache = dir.appendingPathComponent("cache")
        let service = SACDService(helper: dir.appendingPathComponent("unused"), cache: cache)
        do {
            _ = try await service.tracks(in: XCTUnwrap(URL(string: "https://example.invalid/a.iso")))
            XCTFail("Accepted a remote URL")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path)) }
        do {
            _ = try await service.materialize(SACDTrack(number: 1, title: "", album: "", artist: "",
                                                       area: "../escape", duration: 0), from: dir)
            XCTFail("Accepted an invalid selector")
        } catch { XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path)) }
    }

    func testCancellationCleansWorkingDirectory() async throws {
        let dir = try directory(), cache = dir.appendingPathComponent("cache")
        let helper = dir.appendingPathComponent("slow-helper")
        try Data("#!/bin/sh\nexec /bin/sleep 120\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let task = Task { try await SACDService(helper: helper, cache: cache).tracks(in: helper) }
        try await Task.sleep(nanoseconds: 200_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
    }
}
