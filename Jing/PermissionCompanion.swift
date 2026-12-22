import AppKit
import ApplicationServices
import CoreGraphics
import CoreImage
import CoreServices
import Darwin
import Observation
import QuartzCore
import SwiftUI

// MARK: - Permission Kinds

enum JingPermissionKind: String, CaseIterable, Identifiable, Sendable {
    case fullDiskAccess
    case appManagement
    case finderAutomation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fullDiskAccess: String(localized: "完全磁盘访问")
        case .appManagement: String(localized: "App 管理")
        case .finderAutomation: String(localized: "访达控制")
        }
    }

    var rationale: String {
        switch self {
        case .fullDiskAccess:
            String(localized: "扫描应用缓存与卸载残留")
        case .appManagement:
            String(localized: "卸载时将应用移入废纸篓")
        case .finderAutomation:
            String(localized: "调用访达执行废纸篓移入")
        }
    }

    var supportsIconDragDrop: Bool {
        switch self {
        case .fullDiskAccess, .appManagement: true
        case .finderAutomation: false
        }
    }

    var symbolName: String {
        switch self {
        case .fullDiskAccess: "externaldrive"
        case .appManagement: "square.grid.2x2"
        case .finderAutomation: "trash"
        }
    }

    var systemSettingsURL: URL {
        switch self {
        case .fullDiskAccess:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!
        case .appManagement:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!
        case .finderAutomation:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!
        }
    }
}

// MARK: - Darwin TCC Notification Registration

private func registerDarwinTCCObserver(_ observer: UnsafeRawPointer) {
    guard let center = CFNotificationCenterGetDarwinNotifyCenter() else { return }
    CFNotificationCenterAddObserver(
        center,
        observer,
        { _, _, _, _, _ in
            Task { @MainActor in
                PermissionCompanionController.shared.refreshStatuses()
            }
        },
        "com.apple.tcc.access.changed" as CFString,
        nil,
        .deliverImmediately
    )
}

// MARK: - Companion State & Controller

@MainActor
@Observable
final class PermissionCompanionController {
    enum Mode: Equatable, Sendable {
        case closed
        case modal
        case docked
    }

    enum DockSide: Equatable, Sendable {
        case right
        case left
    }

    static let shared = PermissionCompanionController()

    private(set) var fullDiskAccessGranted: Bool = false
    private(set) var appManagementGranted: Bool = false
    private(set) var finderAutomationGranted: Bool = false

    var grantedCount: Int {
        (fullDiskAccessGranted ? 1 : 0)
            + (appManagementGranted ? 1 : 0)
            + (finderAutomationGranted ? 1 : 0)
    }

    var allGranted: Bool {
        fullDiskAccessGranted && appManagementGranted && finderAutomationGranted
    }

    private(set) var isPresented: Bool = false

    // Internal companion UI state
    private(set) var mode: Mode = .closed
    private(set) var activeKind: JingPermissionKind = .fullDiskAccess
    private(set) var dockSide: DockSide = .right
    private(set) var bannerExpanded: Bool = false
    private(set) var isLifted: Bool = false
    private(set) var hasDraggedOnce: Bool = false

    // MARK: Constants

    private static let panelWidth: CGFloat = 388
    private static let initialPanelHeight: CGFloat = 344
    private static let dockGap: CGFloat = 16
    private static let screenMargin: CGFloat = 12
    private static let glideDuration: TimeInterval = 0.36
    private static let statusPollInterval: TimeInterval = 0.50
    private static let trackingInterval: TimeInterval = 1.0 / 20.0
    private static let autoDismissDwellNanoseconds: UInt64 = 720_000_000
    private static let hasDraggedOnceKey = "Jing.PermissionCompanion.hasDraggedOnce"

    // MARK: Window & Runtime Tracking (non-observed)

    @ObservationIgnored private let defaults: UserDefaults = .standard
    @ObservationIgnored private var panel: CompanionPanel?
    @ObservationIgnored private var ghostOverlay: GhostDragOverlayWindow?
    @ObservationIgnored private var spotlightScrim: SpotlightScrimWindow?
    @ObservationIgnored private weak var socketView: DraggableIconNSView?
    @ObservationIgnored private var visibilityObserverTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var isPanelOccluded: Bool = false

    @ObservationIgnored private var trackingTimer: Timer?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var statusRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var statusRefreshInFlight: Bool = false
    @ObservationIgnored private var statusRefreshQueued: Bool = false
    @ObservationIgnored private var autoDismissTask: Task<Void, Never>?
    @ObservationIgnored private var postDropRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var relaunchFocusTask: Task<Void, Never>?

    @ObservationIgnored private var lastKnownSysFrame: NSRect?
    @ObservationIgnored private var lastAuthPromptVisible: Bool = false
    @ObservationIgnored private var lastTrackingTimestamp: CFTimeInterval = 0
    @ObservationIgnored private var manualOverrideOffset: CGPoint?
    @ObservationIgnored private var isDraggingPanel: Bool = false
    @ObservationIgnored private var isGliding: Bool = false
    @ObservationIgnored private var pendingInitialDockGlide: Bool = false
    @ObservationIgnored private var manualReplayRequested: Bool = false
    @ObservationIgnored private var glideGeneration: UInt64 = 0

    private init() {
        hasDraggedOnce = defaults.bool(forKey: Self.hasDraggedOnceKey)
        refreshStatuses()
        registerDarwinTCCObserver(Unmanaged.passUnretained(self).toOpaque())
        registerAppVisibilityObservers()
    }

