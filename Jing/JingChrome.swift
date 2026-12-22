import AppKit
import Observation
import SwiftUI

// MARK: - Notifications & Preferences

extension Notification.Name {
    static let jingOpenSettings = Notification.Name("com.elijah7x.Jing.openSettings")
    static let jingSwitchToClean = Notification.Name("com.elijah7x.Jing.switchToClean")
    static let jingSwitchToUninstall = Notification.Name("com.elijah7x.Jing.switchToUninstall")
    static let jingTriggerRescan = Notification.Name("com.elijah7x.Jing.triggerRescan")
    static let jingTriggerSearch = Notification.Name("com.elijah7x.Jing.triggerSearch")
}

@MainActor
@Observable
final class JingCommandState {
    static let shared = JingCommandState()
    var canSwitchPages: Bool = true
    var canRescan: Bool = false
    var canSearch: Bool = false
    var activePage: JingPage = .clean
}

enum JingType {
    static let display: Font = .system(size: 24, weight: .semibold)
    static let sheetTitle: Font = .system(size: 18, weight: .semibold)
    static let groupTitle: Font = .system(size: 14.5, weight: .medium)
    static let sectionTitle: Font = .system(size: 13.5, weight: .semibold)
    static let settingTitle: Font = .system(size: 13.5, weight: .medium)
    static let body: Font = .system(size: 13, weight: .regular)
    static let rowTitle: Font = .system(size: 12.5, weight: .regular)
    static let secondary: Font = .system(size: 12, weight: .regular)
    static let caption: Font = .system(size: 11.5, weight: .regular)
    static let micro: Font = .system(size: 11, weight: .regular)
    static let monoPath: Font = .system(size: 11, design: .monospaced)
}

@MainActor
@Observable
final class JingPreferences {
    static let shared = JingPreferences()
    nonisolated static let defaultBackdropOpacity: Double = 0.75
    private static let backdropOpacityKey = "windowBackdropOpacity"
    private static let autoUpdateKey = "autoUpdateEnabled"

    /// Check for updates, download them in the background, and install them while Jing is idle or quits.
    var autoUpdateEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoUpdateEnabled, forKey: Self.autoUpdateKey)
        }
    }

    var backdropOpacity: Double {
        didSet {
            let clamped = Self.clampOpacity(backdropOpacity)
            if backdropOpacity != clamped {
                backdropOpacity = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.backdropOpacityKey)
        }
    }

    private init() {
        let initial: Double
        if let saved = UserDefaults.standard.object(forKey: Self.backdropOpacityKey) as? Double {
            initial = Self.clampOpacity(saved)
        } else {
            initial = Self.defaultBackdropOpacity
        }
        backdropOpacity = initial
        autoUpdateEnabled = UserDefaults.standard.object(forKey: Self.autoUpdateKey) as? Bool ?? true
    }

    var isDefaultBackdropOpacity: Bool {
        abs(backdropOpacity - Self.defaultBackdropOpacity) < 0.005
    }

    func resetBackdropOpacity() {
        backdropOpacity = Self.defaultBackdropOpacity
    }

    private static func clampOpacity(_ value: Double) -> Double {
        guard value.isFinite else { return defaultBackdropOpacity }
        return min(max(value, 0.0), 1.0)
    }
}

// MARK: - Relaunch Continuity

struct JingRelaunchSnapshot: Sendable {
    let showingSettings: Bool
    let pageRaw: String
    let companionPresented: Bool
    let companionModeRaw: String
    let companionKindRaw: String
    let manualOverrideX: Double?
    let manualOverrideY: Double?
}

@MainActor
enum JingRelaunchState {
    private static let terminatedAtKey = "Jing.Relaunch.terminatedAt"
    private static let showingSettingsKey = "Jing.Relaunch.showingSettings"
    private static let pageRawKey = "Jing.Relaunch.pageRaw"
    private static let companionPresentedKey = "Jing.Relaunch.companionPresented"
    private static let companionModeRawKey = "Jing.Relaunch.companionModeRaw"
    private static let companionKindRawKey = "Jing.Relaunch.companionKindRaw"
    private static let manualOverrideXKey = "Jing.Relaunch.manualOverrideX"
    private static let manualOverrideYKey = "Jing.Relaunch.manualOverrideY"

    private static var resolvedLaunchSnapshot = false
    private static var cachedLaunchSnapshot: JingRelaunchSnapshot?

    static var launchSnapshot: JingRelaunchSnapshot? {
        if !resolvedLaunchSnapshot {
            resolvedLaunchSnapshot = true
            let defaults = UserDefaults.standard
            let terminatedAt = defaults.double(forKey: terminatedAtKey)
            defaults.removeObject(forKey: terminatedAtKey)

            if terminatedAt > 0 && Date().timeIntervalSince1970 - terminatedAt <= 15.0 {
                cachedLaunchSnapshot = JingRelaunchSnapshot(
                    showingSettings: defaults.bool(forKey: showingSettingsKey),
                    pageRaw: defaults.string(forKey: pageRawKey) ?? "clean",
                    companionPresented: defaults.bool(forKey: companionPresentedKey),
                    companionModeRaw: defaults.string(forKey: companionModeRawKey) ?? "",
                    companionKindRaw: defaults.string(forKey: companionKindRawKey) ?? "",
                    manualOverrideX: defaults.object(forKey: manualOverrideXKey) as? Double,
                    manualOverrideY: defaults.object(forKey: manualOverrideYKey) as? Double
                )
            }
        }
        return cachedLaunchSnapshot
    }

    static func recordWorkspace(showingSettings: Bool, page: JingPage) {
        let defaults = UserDefaults.standard
        defaults.set(showingSettings, forKey: showingSettingsKey)
        defaults.set(page == .uninstall ? "uninstall" : "clean", forKey: pageRawKey)
    }

    static func recordCompanion(
        isPresented: Bool,
        modeRaw: String,
        activeKindRaw: String,
        manualOffset: CGPoint?
    ) {
        let defaults = UserDefaults.standard
        defaults.set(isPresented, forKey: companionPresentedKey)
        defaults.set(modeRaw, forKey: companionModeRawKey)
        defaults.set(activeKindRaw, forKey: companionKindRawKey)
        if let manualOffset, manualOffset.x.isFinite, manualOffset.y.isFinite {
            defaults.set(Double(manualOffset.x), forKey: manualOverrideXKey)
            defaults.set(Double(manualOffset.y), forKey: manualOverrideYKey)
        } else {
            defaults.removeObject(forKey: manualOverrideXKey)
            defaults.removeObject(forKey: manualOverrideYKey)
        }
    }

    static func markTerminating() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: terminatedAtKey)
    }
}

