import AppKit
import SwiftUI

final class JingAppDelegate: NSObject, NSApplicationDelegate {
    @MainActor weak var model: JingModel?
    @MainActor var openMainWindow: (@MainActor () -> Void)?

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let model, model.writing else {
                return .terminateNow
            }
            model.message = JingBannerMessage(
                String(localized: "正在执行操作，请等待当前操作完成后再退出。"),
                recovery: .none,
                isGentle: true
            )
            bringMainWindowForward(in: sender)
            return .terminateCancel
        }
    }

    @MainActor
    private func bringMainWindowForward(in app: NSApplication) {
        app.activate()
        if let window = app.windows.first(where: {
            $0.frameAutosaveName == "JingMainWindow" && ($0.isVisible || $0.isMiniaturized)
        }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openMainWindow?()
            if let window = app.windows.first(where: { $0.frameAutosaveName == "JingMainWindow" && $0.isVisible })
                ?? app.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            JingRelaunchState.markTerminating()
            JingUpdates.installOnQuit()
        }
    }
}

@main
struct JingApp: App {
    @NSApplicationDelegateAdaptor(JingAppDelegate.self) private var appDelegate
    @State private var model = JingModel()

    var body: some Scene {
        Window("Jing", id: "jing") {
            Workspace(model: model, appDelegate: appDelegate)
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
                Button(String(localized: "设置…")) {
                    NotificationCenter.default.post(name: .jingOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                JingFileCommands()
            }
            CommandGroup(before: .toolbar) {
                JingPageCommands()
            }
        }
    }
}

private struct JingFileCommands: View {
    private let commandState = JingCommandState.shared

    var body: some View {
        Button(String(localized: "重新扫描")) {
            NotificationCenter.default.post(name: .jingTriggerRescan, object: nil)
        }
        .keyboardShortcut("r", modifiers: .command)
        .disabled(!commandState.canRescan)

        Button(String(localized: "筛选")) {
            NotificationCenter.default.post(name: .jingTriggerSearch, object: nil)
        }
        .keyboardShortcut("f", modifiers: .command)
        .disabled(!commandState.canSearch)
    }
}

private struct JingPageCommands: View {
    private let commandState = JingCommandState.shared

    var body: some View {
        Button(String(localized: "清理")) {
            NotificationCenter.default.post(name: .jingSwitchToClean, object: nil)
        }
        .keyboardShortcut("1", modifiers: .command)
        .disabled(!commandState.canSwitchPages)

        Button(String(localized: "卸载")) {
            NotificationCenter.default.post(name: .jingSwitchToUninstall, object: nil)
        }
        .keyboardShortcut("2", modifiers: .command)
        .disabled(!commandState.canSwitchPages)
    }
}
