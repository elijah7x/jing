import AppKit
import SwiftUI

final class JingAppDelegate: NSObject, NSApplicationDelegate {
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            JingRelaunchState.markTerminating()
        }
    }
}

@main
struct JingApp: App {
    @NSApplicationDelegateAdaptor(JingAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("Jing", id: "jing") {
            Workspace()
                .frame(minWidth: 780, minHeight: 540)
                .onAppear {
                    if let icon = NSImage(named: "AppIcon") {
                        NSApp.applicationIconImage = icon
                    }
                }
        }
        .defaultSize(width: 920, height: 620)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NotificationCenter.default.post(name: .jingOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