// MARK: - Window Chrome & Translucency Primitives

@MainActor
struct JingWindowConfigurator: NSViewRepresentable {
    init() {}

    func makeNSView(context: Context) -> ConfiguratorView {
        ConfiguratorView()
    }

    func updateNSView(_ nsView: ConfiguratorView, context: Context) {
        nsView.scheduleConfiguration()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: ConfiguratorView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    @MainActor
    final class ConfiguratorView: NSView {
        private var configuredWindowID: ObjectIdentifier?
        private var configurationScheduled = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleConfiguration()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        func scheduleConfiguration() {
            guard !configurationScheduled else { return }
            configurationScheduled = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.configurationScheduled = false
                self.applyWindowConfiguration()
            }
        }

        private func applyWindowConfiguration() {
            guard let window else {
                configuredWindowID = nil
                return
            }

            let windowID = ObjectIdentifier(window)
            let desiredBackground = NSColor.white.withAlphaComponent(0.000001)
            let needsUpdate = configuredWindowID != windowID
                || !window.styleMask.contains(.fullSizeContentView)
                || window.isOpaque
                || !window.titlebarAppearsTransparent
                || window.titleVisibility != .hidden
                || window.titlebarSeparatorStyle != .none
                || !window.hasShadow
                || window.isMovableByWindowBackground
                || window.frameAutosaveName != "JingMainWindow"

            guard needsUpdate else { return }
            configuredWindowID = windowID

            if window.frameAutosaveName != "JingMainWindow" {
                _ = window.setFrameAutosaveName("JingMainWindow")
            }
            window.styleMask.insert(.fullSizeContentView)
            window.isOpaque = false
            window.backgroundColor = desiredBackground
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.hasShadow = true
            window.isMovableByWindowBackground = false
            window.autorecalculatesKeyViewLoop = true
            window.invalidateShadow()
        }
    }
}

/// Authentic Tivano clearer-glass backdrop: uses SwiftUI Liquid Glass (`glassEffect`) on macOS 26+
/// (avoiding `.underWindowBackground`'s ~88% opaque white sheet) and `.hudWindow` on macOS 14/15.
@MainActor
struct JingWindowBackdropView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var opacity: Double = JingPreferences.defaultBackdropOpacity

    init(opacity: Double = JingPreferences.defaultBackdropOpacity) {
        self.opacity = opacity
    }

    var body: some View {
        let shape = ContainerRelativeShape()
        let t = opacity.isFinite ? min(max(opacity, 0), 1) : JingPreferences.defaultBackdropOpacity
        if reduceTransparency || t >= 0.98 {
            shape.fill(JingTheme.solidCanvasFallback(scheme))
        } else if #available(macOS 26.0, *) {
            shape
                .fill(.clear)
                .glassEffect(in: shape)
                .materialActiveAppearance(.matchWindow)
                .overlay {
                    shape.fill(JingTheme.backdropVeil(scheme, opacity: t))
                }
        } else {
            BehindWindowBlurView(
                material: .hudWindow,
                blendingMode: .behindWindow,
                state: .followsWindowActiveState
            )
                .overlay {
                    JingTheme.backdropVeil(scheme, opacity: t)
                }
        }
    }
}

@MainActor
struct BehindWindowBlurView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode
    /// Floating panels stay `.active`; the main window follows its own active state.
    let state: NSVisualEffectView.State

    init(
        material: NSVisualEffectView.Material = .underWindowBackground,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow,
        state: NSVisualEffectView.State = .active
    ) {
        self.material = material
        self.blendingMode = blendingMode
        self.state = state
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        if nsView.state != state {
            nsView.state = state
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSVisualEffectView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

@MainActor
struct WindowDragHandleView: NSViewRepresentable {
    init() {}

    func makeNSView(context: Context) -> DragHandleNSView {
        DragHandleNSView()
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {}

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: DragHandleNSView,
        context: Context
    ) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }

    @MainActor
    final class DragHandleNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { false }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func mouseDown(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

// MARK: - Visibility-Aware Animation Timeline

/// Drives decorative motion at no more than 60 frames per second, and stops completely while the
/// window is minimized or fully covered, or the app is hidden.
@MainActor
struct JingAnimationTimeline<Content: View>: View {
    private let content: (Date) -> Content
    @State private var windowVisible = true

    init(@ViewBuilder content: @escaping (Date) -> Content) {
        self.content = content
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !windowVisible)) { timeline in
            content(timeline.date)
        }
        .background(JingWindowVisibilityProbe { windowVisible = $0 })
    }
}

@MainActor
private struct JingWindowVisibilityProbe: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onChange = onChange
    }

    @MainActor
    final class ProbeView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private var lastReported = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(visibilityChanged),
                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
            center.addObserver(self, selector: #selector(visibilityChanged),
                               name: NSApplication.didHideNotification, object: nil)
            center.addObserver(self, selector: #selector(visibilityChanged),
                               name: NSApplication.didUnhideNotification, object: nil)
            visibilityChanged()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @objc private func visibilityChanged() {
            guard let window else { return }
            let visible = window.occlusionState.contains(.visible) && !NSApp.isHidden
            guard visible != lastReported else { return }
            lastReported = visible
            // Deferred: this can fire while SwiftUI is still updating the view tree.
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onChange?(self.lastReported)
            }
        }
    }
}

// MARK: - Tivano Clear-Glass Theme Tokens

