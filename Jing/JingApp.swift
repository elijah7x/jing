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
                .frame(minWidth: 820, minHeight: 560)
                .onAppear {
                    if let icon = NSImage(named: "AppIcon") {
                        NSApp.applicationIconImage = icon
                    }
                }
        }
        .defaultSize(width: 1000, height: 680)
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    NotificationCenter.default.post(name: .jingOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                JingFileCommands()
            }
            CommandMenu("显示") {
                JingPageCommands()
            }
        }
    }
}

private struct JingFileCommands: View {
    private let commandState = JingCommandState.shared

    var body: some View {
        Button("重新扫描") {
            NotificationCenter.default.post(name: .jingTriggerRescan, object: nil)
        }
        .keyboardShortcut("r", modifiers: .command)
        .disabled(!commandState.canRescan)

        Button("筛选") {
            NotificationCenter.default.post(name: .jingTriggerSearch, object: nil)
        }
        .keyboardShortcut("f", modifiers: .command)
        .disabled(!commandState.canSearch)
    }
}

private struct JingPageCommands: View {
    private let commandState = JingCommandState.shared

    var body: some View {
        Button("清理") {
            NotificationCenter.default.post(name: .jingSwitchToClean, object: nil)
        }
        .keyboardShortcut("1", modifiers: .command)
        .disabled(!commandState.canSwitchPages)

        Button("卸载") {
            NotificationCenter.default.post(name: .jingSwitchToUninstall, object: nil)
        }
        .keyboardShortcut("2", modifiers: .command)
        .disabled(!commandState.canSwitchPages)
    }
}
