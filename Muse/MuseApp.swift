import AppKit
import SwiftUI

@MainActor private final class MuseAppDelegate: NSObject, NSApplicationDelegate {
    var shutdown: (() async -> Void)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown else { return .terminateNow }
        Task {
            await shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let url = Bundle.main.url(forResource: "Muse", withExtension: "icns"),
              let icon = NSImage(contentsOf: url), icon.isValid else {
            NSLog("Could not load Muse.icns for the Dock")
            return
        }
        NSApp.applicationIconImage = icon
    }
}

@main
struct MuseApp: App {
    @NSApplicationDelegateAdaptor(MuseAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var raatMonitor = RAATMonitor()
    @StateObject private var lan = LANAudio()
    @StateObject private var upnp = UPnPModel()
    @StateObject private var playlists = MusePlaylists()
    @StateObject private var model = MuseModel(activate: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)
    @State private var eqEditorOpen = false
    var body: some Scene {
        let locale = L10n.current.locale
        let add = L10n.text("menu.add"), rescan = L10n.text("menu.rescan")
        Window("Muse", id: "library") {
            MuseWindow().environmentObject(model).environmentObject(lan).environmentObject(upnp).environmentObject(playlists)
                .modifier(MuseAppearance())
                .environment(\.locale, locale)
        }
        .defaultSize(width: 1180, height: 760)
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active, appDelegate.shutdown == nil,
                  ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
            appDelegate.shutdown = {
                model.shutdown()
                lan.disable()
                await upnp.shutdown()
                await ExclusiveAudioControl.drain()
            }
            raatMonitor.refresh()
            lan.startOnLaunch(model)
            upnp.start(model)
            model.connectMediaKeys()
        }
        .onChange(of: lan.pending) { _, pending in if pending != nil { openWindow(id: "network-pairing") } }
        .onChange(of: upnp.panelRequest) { _, _ in openWindow(id: "network-pairing") }
        .onChange(of: model.busy == nil) { _, finished in if finished { lan.refreshLibrary() } }
        .onChange(of: model.playing) { _, playing in if playing && lan.receivingAudio && !lan.managed { lan.stopAudio() } }
        .commands {
            MuseEQCommands(model: model, editorOpen: eqEditorOpen)
            CommandGroup(replacing: .newItem) {
                Button(add) { model.addFolder() }.keyboardShortcut("o")
                Button(rescan) { model.rescan() }.keyboardShortcut("r")
            }
        }
        Window(L10n.text("output.title"), id: "audio-output") {
            MuseOutputSettings().environmentObject(model).environmentObject(raatMonitor)
                .musePanel(L10n.text("output.title"), icon: "hifispeaker.2")
                .frame(minWidth: 420, minHeight: 360)
                .environment(\.locale, locale)
        }
        .defaultSize(width: 500, height: 525)
        Window(L10n.text("output.preferences"), id: "playback-preferences") {
            MusePlaybackPreferences().environmentObject(model)
                .musePanel(L10n.text("output.preferences"), icon: "gearshape")
                .frame(minWidth: 420, minHeight: 360)
                .environment(\.locale, locale)
        }
        .defaultSize(width: 500, height: 525)
        Window(L10n.text("eq.title"), id: "headphone-eq") {
            MuseEQEditor(initial: model.eqPresets.active(on: model.eqOutputUID), outputUID: model.eqOutputUID)
                .musePanel(L10n.text("eq.title"), icon: "slider.vertical.3")
                .environmentObject(model).environment(\.locale, locale)
                .onAppear { eqEditorOpen = true }
                .onDisappear { eqEditorOpen = false }
        }
        .defaultSize(width: 620, height: 600)
        Window(L10n.text("lan.title"), id: "network-pairing") {
            MuseLANWindow(lan: lan).environmentObject(model).environmentObject(upnp)
                .musePanel(L10n.text("lan.title"), icon: "network")
                .environment(\.locale, locale)
        }
        .defaultSize(width: 620, height: 650)
        Settings {
            InterfaceSettings()
                .musePanel(L10n.text("settings.appearance"), icon: "paintpalette")
                .environment(\.locale, locale)
        }
    }

    private struct InterfaceSettings: View {
        @AppStorage(LanguagePreference.key) private var preference = LanguagePreference.system.rawValue

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                MuseThemePicker().musePanelCard()
                language.musePanelCard()
            }
            .padding(20).frame(width: 490)
        }

        private var language: some View {
            VStack(alignment: .leading, spacing: 12) {
                Label(L10n.text("settings.language"), systemImage: "globe").font(.headline)
                Picker(L10n.text("settings.language"), selection: Binding(get: { preference }, set: {
                    guard let choice = LanguagePreference(rawValue: $0) else { return }
                    choice.save(to: .standard)
                    L10n.current.apply(choice, preferred: L10n.systemLanguages)
                })) {
                    Text(L10n.text("settings.system")).tag(LanguagePreference.system.rawValue)
                    Text(L10n.text("settings.english")).tag(LanguagePreference.english.rawValue)
                    Text(L10n.text("settings.chinese")).tag(LanguagePreference.chinese.rawValue)
                }
                .pickerStyle(.segmented).labelsHidden()
                Text(L10n.text("settings.systemMenus")).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
