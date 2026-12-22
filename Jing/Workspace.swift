import AppKit
import JingCore
import Observation
import SwiftUI

struct Workspace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openWindow) private var openWindow

    let model: JingModel
    let appDelegate: JingAppDelegate
    private var preferences: JingPreferences { JingPreferences.shared }
    private var permissions: PermissionCompanionController { PermissionCompanionController.shared }
    @State private var showingSettings = false
    @State private var showingHushwoodInSettings = false
    @State private var lastActiveRefresh: ContinuousClock.Instant?

    @State private var cleanSearch = ""
    @State private var cleanFilter: CleanRowFilter = .all
    @State private var expandedCleanGroups: Set<JingGroup> = []

    @State private var uninstallShowingDetail = false
    @State private var selectedUninstallAppPath: String?
    @State private var uninstallSearch = ""
    @State private var uninstallSort: UninstallSortField = .size
    @State private var uninstallModeByApp: [String: UninstallMode] = [:]

    private struct ConfirmSnapshot {
        let intent: JingConfirmIntent
        let page: JingPage
        let activeAppPath: String?
        let selectedPaths: Set<String>
        let retryPaths: Set<String>
        let retryableResults: [JingResult]
        let summary: JingSelectionSummary
        let keptPersonalCount: Int
        let selectedPersonalCount: Int
        let requiresAdminAuth: Bool
    }

    @State private var confirmSnapshot: ConfirmSnapshot?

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
              let path = model.activeUninstallAppPath,
              let rows = model.details[path] else { return 0 }
        return rows.filter { row in
            !row.blocked
                && row.path != path
                && row.group != .app
                && JingFormat.isPersonalDataRow(row)
                && !model.selected.contains(row.path)
        }.count
    }

    private var activeUninstallSelectedPersonalCount: Int {
        guard model.page == .uninstall,
              let path = model.activeUninstallAppPath,
              let rows = model.details[path] else { return 0 }
        return rows.filter { row in
            !row.blocked
                && row.path != path
                && row.group != .app
                && JingFormat.isPersonalDataRow(row)
                && model.selected.contains(row.path)
        }.count
    }

    private var receiptHasActionableIssue: Bool {
        model.results.contains {
            ReceiptCategory.from($0) == .failed || $0.retryable
        }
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
        let showingConfirm = confirmSnapshot != nil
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
                        canInstallUpdate: { !model.busy && !model.writing },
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
                    updateAvailable: JingUpdater.shared.hasAvailableUpdate,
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
            .blur(radius: showingModalOverlay ? 20 : 0)
            .opacity(showingFullCanvasExecution ? 0 : (showingModalOverlay ? (scheme == .dark ? 0.45 : 0.42) : 1))
            .scaleEffect(showingModalOverlay && !reduceMotion ? 0.992 : 1)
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
                .overlay(alignment: .top) {
                    if let banner = model.message {
                        topMessageBanner(banner: banner)
                            .frame(maxWidth: 560)
                            .padding(.horizontal, 24)
                            .padding(.top, 46)
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                }
                .transition(reduceMotion ? .identity : .opacity)
                .zIndex(30)
            }

            if let snapshot = confirmSnapshot {
                inWindowBackdrop {
                    if !model.busy {
                        dismissConfirm()
                    }
                } content: {
                    ConfirmActionSheet(
                        intent: snapshot.intent,
                        page: snapshot.page,
                        summary: snapshot.summary,
                        keptPersonalCount: snapshot.keptPersonalCount,
                        selectedPersonalCount: snapshot.selectedPersonalCount,
                        requiresAdminAuth: snapshot.requiresAdminAuth,
                        retryableResults: snapshot.retryableResults,
                        busy: model.busy,
                        onCancel: { dismissConfirm() },
                        onConfirm: { confirm(snapshot) }
                    )
                }
                .transition(reduceMotion ? .identity : .opacity)
                .zIndex(50)
            }

            if showingReceiptModal {
                inWindowBackdrop {
                    if !model.busy && !receiptHasActionableIssue {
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
                                presentConfirm(.retry)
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
            appDelegate.model = model
            appDelegate.openMainWindow = { @MainActor in
                openWindow(id: "jing")
            }
            if !model.didHandleLaunchRestore {
                model.didHandleLaunchRestore = true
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
                lastActiveRefresh = .now
            } else {
                permissions.refreshStatuses()
                lastActiveRefresh = .now
            }
            if model.page == .uninstall {
                model.loadApps()
            }
            model.syncAutomaticTrashMonitoring(fullDiskAccessGranted: permissions.fullDiskAccessGranted)
            syncAutomaticUpdates()
            syncCommandState()
        }
        .onDisappear {
            if confirmSnapshot != nil {
                dismissConfirm()
            }
        }
        .onChange(of: model.busy) { syncCommandState() }
        .onChange(of: isDetailStage) { syncCommandState() }
        .onChange(of: confirmSnapshot != nil) { _, presented in
            model.confirmationPresented = presented
            syncCommandState()
        }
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
        .onChange(of: model.page) { _, newPage in
            if newPage == .uninstall {
                model.loadApps()
            }
            syncCommandState()
            JingRelaunchState.recordWorkspace(showingSettings: showingSettings, page: model.page)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            lastActiveRefresh = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if let last = lastActiveRefresh, last.duration(to: .now) < .seconds(1) {
                return
            }
            lastActiveRefresh = .now
            permissions.refreshStatuses()
            model.refreshProtectedEntries()
            model.refreshRunningState()
            model.syncAutomaticTrashMonitoring(fullDiskAccessGranted: permissions.fullDiskAccessGranted)
        }
        .onReceive(NotificationCenter.default.publisher(for: .jingOpenSettings)) { _ in
            if confirmSnapshot == nil && model.results.isEmpty {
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
                expandedCleanGroups.insert(.system)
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
                onRequestApply: { presentConfirm(.apply) }
            )
        case .uninstall:
            UninstallWorkspaceView(
                model: model,
                showingDetail: $uninstallShowingDetail,
                selectedAppPath: $selectedUninstallAppPath,
                searchText: $uninstallSearch,
                sortField: $uninstallSort,
                modeByApp: $uninstallModeByApp,
                onRequestApply: { presentConfirm(.apply) }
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
                JingCapsuleButton(String(localized: "权限设置"), scale: .small) {
                    model.openPermissions(.fullDiskAccess)
                }
            case .rescan:
                JingCapsuleButton(String(localized: "重新扫描"), scale: .small, disabled: model.busy) {
                    model.retryFailedScan()
                }
            case .none:
                EmptyView()
            }

            JingCircleIconButton(systemImage: "xmark", label: String(localized: "关闭提示"), size: 22) {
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

    private func presentConfirm(_ intent: JingConfirmIntent) {
        guard !model.busy else { return }
        let retryable = model.results.filter(\.retryable)
        let snapshot = ConfirmSnapshot(
            intent: intent,
            page: model.page,
            activeAppPath: model.activeUninstallAppPath,
            selectedPaths: model.selected,
            retryPaths: Set(retryable.map(\.path)),
            retryableResults: retryable,
            summary: currentSelectionSummary,
            keptPersonalCount: intent == .apply ? activeUninstallUnselectedPersonalCount : 0,
            selectedPersonalCount: intent == .apply ? activeUninstallSelectedPersonalCount : 0,
            requiresAdminAuth: intent == .retry ? model.retryRequiresPrivilege : model.selectionRequiresPrivilege
        )
        model.confirmationPresented = true
        confirmSnapshot = snapshot
    }

    private func dismissConfirm() {
        confirmSnapshot = nil
        model.confirmationPresented = false
    }

    private func confirm(_ snapshot: ConfirmSnapshot) {
        let stillMatches = matchesLiveState(snapshot)
        dismissConfirm()
        guard stillMatches else {
            model.message = JingBannerMessage(String(localized: "所选项目已发生变化，请重新复核后再确认。"), recovery: .none)
            return
        }
        switch snapshot.intent {
        case .apply:
            model.apply()
        case .retry:
            model.retry()
        }
    }

    private func matchesLiveState(_ snapshot: ConfirmSnapshot) -> Bool {
        guard snapshot.page == model.page,
              snapshot.activeAppPath == model.activeUninstallAppPath,
              snapshot.selectedPaths == model.selected else {
            return false
        }
        let liveRetryable = model.results.filter(\.retryable)
        guard snapshot.retryPaths == Set(liveRetryable.map(\.path)),
              snapshot.retryableResults == liveRetryable else {
            return false
        }
        guard summariesMatch(snapshot.summary, currentSelectionSummary) else {
            return false
        }
        switch snapshot.intent {
        case .apply:
            return snapshot.keptPersonalCount == activeUninstallUnselectedPersonalCount
                && snapshot.selectedPersonalCount == activeUninstallSelectedPersonalCount
                && snapshot.requiresAdminAuth == model.selectionRequiresPrivilege
        case .retry:
            return snapshot.requiresAdminAuth == model.retryRequiresPrivilege
        }
    }

    private func summariesMatch(_ lhs: JingSelectionSummary, _ rhs: JingSelectionSummary) -> Bool {
        lhs.count == rhs.count
            && lhs.knownBytes == rhs.knownBytes
            && lhs.unknownCount == rhs.unknownCount
            && lhs.samplePaths == rhs.samplePaths
            && lhs.affectedApps == rhs.affectedApps
            && lhs.appBundleCount == rhs.appBundleCount
            && lhs.dataRowCount == rhs.dataRowCount
            && lhs.homebrewBundleCount == rhs.homebrewBundleCount
    }

    private func syncCommandState() {
        let state = JingCommandState.shared
        let unobstructed = confirmSnapshot == nil && model.results.isEmpty
        state.canSwitchPages = !model.busy && unobstructed
        state.canSearch = !showingSettings && unobstructed && isDetailStage
        state.canRescan = state.canSearch && (model.page == .uninstall ? !model.writing : !model.busy)
        state.activePage = model.page
    }

    private func syncAutomaticUpdates() {
        JingUpdater.shared.setAutomaticChecks(enabled: preferences.autoUpdateEnabled)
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
        guard !model.busy, confirmSnapshot == nil, model.results.isEmpty else { return }
        showingHushwoodInSettings = false
        setSettingsPresented(false)
        guard model.page != target else { return }
        if target == .uninstall {
            model.loadApps()
        }
        runAnimated(.easeOut(duration: 0.20), reduceMotion: reduceMotion) {
            if target == .uninstall { uninstallShowingDetail = hasUninstallDetail }
            model.page = target
        }
    }

    @ViewBuilder
    private var keyboardCommandBridge: some View {
        Group {
            if confirmSnapshot != nil {
                if !model.busy {
                    Button("") {
                        dismissConfirm()
                    }
                    .keyboardShortcut(.cancelAction)
                }
            } else if !model.results.isEmpty {
                if !model.busy && !receiptHasActionableIssue {
                    Button("") {
                        model.results = []
                    }
                    .keyboardShortcut(.cancelAction)
                }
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