    private func registerAppVisibilityObservers() {
        let center = NotificationCenter.default
        let handler: @Sendable (Notification) -> Void = { _ in
            Task { @MainActor in
                PermissionCompanionController.shared.handleCompanionVisibilityChanged()
            }
        }
        visibilityObserverTokens.append(
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: nil,
                queue: .main,
                using: handler
            )
        )
        visibilityObserverTokens.append(
            center.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: nil,
                queue: .main,
                using: handler
            )
        )
    }

    private var isCompanionVisible: Bool {
        guard isPresented, let panel, !NSApp.isHidden, panel.isVisible else {
            return false
        }
        return !isPanelOccluded
    }

    private func handleCompanionVisibilityChanged() {
        if let panel {
            isPanelOccluded = !panel.occlusionState.contains(.visible)
        }
        if isCompanionVisible {
            refreshStatuses()
            startStatusPollTimer()
            if mode == .docked {
                startTrackingTimer()
            }
        } else {
            stopTrackingTimer()
            stopGhostTutorial()
            if NSApp.isHidden {
                stopStatusPollTimer()
                hideSpotlightScrim()
            }
        }
    }

    private var modeRawValue: String {
        switch mode {
        case .closed: "closed"
        case .modal: "modal"
        case .docked: "docked"
        }
    }

    private func persistCompanionState() {
        JingRelaunchState.recordCompanion(
            isPresented: isPresented,
            modeRaw: modeRawValue,
            activeKindRaw: activeKind.rawValue,
            manualOffset: manualOverrideOffset
        )
    }

    private func startTrackingAndPolling() {
        startStatusPollTimer()
        startTrackingTimer()
    }

    // MARK: Public API

    func isGranted(_ kind: JingPermissionKind) -> Bool {
        switch kind {
        case .fullDiskAccess: fullDiskAccessGranted
        case .appManagement: appManagementGranted
        case .finderAutomation: finderAutomationGranted
        }
    }

    func refreshStatuses() {
        if statusRefreshInFlight {
            statusRefreshQueued = true
            return
        }
        statusRefreshInFlight = true

        applyRefreshedStatuses(
            fda: Self.probeFullDiskAccess(),
            appMgmt: Self.probeAppManagement(),
            finder: nil
        )

        statusRefreshTask = Task { @MainActor [weak self] in
            let finder = await Task.detached(priority: .utility) {
                Self.probeFinderAutomation()
            }.value
            guard let self, !Task.isCancelled else { return }
            self.applyRefreshedStatuses(fda: nil, appMgmt: nil, finder: finder)
            self.statusRefreshInFlight = false
            self.statusRefreshTask = nil
            if self.statusRefreshQueued {
                self.statusRefreshQueued = false
                self.refreshStatuses()
            }
        }
    }

    private func applyRefreshedStatuses(fda: Bool?, appMgmt: Bool?, finder: Bool?) {
        let previouslyAllGranted = allGranted
        let previouslyActiveGranted = isGranted(activeKind)

        if let fda, fullDiskAccessGranted != fda { fullDiskAccessGranted = fda }
        if let appMgmt, appManagementGranted != appMgmt { appManagementGranted = appMgmt }
        if let finder, finderAutomationGranted != finder { finderAutomationGranted = finder }

        guard isPresented else { return }

        let nowActiveGranted = isGranted(activeKind)
        if !previouslyActiveGranted && nowActiveGranted {
            bannerExpanded = false
            manualReplayRequested = false
            stopGhostTutorial()
            persistCompanionState()
        } else if previouslyActiveGranted && !nowActiveGranted && mode == .docked {
            bannerExpanded = activeKind.supportsIconDragDrop
            updateGhostTutorialState()
        }

        if !previouslyAllGranted && allGranted {
            scheduleAutoDismissAfterAllGranted()
        } else if !allGranted {
            cancelAutoDismiss()
        }
    }

    func presentModal() {
        cancelAutoDismiss()
        relaunchFocusTask?.cancel()
        relaunchFocusTask = nil
        stopTrackingTimer()
        stopGhostTutorial()
        hideSpotlightScrim()

        refreshStatuses()

        mode = .modal
        bannerExpanded = false
        manualOverrideOffset = nil
        isGliding = false
        pendingInitialDockGlide = false
        manualReplayRequested = false

        let panel = ensurePanel()
        let visible = preferredPresentationVisibleFrame()
        let size = panel.frame.size
        let origin = NSPoint(
            x: round(visible.midX - size.width * 0.5),
            y: round(visible.midY - size.height * 0.5 + 16)
        )
        let clampedOrigin = clampOrigin(origin, size: size, within: visible)
        panel.setFrameOrigin(clampedOrigin)
        isPanelOccluded = false
        panel.orderFrontRegardless()

        isPresented = true
        startStatusPollTimer()
        persistCompanionState()
    }

    func requestPermission(_ kind: JingPermissionKind) {
        if kind == .finderAutomation {
            requestFinderAutomationDirectly()
            return
        }
        openCompanion(for: kind)
    }

    private func requestFinderAutomationDirectly() {
        stopGhostTutorial()
        hideSpotlightScrim()
        Task.detached(priority: .userInitiated) {
            let status = Self.determineFinderAutomationStatus(askUserIfNeeded: true)
            await MainActor.run {
                let controller = PermissionCompanionController.shared
                controller.applyRefreshedStatuses(
                    fda: nil,
                    appMgmt: nil,
                    finder: status == OSStatus(noErr)
                )
                controller.refreshStatuses()
                if status != noErr && !controller.finderAutomationGranted {
                    controller.openCompanion(for: .finderAutomation)
                }
            }
        }
    }

    func openCompanion(for kind: JingPermissionKind) {
        cancelAutoDismiss()
        relaunchFocusTask?.cancel()
        relaunchFocusTask = nil
        stopGhostTutorial()
        hideSpotlightScrim()

        let previousMode = mode
        let hadManualOverride = (manualOverrideOffset != nil)

        activeKind = kind
        manualOverrideOffset = nil
        manualReplayRequested = false
        refreshStatuses()

        mode = .docked
        bannerExpanded = kind.supportsIconDragDrop && !isGranted(kind)

        let panel = ensurePanel()
        if !isPresented || previousMode == .closed {
            let visible = preferredPresentationVisibleFrame()
            let size = panel.frame.size
            let startOrigin = NSPoint(
                x: round(visible.midX - size.width * 0.5 + 24),
                y: round(visible.midY - size.height * 0.5 + 16)
            )
            panel.setFrameOrigin(clampOrigin(startOrigin, size: size, within: visible))
        }

        isPanelOccluded = false
        panel.orderFrontRegardless()
        panel.resignKey()
        isPresented = true
        persistCompanionState()

        // Yield Jing focus and open System Settings directly as the key/active application
        NSWorkspace.shared.open(kind.systemSettingsURL)
        activateSystemSettings()

        startStatusPollTimer()

        if let sysFrame = refreshWindowSnapshot() {
            let alignment = computeDockedTargetFrame(for: sysFrame, panelSize: panel.frame.size)
            dockSide = alignment.side

            if previousMode == .modal || previousMode == .closed || hadManualOverride {
                pendingInitialDockGlide = false
                glidePanel(to: alignment.frame, easeInOut: hadManualOverride)
            } else {
                pendingInitialDockGlide = false
                panel.setFrame(alignment.frame, display: true)
                updateGhostTutorialState()
            }
        } else {
            pendingInitialDockGlide = true
        }

        startTrackingTimer()
    }

    func restoreAfterRelaunchIfNeeded(snapshot: JingRelaunchSnapshot) {
        refreshStatuses()
        guard snapshot.companionPresented,
              snapshot.companionModeRaw == "docked",
              !allGranted
        else {
            return
        }

        guard let sysApp = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.systempreferences"
        ).first, !sysApp.isTerminated else {
            return
        }

        let target: JingPermissionKind
        if let saved = JingPermissionKind(rawValue: snapshot.companionKindRaw), !isGranted(saved) {
            target = saved
        } else if let firstUngranted = JingPermissionKind.allCases.first(where: { !isGranted($0) }) {
            target = firstUngranted
        } else {
            return
        }

        cancelAutoDismiss()
        relaunchFocusTask?.cancel()
        relaunchFocusTask = nil
        stopGhostTutorial()
        hideSpotlightScrim()

        if let ox = snapshot.manualOverrideX, let oy = snapshot.manualOverrideY {
            manualOverrideOffset = CGPoint(x: ox, y: oy)
        } else {
            manualOverrideOffset = nil
        }

        activeKind = target
        manualReplayRequested = false
        isGliding = false
        pendingInitialDockGlide = false
        mode = .docked
        bannerExpanded = target.supportsIconDragDrop && !isGranted(target)
        isPresented = true

        let panel = ensurePanel()
        if let sysFrame = refreshWindowSnapshot() {
            let alignment = computeDockedTargetFrame(for: sysFrame, panelSize: panel.frame.size)
            dockSide = alignment.side
            panel.setFrame(alignment.frame, display: true)
        } else {
            let visible = preferredPresentationVisibleFrame()
            let size = panel.frame.size
            let fallbackOrigin = NSPoint(
                x: round(visible.maxX - size.width - Self.screenMargin - 24),
                y: round(visible.midY - size.height * 0.5 + 16)
            )
            panel.setFrameOrigin(clampOrigin(fallbackOrigin, size: size, within: visible))
        }

        isPanelOccluded = false
        panel.orderFrontRegardless()
        panel.resignKey()

        startTrackingAndPolling()
        updateGhostTutorialState()
        persistCompanionState()

        sysApp.activate()
        relaunchFocusTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard !Task.isCancelled, let self, self.isPresented, self.mode == .docked else { return }
            self.panel?.resignKey()
            self.activateSystemSettings()
        }
    }

    func dismiss() {
        cancelAutoDismiss()
        postDropRefreshTask?.cancel()
        postDropRefreshTask = nil
        relaunchFocusTask?.cancel()
        relaunchFocusTask = nil

        stopTrackingTimer()
        stopStatusPollTimer()
        stopGhostTutorial()
        hideSpotlightScrim()

        isPresented = false
        mode = .closed
        bannerExpanded = false
        isLifted = false
        isDraggingPanel = false
        isGliding = false
        pendingInitialDockGlide = false
        manualOverrideOffset = nil
        manualReplayRequested = false
        lastKnownSysFrame = nil
        lastAuthPromptVisible = false
        glideGeneration &+= 1

        panel?.orderOut(nil)
        persistCompanionState()
    }

    // MARK: Companion Interactions

    func replayGhostTutorial() {
        guard isPresented, mode == .docked else { return }
        if isGranted(activeKind) {
            if let nextUngranted = JingPermissionKind.allCases.first(where: { !isGranted($0) }) {
                openCompanion(for: nextUngranted)
            }
            return
        }
        manualReplayRequested = true
        stopGhostTutorial()
        updateGhostTutorialState()
    }

    func registerSocketView(_ view: DraggableIconNSView?) {
        socketView = view
    }

    func handleSocketClicked() {
        guard mode == .modal else { return }
        let target = JingPermissionKind.allCases.first(where: { !isGranted($0) }) ?? .fullDiskAccess
        openCompanion(for: target)
    }

    func updatePreferredHeight(_ rawHeight: CGFloat) {
        guard let panel, rawHeight > 120 else { return }
        let targetHeight = ceil(rawHeight)
        let current = panel.frame
        guard abs(current.height - targetHeight) >= 0.5 else { return }

        // Top-anchored resize: keep frame.maxY flush 0pt with System Settings top edge
        var updated = NSRect(
            x: current.origin.x,
            y: current.maxY - targetHeight,
            width: Self.panelWidth,
            height: targetHeight
        )
        if let screen = screenContaining(rect: current) {
            let visible = screen.visibleFrame
            if updated.minY < visible.minY + 6 {
                updated.origin.y = visible.minY + 6
            }
        }
        panel.setFrame(updated, display: true)
    }

    // MARK: Header Manual Drag Handling

    func handleHeaderDragBegan() {
        isDraggingPanel = true
        isGliding = false
        glideGeneration &+= 1
        stopGhostTutorial()
    }

    func handleHeaderDragMoved(panelFrame: NSRect) {
        guard mode == .docked, let sysFrame = lastKnownSysFrame ?? refreshWindowSnapshot() else {
            return
        }
        lastKnownSysFrame = sysFrame
        manualOverrideOffset = CGPoint(
            x: panelFrame.minX - sysFrame.minX,
            y: panelFrame.maxY - sysFrame.maxY
        )
        let nextSide: DockSide = panelFrame.midX < sysFrame.midX ? .left : .right
        if dockSide != nextSide {
            dockSide = nextSide
        }
    }

    func handleHeaderDragEnded() {
        isDraggingPanel = false
        updateGhostTutorialState()
        persistCompanionState()
    }

    // MARK: Real Icon Drag-and-Drop Callbacks (NSDraggingSource)

    func handleIconDragWillBegin(at screenPoint: NSPoint) {
        isLifted = true
        stopGhostTutorial()

        if let sysFrame = refreshWindowSnapshot() ?? lastKnownSysFrame {
            lastKnownSysFrame = sysFrame
            let cutout = Self.estimatedPrivacyTableRect(in: sysFrame)
            let isInside = cutout.contains(screenPoint)
            showSpotlightScrim(sysFrame: sysFrame, cutoutRect: cutout, hoveringTarget: isInside)
        }
    }

    func handleIconDragMoved(to screenPoint: NSPoint) {
        guard let sysFrame = lastKnownSysFrame ?? refreshWindowSnapshot() else {
            hideSpotlightScrim()
            return
        }
        lastKnownSysFrame = sysFrame
        let cutout = Self.estimatedPrivacyTableRect(in: sysFrame)
        let isInside = cutout.contains(screenPoint)
        showSpotlightScrim(sysFrame: sysFrame, cutoutRect: cutout, hoveringTarget: isInside)
    }

    func handleIconDragEnded(at screenPoint: NSPoint, operation: NSDragOperation) {
        isLifted = false
        hideSpotlightScrim()

        let sysFrame = refreshWindowSnapshot() ?? lastKnownSysFrame
        let droppedInsideSystemSettings: Bool = {
            guard let sysFrame else { return false }
            let cutout = Self.estimatedPrivacyTableRect(in: sysFrame)
            return cutout.insetBy(dx: -14, dy: -14).contains(screenPoint) || sysFrame.contains(screenPoint)
        }()

        if droppedInsideSystemSettings {
            hasDraggedOnce = true
            manualReplayRequested = false
            defaults.set(true, forKey: Self.hasDraggedOnceKey)

            // CRITICAL: Guarantee Jing never holds keyWindow / active-app keyboard routing
            // when System Settings presents its password / Touch ID authentication sheet!
            panel?.resignKey()
            NSApp.keyWindow?.resignKey()
            if NSApp.isActive {
                NSApp.deactivate()
            }
            activateSystemSettings()

            refreshStatuses()

            // Follow-up focus handoff & probes after macOS commits TCC updates
            postDropRefreshTask?.cancel()
            postDropRefreshTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self else { return }
                self.activateSystemSettings()
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled, self.isPresented else { return }
                self.refreshStatuses()
                try? await Task.sleep(nanoseconds: 750_000_000)
                guard !Task.isCancelled, self.isPresented else { return }
                self.refreshStatuses()
            }
        } else {
            updateGhostTutorialState()
        }
    }

    private func activateSystemSettings() {
        guard let sysApp = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.systempreferences"
        ).first else {
            return
        }
        sysApp.activate()
    }

    // MARK: Non-Intrusive Permission Probing (Zero System Dialogs)

    private typealias TCCPreflightFn = @convention(c) (CFString, CFDictionary?) -> Int32

    private static let tccPreflightFn: TCCPreflightFn? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_LAZY),
              let sym = dlsym(handle, "TCCAccessPreflight")
        else {
            return nil
        }
        return unsafeBitCast(sym, to: TCCPreflightFn.self)
    }()

    /// Queries tccd directly for the current process's authorization state without prompting.
    /// Returns `true` when authorized (`0`), `false` when denied (`1`) or undetermined (`2`), or `nil` if unavailable.
    private static func preflightTCCService(_ service: String) -> Bool? {
        guard let fn = tccPreflightFn else { return nil }
        return fn(service as CFString, nil) == 0
    }

    private static func probeFullDiskAccess() -> Bool {
        if let preflight = preflightTCCService("kTCCServiceSystemPolicyAllFiles"), preflight {
            return true
        }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        let directorySentinels = [
            "\(home)/Library/Safari",
            "\(home)/Library/Mail",
            "\(home)/Library/Messages",
            "\(home)/Library/Cookies"
        ]

        let fileSentinels = [
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db"
        ]

        var foundAnySentinel = false

        for path in directorySentinels {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            foundAnySentinel = true
            if (try? fm.contentsOfDirectory(atPath: path)) != nil {
                return true
            }
        }

        for path in fileSentinels {
            guard Darwin.access(path, F_OK) == 0 else { continue }
            foundAnySentinel = true
            let fd = open(path, O_RDONLY | O_NONBLOCK)
            if fd >= 0 {
                close(fd)
                return true
            }
        }

        if !foundAnySentinel {
            let trashPath = "\(home)/.Trash"
            let fd = open(trashPath, O_EVTONLY | O_NOFOLLOW | O_DIRECTORY)
            if fd >= 0 {
                close(fd)
                return true
            }
        }

        return false
    }

    nonisolated private static func determineFinderAutomationStatus(askUserIfNeeded: Bool) -> OSStatus {
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        guard let addressDesc = target.aeDesc else {
            return OSStatus(errAEEventNotPermitted)
        }
        return AEDeterminePermissionToAutomateTarget(
            addressDesc,
            AEEventClass(typeWildCard),
            AEEventID(typeWildCard),
            askUserIfNeeded
        )
    }

    nonisolated private static func probeFinderAutomation() -> Bool {
        determineFinderAutomationStatus(askUserIfNeeded: false) == OSStatus(noErr)
    }

    /// Real-time silent detection for App Management (`kTCCServiceSystemPolicyAppBundles`) via TCC preflight.
    /// System-domain TCC services live in root-only `/Library/Application Support/com.apple.TCC/TCC.db`,
    /// so querying `tccd` via `TCCAccessPreflight` works immediately with or without Full Disk Access.
    private static func probeAppManagement() -> Bool {
        preflightTCCService("kTCCServiceSystemPolicyAppBundles") ?? false
    }

    // MARK: System Settings Window Detection & Coordinate Conversion

    private struct WindowListSnapshot {
        let systemSettingsFrame: NSRect?
        let isAuthPromptVisible: Bool
    }

    private static let authPromptOwners: Set<String> = [
        "SecurityAgent",
        "coreautha",
        "LocalAuthenticationRemoteService",
        "UniversalAccessAuthWarn"
    ]

    /// Inspects on-screen windows with at most one `CGWindowListCopyWindowInfo` call, returning
    /// the frontmost main System Settings window frame (in AppKit screen coordinates) and whether
    /// a macOS authentication prompt is currently visible.
    private static func inspectOnScreenWindows() -> WindowListSnapshot {
        let runningApps = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.systempreferences"
        )
        guard let sysApp = runningApps.first, !sysApp.isHidden else {
            return WindowListSnapshot(systemSettingsFrame: nil, isAuthPromptVisible: false)
        }

        let targetPID = sysApp.processIdentifier
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windowList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return WindowListSnapshot(systemSettingsFrame: nil, isAuthPromptVisible: false)
        }

        // Primary display (origin == .zero in Cocoa) defines the Quartz Y-axis reference height
        let primaryScreenHeight = NSScreen.screens.first?.frame.height
            ?? NSScreen.main?.frame.height
            ?? 900.0

        var sysFrame: NSRect?
        var authVisible = false

        for entry in windowList {
            if !authVisible,
               let owner = entry[kCGWindowOwnerName as String] as? String,
               authPromptOwners.contains(owner) {
                authVisible = true
            }

            if sysFrame == nil,
               let ownerPID = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
               ownerPID == targetPID {
                let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
                let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
                if layer == 0,
                   alpha > 0.05,
                   let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                   let cgRect = CGRect(dictionaryRepresentation: boundsDict),
                   // Guard against Stage Manager left-strip thumbnails, popovers, and mini sheets
                   cgRect.width >= 420,
                   cgRect.height >= 320 {
                    sysFrame = NSRect(
                        x: cgRect.origin.x,
                        y: primaryScreenHeight - cgRect.origin.y - cgRect.size.height,
                        width: cgRect.size.width,
                        height: cgRect.size.height
                    )
                }
            }

            if sysFrame != nil && authVisible {
                break
            }
        }

        return WindowListSnapshot(systemSettingsFrame: sysFrame, isAuthPromptVisible: authVisible)
    }

    @discardableResult
    private func refreshWindowSnapshot() -> NSRect? {
        let snapshot = Self.inspectOnScreenWindows()
        lastKnownSysFrame = snapshot.systemSettingsFrame
        lastAuthPromptVisible = snapshot.isAuthPromptVisible
        return snapshot.systemSettingsFrame
    }

    /// Estimates the right-pane privacy app table rect inside macOS 14/15 System Settings (Cocoa coordinates).
    private static func estimatedPrivacyTableRect(in sysFrame: NSRect) -> NSRect {
        let sidebarWidth = min(max(sysFrame.width * 0.30, 212), 232)
        let horizontalInset: CGFloat = 20
        let topChromeOffset = min(max(sysFrame.height * 0.22, 114), 148)
        let bottomInset: CGFloat = 24

        let x = sysFrame.minX + sidebarWidth + horizontalInset
        let width = max(180, sysFrame.maxX - horizontalInset - x)
        let topY = sysFrame.maxY - topChromeOffset
        let bottomY = sysFrame.minY + bottomInset
        let height = max(140, topY - bottomY)
        return NSRect(x: x, y: bottomY, width: width, height: height)
    }

    private func computeDockedTargetFrame(
        for sysFrame: NSRect,
        panelSize: NSSize
    ) -> (frame: NSRect, side: DockSide) {
        let visible = screenContaining(rect: sysFrame)?.visibleFrame
            ?? preferredPresentationVisibleFrame()

        if let manualOffset = manualOverrideOffset {
            let rawX = sysFrame.minX + manualOffset.x
            let rawTopY = sysFrame.maxY + manualOffset.y
            let clampedX = clamp(
                rawX,
                min: visible.minX + Self.screenMargin,
                max: visible.maxX - panelSize.width - Self.screenMargin
            )
            let clampedTopY = clamp(
                rawTopY,
                min: visible.minY + panelSize.height + Self.screenMargin,
                max: visible.maxY - 6
            )
            let frame = NSRect(
                x: clampedX,
                y: clampedTopY - panelSize.height,
                width: panelSize.width,
                height: panelSize.height
            )
            let side: DockSide = frame.midX < sysFrame.midX ? .left : .right
            return (frame, side)
        }

        let rightX = sysFrame.maxX + Self.dockGap
        let leftX = sysFrame.minX - Self.dockGap - panelSize.width

        let side: DockSide
        let targetX: CGFloat

        if rightX + panelSize.width <= visible.maxX {
            side = .right
            targetX = rightX
        } else if leftX >= visible.minX {
            side = .left
            targetX = leftX
        } else {
            let spaceRight = visible.maxX - sysFrame.maxX
            let spaceLeft = sysFrame.minX - visible.minX
            if spaceLeft > spaceRight {
                side = .left
                targetX = clamp(
                    leftX,
                    min: visible.minX + Self.screenMargin,
                    max: visible.maxX - panelSize.width - Self.screenMargin
                )
            } else {
                side = .right
                targetX = clamp(
                    rightX,
                    min: visible.minX + Self.screenMargin,
                    max: visible.maxX - panelSize.width - Self.screenMargin
                )
            }
        }

        // Exact 0pt flush-top alignment with System Settings' top edge (frame.maxY in Cocoa)
        let targetTopY = clamp(
            sysFrame.maxY,
            min: visible.minY + panelSize.height + 6,
            max: visible.maxY
        )
        let frame = NSRect(
            x: round(targetX),
            y: round(targetTopY - panelSize.height),
            width: panelSize.width,
            height: panelSize.height
        )
        return (frame, side)
    }

    private func glidePanel(to targetFrame: NSRect, easeInOut: Bool) {
        guard let panel else { return }
        glideGeneration &+= 1
        let expectedGeneration = glideGeneration
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            isGliding = false
            panel.setFrame(targetFrame, display: true)
            updateGhostTutorialState()
            return
        }
        isGliding = true
        stopGhostTutorial()

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.glideDuration
            context.allowsImplicitAnimation = true
            context.timingFunction = easeInOut
                ? CAMediaTimingFunction(controlPoints: 0.42, 0.0, 0.58, 1.0)
                : CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrame(targetFrame, display: true)
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.glideGeneration == expectedGeneration else { return }
                self.isGliding = false
                self.updateGhostTutorialState()
            }
        })
    }

    // MARK: Live Tracking Loop (Active ONLY while isPresented && mode == .docked && visible)

    private func startTrackingTimer() {
        guard isPresented, mode == .docked, isCompanionVisible else {
            stopTrackingTimer()
            return
        }
        guard trackingTimer == nil else { return }

        lastTrackingTimestamp = CACurrentMediaTime()
        let timer = Timer(timeInterval: Self.trackingInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tickWindowTracking()
            }
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        trackingTimer = timer
    }

    private func stopTrackingTimer() {
        trackingTimer?.invalidate()
        trackingTimer = nil
    }

    private func tickWindowTracking() {
        guard isPresented, mode == .docked, isCompanionVisible, let panel else {
            stopTrackingTimer()
            stopGhostTutorial()
            return
        }

        let now = CACurrentMediaTime()
        let dt = min(0.10, max(0.001, now - lastTrackingTimestamp))
        lastTrackingTimestamp = now

        guard let sysFrame = refreshWindowSnapshot() else {
            stopGhostTutorial()
            return
        }

        if pendingInitialDockGlide {
            pendingInitialDockGlide = false
            let alignment = computeDockedTargetFrame(for: sysFrame, panelSize: panel.frame.size)
            if dockSide != alignment.side {
                dockSide = alignment.side
            }
            glidePanel(to: alignment.frame, easeInOut: false)
            return
        }

        guard !isGliding, !isDraggingPanel else { return }

        let alignment = computeDockedTargetFrame(for: sysFrame, panelSize: panel.frame.size)
        if dockSide != alignment.side {
            dockSide = alignment.side
        }

        let currentOrigin = panel.frame.origin
        let dx = alignment.frame.origin.x - currentOrigin.x
        let dy = alignment.frame.origin.y - currentOrigin.y
        let distance = hypot(dx, dy)

        if distance > 0.5 {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.setFrameOrigin(alignment.frame.origin)
            } else {
                let factor = 1.0 - exp(-28.0 * dt)
                let nextOrigin = distance < 1.2
                    ? alignment.frame.origin
                    : NSPoint(x: currentOrigin.x + dx * factor, y: currentOrigin.y + dy * factor)
                panel.setFrameOrigin(nextOrigin)
            }
        }

        updateGhostTutorialState()
    }

    // MARK: Status Polling & Auto-Dismiss

    private func startStatusPollTimer() {
        guard isPresented else {
            stopStatusPollTimer()
            return
        }
        guard pollTimer == nil else { return }

        let timer = Timer(timeInterval: Self.statusPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshStatuses()
            }
        }
        timer.tolerance = 0.08
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopStatusPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func scheduleAutoDismissAfterAllGranted() {
        cancelAutoDismiss()
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.autoDismissDwellNanoseconds)
            guard !Task.isCancelled, let self, self.isPresented, self.allGranted else { return }
            self.dismiss()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func cancelAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
    }

    // MARK: Ghost Gloved-Hand Bezier Tutorial Coordination

    private func shouldRunGhostTutorial() -> Bool {
        guard isPresented,
              mode == .docked,
              isCompanionVisible,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              activeKind.supportsIconDragDrop,
              !isLifted,
              !isDraggingPanel,
              !isGliding,
              !isGranted(activeKind),
              lastKnownSysFrame != nil,
              !lastAuthPromptVisible
        else {
            return false
        }
        return !hasDraggedOnce || manualReplayRequested
    }

    private func updateGhostTutorialState() {
        guard shouldRunGhostTutorial() else {
            stopGhostTutorial()
            return
        }
        let overlay = ensureGhostOverlay()
        overlay.startIfNeeded(
            endpointsProvider: { [weak self] in
                self?.liveGhostEndpoints()
            },
            shouldContinue: { [weak self] in
                self?.shouldRunGhostTutorial() ?? false
            }
        )
    }

    private func stopGhostTutorial() {
        ghostOverlay?.stop()
    }

    private func liveGhostEndpoints() -> (start: NSPoint, end: NSPoint, screenFrame: NSRect)? {
        guard let sysFrame = lastKnownSysFrame,
              let socketCenter = liveSocketScreenCenter()
        else {
            return nil
        }

        let targetTable = Self.estimatedPrivacyTableRect(in: sysFrame)
        let endPoint = NSPoint(x: targetTable.midX, y: targetTable.midY)

        let startScreen = screenContaining(point: socketCenter)
        let endScreen = screenContaining(rect: sysFrame)
        let spanFrame: NSRect
        if let startScreen, let endScreen {
            spanFrame = startScreen.frame.union(endScreen.frame)
        } else if let endScreen {
            spanFrame = endScreen.frame
        } else if let startScreen {
            spanFrame = startScreen.frame
        } else {
            spanFrame = (NSScreen.main ?? NSScreen.screens.first)?.frame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        }

        return (start: socketCenter, end: endPoint, screenFrame: spanFrame)
    }

    private func liveSocketScreenCenter() -> NSPoint? {
        if let socketView, let window = socketView.window {
            let localCenter = NSPoint(x: socketView.bounds.midX, y: socketView.bounds.midY)
            let inWindow = socketView.convert(localCenter, to: nil)
            let rectInScreen = window.convertToScreen(NSRect(origin: inWindow, size: .zero))
            return rectInScreen.origin
        }
        guard let panel else { return nil }
        return NSPoint(x: panel.frame.midX, y: panel.frame.maxY - 78)
    }

    // MARK: Spotlight Scrim Coordination

    private func showSpotlightScrim(sysFrame: NSRect, cutoutRect: NSRect, hoveringTarget: Bool) {
        let screenFrame = screenContaining(rect: sysFrame)?.frame
            ?? preferredPresentationScreen()?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let scrim = ensureSpotlightScrim()
        scrim.present(on: screenFrame, cutoutScreenRect: cutoutRect, hoveringTarget: hoveringTarget)
    }

    private func hideSpotlightScrim() {
        spotlightScrim?.dismiss()
    }

    // MARK: Window Factories & Monitors

    private func ensurePanel() -> CompanionPanel {
        if let existing = panel {
            return existing
        }

        let rect = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.initialPanelHeight)
        let newPanel = CompanionPanel(contentRect: rect)

        let rootView = PermissionCompanionCardView(controller: self)
        let hostingView = NonActivatingHostingView(rootView: rootView)
        hostingView.sizingOptions = []
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.frame = NSRect(origin: .zero, size: rect.size)
        hostingView.autoresizingMask = [.width, .height]
        newPanel.contentView = hostingView

        visibilityObserverTokens.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: newPanel,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    PermissionCompanionController.shared.handleCompanionVisibilityChanged()
                }
            }
        )

        panel = newPanel
        return newPanel
    }

    private func ensureGhostOverlay() -> GhostDragOverlayWindow {
        if let existing = ghostOverlay {
            return existing
        }
        let created = GhostDragOverlayWindow()
        created.onAutoCompleted = { [weak self] in
            self?.manualReplayRequested = false
            self?.hasDraggedOnce = true
        }
        ghostOverlay = created
        return created
    }

    private func ensureSpotlightScrim() -> SpotlightScrimWindow {
        if let existing = spotlightScrim {
            return existing
        }
        let created = SpotlightScrimWindow()
        spotlightScrim = created
        return created
    }

    // MARK: Screen & Geometry Utilities

    private func preferredPresentationScreen() -> NSScreen? {
        if let keyScreen = NSApp.keyWindow?.screen {
            return keyScreen
        }
        if let mainScreen = NSApp.mainWindow?.screen {
            return mainScreen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func preferredPresentationVisibleFrame() -> NSRect {
        preferredPresentationScreen()?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func screenContaining(rect: NSRect) -> NSScreen? {
        var bestScreen: NSScreen?
        var bestArea: CGFloat = 0
        for screen in NSScreen.screens {
            let intersection = screen.frame.intersection(rect)
            let area = intersection.width * intersection.height
            if area > bestArea {
                bestArea = area
                bestScreen = screen
            }
        }
        return bestScreen ?? NSScreen.main ?? NSScreen.screens.first
    }

    private func screenContaining(point: NSPoint) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(point) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func clamp(_ value: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        guard maxVal >= minVal else { return minVal }
        return Swift.max(minVal, Swift.min(maxVal, value))
    }

    private func clampOrigin(_ origin: NSPoint, size: NSSize, within visible: NSRect) -> NSPoint {
        NSPoint(
            x: clamp(
                origin.x,
                min: visible.minX + Self.screenMargin,
                max: visible.maxX - size.width - Self.screenMargin
            ),
            y: clamp(
                origin.y,
                min: visible.minY + Self.screenMargin,
                max: visible.maxY - size.height - 6
            )
        )
    }
}

// MARK: - Borderless Non-Activating Companion NSPanel

@MainActor
private final class NonActivatingHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var needsPanelToBecomeKey: Bool { false }
}

@MainActor
private final class CompanionPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isMovable = false
        isMovableByWindowBackground = false
        acceptsMouseMovedEvents = true
        animationBehavior = .none
    }

    // NEVER become keyWindow: prevents .nonactivatingPanel from intercepting keyboard input
    // (and triggering NSBeep '咚咚咚') while the user types their password into System Settings!
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Companion SwiftUI Card