enum JingTheme {
    private static func srgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1.0) -> Color {
        Color(.sRGB, red: r / 255.0, green: g / 255.0, blue: b / 255.0, opacity: a)
    }

    static func inkPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(236, 241, 247, 0.95) : srgb(38, 48, 60, 0.94)
    }

    static func inkSecondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(194, 205, 218, 0.90) : srgb(60, 74, 90, 0.92)
    }

    /// Quietest text tone. Keeps at least 4.5:1 on trays, hovered rows and selected rows; never dim it further.
    static func inkTertiary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(168, 181, 196, 0.86) : srgb(80, 93, 109, 0.93)
    }

    static func inkControlFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(234, 240, 248, 0.90) : srgb(34, 42, 54, 0.90)
    }

    static func inkControlForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(20, 26, 34, 0.96) : srgb(248, 250, 253, 0.98)
    }

    static func inkFocusBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.28) : srgb(34, 44, 58, 0.28)
    }

    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(108, 178, 248) : srgb(59, 132, 224)
    }

    static func accentStrong(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(196, 226, 255) : srgb(40, 102, 184)
    }

    static func accentSoft(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(108, 178, 248, 0.14) : srgb(68, 142, 228, 0.10)
    }

    static func accentBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(108, 178, 248, 0.26) : srgb(68, 142, 228, 0.24)
    }

    static func jadeBg(_ scheme: ColorScheme) -> Color {
        settingsIconTileFill(scheme)
    }

    static func jadeBorder(_ scheme: ColorScheme) -> Color {
        settingsHairline(scheme)
    }

    static func jadeText(_ scheme: ColorScheme) -> Color {
        inkSecondary(scheme)
    }

    static func amberBg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(235, 168, 72, 0.13) : srgb(208, 144, 52, 0.09)
    }

    static func amberBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(235, 168, 72, 0.26) : srgb(208, 144, 52, 0.22)
    }

    static func amberText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(240, 194, 122, 0.92) : srgb(126, 78, 14, 0.96)
    }

    static func statusSuccess(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(92, 206, 138) : srgb(42, 158, 92)
    }

    static func overlay(_ scheme: ColorScheme, _ alpha: Double) -> Color {
        scheme == .dark ? Color.white.opacity(alpha) : srgb(24, 34, 48, alpha)
    }

    static func sidebarFill(_ scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [srgb(24, 30, 38, 0.68), srgb(18, 23, 30, 0.64)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [srgb(242, 247, 252, 0.66), srgb(232, 240, 248, 0.62)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func solidCanvasFallback(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(24, 29, 36) : srgb(245, 248, 252)
    }

    static func canvasFill(_ scheme: ColorScheme) -> LinearGradient {
        let start = UnitPoint(x: 0.29, y: 0.0)
        let end = UnitPoint(x: 0.71, y: 1.0)
        if scheme == .dark {
            return LinearGradient(
                colors: [srgb(18, 23, 30, 0.17), srgb(13, 17, 23, 0.14)],
                startPoint: start,
                endPoint: end
            )
        }
        return LinearGradient(
            colors: [srgb(248, 251, 255, 0.11), srgb(235, 243, 252, 0.08)],
            startPoint: start,
            endPoint: end
        )
    }

    static func backdropVeil(_ scheme: ColorScheme, opacity: Double) -> LinearGradient {
        let t = opacity.isFinite ? min(max(opacity, 0), 1) : JingPreferences.defaultBackdropOpacity
        let start = UnitPoint(x: 0.29, y: 0.0)
        let end = UnitPoint(x: 0.71, y: 1.0)

        let stockTop: Double
        let stockBottom: Double
        if scheme == .dark {
            stockTop = 0.26
            stockBottom = 0.22
        } else {
            stockTop = 0.18
            stockBottom = 0.14
        }

        let top: Double
        let bottom: Double
        if t <= 0.5 {
            let u = t / 0.5
            top = stockTop * u
            bottom = stockBottom * u
        } else {
            let u = (t - 0.5) / 0.5
            top = stockTop + (1.0 - stockTop) * u
            bottom = stockBottom + (1.0 - stockBottom) * u
        }

        if scheme == .dark {
            return LinearGradient(
                colors: [srgb(24, 29, 36, top), srgb(18, 23, 30, bottom)],
                startPoint: start,
                endPoint: end
            )
        }
        return LinearGradient(
            colors: [srgb(246, 249, 253, top), srgb(240, 245, 251, bottom)],
            startPoint: start,
            endPoint: end
        )
    }

    static func companionFill(_ scheme: ColorScheme) -> LinearGradient {
        let start = UnitPoint(x: 0.33, y: 0.0)
        let end = UnitPoint(x: 0.67, y: 1.0)
        if scheme == .dark {
            return LinearGradient(
                colors: [srgb(30, 36, 44, 0.66), srgb(22, 27, 34, 0.60)],
                startPoint: start,
                endPoint: end
            )
        }
        return LinearGradient(
            colors: [srgb(250, 252, 255, 0.62), srgb(240, 246, 252, 0.56)],
            startPoint: start,
            endPoint: end
        )
    }

    static func dockFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.075) : Color.white.opacity(0.46)
    }

    static func dockRim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.13) : Color.white.opacity(0.68)
    }

    static func trayFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.035) : Color.white.opacity(0.26)
    }

    static func trayBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.055) : Color.white.opacity(0.48)
    }

    static func settingsTrayFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.048) : srgb(24, 34, 48, 0.042)
    }

    static func settingsHairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.065) : srgb(24, 34, 48, 0.065)
    }

    static func settingsIconTileFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.060) : srgb(24, 34, 48, 0.045)
    }

    static func rowHover(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.045) : srgb(36, 54, 74, 0.038)
    }

    static func rowSelected(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : srgb(30, 40, 54, 0.085)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : srgb(36, 54, 74, 0.06)
    }

    static func windowRim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.56)
    }

    static func modalScrim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(12, 16, 22, 0.44) : srgb(242, 246, 251, 0.54)
    }

    static func modalCardTint(_ scheme: ColorScheme) -> LinearGradient {
        if scheme == .dark {
            return LinearGradient(
                colors: [srgb(32, 39, 48, 0.72), srgb(24, 29, 36, 0.66)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        return LinearGradient(
            colors: [srgb(252, 254, 255, 0.78), srgb(245, 249, 253, 0.72)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    static func modalCardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.14) : srgb(24, 34, 48, 0.09)
    }

    // Control surface tokens
    static func pillFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : srgb(36, 54, 74, 0.045)
    }

    static func pillHoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.105) : srgb(36, 54, 74, 0.085)
    }

    static func pillBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.075) : srgb(36, 54, 74, 0.065)
    }

    fileprivate static func prominentFill(_ scheme: ColorScheme, hovered: Bool) -> Color {
        if scheme == .dark {
            return srgb(232, 238, 246, hovered ? 0.95 : 0.88)
        }
        return srgb(32, 42, 54, hovered ? 0.94 : 0.86)
    }

    fileprivate static func prominentForeground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(20, 26, 34, 0.96) : srgb(248, 250, 253, 0.96)
    }

    fileprivate static func prominentBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.14)
    }

    fileprivate static func prominentShadow(_ scheme: ColorScheme, hovered: Bool) -> Color {
        if scheme == .dark {
            return Color.black.opacity(hovered ? 0.22 : 0.14)
        }
        return Color.black.opacity(hovered ? 0.14 : 0.08)
    }

    fileprivate static func capsuleDefaultFill(_ scheme: ColorScheme, hovered: Bool) -> Color {
        if scheme == .dark {
            return Color.white.opacity(hovered ? 0.12 : 0.072)
        }
        return srgb(24, 34, 48, hovered ? 0.11 : 0.062)
    }

    fileprivate static func capsuleDefaultBorder(_ scheme: ColorScheme, hovered: Bool) -> Color {
        if scheme == .dark {
            return Color.white.opacity(hovered ? 0.12 : 0.08)
        }
        return srgb(24, 34, 48, hovered ? 0.095 : 0.055)
    }

    fileprivate static func dangerHoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(235, 88, 88, 0.18) : srgb(198, 62, 62, 0.12)
    }

    fileprivate static func dangerHoverBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(235, 88, 88, 0.38) : srgb(198, 62, 62, 0.30)
    }

    fileprivate static func dangerHoverText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(255, 160, 160, 0.92) : srgb(176, 46, 46, 0.90)
    }

    /// Opaque so white text keeps at least 4.5:1 whatever lies behind the button.
    fileprivate static func dangerSolidFill(_ scheme: ColorScheme, hovered: Bool) -> Color {
        if scheme == .dark {
            return hovered ? srgb(180, 50, 50) : srgb(196, 62, 62)
        }
        return hovered ? srgb(160, 42, 42) : srgb(178, 52, 52)
    }

    fileprivate static let dangerSolidText: Color = .white

    fileprivate static func segTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.055) : srgb(36, 54, 74, 0.045)
    }

    fileprivate static func segActive(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.80)
    }

    fileprivate static func segActiveRim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : srgb(36, 54, 74, 0.055)
    }
}

