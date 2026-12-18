import AppKit
import JingCore
import Observation
import SwiftUI

struct Workspace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    @State private var model = JingModel()
    private var preferences: JingPreferences { JingPreferences.shared }
    private var permissions: PermissionCompanionController { PermissionCompanionController.shared }
    private var titlebar: JingTitlebarMetrics { JingTitlebarMetrics.shared }
    @State private var showingSettings = false
    @State private var didCheckRelaunchRestore = false

    @State private var cleanSearch = ""
    @State private var cleanFilter: CleanRowFilter = .all
    @State private var expandedCleanGroups: Set<String> = ["日志与诊断"]

    @State private var uninstallShowingDetail = false
    @State private var selectedUninstallAppPath: String?
    @State private var uninstallSearch = ""
    @State private var uninstallSort: UninstallSortField = .size
    @State private var uninstallModeByApp: [String: UninstallMode] = [:]
    @State private var savedUninstallChoicesByApp: [String: Set<String>] = [:]

    @State private var confirmIntent: JingConfirmIntent?

    private var cleanOverview: CleanScanOverview {
        JingFormat.cleanOverview(rows: JingFormat.uniqueRows(model.cleanRows))
    }

    private var isDetailStage: Bool {
        switch model.page {
        case .clean:
            return model.cleanScanned && cleanOverview.reclaimableCount > 0
        case .uninstall:
            return uninstallShowingDetail && (!model.apps.isEmpty || !model.trashApps.isEmpty)
        }
    }

    private var currentSelectionSummary: JingSelectionSummary {
        switch model.page {
        case .clean:
            return JingFormat.cleanSelectionSummary(
                rows: model.cleanRows,
                selected: model.selected
            )
        case .uninstall:
            return JingFormat.uninstallSelectionSummary(
                apps: model.apps,
                trashApps: model.trashApps,
                details: model.details,
                selected: model.selected
            )
        }
    }

    private var activeUninstallUnselectedPersonalCount: Int {
        guard model.page == .uninstall,
              let path = selectedUninstallAppPath,
              let rows = model.details[path] else { return 0 }
        return rows.filter { row in
            !row.blocked
                && row.path != path
                && JingFormat.isManualReviewPersonalData(row)
                && !model.selected.contains(row.path)
        }.count
    }

    private var grantedPermissionCount: Int {
        (permissions.fullDiskAccessGranted ? 1 : 0)
            + (permissions.appManagementGranted ? 1 : 0)
            + (permissions.finderAutomationGranted ? 1 : 0)
    }

    private var allPermissionsGranted: Bool {
        grantedPermissionCount == 3
    }

    var body: some View {
        let showingConfirm = confirmIntent != nil
        let showingReceipt = !model.results.isEmpty && !showingConfirm
        let showingOverlay = showingConfirm || !model.results.isEmpty

        ZStack {
            JingWindowBackdropView(opacity: preferences.backdropOpacity)
                .ignoresSafeArea()

            ZStack {
                if showingSettings {
                    JingSettingsView(preferences: preferences, permissions: permissions)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(reduceMotion ? .identity : .opacity)
                } else {
                    mainContentLayer(model: model)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .top) {
                WindowDragHandleView()
                    .frame(height: 40)
                    .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .topLeading) {
                if showingSettings {
                    WhisperBackButton {
                        setSettingsPresented(false)
                    }
                    .padding(.top, max(titlebar.rowCenterY - WhisperBackButton.height / 2, 0))
                    .padding(.leading, titlebar.zoomMaxX + 14)
                    .ignoresSafeArea(.container, edges: .top)
                } else if !isDetailStage {
                    CalligraphicJingSignatureView(page: model.page)
                        .padding(.top, 42)
                        .padding(.leading, 24)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if !showingSettings {
                    HStack(spacing: 4) {
                        if !allPermissionsGranted {
                            WhisperPermissionButton(grantedCount: grantedPermissionCount) {
                                model.openPermissions()
                            }
                        }

                        WhisperSettingsButton(isActive: false) {
                            setSettingsPresented(true)
                        }
                    }
                    // Mirror the close button: same row centre, same inset from the trailing edge.
                    .padding(.top, max(titlebar.rowCenterY - WhisperSettingsButton.size / 2, 0))
                    .padding(.trailing, max(titlebar.closeCenterX - WhisperSettingsButton.size / 2, 4))
                    .ignoresSafeArea(.container, edges: .top)
                }
            }
            .overlay(alignment: isDetailStage ? .bottomLeading : .bottom) {
                if !showingSettings {
                    FloatingZenDock(
                        activePage: model.page,
                        hasTrashedAlert: !model.trashApps.isEmpty,
                        navigationDisabled: model.busy,
                        onSelectPage: { target in
                            switchPage(to: target)
                        }
                    )
                    .padding(.leading, isDetailStage ? 18 : 0)
                    .padding(.bottom, isDetailStage ? 10 : 18)
                    .zIndex(15)
                }
            }
            .overlay(alignment: .top) {
                if let rawMessage = model.message,
                   !rawMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    topMessageBanner(text: rawMessage)
                        .frame(maxWidth: 560)
                        .padding(.horizontal, 24)
                        .padding(.top, 46)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .disabled(showingOverlay)
            .accessibilityHidden(showingOverlay)

            if let intent = confirmIntent {
                inWindowBackdrop {
                    if !model.busy {
                        confirmIntent = nil
                    }
                } content: {
                    ConfirmActionSheet(
                        intent: intent,
                        page: model.page,
                        summary: currentSelectionSummary,
                        keptPersonalCount: intent == .apply ? activeUninstallUnselectedPersonalCount : 0,
                        retryableResults: model.results.filter(\.retryable),
                        busy: model.busy,
                        onCancel: { confirmIntent = nil },
                        onConfirm: {
                            let chosen = intent
                            confirmIntent = nil
                            switch chosen {
                            case .apply:
                                model.apply()
                            case .retry:
                                model.retry()
                            }
                        }
                    )
                }
                .transition(reduceMotion ? .identity : .opacity)
                .zIndex(50)
            }

            if showingReceipt {
                inWindowBackdrop {
                    if !model.busy {
                        model.results = []
                    }
                } content: {
                    ResultsReceiptOverlay(
                        results: model.results,
                        message: model.message,
                        busy: model.busy,
                        writing: model.writing,
                        progress: model.progress,
                        onRequestRetry: {
                            if model.results.contains(where: \.retryable) {
                                confirmIntent = .retry
                            }
                        },
                        onRescan: {
                            guard !model.busy else { return }
                            model.results = []
                            switch model.page {
                            case .clean:
                                model.scanClean()
                            case .uninstall:
                                model.loadApps()
                            }
                        },
                        onOpenPermissions: { model.openPermissions(.fullDiskAccess) },
                        onCancelBusy: { model.cancel() },
                        onDismissMessage: { model.message = nil },
                        onDismiss: { model.results = [] }
                    )
                }
                .transition(reduceMotion ? .identity : .opacity)
                .zIndex(40)
            }
        }
        .background(JingWindowConfigurator())
        .overlay {
            if #unavailable(macOS 26.0) {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(JingTheme.windowRim(scheme), lineWidth: 1)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        .background {
            keyboardCommandBridge
        }
        .onAppear {
            if !didCheckRelaunchRestore {
                didCheckRelaunchRestore = true
                if let snapshot = JingRelaunchState.launchSnapshot {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        showingSettings = snapshot.showingSettings
                        model.page = (snapshot.pageRaw == "uninstall") ? .uninstall : .clean
                    }
                    permissions.restoreAfterRelaunchIfNeeded(snapshot: snapshot)
                }
                if case .failed = JingUpdater.shared.phase {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        showingSettings = true
                    }
                }
                JingRelaunchState.recordWorkspace(showingSettings: showingSettings, page: model.page)
            }
            permissions.refreshStatuses()
            model.syncAutomaticTrashMonitoring(fullDiskAccessGranted: permissions.fullDiskAccessGranted)
            syncAutomaticUpdates()
        }
        .onChange(of: preferences.autoUpdateEnabled) { _, _ in
            syncAutomaticUpdates()
        }
        .onChange(of: showingSettings) { _, _ in
            JingRelaunchState.recordWorkspace(showingSettings: showingSettings, page: model.page)
        }
        .onChange(of: model.page) { _, _ in
            JingRelaunchState.recordWorkspace(showingSettings: showingSettings, page: model.page)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refreshStatuses()
            model.syncAutomaticTrashMonitoring(fullDiskAccessGranted: permissions.fullDiskAccessGranted)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jingOpenSettings)) { _ in
            if confirmIntent == nil && model.results.isEmpty {
                setSettingsPresented(true)
            }
        }
        .onChange(of: permissions.fullDiskAccessGranted) { _, granted in
            model.syncAutomaticTrashMonitoring(fullDiskAccessGranted: granted)
        }
        .onChange(of: model.cleanScanned) { _, scanned in
            if scanned {
                expandedCleanGroups = ["日志与诊断"]
            }
        }
        .onChange(of: model.details.isEmpty) { _, isEmpty in
            if isEmpty {
                savedUninstallChoicesByApp = [:]
            }
        }
    }

    // MARK: - Unified Main Content Canvas

    @ViewBuilder
    private func mainContentLayer(model: JingModel) -> some View {
        switch model.page {
        case .clean:
            CleanWorkspaceView(
                model: model,
                permissions: permissions,
                searchText: $cleanSearch,
                filter: $cleanFilter,
                expandedGroups: $expandedCleanGroups,
                onRequestApply: { confirmIntent = .apply }
            )
        case .uninstall:
            UninstallWorkspaceView(
                model: model,
                showingDetail: $uninstallShowingDetail,
                selectedAppPath: $selectedUninstallAppPath,
                searchText: $uninstallSearch,
                sortField: $uninstallSort,
                modeByApp: $uninstallModeByApp,
                savedChoicesByApp: $savedUninstallChoicesByApp,
                onRequestApply: { confirmIntent = .apply }
            )
        }
    }

    private func topMessageBanner(text: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(JingPalette.amberText(scheme))

            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .lineLimit(3)
                .textSelection(.enabled)

            Spacer(minLength: 8)

            JingCapsuleButton("权限设置", scale: .small) {
                model.openPermissions(.fullDiskAccess)
            }

            JingCircleIconButton(systemImage: "xmark", label: "关闭提示", size: 22) {
                model.message = nil
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(JingPalette.amberFill(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(JingPalette.amberBorder(scheme), lineWidth: 1)
                )
        )
    }

    private func inWindowBackdrop<Content: View>(
        onDismiss: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(scheme == .dark ? 0.26 : 0.07))
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            content()
                .padding(24)
        }
    }

    // MARK: - Actions & Keyboard Bridge

    private func syncAutomaticUpdates() {
        let model = model
        JingUpdater.shared.setAutomaticUpdates(enabled: preferences.autoUpdateEnabled) {
            !model.busy && model.results.isEmpty && !NSApp.isActive
        }
    }

    private func setSettingsPresented(_ open: Bool) {
        guard showingSettings != open else { return }
        runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
            showingSettings = open
        }
    }

    private func switchPage(to target: JingPage) {
        guard model.page != target, !model.busy else { return }
        runAnimated(.easeOut(duration: 0.20), reduceMotion: reduceMotion) {
            model.page = target
        }
    }

    @ViewBuilder
    private var keyboardCommandBridge: some View {
        Group {
            Button("") {
                if model.results.isEmpty && confirmIntent == nil {
                    if showingSettings {
                        setSettingsPresented(false)
                    }
                    if model.page != .clean && !model.busy {
                        switchPage(to: .clean)
                    }
                }
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("") {
                if model.results.isEmpty && confirmIntent == nil {
                    if showingSettings {
                        setSettingsPresented(false)
                    }
                    if model.page != .uninstall && !model.busy {
                        switchPage(to: .uninstall)
                    }
                }
            }
            .keyboardShortcut("2", modifiers: .command)

            if confirmIntent != nil && !model.busy {
                Button("") {
                    confirmIntent = nil
                }
                .keyboardShortcut(.cancelAction)
            } else if !model.results.isEmpty && !model.busy {
                Button("") {
                    model.results = []
                }
                .keyboardShortcut(.cancelAction)
            } else if showingSettings {
                Button("") {
                    setSettingsPresented(false)
                }
                .keyboardShortcut(.cancelAction)
            } else if model.busy && !model.writing {
                Button("") {
                    model.cancel()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .hidden()
    }
}

private struct WhisperPermissionButton: View {
    let grantedCount: Int
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var softAmberDot: Color {
        scheme == .dark
            ? Color(.sRGB, red: 236 / 255.0, green: 184 / 255.0, blue: 102 / 255.0, opacity: 0.88)
            : Color(.sRGB, red: 212 / 255.0, green: 150 / 255.0, blue: 56 / 255.0, opacity: 0.85)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(softAmberDot)
                    .frame(width: 5, height: 5)

                Text("权限 \(grantedCount)/3")
                    .font(.system(size: 11.5, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(JingTheme.inkTertiary(scheme))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(hovered ? JingTheme.rowHover(scheme) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isInside in
            hovered = isInside
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .help("查看系统权限 (\(grantedCount)/3)")
        .accessibilityLabel("系统权限 \(grantedCount) 项已授权，共 3 项")
    }
}
