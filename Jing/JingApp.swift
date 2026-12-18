import AppKit
import SwiftUI

@main
struct JingApp: App {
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
            CommandGroup(after: .appSettings) {
                Button("系统权限…") {
                    PermissionCompanionController.shared.presentModal()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
