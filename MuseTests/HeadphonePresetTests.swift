import XCTest
import AppKit
import SwiftUI
@testable import Muse

final class HeadphonePresetTests: XCTestCase {
    @MainActor func testNetworkRequestWaitsForEQDismissal() async throws {
        final class Panels: ObservableObject { @Published var current: MuseSettingsPanel? }
        struct Host: View {
            @ObservedObject var panels: Panels
            var body: some View { MuseWindow(settingsPanel: $panels.current) }
        }
        let suite = UUID().uuidString, defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
        let panels = Panels(), upnp = UPnPModel()
        let root = Host(panels: panels)
            .environmentObject(MuseModel(preferences: defaults, directory: dir, activate: false, deviceProvider: { [] }))
            .environmentObject(LANAudio(preferences: defaults)).environmentObject(upnp)
            .environmentObject(MusePlaylists(directory: dir)).environmentObject(RAATMonitor())
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        func wait(_ condition: () -> Bool) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(condition())
        }
        panels.current = .eq
        try await wait { window.attachedSheet != nil }
        let eq = try XCTUnwrap(window.attachedSheet)
        let service = UPnPRenderer.Service(type: "", control: dir, event: dir, actions: [])
        upnp.cast([], on: UPnPRenderer(id: suite, name: "Test", host: "", transport: service, rendering: nil, sink: []))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panels.current, .eq)
        XCTAssertTrue(window.attachedSheet === eq)
        panels.current = nil
        try await wait { panels.current == .network && window.attachedSheet != nil && window.attachedSheet !== eq }
        panels.current = nil
        try await wait { window.attachedSheet == nil }
    }

    @MainActor func testEQMenuOpensEditorAsLibrarySheet() async throws {
        let menu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "EQ")?.submenu)
        menu.update()
        let edit = menu.indexOfItem(withTitle: L10n.text("eq.edit"))
        XCTAssertGreaterThanOrEqual(edit, 0)
        guard edit >= 0 else { return }
        menu.performActionForItem(at: edit)
        func librarySheet() -> NSWindow? {
            NSApp.windows.first { $0.identifier?.rawValue == "library" }?.attachedSheet
        }
        func waitForSheet(_ presented: Bool) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            while (librarySheet() != nil) != presented, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(librarySheet() != nil, presented)
        }
        try await waitForSheet(true)
        let sheet = try XCTUnwrap(librarySheet())
        menu.performActionForItem(at: edit)
        await Task.yield()
        XCTAssertTrue(librarySheet() === sheet)
        func cancel(_ window: NSWindow) throws {
            let escape = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
            window.sendEvent(escape)
        }
        try cancel(sheet)
        try await waitForSheet(false)
        menu.update()
        menu.performActionForItem(at: edit)
        try await waitForSheet(true)
        try cancel(XCTUnwrap(librarySheet()))
        try await waitForSheet(false)
    }

    func testPresetsAreHeadphoneSpecificAndRememberedPerOutput() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var library = try HeadphonePresets.load(from: folder)
        let first = HeadphonePreset(name: " Headphones A ", eq: .flat)
        var second = HeadphonePreset(name: "Headphones B", eq: .flat)
        second.eq.bands[0].gain = -3
        try library.save(first); try library.save(second)
        try library.select(first.id, on: "DAC"); try library.select(first.id, on: "Other")
        try library.select(second.id, on: "DAC")
        try library.write(to: folder)
        var restored = try HeadphonePresets.load(from: folder)
        XCTAssertEqual(restored.active(on: "DAC"), second)
        XCTAssertEqual(restored.active(on: "Other")?.name, "Headphones A")
        XCTAssertNil(restored.active(on: "New DAC"))
        restored.remove(first.id)
        XCTAssertNil(restored.active(on: "Other"))
        try restored.select(nil, on: "DAC")
        XCTAssertNil(restored.active(on: "DAC"))
        XCTAssertEqual(restored.presets, [second])
    }

    func testInvalidOrDuplicatePresetCannotReplaceSavedEQ() throws {
        var library = HeadphonePresets()
        var preset = HeadphonePreset(name: "First", eq: .flat)
        try library.save(preset)
        XCTAssertThrowsError(try library.save(HeadphonePreset(name: " FIRST ", eq: .flat)))
        preset.eq.bands[0].q = .nan
        XCTAssertThrowsError(try library.save(preset))
        XCTAssertEqual(library.presets.first?.eq, .flat)
    }

    @MainActor func testAuditionIsTemporaryAndCannotLeakAcrossOutputs() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let devices = ["DAC A", "DAC B"].map { MuseDevice(id: 0, uid: $0, name: $0, detail: "", rates: []) }
        let model = MuseModel(preferences: prefs, directory: folder, activate: false, deviceProvider: { devices })
        model.chooseDevice("DAC A")
        let preset = HeadphonePreset(name: "A", eq: .flat)
        try model.editEQPresets { try $0.save(preset); try $0.select(preset.id, on: "DAC A") }
        var preview = preset.eq
        preview.preamp = -4
        try model.auditionHeadphoneEQ(preview)
        var invalid = preview
        invalid.bands[0].q = 0
        XCTAssertThrowsError(try model.auditionHeadphoneEQ(invalid))
        XCTAssertEqual(model.headphoneEQ, preview)
        model.chooseDevice("DAC B")
        XCTAssertNil(model.headphoneEQ)
        let draft = HeadphonePreset(name: "A edited", eq: preview)
        try model.saveEQPreset(draft, forEditedOutput: "DAC A")
        XCTAssertNil(model.headphoneEQ, "Saving an open draft must not enable it on a newly connected output")
        XCTAssertTrue(try HeadphonePresets.load(from: folder).presets.contains(draft))
        model.chooseDevice("DAC A")
        XCTAssertEqual(model.headphoneEQ, preset.eq)
        model.applyHeadphoneEQ(nil)
        model.restoreHeadphoneEQ()
        XCTAssertEqual(model.headphoneEQ, preset.eq)
        XCTAssertEqual(try HeadphonePresets.load(from: folder).active(on: "DAC A")?.eq, preset.eq)
    }
}