// MARK: - Flat Shadowless Zen Tray

@MainActor
struct ZenTray<Content: View>: View {
    @Environment(\.colorScheme) private var scheme

    private let padding: CGFloat
    private let cornerRadius: CGFloat
    private let content: Content

    init(
        padding: CGFloat = 0,
        cornerRadius: CGFloat = 16,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .padding(padding)
            // Unified with the settings tray: borderless, shadowless, faint ink-gray wash.
            .background(shape.fill(JingTheme.settingsTrayFill(scheme)))
            .clipShape(shape)
    }
}

// MARK: - Hushwood Flat Shadowless Settings Tray

@MainActor
struct JingFlatSettingsTray<Content: View>: View {
    @Environment(\.colorScheme) private var scheme

    private let padding: CGFloat
    private let cornerRadius: CGFloat
    private let content: Content

    init(
        padding: CGFloat = 0,
        cornerRadius: CGFloat = 16,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .padding(padding)
            .background(shape.fill(JingTheme.settingsTrayFill(scheme)))
            .clipShape(shape)
    }
}

// MARK: - Button Scale & Press Style

enum JingButtonScale: Equatable, Hashable, Sendable {
    case small
    case regular
    case large

    var height: CGFloat {
        switch self {
        case .small: 24
        case .regular: 28
        case .large: 32
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .small: 10
        case .regular: 13
        case .large: 18
        }
    }

    var fontSize: CGFloat {
        switch self {
        case .small: 11.5
        case .regular: 12.5
        case .large: 13
        }
    }

    var iconSize: CGFloat {
        switch self {
        case .small: 10.5
        case .regular: 11.5
        case .large: 12
        }
    }

    var contentSpacing: CGFloat {
        switch self {
        case .small: 4
        case .regular, .large: 6
        }
    }
}

private struct JingPressScaleButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: - Jing Capsule Button

@MainActor
struct JingCapsuleButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hovered = false

    private let title: String
    private let systemImage: String?
    private let scale: JingButtonScale
    private let prominent: Bool
    private let isProtected: Bool
    private let disabled: Bool
    private let action: () -> Void

    init(
        _ title: String,
        systemImage: String? = nil,
        scale: JingButtonScale = .regular,
        prominent: Bool = false,
        isProtected: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.scale = scale
        self.prominent = prominent
        self.isProtected = isProtected
        self.disabled = disabled
        self.action = action
    }

    private var activeHover: Bool {
        hovered && !disabled
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: scale.contentSpacing) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: scale.iconSize, weight: prominent ? .medium : .regular))
                }
                Text(title)
                    .font(.system(size: scale.fontSize, weight: prominent ? .medium : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, scale.horizontalPadding)
            .frame(height: scale.height)
            .background {
                let borderLineWidth: CGFloat = prominent ? 0.5 : (isProtected ? 0.75 : 0.5)
                if prominent {
                    backgroundFill
                        .overlay(
                            Capsule()
                                .strokeBorder(borderColor, lineWidth: borderLineWidth)
                        )
                        .shadow(
                            color: JingTheme.prominentShadow(scheme, hovered: activeHover),
                            radius: 6,
                            x: 0,
                            y: 2
                        )
                } else {
                    backgroundFill
                        .overlay(
                            Capsule()
                                .strokeBorder(borderColor, lineWidth: borderLineWidth)
                        )
                }
            }
            .offset(y: activeHover && !reduceMotion ? -0.5 : 0)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1.0)
        .onHover { isInside in
            hovered = isInside
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: activeHover)
    }

    private var foregroundColor: Color {
        if prominent {
            return JingTheme.prominentForeground(scheme)
        }
        if isProtected {
            return JingTheme.inkSecondary(scheme)
        }
        return JingTheme.inkPrimary(scheme)
    }

    @ViewBuilder
    private var backgroundFill: some View {
        if prominent {
            Capsule()
                .fill(JingTheme.prominentFill(scheme, hovered: activeHover))
        } else if isProtected {
            Capsule()
                .fill(activeHover ? JingTheme.rowSelected(scheme) : JingTheme.settingsIconTileFill(scheme))
        } else {
            Capsule()
                .fill(JingTheme.capsuleDefaultFill(scheme, hovered: activeHover))
        }
    }

    private var borderColor: Color {
        if prominent {
            return JingTheme.prominentBorder(scheme)
        }
        if isProtected {
            return JingTheme.settingsHairline(scheme)
        }
        return JingTheme.capsuleDefaultBorder(scheme, hovered: activeHover)
    }
}

// MARK: - Destructive Hover-Only Capsule Button