@MainActor
private struct PermissionCompanionCardView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let controller: PermissionCompanionController

    @State private var closeHovered = false

    private var showDragReplayButton: Bool {
        !reduceMotion
            && controller.mode == .docked
            && controller.activeKind.supportsIconDragDrop
            && !controller.isGranted(controller.activeKind)
    }

    private var hasRemainingDragPermission: Bool {
        !controller.fullDiskAccessGranted || !controller.appManagementGranted
    }

    private var promptLineText: String {
        if controller.allGranted {
            return String(localized: "全部权限已开启，可关闭此窗口")
        }
        if controller.mode == .docked && !controller.isGranted(controller.activeKind) {
            let onRight = controller.dockSide == .left
            if controller.activeKind.supportsIconDragDrop {
                return onRight
                    ? String(localized: "将图标拖入右侧列表并开启开关")
                    : String(localized: "将图标拖入左侧列表并开启开关")
            }
            return onRight
                ? String(localized: "在右侧列表中开启 Jing 的访达权限")
                : String(localized: "在左侧列表中开启 Jing 的访达权限")
        }
        return hasRemainingDragPermission
            ? String(localized: "点击下方「授权」继续")
            : String(localized: "点击「授权」以允许 Jing 控制访达")
    }

    var body: some View {
        VStack(spacing: 0) {
            cardContent
                .fixedSize(horizontal: false, vertical: true)
                .background(
                    GeometryReader { proxy in
                        Color.clear
                            .onAppear {
                                controller.updatePreferredHeight(proxy.size.height)
                            }
                            .onChange(of: proxy.size.height) { _, newHeight in
                                controller.updatePreferredHeight(newHeight)
                            }
                    }
                )
            Spacer(minLength: 0)
        }
        .frame(width: 388, alignment: .top)
    }

    private var cardContent: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)

        return VStack(spacing: 0) {
            headerSection

            ZenTray(padding: 0, cornerRadius: 16) {
                VStack(spacing: 0) {
                    ForEach(Array(JingPermissionKind.allCases.enumerated()), id: \.element.id) { index, kind in
                        if index > 0 {
                            Rectangle()
                                .fill(JingTheme.settingsHairline(scheme))
                                .frame(height: 1)
                                .padding(.horizontal, 14)
                        }
                        permissionRow(for: kind)
                    }
                }
            }
            .padding(.top, 16)
        }
        .padding(.top, 14)
        .padding(.horizontal, 18)
        .padding(.bottom, 18)
        .background {
            if reduceTransparency {
                shape.fill(JingTheme.solidCanvasFallback(scheme))
            } else if #available(macOS 26.0, *) {
                shape
                    .fill(.clear)
                    .glassEffect(in: shape)
                    .materialActiveAppearance(.active)
                    .overlay {
                        shape.fill(JingTheme.canvasFill(scheme))
                    }
            } else {
                ZStack {
                    BehindWindowBlurView(
                        material: .hudWindow,
                        blendingMode: .behindWindow
                    )
                    JingTheme.companionFill(scheme)
                }
                .clipShape(shape)
            }
        }
        .overlay {
            if reduceTransparency {
                shape.strokeBorder(JingTheme.settingsHairline(scheme), lineWidth: 1)
            } else if #unavailable(macOS 26.0) {
                shape.strokeBorder(JingTheme.windowRim(scheme), lineWidth: 1)
            }
        }
    }

    private var headerSection: some View {
        VStack(spacing: 0) {
            DraggableAppIconSocket(
                isLifted: controller.isLifted,
                onRegisterView: { view in controller.registerSocketView(view) },
                onClick: { controller.handleSocketClicked() },
                onDragWillBegin: { point in controller.handleIconDragWillBegin(at: point) },
                onDragMoved: { point in controller.handleIconDragMoved(to: point) },
                onDragEnded: { point, op in controller.handleIconDragEnded(at: point, operation: op) }
            )
            .frame(width: 80, height: 80)
            .padding(.top, 24)
            .padding(.bottom, 14)
            .accessibilityLabel("Jing 应用图标")
            .accessibilityHint(
                controller.mode == .modal
                    ? String(localized: "点按开始配置权限，或将图标拖入系统设置隐私列表")
                    : String(localized: "将图标拖入系统设置隐私列表以授予\(controller.activeKind.title)")
            )

            HStack(alignment: .center, spacing: 5) {
                Text(promptLineText)
                    .font(JingType.body)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if showDragReplayButton {
                    Button {
                        controller.replayGhostTutorial()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(JingType.micro)
                            .foregroundStyle(JingTheme.inkSecondary(scheme))
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("重播拖拽示意")
                    .accessibilityLabel("重播拖拽示意")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background {
            CompanionHeaderDragHandle(
                onDragBegan: { controller.handleHeaderDragBegan() },
                onDragMoved: { frame in controller.handleHeaderDragMoved(panelFrame: frame) },
                onDragEnded: { controller.handleHeaderDragEnded() }
            )
        }
        .overlay(alignment: .topLeading) {
            Button {
                controller.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(closeHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme))
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(
                                closeHovered
                                    ? JingTheme.pillHoverFill(scheme)
                                    : JingTheme.pillFill(scheme)
                            )
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { inside in closeHovered = inside }
            .help("关闭")
            .accessibilityLabel("关闭权限浮层")
        }
        .overlay(alignment: .topTrailing) {
            Text("\(controller.grantedCount) / 3")
                .font(JingType.monoPath)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .frame(height: 24)
                .accessibilityLabel("已授权 \(controller.grantedCount) 项，共 3 项")
        }
    }

    private func permissionRow(for kind: JingPermissionKind) -> some View {
        let granted = controller.isGranted(kind)
        let isActiveTarget = (controller.mode == .docked && controller.activeKind == kind && !granted)

        return HStack(alignment: .center, spacing: 11) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(JingTheme.settingsIconTileFill(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                JingTheme.settingsHairline(scheme),
                                lineWidth: 0.5
                            )
                    )

                Image(systemName: kind.symbolName)
                    .font(JingType.body)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .accessibilityHidden(true)
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                    .font(JingType.settingTitle)
                    .foregroundStyle(JingTheme.inkPrimary(scheme))

                Text(kind.rationale)
                    .font(JingType.caption)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if granted {
                grantedPill
            } else {
                JingCapsuleButton(
                    String(localized: "授权"),
                    scale: .small,
                    prominent: isActiveTarget
                ) {
                    controller.requestPermission(kind)
                }
                .accessibilityLabel("授权\(kind.title)")
                .accessibilityAddTraits(isActiveTarget ? .isSelected : [])
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .frame(minHeight: 52)
        .background(isActiveTarget ? JingTheme.rowSelected(scheme) : Color.clear)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(isActiveTarget ? .isSelected : [])
    }

    private var grantedPill: some View {
        HStack(spacing: 4) {
            Text("✓")
                .font(JingType.micro)
            Text("已授权")
                .font(JingType.caption)
        }
        .foregroundStyle(JingTheme.inkSecondary(scheme))
        .padding(.horizontal, 10)
        .frame(height: 24)
        .fixedSize(horizontal: true, vertical: false)
        .background(Capsule().fill(JingTheme.settingsIconTileFill(scheme)))
        .overlay(
            Capsule().strokeBorder(JingTheme.settingsHairline(scheme), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已授权")
    }
}

// MARK: - Custom Header Drag Handle (Sets manualOverrideOffset)

@MainActor
private struct CompanionHeaderDragHandle: NSViewRepresentable {
    let onDragBegan: () -> Void
    let onDragMoved: (NSRect) -> Void
    let onDragEnded: () -> Void

    func makeNSView(context: Context) -> HeaderDragNSView {
        let view = HeaderDragNSView()
        view.onDragBegan = onDragBegan
        view.onDragMoved = onDragMoved
        view.onDragEnded = onDragEnded
        return view
    }

    func updateNSView(_ nsView: HeaderDragNSView, context: Context) {
        nsView.onDragBegan = onDragBegan
        nsView.onDragMoved = onDragMoved
        nsView.onDragEnded = onDragEnded
    }

    @MainActor
    final class HeaderDragNSView: NSView {
        var onDragBegan: (() -> Void)?
        var onDragMoved: ((NSRect) -> Void)?
        var onDragEnded: (() -> Void)?

        private var isDragging = false
        private var startMouseScreen: NSPoint = .zero
        private var startWindowOrigin: NSPoint = .zero

        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            isDragging = true
            startMouseScreen = NSEvent.mouseLocation
            startWindowOrigin = window.frame.origin
            NSCursor.closedHand.push()
            onDragBegan?()
        }

        override func mouseDragged(with event: NSEvent) {
            guard isDragging, let window else { return }
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - startMouseScreen.x
            let dy = currentMouse.y - startMouseScreen.y
            var nextOrigin = NSPoint(
                x: startWindowOrigin.x + dx,
                y: startWindowOrigin.y + dy
            )
            if let screen = window.screen ?? NSScreen.main {
                let visible = screen.visibleFrame
                let size = window.frame.size
                nextOrigin.x = max(visible.minX + 8, min(visible.maxX - size.width - 8, nextOrigin.x))
                nextOrigin.y = max(visible.minY + 8, min(visible.maxY - size.height - 4, nextOrigin.y))
            }
            window.setFrameOrigin(nextOrigin)
            onDragMoved?(window.frame)
        }

        override func mouseUp(with event: NSEvent) {
            guard isDragging else { return }
            isDragging = false
            NSCursor.pop()
            onDragEnded?()
        }
    }
}

// MARK: - 80x80 Draggable App Icon Socket (Real NSDraggingSource -> System Settings)

@MainActor
private struct DraggableAppIconSocket: NSViewRepresentable {
    let isLifted: Bool
    let onRegisterView: (DraggableIconNSView?) -> Void
    let onClick: () -> Void
    let onDragWillBegin: (NSPoint) -> Void
    let onDragMoved: (NSPoint) -> Void
    let onDragEnded: (NSPoint, NSDragOperation) -> Void

    func makeNSView(context: Context) -> DraggableIconNSView {
        let view = DraggableIconNSView(frame: NSRect(x: 0, y: 0, width: 80, height: 80))
        view.isLifted = isLifted
        view.onClick = onClick
        view.onDragWillBegin = onDragWillBegin
        view.onDragMoved = onDragMoved
        view.onDragEnded = onDragEnded
        view.onDismantle = { onRegisterView(nil) }
        onRegisterView(view)
        return view
    }

    func updateNSView(_ nsView: DraggableIconNSView, context: Context) {
        nsView.isLifted = isLifted
        nsView.onClick = onClick
        nsView.onDragWillBegin = onDragWillBegin
        nsView.onDragMoved = onDragMoved
        nsView.onDragEnded = onDragEnded
        nsView.onDismantle = { onRegisterView(nil) }
        onRegisterView(nsView)
    }

    static func dismantleNSView(_ nsView: DraggableIconNSView, coordinator: ()) {
        nsView.onDismantle?()
    }
}

@MainActor
final class DraggableIconNSView: NSView, NSDraggingSource {
    var onClick: (() -> Void)?
    var onDragWillBegin: ((NSPoint) -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: ((NSPoint, NSDragOperation) -> Void)?
    var onDismantle: (() -> Void)?

    var isLifted: Bool = false {
        didSet {
            if oldValue != isLifted {
                needsDisplay = true
            }
        }
    }

    private var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                needsDisplay = true
            }
        }
    }

    private var trackingArea: NSTrackingArea?
    private var mouseDownLocalPoint: NSPoint?
    private var mouseDownEvent: NSEvent?
    private var activeSession: Bool = false

    private lazy var liveIconImage: NSImage = Self.makeRenderedAppIcon(size: NSSize(width: 80, height: 80))
    private lazy var embossedSocketImage: NSImage = Self.makeEmbossedGrayscaleIcon(from: liveIconImage)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { String(localized: "Jing 应用图标") }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .cursorUpdate],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: isLifted ? .closedHand : .openHand)
    }

    override func cursorUpdate(with event: NSEvent) {
        (isLifted ? NSCursor.closedHand : NSCursor.openHand).set()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        (isLifted ? NSCursor.closedHand : NSCursor.openHand).set()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        NSCursor.arrow.set()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 1, dy: 1)
        let cornerRadius: CGFloat = 18
        let squircle = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)

        if isLifted {
            // Monochrome grayscale 35%-contrast embossed recessed socket appearance
            NSGraphicsContext.saveGraphicsState()
            squircle.addClip()

            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            squircle.fill()

            embossedSocketImage.draw(
                in: rect,
                from: .zero,
                operation: .sourceOver,
                fraction: 0.42
            )

            // Recessed inner shadow rim
            let innerShadowPath = NSBezierPath(rect: rect.insetBy(dx: -16, dy: -16))
            innerShadowPath.append(squircle)
            innerShadowPath.windingRule = .evenOdd

            let innerShadow = NSShadow()
            innerShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            innerShadow.shadowOffset = NSSize(width: 0, height: -2.5)
            innerShadow.shadowBlurRadius = 8
            innerShadow.set()
            NSColor.black.setFill()
            innerShadowPath.fill()
            NSGraphicsContext.restoreGraphicsState()

            NSColor.black.withAlphaComponent(0.10).setStroke()
            squircle.lineWidth = 1
            squircle.stroke()
        } else {
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor(srgbRed: 14/255, green: 30/255, blue: 48/255, alpha: isHovered ? 0.24 : 0.16)
            shadow.shadowOffset = NSSize(width: 0, height: isHovered ? -5 : -4)
            shadow.shadowBlurRadius = isHovered ? 13 : 10
            shadow.set()

            let drawRect = isHovered ? rect.insetBy(dx: -0.8, dy: -0.8) : rect
            liveIconImage.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocalPoint = convert(event.locationInWindow, from: nil)
        mouseDownEvent = event
        activeSession = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !activeSession,
              let startPoint = mouseDownLocalPoint,
              let startEvent = mouseDownEvent
        else { return }

        let currentPoint = convert(event.locationInWindow, from: nil)
        guard hypot(currentPoint.x - startPoint.x, currentPoint.y - startPoint.y) >= 3.5 else {
            return
        }

        activeSession = true
        mouseDownLocalPoint = nil
        mouseDownEvent = nil

        let bundleURL = Bundle.main.bundleURL as NSURL
        let draggingItem = NSDraggingItem(pasteboardWriter: bundleURL)
        let previewImage = Self.makeDragPreviewImage(from: liveIconImage)
        draggingItem.setDraggingFrame(bounds, contents: previewImage)

        let session = beginDraggingSession(with: [draggingItem], event: startEvent, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
    }

    override func mouseUp(with event: NSEvent) {
        if !activeSession, mouseDownLocalPoint != nil {
            onClick?()
        }
        mouseDownLocalPoint = nil
        mouseDownEvent = nil
    }

    // MARK: NSDraggingSource

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        [.copy, .link, .generic]
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool {
        true
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        isLifted = true
        onDragWillBegin?(screenPoint)
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        onDragMoved?(screenPoint)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        activeSession = false
        isLifted = false
        onDragEnded?(screenPoint, operation)
    }

    // MARK: Icon Rendering Helpers

    private static func makeRenderedAppIcon(size: NSSize) -> NSImage {
        let source = NSApp.applicationIconImage ?? NSImage(size: size)
        let rendered = NSImage(size: size)
        rendered.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let rect = NSRect(origin: .zero, size: size)
        NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).addClip()
        source.draw(
            in: rect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        rendered.unlockFocus()
        return rendered
    }

    private static func makeEmbossedGrayscaleIcon(from icon: NSImage) -> NSImage {
        guard let tiff = icon.tiffRepresentation,
              let ciInput = CIImage(data: tiff),
              let filter = CIFilter(name: "CIColorControls")
        else {
            return icon
        }
        filter.setValue(ciInput, forKey: kCIInputImageKey)
        filter.setValue(0.0, forKey: kCIInputSaturationKey)
        filter.setValue(0.35, forKey: kCIInputContrastKey)
        filter.setValue(0.02, forKey: kCIInputBrightnessKey)

        guard let output = filter.outputImage else { return icon }
        let rep = NSCIImageRep(ciImage: output)
        let result = NSImage(size: icon.size)
        result.addRepresentation(rep)
        return result
    }

    private static func makeDragPreviewImage(from icon: NSImage) -> NSImage {
        let size = NSSize(width: 80, height: 80)
        let image = NSImage(size: size)
        image.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let rect = NSRect(origin: .zero, size: size)
        let path = NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18)
        path.addClip()
        icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.90)
        image.unlockFocus()
        return image
    }
}

