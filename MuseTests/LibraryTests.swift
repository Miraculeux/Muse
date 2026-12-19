import XCTest
import AVFoundation
import ImageIO
import SwiftUI
import Vision
@testable import Muse

final class LibraryTests: XCTestCase {
    @MainActor func testThemeActionContrast() throws {
        func luminance(_ color: Color) throws -> Double {
            let rgb = try XCTUnwrap(NSColor(color).usingColorSpace(.sRGB))
            func linear(_ component: CGFloat) -> Double {
                component <= 0.04045 ? component / 12.92 : pow((component + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for theme in MuseTheme.allCases {
            let foreground = try luminance(theme.onAccent)
            let background = try luminance(theme.accent)
            let ratio = (max(foreground, background) + 0.05) / (min(foreground, background) + 0.05)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, theme.name)
        }
    }

    @MainActor func testThemeCardsUpdateOpenWindowsAndPersist() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(MuseTheme.vinyl.rawValue, forKey: MuseTheme.key)
        final class State { var theme: MuseTheme? }
        struct Probe: View {
            @Environment(\.museTheme) var theme
            let state: State
            var body: some View {
                MuseBackdrop().onChange(of: theme, initial: true) { _, value in state.theme = value }
            }
        }
        let state = State()
        let other = NSWindow(contentViewController: NSHostingController(rootView:
            Probe(state: state).modifier(MuseAppearance()).defaultAppStorage(defaults)))
        other.setContentSize(NSSize(width: 300, height: 240))
        other.orderFront(nil)
        defer { other.orderOut(nil) }
        let host = NSHostingController(rootView: MuseThemePicker().frame(width: 420)
            .padding(20).background { MuseBackdrop() }
            .overlay(alignment: .topLeading) { Color.accentColor.frame(width: 12, height: 12) }
            .modifier(MuseAppearance()).defaultAppStorage(defaults))
        let window = NSWindow(contentViewController: host)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(state.theme, .vinyl)
        XCTAssertEqual(other.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), .darkAqua)
        let themes: [MuseTheme] = [.sakura, .ocean, .matcha, .sunset, .midnight, .vinyl]
        var preview: NSColor?
        for index in [0, 1, 2, 3, 4, 5, 0] {
            let theme = themes[index]
            let y = CGFloat(60 + index / 3 * 115)
            let x = CGFloat(86 + index % 3 * 144)
            let local = NSPoint(x: x, y: host.view.isFlipped ? y : host.view.bounds.height - y)
            let point = host.view.convert(local, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertEqual(defaults.string(forKey: MuseTheme.key), theme.rawValue)
            XCTAssertEqual(state.theme, theme)
            XCTAssertEqual(other.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]),
                           index < 4 ? .aqua : .darkAqua)
            let view = host.view
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
            let sakura = try XCTUnwrap(bitmap.colorAt(x: Int(80 * scale), y: Int(58 * scale))?.usingColorSpace(.sRGB))
            if let preview {
                XCTAssertEqual(sakura.greenComponent, preview.greenComponent, accuracy: 0.01, theme.name)
                XCTAssertEqual(sakura.blueComponent, preview.blueComponent, accuracy: 0.01, theme.name)
            } else { preview = sakura }
            // Compare against the same window's rendered accent, including AppKit color management.
            let accent = try XCTUnwrap(bitmap.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB))
            let border = try XCTUnwrap(bitmap.colorAt(x: Int((x - 64.5) * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
            XCTAssertEqual(border.redComponent, accent.redComponent, accuracy: 0.05, theme.name)
            XCTAssertEqual(border.greenComponent, accent.greenComponent, accuracy: 0.05, theme.name)
            XCTAssertEqual(border.blueComponent, accent.blueComponent, accuracy: 0.05, theme.name)
        }
    }

    @MainActor func testTrackTableLeavesEmptyRowsTransparent() async throws {
        let model = MuseModel(activate: false, deviceProvider: { [] })
        let songs = (1...4).map(song)
        let content = MuseTrackTable(songs, model: model, albumOrder: true)
            .environmentObject(UPnPModel()).environmentObject(MusePlaylists())
            .background { MuseBackdrop() }.modifier(MuseAppearance())
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 1040, height: 550))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(250))
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        let tracks = try XCTUnwrap(table(in: controller.view))
        XCTAssertEqual(tracks.numberOfRows, songs.count)
        XCTAssertFalse(tracks.usesAlternatingRowBackgroundColors)
        XCTAssertGreaterThanOrEqual(tracks.rect(ofRow: 0).height, 36)
    }

    @MainActor func testPlayerTrackInfoOpensNowPlayingWithoutChangingTrack() async throws {
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let model = MuseModel(preferences: preferences, directory: directory, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let track = song(1)
        model.play([track], from: track)
        var expanded = false
        let root = MusePlayer(queueOpen: .constant(false),
                              nowPlaying: Binding(get: { expanded }, set: { expanded = $0 }),
                              showOutput: {}, openAlbum: { _ in }, canOpenAlbum: false, remoteLyrics: nil)
            .environmentObject(model)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: controller)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        for width: CGFloat in [1180, 850] {
            expanded = false
            window.setContentSize(NSSize(width: width, height: 108))
            try await Task.sleep(for: .milliseconds(120))
            let point = controller.view.convert(NSPoint(x: 94, y: 54), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            XCTAssertTrue(expanded, "Track info did not open Now Playing at width \(width)")
            XCTAssertEqual(model.current?.id, track.id)
            XCTAssertFalse(model.playing)
        }
    }

    @MainActor func testLongTrackTimelineKeepsStableOriginAcrossMinuteAndHourBoundaries() throws {
        struct Timeline: View {
            let model: MuseModel
            let seconds: Double
            @GestureState private var draft: Double?
            var body: some View {
                MuseTimeline(model: model, duration: model.playbackClock.duration, seconds: draft ?? seconds, draft: $draft)
            }
        }
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let model = MuseModel(preferences: preferences, directory: directory, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let track = Song(url: directory.appendingPathComponent("Long.flac"), title: "Long", artist: "", album: "",
                         albumArtist: "", disc: 1, number: 1, duration: 7200, rate: 44100, channels: 2, cover: nil, sacd: nil)
        model.play([track], from: track)
        func origin(_ seconds: Double) throws -> Int {
            let view = NSHostingView(rootView: Timeline(model: model, seconds: seconds)
                .frame(width: 360, height: 30).accentColor(.red).background(.white))
            view.frame.size = view.fittingSize
            view.layoutSubtreeIfNeeded()
            let pixels = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: pixels)
            return try XCTUnwrap((0..<pixels.pixelsWide).first { x in
                guard let color = pixels.colorAt(x: x, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent - color.greenComponent > 0.5
            })
        }
        XCTAssertEqual(try origin(599), try origin(600))
        XCTAssertEqual(try origin(3599), try origin(3600))
    }

    @MainActor func testEmptyTrackPagesFillSpaceBelowNotice() async throws {
        let model = MuseModel(activate: false)
        let index = MuseSearchIndex(tracks: [])
        for scope in [MuseTrackScope.frequent, .recent, .all] {
            var size = CGSize.zero
            let detail = VStack(alignment: .leading, spacing: 0) {
                Text("Notice").frame(height: 40)
                MuseIndexedTracks(index: index, scope: scope, query: "", model: model)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            }.frame(width: 800, height: 600)
            let window = NSWindow(contentViewController: NSHostingController(rootView: detail))
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(size, CGSize(width: 800, height: 560), "\(scope)")
        }
    }

    @MainActor func testNowPlayingRecordRotatesAndHoldsItsAngleWhilePaused() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).tiff")
        let cover = NSImage(size: NSSize(width: 100, height: 100), flipped: false) { rect in
            NSColor.black.setFill()
            rect.fill()
            NSColor.white.setFill()
            CGRect(x: 50, y: 0, width: 50, height: 100).fill()
            return true
        }
        try XCTUnwrap(cover.tiffRepresentation).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let hosting = NSHostingController(rootView: MuseRecord(cover: url, spinning: false))
        let window = NSWindow(contentViewController: hosting)
        window.setContentSize(NSSize(width: 240, height: 240))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func angle() throws -> Double {
            let view = hosting.view
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            // Locate the black/white boundary a quarter of the way up the label.
            let mid = bitmap.pixelsWide / 2, radius = bitmap.pixelsHigh / 6
            for x in (mid - radius)..<(mid + radius) {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2 + radius)?.usingColorSpace(.sRGB))
                if color.redComponent > 0.95 && color.greenComponent > 0.95 {
                    return atan(Double(x - mid) / Double(radius)) * 180 / .pi
                }
            }
            throw MuseError.message("Record label was not rendered")
        }
        try await Task.sleep(for: .milliseconds(300))
        let start = try angle()
        hosting.rootView = MuseRecord(cover: url, spinning: true)
        try await Task.sleep(for: .milliseconds(600))
        let moving = try angle()
        XCTAssertGreaterThan(abs(moving - start), 3)
        hosting.rootView = MuseRecord(cover: url, spinning: false)
        try await Task.sleep(for: .milliseconds(100))
        let paused = try angle()
        XCTAssertEqual(paused, moving, accuracy: 3)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(try angle(), paused, accuracy: 0.1)
        hosting.rootView = MuseRecord(cover: url, spinning: true)
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertGreaterThan(abs(try angle() - start), abs(paused - start) + 3)
    }

    @MainActor func testDisplayedLyricAdvancesWhenRestoredLocalTrackResumes() async throws {
        let key = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: key))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        let music = dir.appendingPathComponent("Music"), cache = dir.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        defer { prefs.removePersistentDomain(forName: key); try? FileManager.default.removeItem(at: dir) }
        do {
            let url = music.appendingPathComponent("Resume.wav")
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = 44100
            for _ in 0..<16 { try file.write(from: buffer) }
        }
        try "[00:00]Opening\n[00:02]Restored line\n[00:03]Following line\n[00:06]After seek"
            .write(to: music.appendingPathComponent("Resume.lrc"), atomically: true, encoding: .utf8)
        prefs.set([music.path], forKey: "roots")
        prefs.set(0, forKey: "volume"); prefs.set(false, forKey: "preferExclusivePCM")
        let previous = MuseModel(preferences: prefs, directory: cache, activate: false)
        previous.rescan()
        func wait(_ description: String, _ condition: () throws -> Bool) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(5))
            repeat {
                if try condition() { return }
                try await Task.sleep(for: .milliseconds(40))
            } while ContinuousClock.now < limit
            throw MuseError.message("Timed out: \(description)")
        }
        try await wait("Track scanned") { !previous.tracks.isEmpty }
        let track = try XCTUnwrap(previous.tracks.first)
        previous.play([track], from: track)
        previous.finishScrub(previous.beginScrub(), at: 2)
        previous.shutdown()
        let model = MuseModel(preferences: prefs, directory: cache)
        defer { model.shutdown() }
        guard model.effectiveDevice != nil else { throw XCTSkip("No audio output") }
        func player(expanded: Bool) -> some View {
            MusePlayer(queueOpen: .constant(false), nowPlaying: .constant(expanded), showOutput: {}, openAlbum: { _ in },
                       canOpenAlbum: false, remoteLyrics: nil).environmentObject(model)
                .modifier(MuseAppearance()).defaultAppStorage(prefs)
        }
        let hosting = NSHostingController(rootView: player(expanded: false))
        let window = NSWindow(contentViewController: hosting)
        window.setContentSize(NSSize(width: 1180, height: 150))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func displayedText() throws -> [String] {
            let view = hosting.view
            view.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let image = try XCTUnwrap(bitmap.cgImage)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }
        try await wait("Queue restored") { model.current != nil }
        try await wait("Restored lyric rendered") { try displayedText().contains("Restored line") }
        XCTAssertFalse(model.playing)
        model.toggle()
        try await wait("Playback advances past the next timestamp") { model.position >= 3 }
        try await wait("Following lyric rendered") { try displayedText().contains("Following line") }
        prefs.set(MuseTheme.midnight.rawValue, forKey: MuseTheme.key)
        try await wait("Dark theme applied during playback") {
            window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        XCTAssertTrue(model.playing)
        XCTAssertEqual(model.current?.id, track.id)
        model.toggle()
        model.seek(6)
        try await wait("Seek lyric rendered") { try displayedText().contains("After seek") }
        window.setContentSize(NSSize(width: 850, height: 520))
        hosting.rootView = player(expanded: true)
        try await wait("Expanded player shows the track and surrounding lyrics") {
            let text = try displayedText().joined(separator: " ")
            return text.contains("Resume") && text.contains("Following line") && text.contains("After seek")
        }
        hosting.rootView = player(expanded: false)
        try await wait("Collapsed player still shows the current lyric") {
            let text = try displayedText()
            return text.contains("After seek") && !text.contains("Following line")
        }
        model.cancelScrub(model.beginScrub())
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.position, 6)
        model.seekLyric(2, songID: "previous-track", play: true)
        model.seekLyric(2, songID: "previous-track", play: false)
        model.seekLyric(16, songID: track.id, play: true)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.position, 6)
        model.seekLyric(3, songID: track.id, play: false)
        XCTAssertEqual(model.position, 3)
        XCTAssertFalse(model.playing)
        model.seekLyric(2, songID: track.id, play: true)
        try await wait("Lyric button starts the paused song at its timestamp") {
            model.playing && model.position > 2.2 && model.position < 4
        }
        model.seekLyric(6, songID: track.id, play: true)
        try await wait("Lyric button keeps playing after a forward jump") { model.playing && model.position > 6.2 }
        let pending = model.beginScrub(), stoppedAt = model.position
        model.cancelScrub(pending)
        try await wait("Cancelled drag resumes the playback clock") { model.position > stoppedAt + 0.2 }
    }

    @MainActor func testLyricScrollFollowsDistantLinesWithoutScrollbars() async throws {
        let lines = (0..<60).map { String(format: "[00:%02d]Line %d", $0, $0) }.joined(separator: "\n")
        let lyrics = try XCTUnwrap(TimedLyrics.decode(Data(lines.utf8)))
        var played: Double?
        func view(_ index: Int, pointerY: CGFloat? = nil) -> some View {
            MuseLyricScroller(lyrics: lyrics, active: index, duration: 60, fontSize: 20, gutter: 90,
                              pointerY: pointerY, seek: { _ in }, play: { played = $0 })
        }
        let controller = NSHostingController(rootView: view(48))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 560, height: 320))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap(scrollView).first
        }
        try await Task.sleep(for: .milliseconds(250))
        let scroll = try XCTUnwrap(scrollView(controller.view))
        XCTAssertFalse(scroll.hasVerticalScroller)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 48 * 40, accuracy: 2)
        window.setContentSize(NSSize(width: 660, height: 480))
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(scroll.documentVisibleRect.minY, 48 * 60, accuracy: 2)
        let pointerY: CGFloat = 220
        func clickTime() async throws {
            let point = scroll.convert(NSPoint(x: 45, y: pointerY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        controller.rootView = view(48, pointerY: pointerY)
        try await Task.sleep(for: .milliseconds(100))
        try await clickTime()
        XCTAssertEqual(played, 49)
        controller.rootView = view(2, pointerY: pointerY)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertLessThan(scroll.documentVisibleRect.minY, 150)
        try await clickTime()
        XCTAssertEqual(played, 3)
    }

    func testSidecarLyricsFollowPlaybackAndBackwardSeek() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("Sample's 歌.flac")
        XCTAssertNil(try TimedLyrics.load(for: audio))
        let source = "\u{FEFF}[ar:test]\r\n[00:04.250][00:01.25]First\r\n[00:02.00]Second\r\n[00:03]\r\n[offset:+250]"
        try source.write(to: directory.appendingPathComponent("Sample's 歌.lrc"), atomically: true, encoding: .utf8)
        let lyrics = try XCTUnwrap(TimedLyrics.load(for: audio))
        XCTAssertNil(lyrics.line(at: 0.99))
        XCTAssertEqual(lyrics.line(at: 1), "First")
        XCTAssertNil(lyrics.line(at: 3))
        XCTAssertEqual(lyrics.line(at: 4), "First")
        XCTAssertEqual(lyrics.line(at: 1.75), "Second")
        XCTAssertNil(lyrics.index(at: 0.99))
        XCTAssertEqual(lyrics.index(at: 4), 3)
        XCTAssertEqual(lyrics.index(at: 3), 2)
        XCTAssertEqual(lyrics.index(at: 1), 0)
        let sidecar = audio.deletingPathExtension().appendingPathExtension("lrc")
        try "[01:00.002]Boundary\n[offset:1]".write(to: sidecar, atomically: true, encoding: .utf8)
        let boundary = try XCTUnwrap(TimedLyrics.load(for: audio))
        XCTAssertNil(boundary.line(at: 60.000999))
        XCTAssertEqual(boundary.line(at: 60.001), "Boundary")
        try "[ar:test]\n[00:00]".write(to: sidecar, atomically: true, encoding: .utf8)
        XCTAssertNil(try TimedLyrics.load(for: audio))
        let lastLine = Data("\n[00:01]Last".utf8)
        try (Data(repeating: 32, count: 1024 * 1024 - lastLine.count) + lastLine).write(to: sidecar)
        XCTAssertEqual(try TimedLyrics.load(for: audio)?.line(at: 1), "Last")
        try Data(repeating: 32, count: 1024 * 1024 + 1).write(to: sidecar)
        XCTAssertThrowsError(try TimedLyrics.load(for: audio)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadTooLarge)
        }
        let target = directory.appendingPathComponent("other.txt")
        try source.write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: sidecar)
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: target)
        XCTAssertThrowsError(try TimedLyrics.sidecarData(for: audio, sharing: true))
        XCTAssertEqual(try TimedLyrics.load(for: audio)?.line(at: 1), "First")
    }

    @MainActor func testRemoteSidebarHeaderSelectsAndDoubleClickTogglesDisclosure() async throws {
        let suite = "MuseTests.remoteSidebar.\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(["test-peer": "M4Pro"], forKey: "lanTrustedDevices")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = MuseWindow()
            .environmentObject(MuseModel(preferences: preferences, directory: directory, activate: false, deviceProvider: { [] }))
            .environmentObject(LANAudio(preferences: preferences))
            .environmentObject(UPnPModel())
            .environmentObject(MusePlaylists(directory: directory))
            .environmentObject(RAATMonitor())
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView, table.numberOfRows >= 9 { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(200))
        let content = try XCTUnwrap(window.contentView)
        let sidebar = try XCTUnwrap(table(in: content))
        let initialRows = sidebar.numberOfRows
        let outline = try XCTUnwrap(sidebar as? NSOutlineView)
        let headerRow = try XCTUnwrap((0..<initialRows).first { row in
            outline.level(forRow: row) == 1 && (outline.item(atRow: row).map { outline.isExpandable($0) } ?? false)
        })
        XCTAssertNotEqual(sidebar.selectedRow, headerRow)
        func click(_ row: Int, count: Int = 1) async throws {
            let rect = sidebar.rect(ofRow: row)
            let point = sidebar.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            for clickCount in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1
                    ))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.15))
        }
        try await click(headerRow)
        XCTAssertEqual(sidebar.selectedRow, headerRow)
        XCTAssertEqual(sidebar.numberOfRows, initialRows)
        let childCount = 2 + MuseSourceFormat.allCases.count
        try await click(headerRow, count: 2)
        XCTAssertEqual(sidebar.numberOfRows, initialRows + childCount)
        XCTAssertEqual(sidebar.selectedRow, headerRow)
        for row in (headerRow + 1)...(headerRow + childCount) {
            let item = try XCTUnwrap(outline.item(atRow: row))
            XCTAssertTrue(outline.delegate?.outlineView?(outline, shouldSelectItem: item) ?? true)
            sidebar.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(sidebar.selectedRow, row)
        }
        try await click(headerRow, count: 2)
        XCTAssertEqual(sidebar.numberOfRows, initialRows)
        XCTAssertEqual(sidebar.selectedRow, headerRow)
        let header = try XCTUnwrap(outline.item(atRow: headerRow))
        outline.expandItem(header)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sidebar.numberOfRows, initialRows + childCount)
        try await click(headerRow, count: 2)
        XCTAssertEqual(sidebar.numberOfRows, initialRows)
    }

    @MainActor func testMainWindowUsesNonCollapsingNativeSidebar() async throws {
        func sidebar(in view: NSView) -> NSSplitViewItem? {
            if let split = view as? NSSplitView, let controller = split.delegate as? NSSplitViewController,
               let item = controller.splitViewItems.first(where: { $0.behavior == .sidebar }) { return item }
            return view.subviews.lazy.compactMap { sidebar(in: $0) }.first
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var item: NSSplitViewItem?
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            item = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).compactMap { sidebar(in: $0) }.first
        } while item?.canCollapse != false && ContinuousClock.now < deadline
        let native = try XCTUnwrap(item)
        XCTAssertFalse(native.canCollapse)
        let view = native.viewController.view
        let toolbar = try XCTUnwrap(view.window?.toolbar)
        XCTAssertEqual(toolbar.items.suffix(2).map(\.label), [L10n.text("settings.title"), L10n.text("queue.title")])
        let split = try XCTUnwrap((native.viewController.parent as? NSSplitViewController)?.splitView)
        let pane = try XCTUnwrap(split.arrangedSubviews.first(where: { view.isDescendant(of: $0) }))
        let original = pane.frame.maxX
        XCTAssertEqual(pane.frame.width, 168, accuracy: 1, "The library sidebar should start at its minimum width")
        defer { split.setPosition(original, ofDividerAt: 0) }
        split.setPosition(0, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame.width, 168, accuracy: 1)
        split.setPosition(360, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame.width, 360, accuracy: 1)
        split.setPosition(split.bounds.width - 30, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.frame.width, 400, accuracy: 1)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        // Outside row content both areas should let the native sidebar material show through.
        for y: CGFloat in [75, 220] {
            let pixel = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide - Int(9 * scale), y: Int(y * scale)))
            XCTAssertLessThan(pixel.alphaComponent, 0.05)
        }
        native.isCollapsed = true
        split.layoutSubtreeIfNeeded()
        XCTAssertTrue(split.isSubviewCollapsed(pane))
        native.isCollapsed = false
        split.layoutSubtreeIfNeeded()
        XCTAssertFalse(split.isSubviewCollapsed(pane))
    }

    @MainActor func testDraggingPastQueueMinimumStopsWithoutCollapsing() {
        XCTAssertEqual(MuseQueueResize.width(start: 400, translation: 600), 238)
        XCTAssertEqual(MuseQueueResize.width(start: 238, translation: -50), 288)
        XCTAssertEqual(MuseQueueResize.width(start: 400, translation: 0, limit: 290), 400)
        XCTAssertEqual(MuseQueueResize.width(start: 400, translation: -20, limit: 290), 400)
        XCTAssertEqual(MuseQueueResize.width(start: 400, translation: 20, limit: 290), 270)
    }

    @MainActor func testWindowQueueLayoutSurvivesRepeatedPresentation() async throws {
        final class State: ObservableObject {
            @Published var open = false
            var visible = false
            var panelWidth: CGFloat = 0
            var detailWidths: [CGFloat] = []
        }
        struct Layout: View {
            @ObservedObject var state: State
            let model: MuseModel
            var body: some View {
                NavigationSplitView { Text("Library") } detail: {
                    MuseQueueSplit(isPresented: state.open) {
                        Text("Album").frame(maxWidth: .infinity)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { state.detailWidths.append($0) }
                    } panel: {
                        MuseQueue().environmentObject(model)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { state.panelWidth = $0 }
                            .onAppear { state.visible = true }.onDisappear { state.visible = false }
                    }.toolbar { Toggle("Queue", isOn: $state.open) }
                }
            }
        }
        let state = State(), model = MuseModel(activate: false, deviceProvider: { [] })
        model.enqueue([song(1), song(2)], next: false)
        let window = NSWindow(contentViewController: NSHostingController(rootView: Layout(state: state, model: model)))
        window.setContentSize(NSSize(width: 1180, height: 760))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for width in [1180, 850, 660, 1470] {
            window.setContentSize(NSSize(width: width, height: 760))
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(60))
            let closedWidth = try XCTUnwrap(state.detailWidths.last)
            let panelWidth = min(400, max(238, closedWidth - 282))
            for open in [true, false] {
                state.detailWidths = []
                state.open = open
                let expected = closedWidth - (open ? panelWidth : 0)
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                repeat {
                    try await Task.sleep(for: .milliseconds(20))
                    window.layoutIfNeeded()
                } while (state.visible != open || abs((state.detailWidths.last ?? -1) - expected) > 1)
                    && ContinuousClock.now < deadline
                XCTAssertEqual(state.visible, open)
                XCTAssertEqual(try XCTUnwrap(state.detailWidths.last), expected, accuracy: 1)
                XCTAssertTrue(state.detailWidths.allSatisfy { abs($0 - expected) <= 1 },
                              "The album wall must not reflow through intermediate widths: \(state.detailWidths)")
                if open { XCTAssertEqual(state.panelWidth, panelWidth, accuracy: 1) }
            }
        }
    }

    @MainActor func testQueueTitleFitsFullTextAtNarrowInspectorWidth() {
        let title = "The 4 Seasons: Violin Concerto in F Minor, Op. 8 No. 4, RV 297: II. Largo"
        let size = CGSize(width: 145, height: 1000)
        let track = Song(url: URL(fileURLWithPath: "/test/track.flac"), title: title, artist: "", album: "",
                         albumArtist: "", disc: 1, number: 1, duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let actual = NSHostingController(rootView: MuseQueueTitle(song: track).lineLimit(1)).sizeThatFits(in: size)
        let full = NSHostingController(rootView: Text(title)).sizeThatFits(in: size)
        let single = NSHostingController(rootView: Text(title).lineLimit(1)).sizeThatFits(in: size)
        XCTAssertGreaterThan(full.height, single.height)
        XCTAssertEqual(actual.height, full.height, accuracy: 1)
    }

    func testReplayGainTagReadersAndPeerCatalog() async throws {
        let root = try metadataDirectory(), files = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().appendingPathComponent("Fixtures")
        let metadata = MediaMetadata(tags: [.init(key: "REPLAYGAIN_ALBUM_GAIN", value: "-3 dB")])
        for name in ["tone.flac", "interchange.aiff", "aac.m4a", "wave.wav"] {
            let url = root.appendingPathComponent(name)
            try FileManager.default.copyItem(at: files.appendingPathComponent(name), to: url)
            if url.pathExtension == "wav" {
                var data = try Data(contentsOf: url)
                let tag = ID3v2File.encodeTag(frames: [
                    ID3Frame(id: "TPOS", data: ID3Frame.encodeText("2/3")),
                    ID3Frame(id: "TXXX", data: ID3Frame.encodeTXXX(description: "REPLAYGAIN_ALBUM_GAIN", value: "invalid")),
                    ID3Frame(id: "TXXX", data:
                    ID3Frame.encodeTXXX(description: "replaygain_album_gain", value: "-3 dB"))], padding: 0)
                func le(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).littleEndian) { Data($0) } }
                data.append(Data("id3 ".utf8) + le(tag.count) + tag)
                if !tag.count.isMultiple(of: 2) { data.append(0) }
                data.replaceSubrange(4..<8, with: le(data.count - 8))
                try data.write(to: url)
            } else { try MetadataService().write(metadata, to: url) }
            let songs = try await MusicLibrary.read(url: url, directory: root)
            let song = try XCTUnwrap(songs.first)
            XCTAssertEqual(song.replayGain?.albumDB, -3, name)
            if name == "wave.wav" { XCTAssertEqual(song.disc, 2) }
            var track = try XCTUnwrap(LANAudio.makeCatalog([song]).0.first)
            func roundTrip(_ track: LANTrack) throws -> Song {
                let bytes = try PropertyListEncoder().encode(track)
                let copy = try PropertyListDecoder().decode(LANTrack.self, from: bytes)
                return try XCTUnwrap(RemoteLibrary.Index([copy], peer: "test").albums.first?.songs.first)
            }
            XCTAssertEqual(try roundTrip(track).replayGain, song.replayGain)
            track.metadata?.replayGain = nil
            XCTAssertNil(try roundTrip(track).replayGain)
        }
    }

    func testReplayGainModesPeaksAndMalformedTags() throws {
        let md = MediaMetadata(tags: [
            .init(key: "ReplayGain_Track_Gain", value: " NaN dB "),
            .init(key: "replaygain_track_gain", value: " +6.0 DB\n"),
            .init(key: "REPLAYGAIN_TRACK_PEAK", value: "0.75"),
            .init(key: "REPLAYGAIN_ALBUM_GAIN", value: "-6.02060 dB"),
            .init(key: "REPLAYGAIN_ALBUM_PEAK", value: "-1")])
        var tags = ReplayGain(metadata: md)
        XCTAssertEqual(tags.multiplier(.off), 1)
        XCTAssertEqual(tags.multiplier(.track), 1 / 0.75, accuracy: 0.00001)
        XCTAssertEqual(tags.multiplier(.album), 0.5, accuracy: 0.00001)
        tags.albumDB = nil
        XCTAssertEqual(tags.multiplier(.album), tags.multiplier(.track))
        for value in ["", "3oops", "inf", "1000000 dB", "-inf"] {
            let bad = ReplayGain(metadata: MediaMetadata(tags: [.init(key: "REPLAYGAIN_TRACK_GAIN", value: value)]))
            XCTAssertEqual(bad.multiplier(.album), 1)
        }
    }

    @MainActor func testReplayGainCacheMigrationAndNativeItemGain() async throws {
        let directory = try metadataDirectory()
        let root = directory.appendingPathComponent("Music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("01.mp3")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/tone.mp3")
        try FileManager.default.copyItem(at: fixture, to: url)
        try ID3v2File.write(url: url, entries: [("replaygain_track_gain", "+6.02 dB")], cover: nil)
        func scan(_ old: MusicLibrary.Index) async throws -> MusicLibrary.Index {
            try await MusicLibrary.scan(roots: [root], old: old, directory: directory) { _ in }.cache
        }
        let index = try await scan([:])
        let entry = try XCTUnwrap(index[url.path]), song = try XCTUnwrap(entry.songs.first)
        XCTAssertEqual(song.replayGain?.trackDB, 6.02)
        var legacy = song
        legacy.replayGain = nil
        let data = try JSONEncoder().encode([url.path: MusicLibrary.Entry(modified: entry.modified, bytes: entry.bytes,
                                                                           songs: [legacy], rootPaths: entry.rootPaths)])
        let upgraded = try await scan(JSONDecoder().decode(MusicLibrary.Index.self, from: data))
        XCTAssertEqual(upgraded[url.path]?.songs, [song])
        let item = try await PCMPlaybackItem.load(song)
        item.setGain(try XCTUnwrap(song.replayGain).multiplier(.track))
        let parameters = try XCTUnwrap(item.audioMix?.inputParameters.first)
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(parameters.trackID, tracks.first?.trackID)
        func peak(for source: PCMPlaybackItem) async throws -> Float {
            let reader = try AVAssetReader(asset: source.asset)
            let sourceTracks = try await source.asset.loadTracks(withMediaType: .audio)
            let output = AVAssetReaderAudioMixOutput(audioTracks: sourceTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32])
            output.audioMix = source.audioMix
            let provider = reader.outputProvider(for: output)
            try reader.start()
            var result: Float = 0
            while let buffer = try await provider.next() {
                let bytes = try buffer.withUnsafeSampleBuffer { try XCTUnwrap(CMSampleBufferGetDataBuffer($0)).dataBytes() }
                bytes.withUnsafeBytes { for x in $0.bindMemory(to: Float.self) { result = max(result, abs(x)) } }
            }
            return result
        }
        XCTAssertNotNil(parameters.audioTapProcessor)
        let boosted = try await peak(for: item)
        item.setGain(1)
        XCTAssertNil(item.audioMix)
        let unity = try await peak(for: item)
        XCTAssertGreaterThan(unity, 0.01)
        XCTAssertEqual(boosted / unity, 2, accuracy: 0.001)
        let untagged = try await PCMPlaybackItem.load(legacy)
        untagged.setEQ(HeadphoneEQ(preamp: -6.020599913, bands: HeadphoneEQ.flat.bands))
        let attenuated = try await peak(for: untagged)
        XCTAssertEqual(attenuated / unity, 0.5, accuracy: 0.001)
        untagged.setGain(2)
        let combined = try await peak(for: untagged)
        XCTAssertEqual(combined / unity, 1, accuracy: 0.001)
        untagged.setEQ(nil)
        let restored = try await peak(for: untagged)
        XCTAssertEqual(restored / unity, 2, accuracy: 0.001)
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false)
        XCTAssertEqual(model.replayGainMode, .off)
        model.replayGainMode = .album
        XCTAssertEqual(MuseModel(preferences: prefs, activate: false).replayGainMode, .album)
    }
    @MainActor func testFixedUSBVolumeBypassesReplayGainOnlyForConfirmedOutput() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let dac = MuseDevice(id: 0, uid: "confirmed", name: "DAC", detail: "", rates: [])
        let other = MuseDevice(id: 1, uid: "other", name: "Other", detail: "", rates: [])
        prefs.set(dac.uid, forKey: "outputUID")
        prefs.set(0.25, forKey: "volume")
        prefs.set("track", forKey: "replayGainMode")
        let tags = ReplayGain(metadata: MediaMetadata(tags: [.init(key: "REPLAYGAIN_TRACK_GAIN", value: "-6.02060 dB")]))
        let initial = MuseModel(preferences: prefs, activate: false)
        XCTAssertEqual(initial.pcmLevels(forOutput: dac.uid, replayGain: tags).volume, 0.25)
        prefs.set([dac.uid], forKey: "fixedUSBOutputs")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [dac, other] })
        model.refreshDevices()
        XCTAssertTrue(model.volumeLocked)
        XCTAssertFalse(model.hardwareVolume)
        model.toggleMute()
        model.setVolumeDecibels(-30)
        let fixed = model.pcmLevels(forOutput: dac.uid, replayGain: tags)
        XCTAssertEqual(fixed.volume, 1)
        XCTAssertEqual(fixed.gain, 1)
        XCTAssertNoThrow(try model.validateFixedOutput(expected: dac.uid, actual: dac.uid))
        XCTAssertThrowsError(try model.validateFixedOutput(expected: dac.uid, actual: nil))
        XCTAssertThrowsError(try model.validateFixedOutput(expected: dac.uid, actual: other.uid))
        XCTAssertThrowsError(try model.validateFixedOutput(expected: other.uid, actual: dac.uid))
        model.chooseDevice(other.uid)
        XCTAssertFalse(model.volumeLocked)
        let normal = model.pcmLevels(forOutput: other.uid, replayGain: tags)
        XCTAssertEqual(normal.volume, 0.25)
        XCTAssertEqual(normal.gain, 0.5, accuracy: 0.00001)
        model.play([song(1)], at: 0)
        XCTAssertTrue(model.playing)
        model.chooseDevice(dac.uid)
        XCTAssertFalse(model.playing)
        XCTAssertTrue(model.volumeLocked)
        XCTAssertEqual(model.current, song(1))
        model.shutdown()
    }

    func testVolumeSliderQuantizationPreservesStepsAndClampsRange() {
        XCTAssertEqual(MuseVolumeScale.jackStep(at: 0.1, increasing: false), 0.01)
        let boundary = Double(Float(0.01)) * 100
        XCTAssertEqual(MuseVolumeScale.jackStep(at: boundary, increasing: true), 0.1)
        XCTAssertEqual(MuseVolumeScale.jackStep(at: boundary, increasing: false), 0.01)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-20.6, in: -60...0, step: 1), -21)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-20.4, in: -60...0, step: 1), -20)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-21.6, in: -60...0, step: 1), -22)
        XCTAssertEqual(MuseVolumeScale.sliderValue(-61, in: -60...0, step: 1), -60)
        XCTAssertEqual(MuseVolumeScale.sliderValue(1, in: -60...0, step: 1), 0)
        XCTAssertEqual(MuseVolumeScale.sliderValue(19.1, in: 0...100, step: 2.5), 20)
        XCTAssertEqual(MuseVolumeScale.sliderValue(4.9, in: -7...5, step: 2.5), 5)
        XCTAssertEqual(MuseVolumeScale.sliderValue(100, in: 0...100, step: 30), 100)
    }

    func testSoftwareSliderCannotUnmuteByTurningDown() {
        XCTAssertEqual(MuseVolumeScale.adjusted(-.infinity, by: -1, in: -60...0), -.infinity)
        XCTAssertEqual(MuseVolumeScale.adjusted(-.infinity, by: 1, in: -60...0), -60)
    }

    func testJackVolumeZonesAndMuteBoundary() throws {
        var level = JackVolume.hardware(JackVolume.minimum)
        XCTAssertEqual(level.gain, 1)
        for db in 1...30 {
            let quieter = level.nudged(up: false)
            XCTAssertEqual(quieter.scalar, JackVolume.minimum)
            XCTAssertEqual(quieter.gain, pow(10, -Double(db) / 20), accuracy: 0.000001)
            XCTAssertEqual(quieter.nudged(up: true), level)
            XCTAssertEqual(JackVolume(position: quieter.position), quieter)
            XCTAssertEqual(try JackVolume(stored: quieter.stored), quieter)
            level = quieter
        }

        XCTAssertEqual(level.nudged(up: false), .hardware(0))
        XCTAssertEqual(JackVolume.hardware(0).nudged(up: true), level)
        for scalar: Float in [0, 0.0001, 0.001, 0.01, 0.5, 1] {
            let hardware = JackVolume.hardware(scalar)
            XCTAssertEqual(JackVolume(position: hardware.position), hardware)
        }
    }

    func testSavedJackLevelDistinguishesMissingFromInvalid() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        XCTAssertNil(try JackVolume.saved(in: prefs, key: "level"))
        for invalid: Any in ["-20", true, 2, -40, -1.5] {
            prefs.set(invalid, forKey: "level")
            XCTAssertThrowsError(try JackVolume.saved(in: prefs, key: "level"))
        }
        prefs.set(-20, forKey: "level")
        XCTAssertEqual(try JackVolume.saved(in: prefs, key: "level"), .software(-20))
        XCTAssertThrowsError(try JackVolume.saved(in: prefs, key: "level", hardwareOnly: true))
    }

    @MainActor func testDecibelVolumeStepsAreSymmetricAndPreserveMuteAndPreferences() throws {
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set(0.7, forKey: "volume")
        let model = MuseModel(preferences: preferences, activate: false)
        defer { model.shutdown() }
        XCTAssertEqual(model.volume, 0.7, "Existing linear gain preferences must not change on upgrade")
        for start in [-50.0, -20, -6] {
            for step in [1.0, 0.1] {
                model.setVolumeDecibels(start)
                let before = model.volume
                model.setVolumeDecibels(model.volumeDecibels + step)
                XCTAssertEqual(20 * log10(model.volume / before), step, accuracy: 1e-10)
                model.setVolumeDecibels(model.volumeDecibels - step)
                XCTAssertEqual(model.volume, before, accuracy: 1e-10)
            }
        }
        model.setVolumeDecibels(-20.1)
        let beforeMute = model.volume
        model.toggleMute()
        XCTAssertEqual(model.volume, 0)
        XCTAssertEqual(model.volumeDecibels, -.infinity)
        model.toggleMute()
        XCTAssertEqual(model.volume, beforeMute)
        let restored = MuseModel(preferences: preferences, activate: false)
        XCTAssertEqual(restored.volumeDecibels, -20.1, accuracy: 1e-10)
        model.setVolumeDecibels(6)
        XCTAssertEqual(model.volume, 1, "Software volume must not amplify above unity")
        model.setVolumeDecibels(-100)
        XCTAssertEqual(model.volumeDecibels, -60, accuracy: 1e-10)
        let previous = model.volume
        model.setVolumeDecibels(.nan)
        XCTAssertEqual(model.volume, previous)
        XCTAssertNotNil(model.notice)
    }

    private func metadataDirectory() throws -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let directory = root.appendingPathComponent(".metadata-test-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testMetadataFLACInsertionAndLargePaddingKeepStreamInfoFirst() throws {
        let url = try metadataDirectory().appendingPathComponent("track.flac")
        let audio = Data([0xFF, 0xF8, 1, 2, 3])
        let original = Data("fLaC".utf8) + Data([0x80, 0, 0, 34]) + Data(count: 34) + audio
        try original.write(to: url)
        var file = try FlacFile.read(url)
        file.setVorbisComment(VorbisComment(vendor: "Muse", entries: [("TITLE", "Title")]))
        file.setFrontCover(FlacPicture(pictureType: 3, mimeType: "image/png", description: "",
                                       width: 1, height: 1, depth: 24, colors: 0, data: Data([1])))
        try file.write()
        let written = try FlacFile.read(url)
        XCTAssertEqual(written.blocks.first?.type, FlacBlockType.streamInfo)
        XCTAssertEqual(written.vorbisComment.entries.first?.value, "Title")
        XCTAssertEqual(try Data(contentsOf: url).suffix(audio.count), audio)
        let padded = try file.encodeMetadataArea(targetSize: 0x1_000100)
        let parsed = try FlacFile.parse(Data("fLaC".utf8) + padded + audio, url: url)
        XCTAssertEqual(parsed.audioOffset, padded.count + 4)
        XCTAssertGreaterThan(parsed.blocks.filter { $0.type == FlacBlockType.padding }.count, 1)
        file.setVorbisComment(VorbisComment(vendor: "Muse", entries: [("TITLE", String(repeating: "x", count: 0x1_000000))]))
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try file.write())
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertThrowsError(try VorbisComment.decode(Data([0, 0, 0, 0, 255, 255, 255, 255])))
        try MetadataService().write(MediaMetadata(), to: url)
        XCTAssertNil(try FlacFile.read(url).firstPicture)
    }

    func testMetadataID3CustomTextRoundTripsAndTruncatedTagIsNotOverwritten() throws {
        let url = try metadataDirectory().appendingPathComponent("track.mp3")
        let audio = Data(repeating: 0x55, count: 20)
        try audio.write(to: url)
        try ID3v2File.write(url: url, entries: [("MOOD", "Calm"), ("REPLAYGAIN_TRACK_GAIN", "-3.1 dB")], cover: nil)
        let decoded = try ID3v2File.read(url).decoded()
        XCTAssertEqual(decoded.entries.map(\.key), ["MOOD", "REPLAYGAIN_TRACK_GAIN"])
        XCTAssertEqual(decoded.entries.map(\.value), ["Calm", "-3.1 dB"])
        XCTAssertEqual(try Data(contentsOf: url).suffix(audio.count), audio)
        let frames = [ID3Frame(id: "TIT2", data: ID3Frame.encodeText("Title")),
                      ID3Frame(id: "TRCK", data: ID3Frame.encodeText("2/9"))]
        var unsynchronized = ID3v2File.encodeTag(frames: frames, padding: 0)
        var payload = Data()
        for byte in unsynchronized.dropFirst(10) {
            payload.append(byte)
            if byte == 0xFF { payload.append(0) }
        }
        unsynchronized = Data(unsynchronized.prefix(10)) + payload
        unsynchronized[5] = 0x80
        for i in 0..<4 { unsynchronized[6 + i] = UInt8((payload.count >> ((3 - i) * 7)) & 0x7F) }
        try (unsynchronized + audio).write(to: url)
        for summary in [false, true] {
            let tags = try ID3v2File.read(url, summaryOnly: summary).decoded().entries
            XCTAssertEqual(tags.map(\.value), ["Title", "2", "9"])
        }
        var v4Payload = Data()
        for byte in frames[0].data {
            v4Payload.append(byte)
            if byte == 0xFF { v4Payload.append(0) }
        }
        let v4Frame = Data("TIT2".utf8) + Data([0, 0, 0, UInt8(v4Payload.count), 0, 2]) + v4Payload
        let v4 = Data([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, UInt8(v4Frame.count)]) + v4Frame
        try (v4 + audio).write(to: url)
        for summary in [false, true] {
            XCTAssertEqual(try ID3v2File.read(url, summaryOnly: summary).decoded().entries.first?.value, "Title")
        }
        let front = ID3Frame.encodeAPIC(data: Data([1]), mime: "image/png")
        var back = ID3Frame.encodeAPIC(data: Data([2]), mime: "image/png")
        back[11] = 4
        let pictures = ID3v2File(url: url, frames: [ID3Frame(id: "APIC", data: front), ID3Frame(id: "APIC", data: back)], body: audio)
        XCTAssertEqual(pictures.decoded().cover?.data, Data([1]))
        let truncated = Data([0x49, 0x44, 0x33, 3, 0, 0, 0x7F, 0x7F, 0x7F, 0x7F]) + audio
        try truncated.write(to: url)
        XCTAssertThrowsError(try ID3v2File.write(url: url, entries: [("TITLE", "New")], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), truncated)
    }

    func testMetadataMalformedContainerWritesLeaveOriginalUntouched() throws {
        let dir = try metadataDirectory()
        let aiff = Data("FORM".utf8) + Data([0, 0, 0, 14]) + Data("AIFFSSND".utf8)
            + Data([0, 0, 0, 100, 1, 2])
        let dff = Data("FRM8".utf8) + Data(repeating: 0, count: 8) + Data("DSD DSD ".utf8)
            + Data(repeating: 0xFF, count: 8) + Data([1, 2])
        let avi = Data("RIFF".utf8) + Data([14, 0, 0, 0]) + Data("AVI LIST".utf8)
            + Data([100, 0, 0, 0, 1, 2])
        for (ext, bytes) in [("aiff", aiff), ("dff", dff), ("avi", avi)] {
            let url = dir.appendingPathComponent("track.\(ext)")
            try bytes.write(to: url)
            XCTAssertThrowsError(try MetadataService().write(MediaMetadata(), to: url))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        var dsf = Data("DSD ".utf8) + Data([28]) + Data(count: 7)
        dsf += Data([96]) + Data(count: 7) + Data([40]) + Data(count: 7)
        dsf += Data("fmt ".utf8) + Data([52]) + Data(count: 47)
        dsf += Data("data".utf8) + Data([16]) + Data(count: 7) + Data([1, 2, 3, 4])
        let url = dir.appendingPathComponent("track.dsf")
        try dsf.write(to: url)
        XCTAssertThrowsError(try DSFFile.write(url: url, entries: [("TITLE", "New")], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), dsf)
        dsf.replaceSubrange(20..<28, with: Data(count: 8))
        try dsf.write(to: url)
        try DSFFile.write(url: url, entries: [("TITLE", "New")], cover: nil)
        XCTAssertEqual(try DSFFile.read(url).decoded().entries.first?.value, "New")
        XCTAssertEqual(try Data(contentsOf: url)[92..<96], Data([1, 2, 3, 4]))
    }

    func testMetadataMP4ExtendedHeadersAndSplitMediaOffsets() throws {
        func be(_ value: UInt64, _ count: Int) -> Data {
            Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) })
        }
        func atom(_ type: String, _ payload: Data, extended: Bool = false) -> Data {
            if extended { return be(1, 4) + Data(type.utf8) + be(UInt64(payload.count + 16), 8) + payload }
            return be(UInt64(payload.count + 8), 4) + Data(type.utf8) + payload
        }
        func moov(_ offsets: [UInt64], wide: Bool = false) -> Data {
            let table = atom(wide ? "co64" : "stco", Data(count: 4) + be(UInt64(offsets.count), 4)
                             + offsets.reduce(Data()) { $0 + be($1, wide ? 8 : 4) })
            let track = atom("trak", atom("mdia", atom("minf", atom("stbl", table, extended: true))))
            let meta = atom("meta", Data(count: 4) + atom("ilst", Data()), extended: true)
            return atom("moov", track + atom("udta", meta, extended: true), extended: true)
        }
        let url = try metadataDirectory().appendingPathComponent("track.m4a")
        let first = atom("mdat", Data([11, 12, 13]))
        let second = atom("mdat", Data([21, 22, 23]))
        for wide in [false, true] {
            let oldMoov = moov([8, UInt64(first.count + moov([0, 0], wide: wide).count + 8)], wide: wide)
            try (first + oldMoov + second).write(to: url)
            try MP4File.write(url: url, entries: [("TITLE", "New title")], cover: nil)
            let data = try Data(contentsOf: url)
            XCTAssertEqual(try MP4File.read(url).decoded().entries.first?.value, "New title")
            let table = try XCTUnwrap(data.range(of: Data((wide ? "co64" : "stco").utf8))).lowerBound + 12
            let width = wide ? 8 : 4
            func offset(_ start: Int) -> Int { data[start..<start+width].reduce(0) { ($0 << 8) | Int($1) } }
            XCTAssertEqual(offset(table), 8)
            XCTAssertEqual(data[offset(table)], 11)
            XCTAssertEqual(data[offset(table + width)], 21)
        }
        for unsupported in [moov([UInt64(UInt32.max)]) + second,
                            atom("moov", atom("mvex", Data())) + second] {
            try unsupported.write(to: url)
            XCTAssertThrowsError(try MP4File.write(url: url, entries: [("TITLE", "New title")], cover: nil))
            XCTAssertEqual(try Data(contentsOf: url), unsupported)
        }
        let malformed = atom("moov", Data()) + be(1, 4) + Data("mdat".utf8) + be(UInt64.max, 8)
        try malformed.write(to: url)
        XCTAssertThrowsError(try MP4File.write(url: url, entries: [], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), malformed)
    }

    func testMetadataMatroskaTailTagsPreserveCueOffsetsAndFontAttachments() throws {
        func element(_ id: [UInt8], _ body: Data) -> Data {
            precondition(body.count < 127)
            return Data(id) + Data([0x80 | UInt8(body.count)]) + body
        }
        let header = element([0x1A, 0x45, 0xDF, 0xA3], Data())
        let seek = element([0x11, 0x4D, 0x9B, 0x74],
                           element([0x4D, 0xBB], element([0x53, 0xAB], Data([0x12, 0x54, 0xC3, 0x67]))
                                   + element([0x53, 0xAC], Data(repeating: 0xFF, count: 8))))
        let cluster = element([0x1F, 0x43, 0xB6, 0x75], Data([0xE7, 0x81, 0]))
        let cues = element([0x1C, 0x53, 0xBB, 0x6B], Data([0xBB, 0x80]))
        let font = element([0x61, 0xA7],
                           element([0x46, 0x60], Data("font/ttf".utf8)) + element([0x46, 0x5C], Data("FONT".utf8)))
        let attachments = element([0x19, 0x41, 0xA4, 0x69], font)
        let original = header + element([0x18, 0x53, 0x80, 0x67], seek + cluster + cues + attachments)
        let url = try metadataDirectory().appendingPathComponent("track.mka")
        try original.write(to: url)
        XCTAssertNil(try MatroskaFile.read(url).cover)
        let clusterOffset = try XCTUnwrap(original.range(of: cluster)).lowerBound
        let cuesOffset = try XCTUnwrap(original.range(of: cues)).lowerBound
        for title in ["First", "Second"] {
            try MatroskaFile.write(url: url, entries: [("TITLE", title)], cover: (Data([1, 2, 3]), "image/png"))
            let data = try Data(contentsOf: url)
            XCTAssertEqual(data.range(of: cluster)?.lowerBound, clusterOffset)
            XCTAssertEqual(data.range(of: cues)?.lowerBound, cuesOffset)
            XCTAssertNotNil(data.range(of: font))
            XCTAssertEqual(try MatroskaFile.read(url).entries.first?.value, title)
            XCTAssertEqual(try MatroskaFile.read(url, summaryOnly: true).entries.first?.value, title)
            XCTAssertEqual(try MatroskaFile.read(url).cover?.data, Data([1, 2, 3]))
        }
        let live = header + Data([0x18, 0x53, 0x80, 0x67, 0xFF, 0x1F, 0x43, 0xB6, 0x75, 0xFF, 0])
        try live.write(to: url)
        XCTAssertThrowsError(try MatroskaFile.write(url: url, entries: [("TITLE", "New")], cover: nil))
        XCTAssertEqual(try Data(contentsOf: url), live)
    }

    func testMetadataImageWritePreservesAllFrames() throws {
        let url = try metadataDirectory().appendingPathComponent("animation.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, 2, nil))
        let context = try XCTUnwrap(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8,
                                              bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for color in [CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)] {
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        try ImageFile.write(url: url, entries: [])
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 2)
        let tiff = url.deletingPathExtension().appendingPathExtension("tiff")
        let tiffDestination = try XCTUnwrap(CGImageDestinationCreateWithURL(tiff as CFURL, "public.tiff" as CFString, 1, nil))
        CGImageDestinationAddImage(tiffDestination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "Doe, Jane"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifISOSpeedRatings: [100]]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(tiffDestination))
        let entries = try ImageFile.read(tiff).entries
        try ImageFile.write(url: tiff, entries: entries)
        let saved = try ImageFile.read(tiff)
        XCTAssertEqual(saved.entries.first { $0.key == "TIFF:Artist" }?.value, "Doe, Jane")
        XCTAssertEqual(saved.entries.first { $0.key == "EXIF:ISOSpeedRatings" }?.value, "100")
        try ImageFile.write(url: tiff, entries: [])
        XCTAssertNil(try ImageFile.read(tiff).entries.first { $0.key == "TIFF:Artist" })
    }

    func testLibraryIndexAndAsyncCachePreserveAlbumsAndFolders() async throws {
        let root = URL(fileURLWithPath: "/Music")
        let tracks = (0..<30).map { i in
            Song(url: root.appendingPathComponent("Album \(i / 10)/\(i).flac"),
                 title: "Track \(i)", artist: "Artist", album: "Album \(i / 10)", albumArtist: "Artist",
                 disc: 1, number: i % 10, duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        }
        let index = try await MuseLibraryIndex.build(tracks: Array(tracks.reversed()), roots: [root], sort: .directory)
        XCTAssertEqual(index.albums.map(\.title), ["Album 0", "Album 1", "Album 2"])
        XCTAssertEqual(index.albums.flatMap(\.songs), tracks)
        XCTAssertEqual(index.artists.first?.albumIDs.count, 3)
        XCTAssertEqual(index.folders.first?.children?.count, 3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = ["fixture": MusicLibrary.Entry(modified: Date(), bytes: 0, songs: tracks, rootPaths: [root.path])]
        let writer = MusicLibrary.CacheWriter()
        try await writer.save(cache, to: url)
        let persisted = try JSONDecoder().decode(MusicLibrary.Index.self, from: Data(contentsOf: url))
        XCTAssertEqual(persisted["fixture"]?.songs, tracks)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await writer.save([:], to: url)
        }
        do { try await cancelled.value; XCTFail("Cancelled scan overwrote the cache") }
        catch is CancellationError {}
        XCTAssertEqual(try JSONDecoder().decode(MusicLibrary.Index.self, from: Data(contentsOf: url))["fixture"]?.songs, tracks)
    }

    @MainActor func testLargeLibraryIndexAndPersistenceKeepMainActorResponsive() async throws {
        let root = URL(fileURLWithPath: "/Music")
        let tracks = (0..<50_000).map { i in
            Song(url: root.appendingPathComponent("Album \(i / 10)/\(i).flac"),
                 title: "Track \(i)", artist: "Artist", album: "Album \(i / 10)", albumArtist: "Artist",
                 disc: 1, number: i % 10, duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        }
        let cache = Dictionary(uniqueKeysWithValues: tracks.map {
            ($0.id, MusicLibrary.Entry(modified: Date(), bytes: 0, songs: [$0], rootPaths: [root.path]))
        })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var longest = Duration.zero, ticks = 0
        let heartbeat = Task {
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                let now = ContinuousClock.now
                longest = max(longest, previous.duration(to: now)); ticks += 1; previous = now
            }
        }
        defer { heartbeat.cancel() }
        let index = try await MuseLibraryIndex.build(tracks: tracks, roots: [root], sort: .title)
        try await MusicLibrary.cacheWriter.save(cache, to: url)
        let noMatches = try await index.search.albums(index.albums, artists: index.artists, query: "unmatched",
                                                     artist: nil, includeParticipation: false)
        let rows = try await index.search.tracks(in: root, query: "")
        let sorted = try await MuseLibraryWork.sorted(rows, using: [KeyPathComparator(\Song.museTitle, order: .reverse)])
        XCTAssertEqual(index.albums.count, 5000)
        XCTAssertTrue(noMatches.isEmpty)
        XCTAssertEqual(sorted.count, tracks.count)
        XCTAssertEqual(sorted.first?.title, "Track 49999")
        XCTAssertGreaterThan(ticks, 0)
        print("50,000-song index/cache/search/folder/sort: longest main-actor heartbeat gap \(longest)")
        XCTAssertLessThan(longest, .milliseconds(200))
    }

    func testBackgroundSearchPreservesTokensArtistsFoldersAndCancellation() async throws {
        let first = Song(url: URL(fileURLWithPath: "/Music/CD1/01.flac"), title: "Café Song",
                         artist: "Guest", album: "Summer", albumArtist: "Owner", disc: 1, number: 1,
                         duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let second = Song(url: URL(fileURLWithPath: "/MusicOther/02.flac"), title: "Another",
                          artist: "Other", album: "Winter", albumArtist: "Other", disc: 1, number: 2,
                          duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        let songs = [first, second]
        let index = try await MuseLibraryIndex.build(tracks: songs, roots: [], sort: .title)
        for query in ["cafe owner", "  SUMMER  guest ", "01.flac", "Other", "missing"] {
            let actual = try await index.search.albums(index.albums, artists: index.artists, query: query,
                                                       artist: nil, includeParticipation: false)
            XCTAssertEqual(actual, index.albums.filter { $0.songs.contains { $0.museMatches(query) } })
        }
        let credited = try await index.search.albums(index.albums, artists: index.artists, query: "",
                                                     artist: "Guest", includeParticipation: false)
        let participated = try await index.search.albums(index.albums, artists: index.artists, query: "",
                                                         artist: "Guest", includeParticipation: true)
        XCTAssertTrue(credited.isEmpty)
        XCTAssertEqual(participated.flatMap(\.songs), [first])
        let folder = try await index.search.tracks(in: URL(fileURLWithPath: "/Music"), query: "cafe")
        XCTAssertEqual(folder, [first])
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await index.search.tracks(in: URL(fileURLWithPath: "/Music"), query: "")
        }
        do { _ = try await cancelled.value; XCTFail("Cancelled query published results") }
        catch is CancellationError {}
    }

    @MainActor func testAlbumArrowNavigationAcrossPartialRows() {
        typealias Wall = MuseCoverWall<MuseArtist>
        XCTAssertEqual(Wall.destination(from: nil, key: .downArrow, columns: 4, count: 10), 0)
        XCTAssertEqual(Wall.destination(from: 3, key: .rightArrow, columns: 4, count: 10), 4)
        XCTAssertEqual(Wall.destination(from: 4, key: .leftArrow, columns: 4, count: 10), 3)
        XCTAssertEqual(Wall.destination(from: 6, key: .downArrow, columns: 4, count: 10), 9)
        XCTAssertEqual(Wall.destination(from: 9, key: .downArrow, columns: 4, count: 10), 9)
        XCTAssertEqual(Wall.destination(from: 9, key: .upArrow, columns: 3, count: 10), 6)
    }

    @MainActor func testInvalidStoredSoftwareGainRemainsSilent() {
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        for value: Any in [true, "1.0", -1.0, 3.0, Double.nan] {
            prefs.set(value, forKey: "volume")
            prefs.set(value, forKey: "volumeBeforeMute")
            let model = MuseModel(preferences: prefs, activate: false)
            XCTAssertEqual(model.volume, 0)
            XCTAssertEqual(model.notice, L10n.text("volume.invalid"))
            model.toggleMute()
            XCTAssertEqual(model.volume, 0)
        }

    }

    @MainActor func testMalformedDoPConfirmationDoesNotEnablePassthrough() {
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let dac = MuseDevice(id: 0, uid: "test-dac", name: "DAC", detail: "", rates: [176400])
        let model = MuseModel(preferences: prefs, activate: false)
        for value: Any in ["512", true, 64.5, 65, Int.max] {
            prefs.set(value, forKey: "confirmed.test-dac")
            XCTAssertEqual(model.dopLimit(for: dac), 0)
        }
        prefs.set(128, forKey: "confirmed.test-dac")
        XCTAssertEqual(model.dopLimit(for: dac), 128)
    }

    @MainActor func testMuteRestoresVolumeAcrossRelaunchAndHonorsSliderChanges() {
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false)
        model.volume = 0.35
        model.toggleMute()
        XCTAssertEqual(model.volume, 0)
        let restored = MuseModel(preferences: prefs, activate: false)
        restored.toggleMute()
        XCTAssertEqual(restored.volume, 0.35)
        restored.volume = 0.18
        restored.toggleMute()
        restored.toggleMute()
        XCTAssertEqual(restored.volume, 0.18)
    }

    func song(_ n: Int) -> Song {
        Song(url: URL(fileURLWithPath: "/test/\(n).flac"), title: "\(n)", artist: "artist",
             album: "album", albumArtist: "artist", disc: 1, number: n,
             duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
    }

    @MainActor func testImageBadgesDrawBesideShortQueueTitle() throws {
        var track = Song(url: URL(fileURLWithPath: "/test/track.flac"), title: "美杜莎", artist: "", album: "",
                         albumArtist: "", disc: 1, number: 1, duration: 1, rate: 192000, channels: 2,
                         cover: nil, sacd: nil, flacBits: 24)
        for mqa in [false, true] {
            track.taggedMQA = mqa
            let row = MuseQueueTitle(song: track).frame(width: 320).environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: row)
            renderer.scale = 1
            let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            var ink = 0
            for y in 0..<pixels.pixelsHigh {
                for x in 0..<120 {
                    guard let c = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.8 else { continue }
                    if mqa ? min(c.redComponent, c.greenComponent, c.blueComponent) > 0.85 :
                        c.redComponent > 0.55 && c.greenComponent > 0.3 && c.blueComponent < 0.2 { ink += 1 }
                }
            }
            XCTAssertGreaterThan(ink, 20, mqa ? "MQA" : "Hi-Res")
        }
    }

    func testSourceFormatBadgesRespectResolutionAndExplicitTags() {
        func badge(_ ext: String, _ rate: Double, _ bits: Int?, mqa: Bool? = nil) -> String? {
            Song(url: URL(fileURLWithPath: "/test/MQA.\(ext)"), title: "Hi-Res", artist: "", album: "", albumArtist: "",
                 disc: 0, number: 0, duration: 1, rate: rate, channels: 2, cover: nil, sacd: nil,
                 flacBits: bits, taggedMQA: mqa).formatBadge
        }
        XCTAssertNil(badge("flac", 48000, 24))
        XCTAssertNil(badge("flac", 96000, 16))
        XCTAssertNil(badge("m4a", 96000, nil))
        XCTAssertNil(badge("mp3", 96000, 24, mqa: true))
        XCTAssertNil(badge("flac", .infinity, 24))
        XCTAssertEqual(badge("flac", 88200, 24), "Hi-Res")
        XCTAssertEqual(badge("flac", 96000, 24, mqa: true), "MQA")
        XCTAssertEqual(badge("iso", 2822400, nil), "DSD64")
        XCTAssertEqual(badge("dsf", 5644800, nil), "DSD128")
        XCTAssertEqual(badge("dff", 6144000, nil), "DSD128")
        XCTAssertEqual(badge("dff", 0, nil), "DSD")
        var metadata = MediaMetadata()
        metadata.tags = [.init(key: "TITLE", value: "MQA"), .init(key: "MQA", value: "no"), .init(key: "ENCODER", value: "MQA decoder"),
                         .init(key: "ENCODER", value: "MQAEncodeSimulator")]
        XCTAssertFalse(metadata.hasMQATag)
        metadata.tags.append(.init(key: "encoder", value: " MQAEncode v1.0"))
        XCTAssertTrue(metadata.hasMQATag)
    }

    func testFormatWallsShowWholeMatchingAlbumsAndRespectSearch() async throws {
        func track(_ name: String, _ album: String, _ ext: String, mqa: Bool = false) -> Song {
            Song(url: URL(fileURLWithPath: "/test/\(album)/\(name).\(ext)"), title: name, artist: "", album: album,
                 albumArtist: "", disc: 1, number: 0, duration: 1, rate: 96000, channels: 2, cover: nil, sacd: nil,
                 flacBits: name == "CD" ? 16 : 24, taggedMQA: mqa)
        }
        let mixed = [track("CD", "Mixed", "flac"), track("High", "Mixed", "flac"), track("Master", "Mixed", "flac", mqa: true)]
        let dsd = track("Concert", "Live", "dsf")
        let albums = [MuseAlbum(id: dsd.albumID, songs: [dsd]), MuseAlbum(id: mixed[0].albumID, songs: mixed)]
        XCTAssertEqual(MusePage.formatAlbums(.hiRes).destination(forAlbum: albums[1], peer: nil), .formatAlbums(.hiRes))
        XCTAssertEqual(MusePage.formatAlbums(.hiRes).destination(forAlbum: albums[0], peer: nil), .albums)
        let index = MuseSearchIndex(tracks: mixed + [dsd])
        let remote = RemoteLibrary.Index(LANAudio.makeCatalog(mixed + [dsd]).0, peer: "server")
        let hiResPage = MusePage.formatAlbums(.hiRes, peer: "server")
        let selected = try XCTUnwrap(remote.albums.first { $0.title == "Mixed" })
        XCTAssertEqual(hiResPage.selectedAlbum(selected.id, in: remote.albums), selected)
        let refreshed = RemoteLibrary.Index(LANAudio.makeCatalog([mixed[0], dsd]).0, peer: "server")
        XCTAssertNotNil(MusePage.remoteAlbums("server").selectedAlbum(selected.id, in: refreshed.albums))
        XCTAssertNil(hiResPage.selectedAlbum(selected.id, in: refreshed.albums))
        for (format, query, expected) in [(MuseSourceFormat.hiRes, "CD", [albums[1]]), (.mqa, "", [albums[1]]),
                                           (.dsd, "", [albums[0]]), (.dsd, "Mixed", [])] {
            let result = try await index.albums(albums, artists: [], query: query, artist: nil, includeParticipation: false, format: format)
            XCTAssertEqual(result, expected)
            let page = MusePage.formatAlbums(format, peer: "server")
            let remoteResult = try await remote.search.albums(remote.albums, artists: remote.artists, query: query, artist: nil,
                                                              includeParticipation: false, format: page.format)
            XCTAssertEqual(remoteResult.map(\.title), expected.map(\.title))
            XCTAssertEqual(remoteResult.map { $0.songs.count }, expected.map { $0.songs.count })
            if let album = remoteResult.first {
                XCTAssertEqual(page.destination(forAlbum: album, peer: "server"), page)
                XCTAssertEqual(page.destination(forAlbum: album, peer: "other"), .remoteAlbums("other"))
                XCTAssertEqual(page.destination(forAlbum: album, peer: nil), .albums)
            }
        }
    }

    func testMQABadgeMigratesFLACCacheAndReachesPeerCatalog() async throws {
        let directory = try metadataDirectory(), root = directory.appendingPathComponent("Music")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("01.flac")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/tone.flac")
        try FileManager.default.copyItem(at: fixture, to: url)
        try MetadataService().write(MediaMetadata(tags: [.init(key: "MQAENCODER", value: "MQAEncode v1.1"),
                                                         .init(key: "originalsamplerate", value: "96000")]), to: url)
        let first = try await MusicLibrary.scan(roots: [root], old: [:], directory: directory) { _ in }
        let entry = try XCTUnwrap(first.cache.values.first)
        var old = try XCTUnwrap(entry.songs.first)
        old.mqaOriginalRate = nil
        let legacy = first.cache.mapValues { MusicLibrary.Entry(modified: $0.modified, bytes: $0.bytes, songs: [old], rootPaths: $0.rootPaths) }
        let migrated = try await MusicLibrary.scan(roots: [root], old: legacy, directory: directory) { _ in }
        let track = try XCTUnwrap(migrated.visible.values.first?.songs.first)
        XCTAssertEqual(track.formatBadge, "MQA")
        XCTAssertEqual(track.mqaOriginalRate, 96000)
        let data = try PropertyListEncoder().encode(LANAudio.makeCatalog([track]).0)
        let catalog = try PropertyListDecoder().decode([LANTrack].self, from: data)
        let peerTrack = try XCTUnwrap(RemoteLibrary.Index(catalog, peer: "test").albums.first?.songs.first)
        XCTAssertEqual(peerTrack.formatBadge, "MQA")
        XCTAssertEqual(peerTrack.mqaOriginalRate, 96000)
    }

    func testPlaybackActivityBalancesLifetimesWithoutKeepingDisplayAwake() {
        var starts = 0, ends = 0
        var activity: PlaybackActivity? = PlaybackActivity(begin: { options in
            XCTAssertTrue(options.contains(.idleSystemSleepDisabled))
            XCTAssertFalse(options.contains(.idleDisplaySleepDisabled))
            starts += 1
            return NSObject()
        }, end: { _ in ends += 1 })
        activity?.setActive(false)
        XCTAssertEqual(starts, 0); XCTAssertEqual(ends, 0)
        activity?.setActive(true); activity?.setActive(true)
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 0)
        activity?.setActive(false); activity?.setActive(false)
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 1)
        activity?.setActive(true)
        XCTAssertEqual(starts, 2)
        activity = nil
        XCTAssertEqual(ends, 2)
    }

    func testGlobalViewsFilterAndRankLocalTracks() async throws {
        var first = song(1), second = song(2)
        first.addedAt = Date(timeIntervalSince1970: 10)
        second.addedAt = Date(timeIntervalSince1970: 20)
        let legacy = song(3), index = MuseSearchIndex(tracks: [first, legacy, second])
        let counts = [first.id: 2, second.id: 1]
        let recent = try await index.tracks(in: .recent, query: "", counts: counts)
        let frequent = try await index.tracks(in: .frequent, query: "artist", counts: counts)
        let all = try await index.tracks(in: .all, query: "album 3", counts: counts)
        XCTAssertEqual(recent.map(\.id), [second.id, first.id, legacy.id])
        XCTAssertEqual(frequent.map(\.id), [first.id, second.id])
        XCTAssertEqual(all.map(\.id), [legacy.id])
    }

    @MainActor func testAutoAdvanceKeepsLiveAirPlayRouteWithoutChangingSavedOutput() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let speaker = MuseDevice(id: 0, uid: "speaker", name: "Speaker", detail: "", rates: [])
        let airPlay = MuseDevice(id: 0, uid: "airplay", name: "AirPlay", detail: "", rates: [])
        var devices = [speaker, airPlay]
        prefs.set(speaker.uid, forKey: "outputUID")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { devices },
                              readSharedRoute: { _ in .airPlay(airPlay.uid) })
        defer { model.shutdown() }
        model.play([song(1), song(2)], at: 0)
        model.trackFinished()
        XCTAssertEqual(model.current, song(2))
        XCTAssertEqual(model.effectiveDevice, airPlay)
        XCTAssertEqual(prefs.string(forKey: "outputUID"), speaker.uid)
        devices = [speaker]
        model.refreshDevices()
        XCTAssertNil(model.effectiveDevice)
        model.chooseDevice(speaker.uid)
        XCTAssertEqual(model.effectiveDevice, speaker)
    }

    @MainActor func testMixedQueueReadsOutgoingRouteOnSkipRepeatAndJump() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let speaker = MuseDevice(id: 0, uid: "speaker", name: "", detail: "", rates: [])
        let wireless = MuseDevice(id: 0, uid: "wireless", name: "", detail: "", rates: [])
        prefs.set(speaker.uid, forKey: "outputUID")
        let local = song(1), catalog = LANAudio.makeCatalog([local]).0
        let remote = try XCTUnwrap(RemoteLibrary.Index(catalog, peer: "peer").albums.first?.songs.first)
        var outgoing: [String] = []
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [speaker, wireless] },
                              readSharedRoute: { model in
            outgoing.append(try XCTUnwrap(model.current?.id))
            return .airPlay(wireless.uid)
        })
        defer { model.shutdown() }
        model.play([local, remote], at: 0)
        model.next()
        XCTAssertEqual(model.current, remote)
        XCTAssertEqual(model.effectiveDevice, wireless)
        model.previous()
        model.setPlaybackMode(.repeatOne)
        model.trackFinished()
        model.playFromQueue(at: 1, revision: model.queueRevision)
        XCTAssertEqual(model.current, remote)
        XCTAssertEqual(outgoing, [local.id, remote.id, local.id, local.id])
    }

    @MainActor func testScrubRetainsAirPlayButConfirmedReturnToSpeakerClearsOverride() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let speaker = MuseDevice(id: 0, uid: "speaker", name: "", detail: "", rates: [])
        let wireless = MuseDevice(id: 0, uid: "airplay", name: "", detail: "", rates: [])
        prefs.set(speaker.uid, forKey: "outputUID")
        var route: MuseModel.SharedRoute? = .airPlay(wireless.uid)
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [speaker, wireless] },
                              readSharedRoute: { _ in route })
        defer { model.shutdown() }
        model.play([song(1), song(2), song(3)], at: 0)
        let scrub = model.beginScrub()
        route = nil
        model.finishScrub(scrub, at: 0)
        model.next()
        XCTAssertEqual(model.effectiveDevice, wireless)
        route = .other
        model.trackFinished()
        XCTAssertEqual(model.current, song(3))
        XCTAssertEqual(model.effectiveDevice, speaker)
    }

    @MainActor func testFailedRouteReadInvalidatesScrubWithoutChangingPosition() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let speaker = MuseDevice(id: 0, uid: "speaker", name: "", detail: "", rates: [])
        prefs.set(speaker.uid, forKey: "outputUID")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [speaker] },
                              readSharedRoute: { _ in throw MuseError.message("route unavailable") })
        defer { model.shutdown() }
        model.play([song(1)], at: 0)
        let scrub = model.beginScrub()
        model.finishScrub(scrub, at: 1)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.notice, "route unavailable")
        XCTAssertEqual(model.position, 0)
    }

    @MainActor func testPlaybackSleepProtectionReleasesWhenOutputIsUnavailable() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set("missing-output-\(suite)", forKey: "outputUID")
        var starts = 0, ends = 0
        let activity = PlaybackActivity(begin: { _ in starts += 1; return NSObject() }, end: { _ in ends += 1 })
        let model = MuseModel(preferences: prefs, activate: false, playbackActivity: activity)
        defer { model.shutdown() }
        XCTAssertEqual(starts, 0)
        model.play([song(1)], from: song(1))
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.notice, L10n.text("output.unavailable"))
        XCTAssertEqual(starts, 1); XCTAssertEqual(ends, 1)
        model.shutdown()
        XCTAssertEqual(ends, 1)
    }

    @MainActor func testFrequentStatsCountLocalCompletionsButNotSkipsOrPeerTracks() throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let local = song(1), skipped = song(2)
        let peer = Song(url: URL(string: "muse-peer://library/example")!, title: "Remote", artist: "", album: "", albumArtist: "",
                        disc: 0, number: 0, duration: 1, rate: 44100, channels: 2, cover: nil, sacd: nil)
        model.play([skipped, local, peer], at: 0)
        model.next()
        model.setPlaybackMode(.repeatOne)
        model.trackFinished()
        model.setPlaybackMode(.sequential)
        model.trackFinished()
        model.trackFinished()
        XCTAssertEqual(model.playCounts, [local.id: 2])
        XCTAssertEqual(MuseModel(preferences: prefs, activate: false).playCounts, model.playCounts)
    }

    @MainActor func testRepeatModesHandleCompletionAndManualSkip() {
        let model = MuseModel(preferences: UserDefaults(suiteName: UUID().uuidString)!, activate: false)
        defer { model.shutdown() }
        let songs = (1...4).map(song)
        model.play(songs, from: songs[1])
        model.setPlaybackMode(.repeatOne)
        model.trackFinished()
        XCTAssertEqual(model.current, songs[1])
        XCTAssertEqual(model.upcoming, Array(songs.suffix(2)))
        model.next()
        XCTAssertEqual(model.current, songs[2])
        model.removeQueued(at: [2])
        model.setPlaybackMode(.repeatAll)
        model.trackFinished()
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(model.upcoming, [songs[1], songs[2]])
    }

    @MainActor func testShufflePlaysWholeListOnceStartingInMiddle() {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = MuseModel(preferences: prefs, activate: false)
        defer { model.shutdown() }
        let songs = (1...8).map(song)
        model.play(songs + [songs[1]], from: songs[3])
        model.setPlaybackMode(.shuffle)
        model.enqueue([songs[3], songs[7]], next: false)
        XCTAssertEqual(model.current, songs[3])
        XCTAssertEqual(MuseModel(preferences: prefs, activate: false).playbackMode, .shuffle)
        let round = [songs[3]] + model.upcoming
        XCTAssertEqual(round.count, songs.count)
        XCTAssertEqual(Set(round), Set(songs))
        for expected in round {
            XCTAssertEqual(model.current, expected)
            model.trackFinished()
        }
        XCTAssertNil(model.current)
        XCTAssertFalse(model.playing)
    }

    @MainActor func testMediaKeysRespectPausedStateAndQueueOrder() {
        let model = MuseModel(preferences: UserDefaults(suiteName: UUID().uuidString)!, activate: false)
        defer { model.shutdown() }
        XCTAssertEqual(MediaKeyAction.toggle.perform(on: model), .noSuchContent)
        let songs = (1...3).map(song)
        model.enqueue(songs, next: false)
        XCTAssertEqual(MediaKeyAction.pause.perform(on: model), .success)
        XCTAssertNil(model.current)
        XCTAssertEqual(MediaKeyAction.play.perform(on: model), .success)
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(MediaKeyAction.next.perform(on: model), .success)
        XCTAssertEqual(model.current, songs[1])
        XCTAssertEqual(MediaKeyAction.previous.perform(on: model), .success)
        XCTAssertEqual(model.current, songs[0])
        XCTAssertEqual(MediaKeyAction.pause.perform(on: model), .success)
        XCTAssertEqual(MediaKeyAction.pause.perform(on: model), .success)
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.upcoming, Array(songs.dropFirst()))
    }

    @MainActor func testReplayFromHistoryPreservesOccurrencesAndFollowingQueue() {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let a = song(1), b = song(2), c = song(3)
        model.play([a, b, a, c], at: 0)
        for _ in 0..<3 { model.trackFinished() }
        XCTAssertEqual(model.history, [a, b, a])
        let revision = model.queueRevision
        model.playFromQueue(at: 2, revision: revision)
        XCTAssertEqual(model.current, a)
        XCTAssertEqual(model.history, [a, b])
        XCTAssertEqual(model.upcoming, [c])
        model.playFromQueue(at: 0, revision: revision)
        XCTAssertEqual(model.history, [a, b])
        model.trackFinished()
        model.trackFinished()
        XCTAssertNil(model.current)
        XCTAssertEqual(model.history, [a, b, a, c])
        model.playFromQueue(at: 1, revision: model.queueRevision)
        XCTAssertEqual(model.current, b)
        XCTAssertEqual(model.history, [a])
        XCTAssertEqual(model.upcoming, [a, c])
        model.trackFinished()
        XCTAssertEqual(model.current, a)
    }

    @MainActor func testPlayingAnotherAlbumReplacesVisibleQueue() async throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        func album(_ title: String, count: Int) -> MuseAlbum {
            MuseAlbum(id: title, songs: (1...count).map { number in
                Song(url: URL(fileURLWithPath: "/test/\(title)/\(number).flac"), title: "\(title) \(number)",
                     artist: "artist", album: title, albumArtist: "artist", disc: 1, number: number,
                     duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
            })
        }
        let first = album("月出", count: 4)
        let second = album("呸", count: 10)
        model.play(first.defaultSongs, from: try XCTUnwrap(first.defaultSongs.first))
        model.next()
        let window = NSWindow(contentViewController: NSHostingController(rootView: MuseQueue().environmentObject(model)))
        window.setContentSize(NSSize(width: 400, height: 650))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        try await Task.sleep(for: .milliseconds(150))
        let original = try XCTUnwrap(window.contentView.flatMap(table(in:)))
        XCTAssertEqual(original.numberOfRows, 4)
        original.selectRowIndexes([2], byExtendingSelection: false)
        try await Task.sleep(for: .milliseconds(50))
        model.play(second.defaultSongs, from: try XCTUnwrap(second.defaultSongs.first))
        try await Task.sleep(for: .milliseconds(300))
        let visible = try XCTUnwrap(window.contentView.flatMap(table(in:)))
        XCTAssertEqual(model.queueRows, second.defaultSongs)
        XCTAssertEqual(visible.numberOfRows, second.defaultSongs.count)
        XCTAssertEqual(visible.selectedRow, -1)
        let revision = model.queueRevision
        visible.selectRowIndexes([3], byExtendingSelection: false)
        try await Task.sleep(for: .milliseconds(50))
        let third = album("Third", count: 10)
        model.play(third.defaultSongs, at: 0)
        try await Task.sleep(for: .milliseconds(150))
        let replacement = try XCTUnwrap(window.contentView.flatMap(table(in:)))
        XCTAssertEqual(replacement.selectedRow, -1)
        model.removeQueued(at: [3], revision: revision)
        XCTAssertEqual(model.queueRows, third.defaultSongs)
        model.enqueue(first.defaultSongs, next: false)
        XCTAssertEqual(model.queueRows, third.defaultSongs + first.defaultSongs)
    }

    @MainActor func testUnifiedQueueDoubleClickPlaysTheClickedOccurrence() async throws {
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let a = song(1), b = song(2), c = song(3)
        model.play([a, b, a, c], at: 0)
        model.next()
        let window = NSWindow(contentViewController: NSHostingController(rootView: MuseQueue().environmentObject(model)))
        window.setContentSize(NSSize(width: 360, height: 340))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(150))
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        let list = try XCTUnwrap(window.contentView.flatMap(table(in:)))
        XCTAssertEqual(list.numberOfRows, 4)
        func click(_ index: Int, count: Int) async throws {
            let rect = list.rect(ofRow: index)
            let point = list.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            for n in 1...count {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 0, clickCount: n, pressure: 1))
                    NSApp.postEvent(event, atStart: false)
                }
            }
            try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1))
        }
        try await click(2, count: 1)
        XCTAssertEqual(model.current, b)
        try await click(2, count: 2)
        XCTAssertEqual(model.current, a)
        XCTAssertEqual(model.history, [a, b])
        XCTAssertEqual(model.upcoming, [c])
        let revision = model.queueRevision
        try await click(2, count: 2)
        XCTAssertNotEqual(model.queueRevision, revision)
        XCTAssertEqual(model.upcoming, [c])
        try await click(0, count: 2)
        XCTAssertEqual(model.history, [])
        XCTAssertEqual(model.upcoming, [b, a, c])
    }

    @MainActor func testShuffleAfterQueueEndRestoresOnlyNewEntriesInOrder() {
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let a = song(1), b = song(2), c = song(3)
        model.play([a], at: 0)
        model.trackFinished()
        model.enqueue([b, a, b], next: false)
        model.setPlaybackMode(.shuffle)
        XCTAssertEqual(model.upcoming.count, 2)
        XCTAssertEqual(Set(model.upcoming), Set([a, b]))
        model.enqueue([c], next: true)
        model.setPlaybackMode(.sequential)
        XCTAssertEqual(model.upcoming, [c, b, a, b])
        XCTAssertEqual(model.history, [a])
        model.next()
        model.next()
        model.next()
        XCTAssertEqual(model.current, a)
        model.setPlaybackMode(.shuffle)
        model.setPlaybackMode(.sequential)
        XCTAssertEqual(model.upcoming, [b])
    }

    @MainActor func testShuffleRespectsDuplicateChosenInMiddleOfPlaylist() {
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let a = song(1), b = song(2), c = song(3), d = song(4)
        for startShuffled in [false, true] {
            model.setPlaybackMode(startShuffled ? .shuffle : .sequential)
            model.play([a, b, a, c], at: 2)
            model.setPlaybackMode(.shuffle)
            model.enqueue([d], next: true)
            model.setPlaybackMode(.sequential)
            XCTAssertEqual(model.upcoming, [d, c])
        }
    }

    @MainActor func testEditingAcrossCurrentRowKeepsOccurrenceAndPausedState() {
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let a = song(1), b = song(2), c = song(3)
        model.play([a, b, a, c], at: 0)
        model.playFromQueue(at: 2, revision: model.queueRevision)
        model.moveQueued(from: [0], to: 3)
        XCTAssertEqual(model.history, [b])
        XCTAssertEqual(model.current, a)
        XCTAssertEqual(model.upcoming, [a, c])
        model.removeQueued(at: [0])
        XCTAssertEqual(model.queueRows, [a, a, c])
        model.removeQueued(at: [0])
        XCTAssertEqual(model.current, a)
        XCTAssertEqual(model.upcoming, [c])
        XCTAssertFalse(model.playing)
        model.moveQueued(from: [0], to: 2)
        XCTAssertEqual(model.history, [c])
        model.setPlaybackMode(.repeatAll)
        model.removeQueued(at: [1])
        XCTAssertNil(model.current)
        XCTAssertEqual(model.queueRows, [c])
        model.removeQueued(at: [0])
        XCTAssertTrue(model.queueRows.isEmpty)
    }

    @MainActor func testShuffleEditsPreserveOrderedPlaylistAndCurrentOccurrence() throws {
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let a = song(1), b = song(2), c = song(3), d = song(4)
        model.setPlaybackMode(.shuffle)
        model.play([a, b, a, c], at: 2)
        model.enqueue([d], next: true)
        model.removeQueued(at: [1])
        model.setPlaybackMode(.sequential)
        XCTAssertEqual(model.current, a)
        XCTAssertEqual(model.upcoming, [c])
        model.setPlaybackMode(.repeatAll)
        model.next()
        model.next()
        XCTAssertEqual(model.queueRows, [a, b, a, c])

        model.setPlaybackMode(.shuffle)
        model.play([a, b, a, c], at: 2)
        model.enqueue([d], next: true)
        model.moveQueued(from: [1], to: 0)
        XCTAssertEqual(model.history, [d])
        model.setPlaybackMode(.repeatAll)
        XCTAssertEqual(model.upcoming, [c])
        model.next()
        model.next()
        XCTAssertEqual(model.queueRows, [a, b, d, a, c])

        model.setPlaybackMode(.shuffle)
        model.play([a, b, c, b, d], at: 0)
        model.removeQueued(at: [try XCTUnwrap(model.queueRows.firstIndex(of: b))])
        model.setPlaybackMode(.sequential)
        XCTAssertEqual(model.upcoming, [c, b, d])
    }

    @MainActor func testQueueSnapshotAndNonInterruptingEdits() {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = MuseModel(preferences: prefs, activate: false)
        let songs = (1...5).map(song)
        model.play(songs, from: songs[2]); model.shutdown()
        XCTAssertEqual(model.current, songs[2])
        XCTAssertEqual(model.upcoming, Array(songs.suffix(2)))
        model.enqueue([songs[0]], next: true); model.enqueue([songs[1]], next: false)
        model.moveQueued(from: [1], to: 5)
        XCTAssertEqual(model.upcoming.map(\.number), [4,5,2,1])
        model.removeQueued(at: [1,3])
        XCTAssertEqual(model.upcoming.map(\.number), [5,1])
        XCTAssertEqual(model.current, songs[2])
    }

    @MainActor func testStaleQueueActionsCannotEditTheReplacementRow() {
        let model = MuseModel(activate: false, deviceProvider: { [] })
        let a = song(1), b = song(2)
        model.enqueue([a, b, a], next: false)
        let revision = model.queueRevision
        model.removeQueued(at: [0], revision: revision)
        model.removeQueued(at: [0], revision: revision)
        model.moveQueued(from: [2], to: 0, revision: revision)
        XCTAssertEqual(model.upcoming, [b, a])
        XCTAssertEqual(model.notice, L10n.text("queue.changed"))
        model.moveQueued(from: [1], to: 0, revision: model.queueRevision)
        XCTAssertEqual(model.upcoming, [a, b])
    }

    @MainActor func testScrubbingPreservesTrackAndQueueAndIgnoresStaleRelease() {
        let model = MuseModel(preferences: UserDefaults(suiteName: UUID().uuidString)!, activate: false)
        defer { model.shutdown() }
        let songs = (1...3).map(song)
        model.play(songs, from: songs[0])
        let midpoint = model.beginScrub()
        model.finishScrub(midpoint, at: 5)
        XCTAssertEqual(model.current, songs[0]); XCTAssertEqual(model.position, 5)
        XCTAssertEqual(model.upcoming, Array(songs.dropFirst()))
        model.finishScrub(model.beginScrub(), at: 10)
        XCTAssertFalse(model.playing); XCTAssertEqual(model.current, songs[0]); XCTAssertEqual(model.position, 10)
        model.finishScrub(model.beginScrub(), at: 2)
        XCTAssertFalse(model.playing); XCTAssertEqual(model.position, 2)
        let stale = model.beginScrub()
        model.next()
        model.finishScrub(stale, at: 8)
        XCTAssertEqual(model.current, songs[1]); XCTAssertEqual(model.position, 0)
    }

    @MainActor func testDoPContinuationTracksAudibleBoundariesAndDuplicateOccurrences() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let device = MuseDevice(id: 0, uid: "album-test", name: "test", detail: "", rates: [])
        prefs.set(device.uid, forKey: "outputUID")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [device] })
        defer { model.shutdown() }
        func dsd(_ i: Int) -> Song {
            Song(url: URL(fileURLWithPath: "/test/\(i).dsf"), title: "\(i)", artist: "", album: "", albumArtist: "",
                 disc: 1, number: i, duration: 10, rate: 2822400, channels: 2, cover: nil, sacd: nil)
        }
        let first = dsd(1), second = dsd(2), pcm = song(3)
        model.play([first, second, second, pcm], at: 0)
        let tail = model.dopSuccessors(after: first)
        XCTAssertEqual(tail, [second, second])
        XCTAssertFalse(model.acceptDoPContinuation([first], frameCounts: [5,10], carrier: 10, start: 2))
        XCTAssertTrue(model.acceptDoPContinuation(tail, frameCounts: [5,10,20], carrier: 10, start: 2))
        model.syncDoPPosition(2.4)
        XCTAssertEqual(model.current, first)
        model.syncDoPPosition(2.5)
        XCTAssertEqual(model.current, second)
        XCTAssertEqual(model.position, 0)
        XCTAssertEqual(model.playbackClock.duration, 1)
        model.syncDoPPosition(3.75)
        XCTAssertEqual(model.history, [first, second])
        XCTAssertEqual(model.upcoming, [pcm])
        XCTAssertEqual(model.playCounts[first.id], 1)
        XCTAssertEqual(model.playCounts[second.id], 1)
        XCTAssertEqual(model.position, 0.25)
        model.trackFinished()
        XCTAssertEqual(model.current, pcm)
        XCTAssertEqual(model.playCounts[second.id], 2)
    }

    @MainActor func testRemoteDoPVolumeLocksBeforeOwnershipAndUnlocksOnPCM() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        model.remotePreparing(dop: true)
        XCTAssertTrue(model.hardwareVolume)
        XCTAssertFalse(model.outputIsExclusive)
        model.remoteReady("DoP", dop: true)
        XCTAssertTrue(model.hardwareVolume)
        XCTAssertTrue(model.outputIsExclusive)
        model.remoteReady("PCM", dop: false)
        XCTAssertFalse(model.hardwareVolume)
        XCTAssertFalse(model.outputIsExclusive)
    }

    @MainActor func testLocalIntegerOutputPreferenceDoesNotInterruptRemoteFLAC() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let device = MuseDevice(id: 0, uid: "test-dac", name: "DAC", detail: "", rates: [])
        prefs.set(device.uid, forKey: "outputUID")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [device] })
        defer { model.shutdown() }
        let track = Song(url: URL(string: "muse-peer://library/track.flac")!, title: "Remote", artist: "",
                         album: "", albumArtist: "", disc: 1, number: 1, duration: 10, rate: 96000,
                         channels: 2, cover: nil, sacd: nil, sourcePeer: "peer")
        model.play([track], at: 0)
        model.setStrictFLAC(true)
        XCTAssertTrue(model.playing)
        XCTAssertFalse(model.hardwareVolume)
        model.setStrictFLAC(false)
        XCTAssertTrue(model.playing)
    }

    @MainActor func testStrictFLACVolumeStaysLockedDuringTrackChanges() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let device = MuseDevice(id: 0, uid: "test-dac", name: "Test DAC", detail: "", rates: [])
        prefs.set(device.uid, forKey: "outputUID")
        prefs.set(true, forKey: "strictFLAC")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [device] })
        defer { model.shutdown() }
        let tracks = [song(1), song(2)]
        model.play(tracks, at: 0)
        XCTAssertTrue(model.hardwareVolume)
        var observedUnlock = false
        let changes = model.objectWillChange.sink {
            if !model.hardwareVolume { observedUnlock = true }
        }
        model.next()
        changes.cancel()
        XCTAssertFalse(observedUnlock)
        XCTAssertEqual(model.current, tracks[1])
        XCTAssertTrue(model.hardwareVolume)
        XCTAssertFalse(model.outputIsExclusive)
        let volume = model.volume
        model.toggleMute()
        model.setVolumeDecibels(-30)
        XCTAssertEqual(model.volume, volume)
        model.pauseAndReleaseOutput()
        XCTAssertFalse(model.hardwareVolume)
        model.setStrictFLAC(false)
        model.play(tracks, at: 0)
        XCTAssertFalse(model.hardwareVolume)
    }

    @MainActor func testScrubbingUnknownDurationResumesBeforeTransportRuns() throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set("test-scrub-output", forKey: "outputUID")
        let device = MuseDevice(id: 0, uid: "test-scrub-output", name: "Test Output", detail: "", rates: [])
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [device] })
        defer { model.shutdown() }
        let track = Song(url: URL(fileURLWithPath: "/missing/unknown.flac"), title: "Unknown", artist: "",
                         album: "", albumArtist: "", disc: 1, number: 1, duration: 0,
                         rate: 44100, channels: 2, cover: nil, sacd: nil)
        model.play([track], from: track)
        let scrub = model.beginScrub()
        model.finishScrub(scrub, at: 5)
        XCTAssertTrue(model.playing)
        XCTAssertEqual(model.position, 5)
    }

    @MainActor func testLiveSharedPCMSeeksKeepQueuedTrack() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let url: URL
        if let path = ProcessInfo.processInfo.environment["MUSE_SEEK_TEST_FILE"] {
            url = URL(fileURLWithPath: path)
        } else {
            url = tmp.appendingPathComponent("seek.flac")
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 24
            ])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = 44100
            for _ in 0..<12 { try file.write(from: buffer) }
        }
        let file = try AVAudioFile(forReading: url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        let first = Song(url: url, title: "Seek", artist: "", album: "", albumArtist: "", disc: 1, number: 1,
                         duration: duration / 2, rate: file.processingFormat.sampleRate, channels: 2, cover: nil, sacd: nil)
        let next = song(2), prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set(0.0, forKey: "volume"); prefs.set(false, forKey: "preferExclusivePCM"); prefs.set(false, forKey: "matchUSBRate")
        var playbackActivities = 0
        let activity = PlaybackActivity(begin: { _ in playbackActivities += 1; return NSObject() },
                                        end: { _ in playbackActivities -= 1 })
        let model = MuseModel(preferences: prefs, directory: tmp, playbackActivity: activity)
        defer { model.shutdown() }
        guard model.effectiveDevice != nil else { throw XCTSkip("No PCM output available") }
        let gate = DispatchSemaphore(value: 0)
        let restoring = expectation(description: "Previous exclusive output is restoring")
        ExclusiveAudioControl.queue.async {
            restoring.fulfill()
            XCTAssertEqual(gate.wait(timeout: .now() + 3), .success)
        }
        defer { gate.signal() }
        await fulfillment(of: [restoring], timeout: 1)
        model.play([first, next], from: first)
        XCTAssertEqual(playbackActivities, 1)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(model.signal, L10n.text("status.preparing"))
        XCTAssertEqual(model.position, 0)
        model.toggle()
        XCTAssertFalse(model.playing)
        XCTAssertEqual(playbackActivities, 0)
        gate.signal()
        await ExclusiveAudioControl.drain()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertFalse(model.playing)
        XCTAssertEqual(model.position, 0)
        model.toggle()
        XCTAssertEqual(playbackActivities, 1)
        func waitForPlayback(after seconds: Double) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while model.position <= seconds + 0.1, model.current == first, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertGreaterThan(model.position, seconds + 0.1)
            XCTAssertLessThan(model.position, seconds + 3)
            XCTAssertEqual(model.current, first)
            XCTAssertEqual(model.upcoming, [next])
        }
        try await waitForPlayback(after: 0)
        XCTAssertEqual(model.playbackClock.duration, duration, accuracy: 0.01)
        for fraction in [0.5, 0.8, 0.25] {
            let target = duration * fraction
            let started = ContinuousClock.now
            model.finishScrub(model.beginScrub(), at: target)
            try await waitForPlayback(after: target)
            let latency = started.duration(to: .now)
            print("Seek to \(Int(target))s: playback clock advanced after \(latency)")
            XCTAssertLessThan(latency, .seconds(1.5))
            XCTAssertEqual(playbackActivities, 1)
        }
        model.removeQueued(at: [model.history.count + 1])
        model.trackFinished()
        XCTAssertFalse(model.playing)
        XCTAssertEqual(playbackActivities, 0)
        model.play([next, first], from: next)
        model.removeQueued(at: [0])
        XCTAssertEqual(model.current, first)
        XCTAssertTrue(model.playing)
        XCTAssertEqual(playbackActivities, 1)
        model.shutdown()
        XCTAssertEqual(playbackActivities, 0)
    }

    @MainActor func testAlbumCardsKeepTheirWidthWhenSidebarWidensWithQueueOpen() async throws {
        let albums = (1...6).map { MuseAlbum(id: "\($0)", songs: [], directoryName: "\($0)") }
        let split = MuseQueueSplit(isPresented: true) {
            MuseCoverWall(items: albums, active: true, cover: \.cover, title: \.directoryName,
                          subtitle: { _ in "" }) { _ in }
        } panel: { Color.clear }
        let controller = NSHostingController(rootView: split)
        let window = NSWindow(contentViewController: controller)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        func cards(in view: NSView) -> [CGRect] {
            if let target = view as? CoverPointerTarget.Surface {
                return [target.convert(target.bounds, to: controller.view)]
            }
            return view.subviews.flatMap { cards(in: $0) }
        }
        var widths: [CGFloat] = []
        for sidebar in [168, 203, 204, 205, 256, 400, 168] {
            window.setContentSize(NSSize(width: 1180 - sidebar, height: 760))
            try await Task.sleep(for: .milliseconds(100))
            let frames = cards(in: controller.view)
            let left = try XCTUnwrap(frames.map(\.minX).min())
            XCTAssertEqual(left, 24, accuracy: 1, "Sidebar: \(sidebar)")
            XCTAssertLessThanOrEqual(try XCTUnwrap(frames.map(\.maxX).max()), controller.view.bounds.width - 400 - 24)
            widths.append(contentsOf: frames.map(\.width))
        }
        window.setContentSize(NSSize(width: 850 - 400, height: 760))
        try await Task.sleep(for: .milliseconds(100))
        let narrow = cards(in: controller.view)
        XCTAssertLessThanOrEqual(try XCTUnwrap(narrow.map(\.maxX).max()), 850 - 400 - 238 - 24)
        widths.append(contentsOf: narrow.map(\.width))
        XCTAssertGreaterThan(try XCTUnwrap(widths.first), 0)
        XCTAssertEqual(Set(widths).count, 1, "Album widths: \(widths)")
    }

    @MainActor func testAlbumCardContextMenuTargetsClickedAlbum() throws {
        let albums = ["First", "Second"].map { name in
            MuseAlbum(id: name, songs: [], directoryName: name)
        }
        var revealed: String?, edited: String?, queued: String?
        let wall = MuseCoverWall(items: albums, active: true, cover: \.cover, title: \.directoryName,
                                 subtitle: { _ in "" }, play: { _ in XCTFail("Unexpected playback") },
                                 reveal: { revealed = $0.id }, openInMediaTagger: { edited = $0.id },
                                 enqueue: { queued = $0.id }) { _ in XCTFail("Unexpected navigation") }
        let host = NSHostingView(rootView: wall.frame(width: 360, height: 260))
        let window = NSWindow(contentViewController: NSHostingController(rootView: EmptyView()))
        window.contentView = host
        window.setContentSize(NSSize(width: 360, height: 260))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        host.layoutSubtreeIfNeeded()
        let point = NSPoint(x: 235, y: 205)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        var view = host.hitTest(host.convert(point, from: nil))
        var menu: NSMenu?
        while let current = view, menu == nil {
            menu = current.menu(for: event)
            view = current.superview
        }
        let actions = try XCTUnwrap(menu)
        for key in ["seeker.open", "mediatagger.open", "queue.append"] {
            let index = actions.indexOfItem(withTitle: L10n.text(key))
            XCTAssertGreaterThanOrEqual(index, 0)
            if index >= 0 { actions.performActionForItem(at: index) }
        }
        XCTAssertEqual(revealed, "Second")
        XCTAssertEqual(edited, "Second")
        XCTAssertEqual(queued, "Second")
    }

    func testAlbumWallSortUsesAlbumDirectoryAndAlbumArtist() {
        func album(_ title: String, _ path: String, _ credit: String) -> MuseAlbum {
            let song = Song(url: URL(fileURLWithPath: "/Music/\(path)/1.flac"), title: "Track", artist: "Performer",
                            album: title, albumArtist: credit, disc: 1, number: 1, duration: 10, rate: 44100,
                            channels: 2, cover: nil, sacd: nil)
            return MuseAlbum(id: song.albumID, songs: [song])
        }
        let albums = [album("B", "Set 1/CD3", "Z"), album("A", "Set 10/CD1", "Y"), album("C", "Set 2/CD2", "X")]
        XCTAssertEqual(albums.sorted(by: MuseAlbumSort.title.precedes).map(\.title), ["A", "B", "C"])
        XCTAssertEqual(albums.sorted(by: MuseAlbumSort.directory.precedes).map(\.title), ["B", "C", "A"])
        XCTAssertEqual(albums.sorted(by: MuseAlbumSort.artist.precedes).map(\.title), ["C", "A", "B"])
    }

    func testArtistWallMatchesExactAlbumCreditRatherThanOtherMetadata() {
        func album(_ title: String, _ credit: String) -> MuseAlbum {
            let song = Song(url: URL(fileURLWithPath: "/\(title)/1.flac"), title: "Alexis Cole", artist: "Performer",
                            album: title, albumArtist: credit, disc: 1, number: 1, duration: 10, rate: 44100,
                            channels: 2, cover: nil, sacd: nil)
            return MuseAlbum(id: song.albumID, songs: [song])
        }

        let albums = [album("A", "Alexis Cole"), album("B", " alexis cole "), album("C", "Alexis Cole Trio"),
                      album("Alexis Cole", "Other")]
        XCTAssertEqual(albums.filter { $0.matchesArtist("Alexis Cole") }.map(\.title), ["A", "B"])
    }

    func testArtistDirectoryIncludesGuestsAndUsesFirstAlbumCover() {
        func track(_ album: String, _ artist: String, _ credit: String) -> Song {
            Song(url: URL(fileURLWithPath: "/\(album)/\(artist).flac"), title: "Track", artist: artist,
                 album: album, albumArtist: credit, disc: 1, number: 1, duration: 10, rate: 44100,
                 channels: 2, cover: URL(fileURLWithPath: "/\(album)/cover.jpg"), sacd: nil)
        }
        let solo = MuseAlbum(id: "solo", songs: [track("Z", "Guest", "Guest")])
        let compilation = MuseAlbum(id: "comp", songs: [track("A", " guest ", "Band"), track("A", "Other", "Band")])
        let artists = MuseArtist.list(from: [solo, compilation])
        XCTAssertEqual(artists.map(\.id), ["band", "guest", "other"])
        XCTAssertEqual(artists[1].albumIDs, ["solo", "comp"])
        XCTAssertEqual(artists[1].cover, compilation.cover)
        XCTAssertEqual(artists[0].albumIDs, ["comp"])
    }

    func testCompilationGroupsPerformersAndDiscsButSeparatesEditions() {
        func track(_ path: String, _ performer: String, album: String = "Classics") -> Song {
            Song(url: URL(fileURLWithPath: path), title: performer, artist: performer, album: album,
                 albumArtist: performer, disc: 0, number: 1, duration: 10, rate: 44100, channels: 2, cover: nil, sacd: nil)
        }
        let a = track("/Music/Edition/CD1/A.flac", "A"), b = track("/Music/Edition/Disc 2/B.flac", "B")
        let c = track("/Music/Edition/C.flac", "C")
        XCTAssertEqual(a.albumID, b.albumID)
        XCTAssertEqual(a.albumID, c.albumID)
        XCTAssertNotEqual(a.albumID, track("/Music/Other/CD1/A.flac", "A").albumID)
        XCTAssertNotEqual(a.albumID, track("/Music/Edition/CD1/D.flac", "A", album: "Encore").albumID)
        let album = MuseAlbum(id: a.albumID, songs: [b, a])
        XCTAssertEqual(album.songs.map(\.artist), ["A", "B"])
        XCTAssertEqual(album.artist, L10n.text("library.variousArtists"))
    }

    func testScanReusesMetadataAndDeduplicatesOverlappingRoots() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let library = tmp.appendingPathComponent("Album"), cache = tmp.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let url = library.appendingPathComponent("01.flac")
        var flac = Data("fLaC".utf8)
        flac.append(contentsOf: [0x80,0,0,34])
        var header = Data(repeating: 0, count: 34)
        // STREAMINFO: 44.1 kHz, stereo, 16 bits, one second.
        let fields = (UInt64(44100) << 44) | (1 << 41) | (15 << 36) | 44100
        withUnsafeBytes(of: fields.bigEndian) { header.replaceSubrange(10..<18, with: $0) }
        flac.append(header); try flac.write(to: url)
        let first = try await MusicLibrary.scan(roots: [tmp,library], old: [:], directory: cache) { _ in }
        XCTAssertTrue(first.problems.isEmpty)
        XCTAssertEqual(first.visible.count, 1)
        let s = try XCTUnwrap(first.visible.values.first?.songs.first)
        let added = try XCTUnwrap(s.addedAt)
        XCTAssertEqual(s.url.resolvingSymlinksInPath().path, url.resolvingSymlinksInPath().path)
        XCTAssertEqual(s.rate, 44100); XCTAssertEqual(s.duration, 1)
        XCTAssertEqual(s.bitDepth, 16)
        XCTAssertEqual(s.album, "Album")
        let second = try await MusicLibrary.scan(roots: [library], old: first.cache, directory: cache) { _ in }
        XCTAssertEqual(second.visible.values.first?.songs, [s])
        var legacySong = s
        legacySong.flacBits = nil
        let legacy = first.cache.mapValues { MusicLibrary.Entry(modified: $0.modified, bytes: $0.bytes, songs: [legacySong], rootPaths: $0.rootPaths) }
        let upgraded = try await MusicLibrary.scan(roots: [library], old: legacy, directory: cache) { _ in }
        XCTAssertEqual(upgraded.visible.values.first?.songs.first?.bitDepth, 16)
        XCTAssertEqual(upgraded.visible.values.first?.songs.first?.addedAt, added)
        legacySong.addedAt = nil
        let undated = first.cache.mapValues { MusicLibrary.Entry(modified: $0.modified, bytes: $0.bytes, songs: [legacySong], rootPaths: $0.rootPaths) }
        let migrated = try await MusicLibrary.scan(roots: [library], old: undated, directory: cache) { _ in }
        XCTAssertNil(try XCTUnwrap(migrated.visible.values.first?.songs.first).addedAt)
    }

    private func watcherFixture() throws -> URL {
        let folder = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @MainActor private func awaitWatcher(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testWatcherCacheExclusionAcrossMacOSTmpAliases() {
        let fm = FileManager.default
        let short = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let physical = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        let name = UUID().uuidString
        for (root, cacheParent) in [(short, physical), (physical, short)] {
            let cache = cacheParent.appendingPathComponent(name)
            XCTAssertFalse(fm.fileExists(atPath: cache.path))
            XCTAssertEqual(MusicLibrary.excludedPaths(in: root, directory: cache), ["/private/tmp/\(name)"])
        }
    }

    func testAliasRootBrowseAndOfflineCacheMembership() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Music", isDirectory: true)
        let album = root.appendingPathComponent("Album", isDirectory: true)
        let alias = folder.appendingPathComponent("Alias", isDirectory: true)
        let cache = folder.appendingPathComponent("Cache")
        try fm.createDirectory(at: album, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        try fm.copyItem(at: fixture, to: album.appendingPathComponent("track.flac"))
        let first = try await MusicLibrary.scan(roots: [alias, root], old: [:], directory: cache) { _ in }
        let track = try XCTUnwrap(first.visible.values.first?.songs.first)
        let index = try await MuseLibraryIndex.build(tracks: [track], roots: [alias], sort: .directory)
        let child = try XCTUnwrap(index.folders.first?.children?.first?.id)
        XCTAssertEqual(child.path, alias.appendingPathComponent("Album").path)
        for url in [alias, child] {
            let rows = try await index.search.tracks(in: url, query: "")
            XCTAssertEqual(rows, [track])
        }
        try fm.removeItem(at: alias)
        let oneOffline = try await MusicLibrary.scan(roots: [alias, root], old: first.cache, directory: cache) { _ in }
        XCTAssertEqual(oneOffline.visible.count, 1)
        let onlyOffline = try await MusicLibrary.scan(roots: [alias], old: oneOffline.cache, directory: cache) { _ in }
        XCTAssertTrue(onlyOffline.visible.isEmpty)
        XCTAssertEqual(onlyOffline.cache.values.first?.songs, [track])
        XCTAssertEqual(onlyOffline.cache.values.first?.rootPaths, [alias.path])
    }

    func testScanPreservesDateAcrossTransientReadFailureButDropsDeletedFiles() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Music"), cache = folder.appendingPathComponent("Cache")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("track.wav"), deleted = root.appendingPathComponent("deleted.wav")
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "wave", withExtension: "wav"))
        for target in [file, deleted] { try fm.copyItem(at: fixture, to: target) }
        let first = try await MusicLibrary.scan(roots: [root], old: [:], directory: cache) { _ in }
        let path = MusicLibrary.physicalPath(file)
        let added = try XCTUnwrap(first.cache[path]?.songs.first?.addedAt)
        try fm.removeItem(at: deleted)
        try Data("incomplete transfer".utf8).write(to: file)
        let incomplete = try await MusicLibrary.scan(roots: [root], old: first.cache, directory: cache) { _ in }
        XCTAssertEqual(incomplete.problems.count, 1)
        XCTAssertTrue(incomplete.visible.isEmpty)
        XCTAssertEqual(Array(incomplete.cache.keys), [path])
        try Data(contentsOf: fixture).write(to: file)
        let restored = try await MusicLibrary.scan(roots: [root], old: incomplete.cache, directory: cache) { _ in }
        XCTAssertEqual(restored.visible[path]?.songs.first?.addedAt, added)
    }

    @MainActor func testWatcherRecursesAndIgnoresItsCacheAndRemovedRoots() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        defer { try? fm.removeItem(at: folder) }
        let realParent = folder.appendingPathComponent("actual"), alias = folder.appendingPathComponent("alias")
        try fm.createDirectory(at: realParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: realParent)
        let root = alias.appendingPathComponent("Music", isDirectory: true)
        let nested = root.appendingPathComponent("Artist/Album", isDirectory: true)
        let cache = realParent.appendingPathComponent("Music/Cache", isDirectory: true)
        for folder in [nested, cache] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set([root.path], forKey: "roots")
        let model = MuseModel(preferences: prefs, directory: cache, activate: false)
        defer { model.shutdown() }
        model.watchLibraryFolders()
        let song = nested.appendingPathComponent("track.flac")
        try fm.copyItem(at: fixture, to: song)
        let songPath = try XCTUnwrap(song.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        try await awaitWatcher { model.busy == nil && model.tracks.map(\.url.path) == [songPath] }
        let renamed = nested.appendingPathComponent("renamed.flac")
        try fm.moveItem(at: song, to: renamed)
        let renamedPath = try XCTUnwrap(renamed.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        try await awaitWatcher { model.busy == nil && model.tracks.map(\.url.path) == [renamedPath] }
        try fm.removeItem(at: renamed)
        try await awaitWatcher { model.busy == nil && model.tracks.isEmpty }
        let beforeCacheWrite = model.libraryRevision
        try fm.copyItem(at: fixture, to: cache.appendingPathComponent("cached.flac"))
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertEqual(model.libraryRevision, beforeCacheWrite, "No scan for app-owned files inside a selected root")
        model.removeFolder(model.roots[0])
        try await awaitWatcher { model.busy == nil }
        let revision = model.libraryRevision
        try fm.copyItem(at: fixture, to: song)
        try await Task.sleep(for: .seconds(2.5))
        XCTAssertEqual(model.libraryRevision, revision)
    }

    @MainActor func testIdleServerSuspendsProbesAndReconcilesOnConnection() async throws {
        let folder = try watcherFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = expectation(description: "Initial subscription only while idle")
        first.assertForOverFulfill = true
        let resumed = expectation(description: "NAS reconciliation on connection")
        let marker = folder.appendingPathComponent("connected")
        let watcher = LibraryDirectoryWatcher(roots: [folder], directory: folder.appendingPathComponent("Cache"),
            idle: true, probeInterval: .milliseconds(25), reconciliationInterval: .seconds(3600), probe: { _ in
                if !FileManager.default.fileExists(atPath: marker.path) { first.fulfill() }
                return .remoteOrUnknown
            }) { reason in
                if reason == .periodicCheck { resumed.fulfill() }
            }
        defer { watcher.stop() }
        await fulfillment(of: [first], timeout: 3)
        watcher.setIdle(false)
        watcher.setIdle(true)
        try await Task.sleep(for: .milliseconds(150))
        try Data().write(to: marker)
        watcher.setIdle(false)
        await fulfillment(of: [resumed], timeout: 3)
    }

    @MainActor func testWatcherReconcilesSilentNASAndDetectsReconnectWithoutEvents() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        defer { try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Music", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let cache = folder.appendingPathComponent("Cache")
        var reconciled = 0
        let remote = LibraryDirectoryWatcher(roots: [root], directory: cache, probeInterval: .milliseconds(30),
                                             reconciliationInterval: .milliseconds(150), probe: { _ in .remoteOrUnknown }) { reason in
            if reason == .periodicCheck { reconciled += 1 }
        }
        try await awaitWatcher { reconciled > 0 }
        remote.stop()
        let stopped = reconciled
        let disconnected = folder.appendingPathComponent("offline")
        let initial = expectation(description: "Initial probe sees offline root")
        initial.assertForOverFulfill = false
        try Data().write(to: disconnected)
        var transitions = 0
        let watcher = LibraryDirectoryWatcher(roots: [root], directory: cache, probeInterval: .milliseconds(50),
                                             reconciliationInterval: .seconds(3600), probe: { _ in
            if FileManager.default.fileExists(atPath: disconnected.path) { initial.fulfill(); return .offline }
            return .remoteOrUnknown
        }) { reason in
            XCTAssertEqual(reason, .change)
            transitions += 1
        }
        defer { watcher.stop() }
        await fulfillment(of: [initial], timeout: 3)
        try fm.removeItem(at: disconnected)
        try await awaitWatcher { transitions >= 1 }
        let reconnected = transitions
        try Data().write(to: disconnected)
        try await awaitWatcher { transitions > reconnected }
        XCTAssertEqual(reconciled, stopped)
    }

    @MainActor func testWatcherFollowsRetargetedAliasWithoutWaitingForPeriodicScan() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        defer { try? fm.removeItem(at: folder) }
        let a = folder.appendingPathComponent("A"), b = folder.appendingPathComponent("B")
        for target in [a, b] { try fm.createDirectory(at: target, withIntermediateDirectories: true) }
        let alias = folder.appendingPathComponent("Music")
        try fm.createSymbolicLink(at: alias, withDestinationURL: a)
        var changes = 0
        let watcher = LibraryDirectoryWatcher(roots: [alias], directory: folder.appendingPathComponent("Cache"),
                                              probeInterval: .milliseconds(50), reconciliationInterval: .seconds(3600)) { reason in
            XCTAssertEqual(reason, .change)
            changes += 1
        }
        defer { watcher.stop() }
        try Data().write(to: a.appendingPathComponent("before.flac"))
        try await awaitWatcher { changes > 0 }
        let beforeSwap = changes
        try fm.removeItem(at: alias)
        try fm.createSymbolicLink(at: alias, withDestinationURL: b)
        try await awaitWatcher { changes > beforeSwap }
        let afterSwap = changes
        try Data().write(to: b.appendingPathComponent("after.flac"))
        try await awaitWatcher { changes > afterSwap }
    }

    @MainActor func testSlowNASProbeDoesNotDelayLocalChanges() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        defer { try? fm.removeItem(at: folder) }
        let nas = folder.appendingPathComponent("NAS"), local = folder.appendingPathComponent("Local")
        for root in [nas, local] { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        let gate = DispatchSemaphore(value: 0), probing = expectation(description: "NAS probe started")
        var changed = false
        let watcher = LibraryDirectoryWatcher(roots: [nas, local], directory: folder.appendingPathComponent("Cache"),
                                              probeInterval: .seconds(60), probe: { url in
            if url == nas {
                probing.fulfill()
                _ = gate.wait(timeout: .now() + 15)
                return .offline
            }
            return .local
        }) { reason in if reason == .change { changed = true } }
        defer { watcher.stop(); gate.signal() }
        await fulfillment(of: [probing], timeout: 3)
        try Data().write(to: local.appendingPathComponent("new.flac"))
        try await awaitWatcher { changed }
    }

    @MainActor func testWatcherChangesDuringScanCoalesceWithoutCancellingIt() async throws {
        let folder = try watcherFixture(), fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        try fm.copyItem(at: fixture, to: folder.appendingPathComponent("track.flac"))
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set([folder.path], forKey: "roots")
        let model = MuseModel(preferences: prefs, directory: folder.appendingPathComponent("Cache"), activate: false)
        var publications = 0
        let observation = model.$tracks.dropFirst().sink { _ in
            publications += 1
            if publications == 1 { for _ in 0..<50 { model.libraryDidChange() } }
            if publications == 3 { model.libraryDidChange(.periodicCheck) }
        }
        defer { observation.cancel() }
        model.rescan()
        // One partial publication, then the manual and follow-up scans both finish.
        try await awaitWatcher { model.libraryRevision >= 3 && model.busy == nil }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(model.libraryRevision, 3)
        model.libraryDidChange()
        model.shutdown()
        model.libraryDidChange()
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(model.libraryRevision, 3)
    }

    func testOfflineRootHiddenUntilReconnected() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let external = tmp.appendingPathComponent("Music"), local = tmp.appendingPathComponent("MusicLocal")
        let cache = tmp.appendingPathComponent("Cache"), detached = tmp.appendingPathComponent("Detached")
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        for root in [external, local] {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try fm.copyItem(at: fixture, to: root.appendingPathComponent("tone.flac"))
        }
        func scan(_ old: MusicLibrary.Index) async throws -> MusicLibrary.ScanResult {
            try await MusicLibrary.scan(roots: [external, local], old: old, directory: cache) { _ in }
        }
        let first = try await scan([:])
        XCTAssertEqual(first.visible.count, 2)
        try fm.moveItem(at: external, to: detached)
        let offline = try await scan(first.cache)
        XCTAssertEqual(offline.visible.keys.sorted(), first.visible.keys.filter { $0.contains("/MusicLocal/") })
        XCTAssertEqual(offline.cache.count, 2)
        XCTAssertEqual(offline.problems.count, 1)
        XCTAssertEqual(offline.problems.first?.url, external)
        try fm.moveItem(at: detached, to: external)
        try fm.removeItem(at: local.appendingPathComponent("tone.flac"))
        let restored = try await scan(offline.cache)
        XCTAssertEqual(restored.visible.keys.sorted(), first.visible.keys.filter { $0.contains("/Music/") })
        XCTAssertEqual(restored.cache.count, 1)
        XCTAssertTrue(restored.problems.isEmpty)
    }

    @MainActor func testUnreadableQueueIsReportedAndNotOverwrittenOnQuit() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite); try? fm.removeItem(at: folder) }
        let invalid = Data("invalid queue".utf8)
        prefs.set(invalid, forKey: "lastQueue")
        let model = MuseModel(preferences: prefs, directory: folder, activate: false)
        model.rescan()
        try await awaitWatcher { model.busy == nil }
        XCTAssertNotNil(model.notice)
        model.shutdown()
        XCTAssertEqual(prefs.data(forKey: "lastQueue"), invalid)
    }

    @MainActor func testSavedQueueSurvivesLaunchWithDisconnectedMusicFolder() async throws {
        let fm = FileManager.default, folder = try watcherFixture()
        let suite = UUID().uuidString, prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite); try? fm.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Music"), cache = folder.appendingPathComponent("Cache")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        try fm.copyItem(at: fixture, to: root.appendingPathComponent("tone.flac"))
        prefs.set([root.path], forKey: "roots")
        let first = MuseModel(preferences: prefs, directory: cache, activate: false, deviceProvider: { [] })
        first.rescan()
        try await awaitWatcher { first.busy == nil }
        let track = try XCTUnwrap(first.tracks.first)
        first.play([track, track], at: 0)
        first.shutdown()
        try fm.moveItem(at: root, to: folder.appendingPathComponent("Detached"))
        let restored = MuseModel(preferences: prefs, directory: cache, activate: false)
        defer { restored.shutdown() }
        restored.rescan()
        try await awaitWatcher { restored.busy == nil }
        XCTAssertTrue(restored.tracks.isEmpty)
        XCTAssertEqual(restored.current?.id, track.id)
        XCTAssertEqual(restored.upcoming.map(\.id), [track.id])
        XCTAssertFalse(restored.playing)
    }

    func testScanNoticesKeepDistinctFileTargets() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let roots = ["A", "B"].map { tmp.appendingPathComponent($0) }
        let name = "坏 #1 & 2%20.dsf"
        for root in roots {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("invalid".utf8).write(to: root.appendingPathComponent(name))
        }
        let scan = try await MusicLibrary.scan(roots: roots, old: [:], directory: tmp) { _ in }
        XCTAssertEqual(scan.problems.map { $0.url.resolvingSymlinksInPath().path },
                       roots.map { $0.appendingPathComponent(name).resolvingSymlinksInPath().path })
    }

    @MainActor func testModelPublishesPlayableTracksBeforeScanFinishes() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        let root = tmp.appendingPathComponent("Music")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = try XCTUnwrap(Bundle(for: LibraryTests.self).url(forResource: "tone", withExtension: "flac"))
        for n in 1...4 { try fm.copyItem(at: fixture, to: root.appendingPathComponent("\(n).flac")) }
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set([root.path], forKey: "roots")
        let model = MuseModel(preferences: prefs, directory: tmp, activate: false)
        let partial = expectation(description: "First track visible while scan is active")
        let complete = expectation(description: "All four distinct tracks visible")
        let first = model.$tracks.first { !$0.isEmpty }.sink { rows in
            XCTAssertNotNil(model.busy)
            XCTAssertEqual(rows.map(\.title), ["Signal A"])
            partial.fulfill()
        }
        let all = model.$tracks.first { Set($0.map(\.id)).count == 4 }.sink { _ in complete.fulfill() }
        defer { first.cancel(); all.cancel(); model.shutdown() }
        model.rescan()
        wait(for: [partial, complete], timeout: 10, enforceOrder: true)
    }

    func testRealFLACAndMP3NativeDecodeAndTags() async throws {
        let bundle = Bundle(for: LibraryTests.self)
        for (ext, title) in [("flac","Signal A"), ("mp3","Signal B")] {
            let url = try XCTUnwrap(bundle.url(forResource: "tone", withExtension: ext))
            let songs = try await MusicLibrary.read(url: url, directory: FileManager.default.temporaryDirectory)
            let song = try XCTUnwrap(songs.first)
            XCTAssertEqual(song.title, title); XCTAssertEqual(song.album, "Muse Test")
            XCTAssertEqual(song.artist, "Muse"); XCTAssertEqual(song.rate, 44100)
            let asset = AVURLAsset(url: url)
            let playable = try await asset.load(.isPlayable)
            XCTAssertTrue(playable)
            let audio = try AVAudioFile(forReading: url)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
            try audio.read(into: buffer)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            XCTAssertGreaterThan((0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0, 0.01)
        }
    }

    func testScanRealWaveAIFFAndM4AStreams() async throws {
        let directory = try metadataDirectory()
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let cases = [
            ("wave.wav", "wave.WAV", "Wave Tone", "PCM", 24),
            ("interchange.aiff", "tone.aiff", "AIFF Tone", "PCM", 16),
            ("interchange.aiff", "alias.AIF", "AIFF Tone", "PCM", 16),
            ("aac.m4a", "aac.m4a", "AAC Tone", "AAC", 0),
            ("alac.m4a", "alac.M4A", "ALAC Tone", "ALAC", 24)
        ]
        for (fixture, name, _, _, _) in cases {
            let url = Bundle(for: LibraryTests.self).url(forResource: fixture, withExtension: nil)
                ?? fixtures.appendingPathComponent(fixture)
            try FileManager.default.copyItem(at: url,
                                             to: directory.appendingPathComponent(name))
        }
        try Data("not audio".utf8).write(to: directory.appendingPathComponent("broken.m4a"))
        try Data().write(to: directory.appendingPathComponent("ignored.mp4"))
        let scan = try await MusicLibrary.scan(roots: [directory], old: [:], directory: directory) { _ in }
        XCTAssertEqual(scan.problems.map(\.url.lastPathComponent), ["broken.m4a"])
        XCTAssertEqual(scan.visible.count, cases.count)
        var previous = scan.cache
        let wavePath = try XCTUnwrap(previous.keys.first { $0.hasSuffix("/wave.WAV") })
        let entry = try XCTUnwrap(previous[wavePath])
        var missingDepth = try XCTUnwrap(entry.songs.first)
        missingDepth.flacBits = nil
        previous[wavePath] = MusicLibrary.Entry(modified: entry.modified, bytes: entry.bytes,
                                                songs: [missingDepth], rootPaths: entry.rootPaths)
        let migrated = try await MusicLibrary.scan(roots: [directory], old: previous, directory: directory) { _ in }
        XCTAssertEqual(migrated.visible[wavePath]?.songs.first?.bitDepth, 24)
        for (_, name, title, codec, depth) in cases {
            let song = try XCTUnwrap(scan.visible.values.flatMap(\.songs).first { $0.url.lastPathComponent == name })
            XCTAssertEqual(song.title, title); XCTAssertEqual(song.album, "Fixture"); XCTAssertEqual(song.artist, "Muse")
            XCTAssertEqual(song.number, 3); XCTAssertEqual(song.channels, 1); XCTAssertEqual(song.rate, 48_000)
            XCTAssertEqual(song.duration, 0.125, accuracy: 0.025); XCTAssertEqual(song.bitDepth, depth)
            let catalog = try UPnPCatalog(songs: [song])
            let object = try XCTUnwrap(catalog.objects[UPnPCatalog.id(song)])
            let xml = catalog.didl([object], base: URL(string: "http://localhost/")!)
            let res = try XCTUnwrap(UPnPXML.parse(Data(xml.utf8)).children.first?.child("res"))
            XCTAssertEqual(res.attributes["bitsPerSample"], depth == 0 ? nil : String(depth))
            let (_, info) = try await MetadataService().readAll(song.url)
            XCTAssertEqual(info.codec, codec)
            let audio = try AVAudioFile(forReading: song.url)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
            try audio.read(into: buffer)
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            XCTAssertGreaterThan((0..<Int(buffer.frameLength)).map { abs(samples[$0]) }.max() ?? 0, 0.01)
        }
    }

    func testRemoteCatalogPreservesAIFAlias() throws {
        let metadata = RemoteMetadata(albumID: UUID(), album: "Album", albumArtist: "Muse", fileType: "aif",
                                      disc: 1, number: 2, channels: 1, bits: 16, rate: 48_000, duration: 1,
                                      coverID: nil, area: nil)
        let track = LANTrack(id: UUID(), title: "Tone", artist: "Muse", metadata: metadata)
        let song = try XCTUnwrap(RemoteLibrary.Index([track], peer: "fixture").albums.first?.songs.first)
        XCTAssertEqual(song.url.pathExtension, "aif")
        XCTAssertEqual(song.bitDepth, 16)
    }
}
