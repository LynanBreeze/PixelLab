import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // When launched as a bare SwiftPM executable (Xcode Package.swift or `swift run`),
        // there is no .app bundle / Info.plist, so macOS defaults to `.prohibited`,
        // keeping windows inactive (grey toggles) and preventing sustained EDR/HDR headroom.
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.setActivationPolicy(.regular)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleURL.pathExtension != "app" {
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

@main
struct RawFlowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .frame(minWidth: 1200, minHeight: 720)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .commands { AppCommands(model: model) }

        Window(L("导出与分享"), id: "export") {
            ExportWindow()
                .environment(model)
                .preferredColorScheme(.dark)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)

        Window(L("设置"), id: "settings") {
            SettingsWindow()
                .environment(model)
                .preferredColorScheme(.dark)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}