// MARK: - Cross-Window Gloved-Hand Bezier Ghost Overlay Window

@MainActor
private final class GhostDragOverlayWindow: NSWindow {
    private static let cycleDuration: CFTimeInterval = 3.20
    private static let maxCyclesPerRun: Double = 2.0
    private static let fadeInDuration: CFTimeInterval = 0.16
    private static let flightEndTime: CFTimeInterval = 1.92
    private static let fadeOutEndTime: CFTimeInterval = 2.28
    private static let arcLiftHeight: CGFloat = 44.0

    var onAutoCompleted: (() -> Void)?

    private let canvasView = GhostDragCanvasView(frame: .zero)
    private var timer: Timer?
    private var animationStartTime: CFTimeInterval = 0
    private var endpointsProvider: (() -> (start: NSPoint, end: NSPoint, screenFrame: NSRect)?)?
    private var shouldContinueCheck: (() -> Bool)?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        let initialFrame = (NSScreen.main ?? NSScreen.screens.first)?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        canvasView.frame = NSRect(origin: .zero, size: initialFrame.size)
        canvasView.autoresizingMask = [.width, .height]
        contentView = canvasView
    }

    func startIfNeeded(
        endpointsProvider: @escaping () -> (start: NSPoint, end: NSPoint, screenFrame: NSRect)?,
        shouldContinue: @escaping () -> Bool
    ) {
        self.endpointsProvider = endpointsProvider
        self.shouldContinueCheck = shouldContinue

        guard timer == nil else { return }
        guard let initial = endpointsProvider() else {
            stop()
            return
        }

        if frame != initial.screenFrame {
            setFrame(initial.screenFrame, display: false)
        }
        orderFrontRegardless()
        animationStartTime = CACurrentMediaTime()

        let tickTimer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepAnimation()
            }
        }
        tickTimer.tolerance = 0.003
        RunLoop.main.add(tickTimer, forMode: .common)
        timer = tickTimer
        stepAnimation()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        canvasView.clear()
        orderOut(nil)
    }

    private func stepAnimation() {
        guard shouldContinueCheck?() == true,
              let endpoints = endpointsProvider?()
        else {
            stop()
            return
        }

        if frame != endpoints.screenFrame {
            setFrame(endpoints.screenFrame, display: false)
        }

        let start = NSPoint(
            x: endpoints.start.x - frame.origin.x,
            y: endpoints.start.y - frame.origin.y
        )
        let end = NSPoint(
            x: endpoints.end.x - frame.origin.x,
            y: endpoints.end.y - frame.origin.y
        )

        // Control point arches +44pt UPWARD in Cocoa coordinates (+Y is up) across the 16pt gap
        let ctrl = NSPoint(
            x: (start.x + end.x) * 0.5,
            y: max(start.y, end.y) + Self.arcLiftHeight
        )

        let rawElapsed = CACurrentMediaTime() - animationStartTime
        if rawElapsed >= Self.cycleDuration * Self.maxCyclesPerRun {
            stop()
            onAutoCompleted?()
            return
        }
        let elapsed = rawElapsed.truncatingRemainder(dividingBy: Self.cycleDuration)

        let position: NSPoint
        let alpha: CGFloat
        let scale: CGFloat

        if elapsed < Self.fadeInDuration {
            // 0.00s ..< 0.16s: smooth fade-in at live socket center
            let t = CGFloat(elapsed / Self.fadeInDuration)
            let smooth = t * t * (3.0 - 2.0 * t)
            position = start
            alpha = 0.70 * smooth
            scale = 0.93 + 0.07 * smooth
        } else if elapsed < Self.flightEndTime {
            // 0.16s ..< 2.00s (1.84s): quadratic Bezier flight with heavy ease-out
            let u = (elapsed - Self.fadeInDuration) / (Self.flightEndTime - Self.fadeInDuration)
            let eased = CGFloat(1.0 - pow(1.0 - u, 3.4))
            let inv = 1.0 - eased
            let x = inv * inv * start.x + 2.0 * inv * eased * ctrl.x + eased * eased * end.x
            let y = inv * inv * start.y + 2.0 * inv * eased * ctrl.y + eased * eased * end.y
            position = NSPoint(x: x, y: y)
            alpha = 0.70
            scale = 1.0 + 0.035 * sin(eased * .pi)
        } else if elapsed < Self.fadeOutEndTime {
            // 2.00s ..< 2.36s (0.36s): hold at target list center and fade out
            let t = CGFloat((elapsed - Self.flightEndTime) / (Self.fadeOutEndTime - Self.flightEndTime))
            let smooth = t * t * (3.0 - 2.0 * t)
            position = end
            alpha = 0.70 * (1.0 - smooth)
            scale = 1.0 - 0.04 * smooth
        } else {
            // 2.36s ..< 3.50s (1.14s): calm pause before next cycle
            position = end
            alpha = 0.0
            scale = 0.96
        }

        canvasView.update(center: position, alpha: alpha, scale: scale)
    }
}

