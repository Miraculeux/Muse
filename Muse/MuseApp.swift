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
            MuseWindow().environmentObject(model).environmentObject(raatMonitor).environmentObject(lan).environmentObject(upnp).environmentObject(playlists)
                .environment(\.locale, locale)
                .onAppear {
                    if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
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
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            MuseEQCommands(model: model, editorOpen: eqEditorOpen)
            CommandGroup(replacing: .newItem) {
                Button(add) { model.addFolder() }.keyboardShortcut("o")
                Button(rescan) { model.rescan() }.keyboardShortcut("r")
            }
        }
        Window(L10n.text("eq.title"), id: MuseEQCommands.windowID) {
            MuseEQEditor(initial: model.eqPresets.active(on: model.eqOutputUID), outputUID: model.eqOutputUID)
                .environmentObject(model).environment(\.locale, locale)
                .onAppear { eqEditorOpen = true }
                .onDisappear { eqEditorOpen = false }
        }
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        Settings { LanguageSettings().environment(\.locale, locale) }
    }

    private struct LanguageSettings: View {
        @AppStorage(LanguagePreference.key) private var preference = LanguagePreference.system.rawValue

        var body: some View {
            Form {
                Picker(L10n.text("settings.language"), selection: Binding(get: { preference }, set: {
                    guard let choice = LanguagePreference(rawValue: $0) else { return }
                    choice.save(to: .standard)
                    L10n.current.apply(choice, preferred: L10n.systemLanguages)
                })) {
                    Text(L10n.text("settings.system")).tag(LanguagePreference.system.rawValue)
                    Text(L10n.text("settings.english")).tag(LanguagePreference.english.rawValue)
                    Text(L10n.text("settings.chinese")).tag(LanguagePreference.chinese.rawValue)
                }
                Text(L10n.text("settings.systemMenus")).font(.callout).foregroundStyle(.secondary)
            }.padding(20).frame(width: 420)
        }
    }
}