@MainActor
struct JingDestructiveHoverButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var hovered = false

    private let title: String
    private let systemImage: String?
    private let scale: JingButtonScale
    private let prominent: Bool
    private let irreversible: Bool
    private let disabled: Bool
    private let action: () -> Void

    /// - Parameter irreversible: The action cannot be undone, so the button is solid red at rest as well.
    init(
        _ title: String,
        systemImage: String? = nil,
        scale: JingButtonScale = .large,
        prominent: Bool = false,
        irreversible: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.scale = scale
        self.prominent = prominent
        self.irreversible = irreversible
        self.disabled = disabled
        self.action = action
    }

    private var activeHover: Bool {
        hovered && !disabled
    }

    private var solid: Bool { prominent || irreversible }
    private var showsSolidRed: Bool { irreversible || (prominent && activeHover) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: scale.contentSpacing) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: scale.iconSize, weight: solid ? .medium : .regular))
                }
                Text(title)
                    .font(.system(size: scale.fontSize, weight: solid ? .medium : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, scale.horizontalPadding)
            .frame(height: scale.height)
            .background {
                if solid {
                    Capsule()
                        .fill(
                            showsSolidRed
                                ? JingTheme.dangerSolidFill(scheme, hovered: activeHover)
                                : JingTheme.prominentFill(scheme, hovered: false)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    showsSolidRed
                                        ? JingTheme.dangerHoverBorder(scheme)
                                        : JingTheme.prominentBorder(scheme),
                                    lineWidth: showsSolidRed ? 1 : 0.5
                                )
                        )
                        .shadow(
                            color: JingTheme.prominentShadow(scheme, hovered: activeHover),
                            radius: 6,
                            x: 0,
                            y: 2
                        )
                } else {
                    Capsule()
                        .fill(
                            activeHover
                                ? JingTheme.dangerHoverFill(scheme)
                                : JingTheme.pillFill(scheme)
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    activeHover
                                        ? JingTheme.dangerHoverBorder(scheme)
                                        : JingTheme.pillBorder(scheme),
                                    lineWidth: 1
                                )
                        )
                }
            }
            .offset(y: solid && activeHover && !reduceMotion ? -0.5 : 0)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1.0)
        .onHover { isInside in
            hovered = isInside
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: activeHover)
    }

    private var foregroundColor: Color {
        if solid {
            return showsSolidRed
                ? JingTheme.dangerSolidText
                : JingTheme.prominentForeground(scheme)
        }
        return activeHover
            ? JingTheme.dangerHoverText(scheme)
            : JingTheme.inkPrimary(scheme)
    }
}

// MARK: - Connected Capsule Segmented Picker

@MainActor
struct JingSegmentedPicker<Option: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var activeSegmentNamespace

    @Binding private var selection: Option
    private let options: [(Option, String)]
    private let disabledOptions: Set<Option>

    @State private var hoveredOption: Option?

    init(
        selection: Binding<Option>,
        options: [(Option, String)],
        disabledOptions: Set<Option> = []
    ) {
        self._selection = selection
        self.options = options
        self.disabledOptions = disabledOptions
    }

    private struct SegmentEntry: Identifiable {
        let id: Option
        let title: String
    }

    var body: some View {
        let entries = options.map { SegmentEntry(id: $0.0, title: $0.1) }
        HStack(spacing: 2) {
            ForEach(entries) { entry in
                let option = entry.id
                let label = entry.title
                let isSelected = selection == option
                let isDisabled = disabledOptions.contains(option)
                let isHovered = hoveredOption == option && !isDisabled

                Button {
                    guard !isDisabled, selection != option else { return }
                    if reduceMotion {
                        selection = option
                    } else {
                        withAnimation(.easeOut(duration: 0.16)) {
                            selection = option
                        }
                    }
                } label: {
                    Text(label)
                        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                        .lineLimit(1)
                        .foregroundStyle(
                            (isSelected || isHovered)
                                ? JingTheme.inkPrimary(scheme)
                                : JingTheme.inkSecondary(scheme)
                        )
                        .padding(.horizontal, 11)
                        .frame(height: 23)
                        .fixedSize(horizontal: true, vertical: false)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(JingTheme.segActive(scheme))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(JingTheme.segActiveRim(scheme), lineWidth: 0.5)
                                    )
                                    .shadow(
                                        color: Color.black.opacity(0.05),
                                        radius: scheme == .dark ? 3 : 2,
                                        x: 0,
                                        y: 1
                                    )
                                    .matchedGeometryEffect(
                                        id: "activeSegment",
                                        in: activeSegmentNamespace
                                    )
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .opacity(isDisabled ? 0.38 : 1.0)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .onHover { inside in
                    if inside {
                        hoveredOption = option
                    } else if hoveredOption == option {
                        hoveredOption = nil
                    }
                }
            }
        }
        .padding(2.5)
        .background(
            Capsule()
                .fill(JingTheme.segTrack(scheme))
        )
        .overlay(
            Capsule()
                .strokeBorder(JingTheme.hairline(scheme), lineWidth: 0.5)
        )
    }
}

// MARK: - Zen Tag

@MainActor
struct JingTag: View {
    enum Style: Equatable, Hashable, Sendable {
        case neutral
        case recommended
        case amber
        case jade
    }

    @Environment(\.colorScheme) private var scheme

    private let text: String
    private let style: Style

    init(_ text: String, style: Style = .neutral) {
        self.text = text
        self.style = style
    }

    var body: some View {
        Text(text)
            .font(JingType.micro)
            .monospacedDigit()
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay {
                if style == .jade {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(JingTheme.pillBorder(scheme), lineWidth: 1)
                }
            }
    }

    private var backgroundColor: Color {
        switch style {
        case .neutral: JingTheme.pillFill(scheme)
        case .recommended: JingTheme.rowSelected(scheme)
        case .amber: JingTheme.amberBg(scheme)
        case .jade: JingTheme.settingsIconTileFill(scheme)
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .neutral: JingTheme.inkSecondary(scheme)
        case .recommended: JingTheme.inkPrimary(scheme)
        case .amber: JingTheme.amberText(scheme)
        case .jade: JingTheme.inkSecondary(scheme)
        }
    }
}

// MARK: - Zen Brush Hover Citation Icon ('禅意手写毛笔引注符')