@MainActor
private final class GhostDragCanvasView: NSView {
    private var actorCenter: NSPoint = .zero
    private var actorAlpha: CGFloat = 0
    private var actorScale: CGFloat = 1

    private lazy var iconImage: NSImage = {
        let size = NSSize(width: 80, height: 80)
        let source = NSApp.applicationIconImage ?? NSImage(size: size)
        let img = NSImage(size: size)
        img.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let rect = NSRect(origin: .zero, size: size)
        NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).addClip()
        source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
        img.unlockFocus()
        return img
    }()

    private lazy var glovedHandImage: NSImage = NSCursor.closedHand.image

    override var isOpaque: Bool { false }

    func update(center: NSPoint, alpha: CGFloat, scale: CGFloat) {
        actorCenter = center
        actorAlpha = alpha
        actorScale = scale
        needsDisplay = true
    }

    func clear() {
        actorAlpha = 0
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard actorAlpha > 0.005 else { return }

        let iconSide: CGFloat = 80 * actorScale
        let iconRect = NSRect(
            x: actorCenter.x - iconSide * 0.5,
            y: actorCenter.y - iconSide * 0.5,
            width: iconSide,
            height: iconSide
        )

        // 70%-opacity 80x80 Jing AppIcon with soft elevated drop shadow
        NSGraphicsContext.saveGraphicsState()
        let iconShadow = NSShadow()
        iconShadow.shadowColor = NSColor.black.withAlphaComponent(0.32 * (actorAlpha / 0.70))
        iconShadow.shadowOffset = NSSize(width: 0, height: -10)
        iconShadow.shadowBlurRadius = 18
        iconShadow.set()

        iconImage.draw(
            in: iconRect,
            from: .zero,
            operation: .sourceOver,
            fraction: actorAlpha
        )
        NSGraphicsContext.restoreGraphicsState()

        // Crisp white macOS gloved closedHand cursor grasping the icon
        let baseHandSize = max(28.0, glovedHandImage.size.width * 1.65)
        let handSide = baseHandSize * actorScale
        let handRect = NSRect(
            x: actorCenter.x - handSide * 0.48,
            y: actorCenter.y - handSide * 0.54,
            width: handSide,
            height: handSide
        )

        NSGraphicsContext.saveGraphicsState()
        let handShadow = NSShadow()
        handShadow.shadowColor = NSColor.black.withAlphaComponent(0.38 * (actorAlpha / 0.70))
        handShadow.shadowOffset = NSSize(width: 0, height: -2)
        handShadow.shadowBlurRadius = 5
        handShadow.set()

        NSGraphicsContext.current?.imageInterpolation = .high
        glovedHandImage.draw(
            in: handRect,
            from: .zero,
            operation: .sourceOver,
            fraction: min(1.0, actorAlpha / 0.70)
        )
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Full-Screen Drag Spotlight Scrim Window

@MainActor
private final class SpotlightScrimWindow: NSWindow {
    private let scrimView = SpotlightScrimView(frame: .zero)

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        let initialFrame = (NSScreen.main ?? NSScreen.screens.first)?.frame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        // Above System Settings (.normal) and below floating CompanionPanel (.floating)
        level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none

        scrimView.frame = NSRect(origin: .zero, size: initialFrame.size)
        scrimView.autoresizingMask = [.width, .height]
        contentView = scrimView
    }

    func present(on screenFrame: NSRect, cutoutScreenRect: NSRect, hoveringTarget: Bool) {
        if frame != screenFrame {
            setFrame(screenFrame, display: false)
        }
        let localCutout = NSRect(
            x: cutoutScreenRect.origin.x - screenFrame.origin.x,
            y: cutoutScreenRect.origin.y - screenFrame.origin.y,
            width: cutoutScreenRect.size.width,
            height: cutoutScreenRect.size.height
        )
        scrimView.update(cutoutRect: localCutout, hoveringTarget: hoveringTarget)

        if !isVisible {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                alphaValue = 1
                orderFrontRegardless()
            } else {
                alphaValue = 0
                orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.animator().alphaValue = 1
                }
            }
        }
    }

    func dismiss() {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        animator().alphaValue = 0
        NSAnimationContext.endGrouping()
        alphaValue = 0
        orderOut(nil)
    }
}

