import XCTest
import AppKit
import SwiftUI
@testable import Muse

final class HeadphonePresetTests: XCTestCase {
    @MainActor func testReEnablingExclusiveSpeakersRequiresConfirmationForSavedVolumeManagement() async throws {
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "manageSpeakerVolume")
        let model = MuseModel(preferences: prefs, activate: false, deviceProvider: { [] })
        defer { model.shutdown() }
        let host = NSHostingController(rootView: MusePlaybackPreferences().environmentObject(model))
        let window = NSWindow(contentViewController: host)
        window.setContentSize(NSSize(width: 500, height: 550))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        func controls<T: NSControl>(_ root: NSView, of type: T.Type) -> [T] {
            if let control = root as? T { return [control] }
            return root.subviews.flatMap { controls($0, of: type) }
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            XCTAssertTrue(condition())
        }
        func switches() -> [NSSwitch] {
            controls(host.view, of: NSSwitch.self).sorted {
                $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
            }
        }
        func choose(_ key: String) async throws {
            try await waitFor { window.attachedSheet?.contentView != nil }
            let buttons = controls(try XCTUnwrap(window.attachedSheet?.contentView), of: NSButton.self)
            let button = try XCTUnwrap(buttons.first { $0.title == L10n.text(key) })
            button.performClick(nil)
            try await waitFor { window.attachedSheet == nil }
        }
        try await waitFor { switches().count >= 2 }
        XCTAssertFalse(try XCTUnwrap(switches().dropFirst().first).isEnabled)
        try XCTUnwrap(switches().first).performClick(nil)
        try await choose("common.cancel")
        XCTAssertFalse(model.preferExclusiveSpeakers)
        XCTAssertTrue(model.manageSpeakerVolume)
        try XCTUnwrap(switches().first).performClick(nil)
        try await choose("volume.speaker.exclusiveOnly")
        XCTAssertTrue(model.preferExclusiveSpeakers)
        XCTAssertFalse(model.manageSpeakerVolume)
        let manage = try XCTUnwrap(switches().dropFirst().first)
        XCTAssertTrue(manage.isEnabled)
        manage.performClick(nil)
        try await choose("common.cancel")
        XCTAssertFalse(model.manageSpeakerVolume)
    }

    @MainActor func testToolPanelsOpenAsIndependentWindows() async throws {
        let menu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "EQ")?.submenu)
        menu.update()
        let edit = menu.indexOfItem(withTitle: L10n.text("eq.edit"))
        XCTAssertGreaterThanOrEqual(edit, 0)
        guard edit >= 0 else { return }
        menu.performActionForItem(at: edit)
        func visibleWindow(_ id: String) async throws -> NSWindow {
            let limit = ContinuousClock.now.advanced(by: .seconds(3))
            let theme = UserDefaults.standard.string(forKey: MuseTheme.key).flatMap(MuseTheme.init) ?? .sakura
            let appearance: NSAppearance.Name = theme.scheme == .dark ? .darkAqua : .aqua
            func find() -> NSWindow? { NSApp.windows.first { $0.identifier?.rawValue == id && $0.isVisible } }
            while find()?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != appearance, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(25))
            }
            let panel = try XCTUnwrap(find())
            XCTAssertEqual(panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), appearance, id)
            return panel
        }
        let eq = try await visibleWindow("headphone-eq")
        defer { eq.performClose(nil) }
        XCTAssertNil(eq.sheetParent)
        let windows = try XCTUnwrap(NSApp.windowsMenu)
        windows.update()
        let pairing = windows.indexOfItem(withTitle: L10n.text("lan.title"))
        guard pairing >= 0 else { return XCTFail("Missing network window command") }
        windows.performActionForItem(at: pairing)
        let network = try await visibleWindow("network-pairing")
        defer { network.performClose(nil) }
        XCTAssertNil(network.sheetParent)
        XCTAssertTrue(eq.isVisible)
        network.makeKeyAndOrderFront(nil)
        func frontPanel() -> NSWindow? { NSApp.orderedWindows.first { $0 === network || $0 === eq } }
        XCTAssertTrue(frontPanel() === network)
        let currentMenu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "EQ")?.submenu)
        currentMenu.update()
        let reopen = currentMenu.indexOfItem(withTitle: L10n.text("eq.edit"))
        guard reopen >= 0 else { return XCTFail("Missing EQ editor command") }
        XCTAssertTrue(currentMenu.items[reopen].isEnabled, "EQ editor command disabled in network window")
        currentMenu.performActionForItem(at: reopen)
        let limit = ContinuousClock.now.advanced(by: .seconds(3))
        while frontPanel() !== eq, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertTrue(frontPanel() === eq)
        XCTAssertTrue(network.isVisible)
        for (key, id) in [("output.title", "audio-output"), ("output.preferences", "playback-preferences")] {
            windows.update()
            let index = windows.indexOfItem(withTitle: L10n.text(key))
            guard index >= 0 else { return XCTFail("Missing window command: \(id)") }
            windows.performActionForItem(at: index)
            let panel = try await visibleWindow(id)
            defer { panel.performClose(nil) }
            XCTAssertNil(panel.sheetParent)
            // SwiftUI can publish the window before AppKit applies its content constraints.
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while panel.contentMinSize == .zero, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertGreaterThanOrEqual(panel.contentMinSize.width, 420, id)
            XCTAssertGreaterThanOrEqual(panel.contentMinSize.height, 360, id)
            XCTAssertTrue(eq.isVisible && network.isVisible)
        }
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