@MainActor
struct ZenBrushCitationButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let text: String
    @State private var hovering = false
    /// Opened by click, Space or VoiceOver, so the note never depends on a pointer.
    @State private var pinned = false
    @FocusState private var focused: Bool

    private static let ensoPath = ensoBrushPath()
    private static let wispPath = ensoDryWispPath()
    private static let teardropPath = citationTeardropPath()

    init(_ text: String) {
        self.text = text
    }

    private var isOpen: Bool { hovering || pinned }

    private func animate(_ updates: () -> Void) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15), updates)
    }

    var body: some View {
        Button {
            animate { pinned.toggle() }
        } label: {
            glyph
        }
        .buttonStyle(.plain)
        .accessibilityLabel("说明")
        .accessibilityValue(text)
        .focused($focused)
        .onHover { isInside in
            animate {
                hovering = isInside
                if !isInside && !focused { pinned = false }
            }
        }
        .onChange(of: focused) { _, isFocused in
            if !isFocused { animate { pinned = false } }
        }
        .onExitCommand {
            animate { pinned = false }
        }
        .overlay(alignment: .bottom) {
            if isOpen {
                annotationSlip
                    .offset(y: -26)
                    .allowsHitTesting(false)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .offset(y: 4))
                    )
                    .zIndex(200)
                    .accessibilityHidden(true)
            }
        }
        .zIndex(isOpen ? 200 : 0)
    }

    private var glyph: some View {
        let activeInk = JingTheme.inkPrimary(scheme)
        let glyphInk = isOpen ? activeInk : JingTheme.inkTertiary(scheme)

        return ZStack {
            // Subtle ink-wash halo on hover
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            activeInk.opacity(scheme == .dark ? 0.22 : 0.13),
                            activeInk.opacity(0.0)
                        ],
                        center: .center,
                        startRadius: 1,
                        endRadius: 11
                    )
                )
                .frame(width: 22, height: 22)
                .opacity(isOpen ? 1 : 0)

            Canvas { ctx, size in
                let sx = size.width / 18.0
                let sy = size.height / 18.0
                ctx.scaleBy(x: sx, y: sy)

                // Organic variable-pressure open Enso brush ring (~55 deg breathing gap)
                ctx.fill(Self.ensoPath, with: .color(glyphInk))

                // Delicate dry-brush wisp trailing the Enso tail
                ctx.stroke(
                    Self.wispPath,
                    with: .color(glyphInk.opacity(0.42)),
                    style: StrokeStyle(lineWidth: 0.45, lineCap: .round)
                )

                // Hand-dabbed off-center calligraphy ink teardrop dot ('注')
                ctx.fill(Self.teardropPath, with: .color(glyphInk.opacity(isOpen ? 0.96 : 0.88)))
            }
            .frame(width: 18, height: 18)
        }
        .frame(width: 22, height: 22)
        .contentShape(Circle())
    }

    private var annotationSlip: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)

        return Text(text)
            .font(.system(size: 12, weight: .regular))
            .foregroundStyle(JingTheme.inkPrimary(scheme))
            .lineSpacing(2.5)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 10)
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(JingTheme.inkPrimary(scheme).opacity(0.45))
                    .frame(width: 2)
                    .padding(.vertical, 1.5)
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .frame(width: 264)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Color.white.opacity(scheme == .dark ? 0.04 : 0.42))
                }
            }
            .overlay(
                shape.strokeBorder(JingTheme.hairline(scheme), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.16 : 0.06), radius: 10, x: 0, y: 4)
    }

    // MARK: Enso & Teardrop Geometry (18x18 design space)

    private static func ensoPoint(at angle: CGFloat) -> CGPoint {
        let rx: CGFloat = 6.45 + 0.16 * sin(angle * 2.0 + 0.45)
        let ry: CGFloat = 6.20 + 0.14 * cos(angle * 3.0 - 0.30)
        return CGPoint(
            x: 9.0 + rx * cos(angle),
            y: 9.0 + ry * sin(angle)
        )
    }

    private static func ensoBrushPath() -> Path {
        // Starts at upper-left (212 deg) with ~1.85pt brush press, sweeps 305 deg clockwise,
        // tapers to ~0.6pt dry-brush tail at 157 deg, leaving a ~55 deg breathing gap.
        let startDeg: CGFloat = 212.0
        let sweepDeg: CGFloat = 305.0
        let steps = 48
        let eps: CGFloat = 0.008

        struct RingSample {
            let point: CGPoint
            let tangent: CGPoint
            let normal: CGPoint
            let halfWidth: CGFloat
        }

        var samples: [RingSample] = []
        samples.reserveCapacity(steps + 1)

        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let angle = (startDeg + t * sweepDeg) * .pi / 180.0
            let p = ensoPoint(at: angle)
            let pPrev = ensoPoint(at: angle - eps)
            let pNext = ensoPoint(at: angle + eps)
            let dx = pNext.x - pPrev.x
            let dy = pNext.y - pPrev.y
            let len = max(1e-4, hypot(dx, dy))
            let tx = dx / len
            let ty = dy / len

            let strokeWidth: CGFloat
            if t < 0.09 {
                let u = t / 0.09
                strokeWidth = 1.24 + (1.88 - 1.24) * sin(u * .pi * 0.5)
            } else {
                let u = (t - 0.09) / 0.91
                let eased = CGFloat(pow(Double(u), 0.88))
                let bristleWave = 0.04 * sin(t * 14.0)
                strokeWidth = max(0.56, 1.88 * (1.0 - eased) + 0.58 * eased + bristleWave)
            }

            samples.append(
                RingSample(
                    point: p,
                    tangent: CGPoint(x: tx, y: ty),
                    normal: CGPoint(x: -ty, y: tx),
                    halfWidth: strokeWidth * 0.5
                )
            )
        }

        guard let first = samples.first, let last = samples.last else { return Path() }

        var path = Path()
        path.move(
            to: CGPoint(
                x: first.point.x + first.normal.x * first.halfWidth,
                y: first.point.y + first.normal.y * first.halfWidth
            )
        )

        for s in samples.dropFirst() {
            path.addLine(
                to: CGPoint(
                    x: s.point.x + s.normal.x * s.halfWidth,
                    y: s.point.y + s.normal.y * s.halfWidth
                )
            )
        }

        // Tapered tail cap
        for step in 1...4 {
            let phi = (CGFloat(step) / 5.0) * .pi
            let c = cos(phi)
            let sn = sin(phi)
            path.addLine(
                to: CGPoint(
                    x: last.point.x + (c * last.normal.x + sn * last.tangent.x) * last.halfWidth,
                    y: last.point.y + (c * last.normal.y + sn * last.tangent.y) * last.halfWidth
                )
            )
        }

        for s in samples.reversed() {
            path.addLine(
                to: CGPoint(
                    x: s.point.x - s.normal.x * s.halfWidth,
                    y: s.point.y - s.normal.y * s.halfWidth
                )
            )
        }

        // Brush-press entry cap
        for step in 1...4 {
            let phi = (CGFloat(step) / 5.0) * .pi
            let c = cos(phi)
            let sn = sin(phi)
            path.addLine(
                to: CGPoint(
                    x: first.point.x + (-c * first.normal.x - sn * first.tangent.x) * first.halfWidth,
                    y: first.point.y + (-c * first.normal.y - sn * first.tangent.y) * first.halfWidth
                )
            )
        }

        path.closeSubpath()
        return path
    }

    private static func ensoDryWispPath() -> Path {
        var path = Path()
        let startAngle: CGFloat = (212.0 + 296.0) * .pi / 180.0
        let endAngle: CGFloat = (212.0 + 314.0) * .pi / 180.0
        let steps = 8
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let a = startAngle + (endAngle - startAngle) * t
            let pt = ensoPoint(at: a)
            if i == 0 {
                path.move(to: pt)
            } else {
                path.addLine(to: pt)
            }
        }
        return path
    }

    private static func citationTeardropPath() -> Path {
        // Organic hand-dabbed calligraphy teardrop dot slightly off-center (9.4, 9.3)
        var dot = Path()
        dot.move(to: CGPoint(x: 8.15, y: 7.45))
        dot.addCurve(
            to: CGPoint(x: 10.95, y: 9.75),
            control1: CGPoint(x: 9.95, y: 7.65),
            control2: CGPoint(x: 11.28, y: 8.70)
        )
        dot.addCurve(
            to: CGPoint(x: 8.85, y: 10.85),
            control1: CGPoint(x: 10.65, y: 10.68),
            control2: CGPoint(x: 9.65, y: 11.15)
        )
        dot.addCurve(
            to: CGPoint(x: 8.15, y: 7.45),
            control1: CGPoint(x: 8.05, y: 10.52),
            control2: CGPoint(x: 7.82, y: 8.65)
        )
        dot.closeSubpath()
        return dot
    }
}

