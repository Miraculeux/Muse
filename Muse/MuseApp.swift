import AppKit
import SwiftUI

private final class MuseAppDelegate: NSObject, NSApplicationDelegate {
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
    @StateObject private var model = MuseModel(activate: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil)
    var body: some Scene {
        Window("Muse", id: "library") {
            MuseWindow().environmentObject(model)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.shutdown()
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加音乐文件夹…") { model.addFolder() }.keyboardShortcut("o")
                Button("重新扫描曲库") { model.rescan() }.keyboardShortcut("r")
            }
        }
    }
}