@MainActor
private final class SpotlightScrimView: NSView {
    private var cutoutRect: NSRect = .zero
    private var hoveringTarget: Bool = false

    override var isOpaque: Bool { false }

    func update(cutoutRect: NSRect, hoveringTarget: Bool) {
        self.cutoutRect = cutoutRect
        self.hoveringTarget = hoveringTarget
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard cutoutRect.width > 1, cutoutRect.height > 1 else { return }

        let cornerRadius: CGFloat = 11
        let fullPath = NSBezierPath(rect: bounds)
        let holePath = NSBezierPath(
            roundedRect: cutoutRect,
            xRadius: cornerRadius,
            yRadius: cornerRadius
        )
        fullPath.append(holePath)
        fullPath.windingRule = .evenOdd

        // 42% black screen dim outside the crisp rounded-rect privacy table spotlight
        NSColor.black.withAlphaComponent(0.42).setFill()
        fullPath.fill()

        // Subtle highlight wash inside spotlight when dragged icon hovers over target
        if hoveringTarget {
            NSColor(srgbRed: 0.24, green: 0.50, blue: 0.78, alpha: 0.08).setFill()
            holePath.fill()
        }

        // Crisp 2pt porcelain-slate focus border around System Settings' privacy table cutout
        let borderRect = cutoutRect.insetBy(dx: 1, dy: 1)
        let borderPath = NSBezierPath(
            roundedRect: borderRect,
            xRadius: max(1, cornerRadius - 1),
            yRadius: max(1, cornerRadius - 1)
        )
        borderPath.lineWidth = 2.0
        NSColor(
            srgbRed: 0.24,
            green: 0.50,
            blue: 0.78,
            alpha: 0.82
        ).setStroke()
        borderPath.stroke()
    }
}