// MARK: - Pure 2-Tab Floating Zen Dock ('底部悬浮玉简坞')

@MainActor
struct FloatingZenDock: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var dockNS

    private let activePage: JingPage
    private let hasTrashedAlert: Bool
    private let navigationDisabled: Bool
    private let onSelectPage: (JingPage) -> Void
    private let settingsActive: Bool
    private let settingsAlert: Bool
    private let updateAvailable: Bool
    private let onToggleSettings: () -> Void

    @State private var hoveredPage: JingPage?
    @State private var gearHovered = false

    static let height: CGFloat = 34

    init(
        activePage: JingPage,
        hasTrashedAlert: Bool = false,
        navigationDisabled: Bool = false,
        settingsActive: Bool = false,
        settingsAlert: Bool = false,
        updateAvailable: Bool = false,
        onSelectPage: @escaping (JingPage) -> Void,
        onToggleSettings: @escaping () -> Void = {}
    ) {
        self.activePage = activePage
        self.hasTrashedAlert = hasTrashedAlert
        self.navigationDisabled = navigationDisabled
        self.settingsActive = settingsActive
        self.settingsAlert = settingsAlert
        self.updateAvailable = updateAvailable
        self.onSelectPage = onSelectPage
        self.onToggleSettings = onToggleSettings
    }

    private var amberBeadColor: Color {
        scheme == .dark
            ? Color(.sRGB, red: 240 / 255.0, green: 178 / 255.0, blue: 82 / 255.0)
            : Color(.sRGB, red: 214 / 255.0, green: 146 / 255.0, blue: 42 / 255.0)
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                pageButton(page: .clean, title: String(localized: "清理"), showAlertDot: false)
                pageButton(page: .uninstall, title: String(localized: "卸载"), showAlertDot: hasTrashedAlert)
            }
            .animation(
                reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22),
                value: activePage
            )
            .padding(3)
            .frame(height: Self.height)
            .background(dockSurface(Capsule()))

            settingsButton
        }
    }

    private func dockSurface<S: InsettableShape>(_ shape: S) -> some View {
        shape
            .fill(JingTheme.dockFill(scheme))
            .overlay(shape.strokeBorder(JingTheme.dockRim(scheme), lineWidth: 0.75))
            .shadow(
                color: Color.black.opacity(scheme == .dark ? 0.20 : 0.05),
                radius: 10,
                x: 0,
                y: 3
            )
    }

    private var settingsHelp: String {
        if updateAvailable { return String(localized: "设置 · 有新版本可更新 (⌘,)") }
        return settingsAlert ? String(localized: "设置 · 有权限未开启 (⌘,)") : String(localized: "设置 (⌘,)")
    }

    // MARK: Settings Bead (same height and surface as the page dock)

    private var settingsButton: some View {
        let activeHighlight = scheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.76)
        return Button(action: onToggleSettings) {
            Image(systemName: "gearshape")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(
                    (settingsActive || gearHovered) ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme)
                )
                .frame(width: 28, height: 28)
                .background {
                    if settingsActive {
                        Circle().fill(activeHighlight)
                    } else if gearHovered {
                        Circle().fill(JingTheme.rowHover(scheme))
                    }
                }
                .padding(3)
                .frame(width: Self.height, height: Self.height)
                .background(dockSurface(Circle()))
                .overlay(alignment: .topTrailing) {
                    if settingsAlert || updateAvailable {
                        Circle()
                            .fill(amberBeadColor)
                            .frame(width: 6, height: 6)
                            .offset(x: -5, y: 5)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { gearHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: gearHovered)
        .help(settingsActive ? String(localized: "返回 (Esc)") : settingsHelp)
        .accessibilityLabel(settingsActive ? String(localized: "关闭设置") : String(localized: "打开设置"))
        .accessibilityValue(updateAvailable ? String(localized: "有新版本可更新") : (settingsAlert ? String(localized: "有权限未开启") : ""))
    }

    // MARK: Page Switch Segment

    private func pageButton(page: JingPage, title: String, showAlertDot: Bool) -> some View {
        let isActive = activePage == page && !settingsActive
        let isHovered = hoveredPage == page && !navigationDisabled
        let activeHighlight = scheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.76)

        return Button {
            guard !navigationDisabled, activePage != page || settingsActive else { return }
            if reduceMotion {
                onSelectPage(page)
            } else {
                withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)) {
                    onSelectPage(page)
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(
                        (isActive || isHovered)
                            ? JingTheme.inkPrimary(scheme)
                            : JingTheme.inkSecondary(scheme)
                    )

                if showAlertDot {
                    Circle()
                        .fill(amberBeadColor)
                        .frame(width: 5.5, height: 5.5)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 28)
            .background {
                if isActive {
                    Capsule()
                        .fill(activeHighlight)
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    scheme == .dark
                                        ? Color.white.opacity(0.10)
                                        : Color.white.opacity(0.68),
                                    lineWidth: 0.5
                                )
                        )
                        .dockMatchedGeometry(
                            id: "dockActiveCapsule",
                            in: dockNS,
                            enabled: !reduceMotion
                        )
                } else if isHovered {
                    Capsule()
                        .fill(JingTheme.rowHover(scheme))
                }
            }
            .overlay(alignment: .bottom) {
                if isActive {
                    brushBaselineStroke
                        .padding(.bottom, 2.5)
                        .dockMatchedGeometry(
                            id: "dockActiveBrush",
                            in: dockNS,
                            enabled: !reduceMotion
                        )
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(navigationDisabled)
        .opacity(navigationDisabled && !isActive ? 0.45 : 1.0)
        .onHover { inside in
            if inside {
                hoveredPage = page
            } else if hoveredPage == page {
                hoveredPage = nil
            }
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // Hand-brushed 18x2.2pt tapered calligraphy ink stroke centered near bottom baseline
    private var brushBaselineStroke: some View {
        let ink = JingTheme.inkPrimary(scheme).opacity(scheme == .dark ? 0.78 : 0.72)
        return Canvas { ctx, size in
            let w = size.width
            let h = size.height
            var path = Path()
            // Subtle tapered brush flick with a poised left-center press and fine trailing tip
            path.move(to: CGPoint(x: 0.4, y: h * 0.62))
            path.addCurve(
                to: CGPoint(x: w * 0.52, y: h * 0.14),
                control1: CGPoint(x: w * 0.16, y: h * 0.10),
                control2: CGPoint(x: w * 0.34, y: h * 0.08)
            )
            path.addCurve(
                to: CGPoint(x: w - 0.3, y: h * 0.46),
                control1: CGPoint(x: w * 0.72, y: h * 0.20),
                control2: CGPoint(x: w * 0.88, y: h * 0.32)
            )
            path.addCurve(
                to: CGPoint(x: w * 0.48, y: h * 0.92),
                control1: CGPoint(x: w * 0.86, y: h * 0.72),
                control2: CGPoint(x: w * 0.68, y: h * 0.94)
            )
            path.addCurve(
                to: CGPoint(x: 0.4, y: h * 0.62),
                control1: CGPoint(x: w * 0.28, y: h * 0.90),
                control2: CGPoint(x: w * 0.12, y: h * 0.82)
            )
            path.closeSubpath()
            ctx.fill(path, with: .color(ink))
        }
        .frame(width: 18, height: 2.2)
        .allowsHitTesting(false)
    }
}

// MARK: - Zen Scanning Motion Primitives

@MainActor
struct ZenInkSweepIndicator: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let width: CGFloat

    init(width: CGFloat = 196) {
        self.width = width
    }

    private var streakGradient: LinearGradient {
        let ink = JingTheme.inkPrimary(scheme)
        return LinearGradient(
            colors: [
                .clear,
                ink.opacity(0.16),
                ink.opacity(0.56),
                ink.opacity(0.16),
                .clear
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }

    var body: some View {
        let trackWidth = max(1, width)

        Group {
            if reduceMotion {
                ZStack {
                    Capsule()
                        .fill(JingTheme.inkTertiary(scheme).opacity(0.18))
                        .frame(width: trackWidth, height: 1.5)

                    Capsule()
                        .fill(streakGradient)
                        .frame(width: trackWidth * 0.48, height: 2.0)
                        .opacity(0.48)
                }
                .frame(width: trackWidth, height: 2.0)
                .clipShape(Capsule())
            } else {
                JingAnimationTimeline { date in
                    let raw = date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: 4.0)
                    let u = (raw >= 0 ? raw : raw + 4.0) / 4.0
                    let streakWidth = trackWidth * 0.44

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(JingTheme.inkTertiary(scheme).opacity(0.18))
                            .frame(width: trackWidth, height: 1.5)

                        if u < 0.88 {
                            let p = min(max(u / 0.88, 0.0), 1.0)
                            let e = p * p * (3.0 - 2.0 * p)
                            let envelope = pow(max(0.0, sin(p * .pi)), 0.75)
                            let startX = -streakWidth * 0.40
                            let endX = trackWidth - streakWidth * 0.60
                            let offsetX = startX + (endX - startX) * CGFloat(e)

                            Capsule()
                                .fill(streakGradient)
                                .frame(width: streakWidth, height: 2.0)
                                .offset(x: offsetX)
                                .opacity(envelope)
                        }
                    }
                    .frame(width: trackWidth, height: 2.0)
                    .clipShape(Capsule())
                }
            }
        }
        .frame(width: trackWidth, height: 10)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
struct ZenInkRippleSpinner: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let size: CGFloat

    init(size: CGFloat = 16) {
        self.size = size
    }

    var body: some View {
        let boxSize = max(1, size)
        let ink = JingTheme.inkPrimary(scheme)

        Group {
            if reduceMotion {
                Canvas { ctx, canvasSize in
                    let s = min(canvasSize.width, canvasSize.height)
                    let center = CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)

                    let dotRadius = s * 0.14
                    let dotRect = CGRect(
                        x: center.x - dotRadius,
                        y: center.y - dotRadius,
                        width: dotRadius * 2,
                        height: dotRadius * 2
                    )
                    ctx.fill(Path(ellipseIn: dotRect), with: .color(ink.opacity(0.65)))

                    let ringRadius = s * 0.38
                    let ringRect = CGRect(
                        x: center.x - ringRadius,
                        y: center.y - ringRadius,
                        width: ringRadius * 2,
                        height: ringRadius * 2
                    )
                    ctx.stroke(
                        Path(ellipseIn: ringRect),
                        with: .color(ink.opacity(0.24)),
                        lineWidth: 1.1
                    )
                }
            } else {
                JingAnimationTimeline { date in
                    let rawPhase = (date.timeIntervalSinceReferenceDate / 3.0)
                        .truncatingRemainder(dividingBy: 1.0)
                    let phase = rawPhase >= 0 ? rawPhase : rawPhase + 1.0

                    Canvas { ctx, canvasSize in
                        let s = min(canvasSize.width, canvasSize.height)
                        let center = CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)

                        let dotRadius = s * 0.14
                        let dotRect = CGRect(
                            x: center.x - dotRadius,
                            y: center.y - dotRadius,
                            width: dotRadius * 2,
                            height: dotRadius * 2
                        )
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(ink.opacity(0.65)))

                        for offset in [0.0, 0.5] {
                            let r = (phase + offset).truncatingRemainder(dividingBy: 1.0)
                            let ringRadius = s * (0.16 + (0.46 - 0.16) * CGFloat(r))
                            let ringOpacity = max(0.0, sin(r * .pi)) * 0.52
                            let ringRect = CGRect(
                                x: center.x - ringRadius,
                                y: center.y - ringRadius,
                                width: ringRadius * 2,
                                height: ringRadius * 2
                            )
                            ctx.stroke(
                                Path(ellipseIn: ringRect),
                                with: .color(ink.opacity(ringOpacity)),
                                lineWidth: 1.1
                            )
                        }
                    }
                }
            }
        }
        .frame(width: boxSize, height: boxSize)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private extension View {
    @ViewBuilder
    func dockMatchedGeometry<ID: Hashable>(
        id: ID,
        in namespace: Namespace.ID,
        enabled: Bool
    ) -> some View {
        if enabled {
            self.matchedGeometryEffect(id: id, in: namespace)
        } else {
            self
        }
    }
}
