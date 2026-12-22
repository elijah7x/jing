import AppKit
import JingCore
import Observation
import SwiftUI

struct Workspace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme

    @State private var model = JingModel()
    private var preferences: JingPreferences { JingPreferences.shared }
    private var permissions: PermissionCompanionController { PermissionCompanionController.shared }
    @State private var showingSettings = false
    @State private var showingHushwoodInSettings = false
    @State private var didCheckRelaunchRestore = false

    @State private var cleanSearch = ""
    @State private var cleanFilter: CleanRowFilter = .all
    @State private var expandedCleanGroups: Set<String> = []

    @State private var uninstallShowingDetail = false
    @State private var selectedUninstallAppPath: String?
    @State private var uninstallSearch = ""
    @State private var uninstallSort: UninstallSortField = .size
    @State private var uninstallModeByApp: [String: UninstallMode] = [:]

    @State private var confirmIntent: JingConfirmIntent?

    private var cleanOverview: CleanScanOverview {
        model.cleanIndex.overview
    }

    private var hasUninstallDetail: Bool {
        !model.apps.isEmpty || !model.trashApps.isEmpty || model.appListLoading
    }

    private var hasUninstallSplitContent: Bool {
        !model.apps.isEmpty || !model.trashApps.isEmpty
    }

    private var isDetailStage: Bool {
        switch model.page {
        case .clean:
            return model.cleanScanned && cleanOverview.reclaimableCount > 0
        case .uninstall:
            return uninstallShowingDetail && hasUninstallSplitContent
        }
    }

    /// In detail stages the dock lives in the sticky footer's leading slot.
    private var dockOnLeading: Bool {
        isDetailStage && !showingSettings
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
                details: model.details.filter { $0.key == model.activeUninstallAppPath },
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
                && row.group != "app"
                && JingFormat.isPersonalDataRow(row)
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
        // Initial in-flight execution takes over the whole canvas with the page's zen animation;
        // completed receipts and in-receipt retries stay in the frosted modal over a deeply blurred backdrop.
        let showingFullCanvasExecution = model.writing && model.results.isEmpty && !showingConfirm
        let showingReceiptModal = !model.results.isEmpty && !showingConfirm
        let showingModalOverlay = showingConfirm || showingReceiptModal
        let showingOverlay = showingModalOverlay || showingFullCanvasExecution

        ZStack {
            JingWindowBackdropView(opacity: preferences.backdropOpacity)
                .ignoresSafeArea()

            ZStack {
                if showingSettings {
                    JingSettingsView(
                        preferences: preferences,
                        permissions: permissions,
                        protectedEntries: model.userProtectedEntries,
                        showingHushwood: $showingHushwoodInSettings,
                        onRemoveProtectedEntry: { model.removeUserProtectedEntry($0) }
                    ) {
                        setSettingsPresented(false)
                    }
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
                if !showingSettings && !isDetailStage {
                    CalligraphicJingSignatureView(page: model.page)
                        .padding(.top, 42)
                        .padding(.leading, 24)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: dockOnLeading ? .bottomLeading : .bottom) {
                FloatingZenDock(
                    activePage: model.page,
                    hasTrashedAlert: !model.trashApps.isEmpty,
                    navigationDisabled: model.busy,
                    settingsActive: showingSettings,
                    settingsAlert: !allPermissionsGranted,
                    onSelectPage: { switchPage(to: $0) },
                    onToggleSettings: {
                        setSettingsPresented(!showingSettings)
                    }
                )
                .padding(.leading, dockOnLeading ? 18 : 0)
                .padding(.bottom, dockOnLeading ? 12 : 18)
                .zIndex(15)
            }
            .overlay(alignment: .top) {
                if !showingReceiptModal && !showingFullCanvasExecution, let banner = model.message {
                    topMessageBanner(banner: banner)
                        .frame(maxWidth: 560)
                        .padding(.horizontal, 24)
                        .padding(.top, 46)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }
            .blur(radius: showingOverlay ? 20 : 0)
            .opacity(showingFullCanvasExecution ? 0 : (showingModalOverlay ? (scheme == .dark ? 0.45 : 0.42) : 1))
            .scaleEffect(showingOverlay && !reduceMotion ? 0.992 : 1)
            .allowsHitTesting(!showingOverlay)
            .disabled(showingOverlay)
            .accessibilityHidden(showingOverlay)

            if showingFullCanvasExecution {
                ExecutionFullCanvasStage(
                    page: model.page,
                    hasTrashedAlert: !model.trashApps.isEmpty,
                    progress: model.progress
                )
                .overlay(alignment: .top) {
                    WindowDragHandleView()
                        .frame(height: 40)
                        .frame(maxWidth: .infinity)
                }
                .transition(reduceMotion ? .identity : .opacity)
                .zIndex(30)
            }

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
                        requiresAdminAuth: intent == .retry ? model.retryRequiresPrivilege : model.selectionRequiresPrivilege,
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

            if showingReceiptModal {
                inWindowBackdrop {
                    let hasActionableIssue = model.results.contains {
                        ReceiptCategory.from($0) == .failed || $0.retryable
                    }
                    if !model.busy && !hasActionableIssue {
                        model.results = []
                    }
                } content: {
                    ResultsReceiptOverlay(
                        results: model.results,
                        message: model.message?.text,
                        busy: model.busy,
                        writing: model.writing,
                        progress: model.progress,
                        appliedBytes: model.appliedBytes,
                        fullDiskAccessGranted: permissions.fullDiskAccessGranted,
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
                                model.loadApps(force: true)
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
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: showingConfirm)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: showingFullCanvasExecution)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: showingReceiptModal)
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
            syncCommandState()
        }
        .onChange(of: model.busy) { syncCommandState() }
        .onChange(of: isDetailStage) { syncCommandState() }
        .onChange(of: confirmIntent) { syncCommandState() }
        .onChange(of: model.results.isEmpty) { syncCommandState() }
        .onReceive(NotificationCenter.default.publisher(for: .jingSwitchToClean)) { _ in
            switchPage(to: .clean)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jingSwitchToUninstall)) { _ in
            switchPage(to: .uninstall)
        }
        .onChange(of: preferences.autoUpdateEnabled) { _, _ in
            syncAutomaticUpdates()
        }
        .onChange(of: showingSettings) { _, isOpen in
            if isOpen {
                model.refreshProtectedEntries()
            } else if showingHushwoodInSettings {
                showingHushwoodInSettings = false
            }
            syncCommandState()
            JingRelaunchState.recordWorkspace(showingSettings: showingSettings, page: model.page)
        }
        .onChange(of: model.page) { _, _ in
            syncCommandState()
            JingRelaunchState.recordWorkspace(showingSettings: showingSettings, page: model.page)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refreshStatuses()
            model.refreshProtectedEntries()
            model.refreshRunningState()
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
                expandedCleanGroups = []
            }
        }
        .onChange(of: model.systemCleanScanned) { _, scanned in
            if scanned {
                expandedCleanGroups.insert("系统数据")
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
                onRequestApply: { confirmIntent = .apply }
            )
        }
    }

    private func topMessageBanner(banner: JingBannerMessage) -> some View {
        HStack(spacing: 10) {
            Image(systemName: banner.isGentle ? "info.circle" : "exclamationmark.circle")
                .font(JingType.settingTitle)
                .foregroundStyle(banner.isGentle ? JingPalette.inkSecondary(scheme) : JingPalette.amberText(scheme))

            Text(banner.text)
                .font(JingType.rowTitle)
                .foregroundStyle(JingPalette.inkPrimary(scheme))
                .lineLimit(3)
                .textSelection(.enabled)

            Spacer(minLength: 8)

            switch banner.recovery {
            case .permissions:
                JingCapsuleButton("权限设置", scale: .small) {
                    model.openPermissions(.fullDiskAccess)
                }
            case .rescan:
                JingCapsuleButton("重新扫描", scale: .small, disabled: model.busy) {
                    model.retryFailedScan()
                }
            case .none:
                EmptyView()
            }

            JingCircleIconButton(systemImage: "xmark", label: "关闭提示", size: 22) {
                model.message = nil
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(banner.isGentle ? JingTheme.dockFill(scheme) : JingPalette.amberFill(scheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            banner.isGentle ? JingPalette.hairline(scheme) : JingPalette.amberBorder(scheme),
                            lineWidth: 1
                        )
                )
        )
    }

    private func inWindowBackdrop<Content: View>(
        onDismiss: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ZStack {
            Rectangle()
                .fill(
                    reduceTransparency
                        ? JingTheme.solidCanvasFallback(scheme).opacity(0.88)
                        : JingTheme.modalScrim(scheme)
                )
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            content()
                .padding(24)
        }
    }

    // MARK: - Actions & Keyboard Bridge

    private func syncCommandState() {
        let state = JingCommandState.shared
        let unobstructed = confirmIntent == nil && model.results.isEmpty
        state.canSwitchPages = !model.busy && unobstructed
        state.canSearch = !showingSettings && unobstructed && isDetailStage
        state.canRescan = state.canSearch && (model.page == .uninstall ? !model.writing : !model.busy)
        state.activePage = model.page
    }

    private func syncAutomaticUpdates() {
        let model = model
        JingUpdater.shared.setAutomaticUpdates(enabled: preferences.autoUpdateEnabled) {
            !model.busy && model.results.isEmpty && !NSApp.isActive
        }
    }

    private func setSettingsPresented(_ open: Bool) {
        guard showingSettings != open else {
            if !open && showingHushwoodInSettings {
                showingHushwoodInSettings = false
            }
            return
        }
        runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
            showingSettings = open
            if !open {
                showingHushwoodInSettings = false
            }
        }
    }

    private func switchPage(to target: JingPage) {
        guard !model.busy, confirmIntent == nil, model.results.isEmpty else { return }
        showingHushwoodInSettings = false
        setSettingsPresented(false)
        guard model.page != target else { return }
        runAnimated(.easeOut(duration: 0.20), reduceMotion: reduceMotion) {
            if target == .uninstall { uninstallShowingDetail = hasUninstallDetail }
            model.page = target
        }
    }

    @ViewBuilder
    private var keyboardCommandBridge: some View {
        Group {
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
            } else if showingSettings && showingHushwoodInSettings {
                Button("") {
                    runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                        showingHushwoodInSettings = false
                    }
                }
                .keyboardShortcut(.cancelAction)
            } else if showingSettings {
                Button("") {
                    setSettingsPresented(false)
                }
                .keyboardShortcut(.cancelAction)
            } else if model.page == .uninstall, !model.writing,
                      let path = selectedUninstallAppPath, model.inspectingAppPaths.contains(path) {
                Button("") { model.cancelInspection(path) }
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
