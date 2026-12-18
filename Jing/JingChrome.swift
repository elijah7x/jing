import AppKit
import Observation
import SwiftUI

// MARK: - Notifications & Preferences

extension Notification.Name {
    static let jingOpenSettings = Notification.Name("com.elijah7x.Jing.openSettings")
}

@MainActor
@Observable
final class JingPreferences {
    static let shared = JingPreferences()
    nonisolated static let defaultBackdropOpacity: Double = 0.75
    private static let backdropOpacityKey = "windowBackdropOpacity"
    private static let autoUpdateKey = "autoUpdateEnabled"

    /// Silently check on launch and periodically; install automatically when idle.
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

            JingTitlebarMetrics.shared.capture(from: window)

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
            JingTitlebarMetrics.shared.capture(from: window)
        }
    }
}

/// Live traffic-light geometry so titlebar-row controls (gear, back) share one optical row
/// and mirror the close button's inset on the trailing edge.
@MainActor
@Observable
final class JingTitlebarMetrics {
    static let shared = JingTitlebarMetrics()

    /// Vertical centre of the traffic lights, measured from the window's top edge.
    private(set) var rowCenterY: CGFloat = 14
    /// Horizontal centre of the close button, measured from the window's leading edge.
    private(set) var closeCenterX: CGFloat = 14
    /// Trailing edge of the zoom button, measured from the window's leading edge.
    private(set) var zoomMaxX: CGFloat = 68

    func capture(from window: NSWindow) {
        guard let close = window.standardWindowButton(.closeButton),
              let zoom = window.standardWindowButton(.zoomButton) else { return }
        let height = window.frame.height
        let closeRect = close.convert(close.bounds, to: nil)
        let zoomRect = zoom.convert(zoom.bounds, to: nil)
        guard closeRect.width > 0, height > 0 else { return }
        let centerY = (height - closeRect.midY).rounded()
        let centerX = closeRect.midX.rounded()
        let maxX = zoomRect.maxX.rounded()
        if abs(centerY - rowCenterY) > 0.5 { rowCenterY = centerY }
        if abs(centerX - closeCenterX) > 0.5 { closeCenterX = centerX }
        if abs(maxX - zoomMaxX) > 0.5 { zoomMaxX = maxX }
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
                .materialActiveAppearance(.active)
                .overlay {
                    shape.fill(JingTheme.backdropVeil(scheme, opacity: t))
                }
        } else {
            BehindWindowBlurView(material: .hudWindow, blendingMode: .behindWindow)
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

    init(
        material: NSVisualEffectView.Material = .underWindowBackground,
        blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    ) {
        self.material = material
        self.blendingMode = blendingMode
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        if nsView.state != .active {
            nsView.state = .active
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

// MARK: - Tivano Clear-Glass Theme Tokens

enum JingTheme {
    private static func srgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1.0) -> Color {
        Color(.sRGB, red: r / 255.0, green: g / 255.0, blue: b / 255.0, opacity: a)
    }

    static func inkPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(232, 238, 245, 0.90) : srgb(50, 62, 76, 0.88)
    }

    static func inkSecondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(168, 182, 198, 0.74) : srgb(92, 106, 122, 0.78)
    }

    static func inkTertiary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(132, 148, 164, 0.56) : srgb(124, 138, 152, 0.68)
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
        scheme == .dark ? srgb(58, 184, 126, 0.12) : srgb(38, 146, 96, 0.085)
    }

    static func jadeBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(58, 184, 126, 0.24) : srgb(38, 146, 96, 0.20)
    }

    static func jadeText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(132, 220, 178, 0.90) : srgb(34, 118, 80, 0.88)
    }

    static func amberBg(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(235, 168, 72, 0.13) : srgb(208, 144, 52, 0.09)
    }

    static func amberBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(235, 168, 72, 0.26) : srgb(208, 144, 52, 0.22)
    }

    static func amberText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(240, 194, 122, 0.90) : srgb(154, 102, 32, 0.88)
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
        scheme == .dark ? srgb(108, 178, 248, 0.13) : srgb(68, 142, 228, 0.095)
    }

    static func hairline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.06) : srgb(36, 54, 74, 0.06)
    }

    static func windowRim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.56)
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

    fileprivate static func jadeHoverFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? srgb(58, 184, 126, 0.18) : srgb(38, 146, 96, 0.14)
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

    fileprivate static func segTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.055) : srgb(36, 54, 74, 0.045)
    }

    fileprivate static func segActive(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.12) : Color.white.opacity(0.80)
    }

    fileprivate static func segActiveRim(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.11) : srgb(36, 54, 74, 0.055)
    }

    fileprivate static func switchOffTrack(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.14) : srgb(36, 54, 74, 0.13)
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
        case .large: 30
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
            return JingTheme.jadeText(scheme)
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
                .fill(activeHover ? JingTheme.jadeHoverFill(scheme) : JingTheme.jadeBg(scheme))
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
            return JingTheme.jadeBorder(scheme)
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
    private let disabled: Bool
    private let action: () -> Void

    init(
        _ title: String,
        systemImage: String? = nil,
        scale: JingButtonScale = .large,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.scale = scale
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
                        .font(.system(size: scale.iconSize, weight: .regular))
                }
                Text(title)
                    .font(.system(size: scale.fontSize, weight: .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(
                activeHover
                    ? JingTheme.dangerHoverText(scheme)
                    : JingTheme.inkPrimary(scheme)
            )
            .padding(.horizontal, scale.horizontalPadding)
            .frame(height: scale.height)
            .background(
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
            )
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

// MARK: - Compact 28x16 Capsule Switch

@MainActor
struct JingSwitch: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding private var isOn: Bool
    private let accessibilityLabel: String

    init(isOn: Binding<Bool>, accessibilityLabel: String) {
        self._isOn = isOn
        self.accessibilityLabel = accessibilityLabel
    }

    var body: some View {
        Button {
            if reduceMotion {
                isOn.toggle()
            } else {
                withAnimation(.easeOut(duration: 0.18)) {
                    isOn.toggle()
                }
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? JingTheme.accent(scheme) : JingTheme.switchOffTrack(scheme))
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isOn ? Color.white.opacity(0.16) : JingTheme.hairline(scheme),
                                lineWidth: 0.5
                            )
                    )

                Circle()
                    .fill(Color.white)
                    .frame(width: 12, height: 12)
                    .shadow(color: Color.black.opacity(0.22), radius: 1.5, x: 0, y: 0.8)
                    .padding(2)
            }
            .frame(width: 28, height: 16)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(.isButton)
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
            .font(.system(size: 11, weight: .regular))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
    }

    private var backgroundColor: Color {
        switch style {
        case .neutral: JingTheme.pillFill(scheme)
        case .recommended: JingTheme.accentSoft(scheme)
        case .amber: JingTheme.amberBg(scheme)
        case .jade: JingTheme.jadeBg(scheme)
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .neutral: JingTheme.inkSecondary(scheme)
        case .recommended: JingTheme.accentStrong(scheme)
        case .amber: JingTheme.amberText(scheme)
        case .jade: JingTheme.jadeText(scheme)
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

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        let restInk = JingTheme.inkSecondary(scheme).opacity(0.62)
        let activeInk = JingTheme.accent(scheme)
        let glyphInk = hovering ? activeInk : restInk

        ZStack {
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
                .opacity(hovering ? 1 : 0)

            Canvas { ctx, size in
                let sx = size.width / 18.0
                let sy = size.height / 18.0
                ctx.scaleBy(x: sx, y: sy)

                // Organic variable-pressure open Enso brush ring (~55 deg breathing gap)
                let enso = Self.ensoBrushPath()
                ctx.fill(enso, with: .color(glyphInk))

                // Delicate dry-brush wisp trailing the Enso tail
                let wisp = Self.ensoDryWispPath()
                ctx.stroke(
                    wisp,
                    with: .color(glyphInk.opacity(0.42)),
                    style: StrokeStyle(lineWidth: 0.45, lineCap: .round)
                )

                // Hand-dabbed off-center calligraphy ink teardrop dot ('注')
                let dot = Self.citationTeardropPath()
                ctx.fill(dot, with: .color(glyphInk.opacity(hovering ? 0.96 : 0.88)))
            }
            .frame(width: 18, height: 18)
        }
        .frame(width: 22, height: 22)
        .contentShape(Circle())
        .onHover { isInside in
            if reduceMotion {
                hovering = isInside
            } else {
                withAnimation(.easeOut(duration: 0.15)) {
                    hovering = isInside
                }
            }
        }
        .overlay(alignment: .bottom) {
            if hovering {
                annotationSlip
                    .offset(y: -26)
                    .allowsHitTesting(false)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .offset(y: 4))
                    )
                    .zIndex(200)
            }
        }
        .zIndex(hovering ? 200 : 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("引注说明")
        .accessibilityValue(text)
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
                    .fill(JingTheme.accent(scheme).opacity(0.75))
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

    @State private var hoveredPage: JingPage?

    init(
        activePage: JingPage,
        hasTrashedAlert: Bool = false,
        navigationDisabled: Bool = false,
        onSelectPage: @escaping (JingPage) -> Void
    ) {
        self.activePage = activePage
        self.hasTrashedAlert = hasTrashedAlert
        self.navigationDisabled = navigationDisabled
        self.onSelectPage = onSelectPage
    }

    private var amberBeadColor: Color {
        scheme == .dark
            ? Color(.sRGB, red: 240 / 255.0, green: 178 / 255.0, blue: 82 / 255.0)
            : Color(.sRGB, red: 214 / 255.0, green: 146 / 255.0, blue: 42 / 255.0)
    }

    var body: some View {
        HStack(spacing: 2) {
            pageButton(page: .clean, title: "清理", showAlertDot: false)
            pageButton(page: .uninstall, title: "卸载", showAlertDot: hasTrashedAlert)
        }
        .animation(
            reduceMotion ? nil : .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22),
            value: activePage
        )
        .padding(3)
        .frame(height: 34)
        .background(
            Capsule().fill(JingTheme.dockFill(scheme))
        )
        .overlay(
            Capsule()
                .strokeBorder(JingTheme.dockRim(scheme), lineWidth: 0.75)
        )
        .shadow(
            color: Color.black.opacity(scheme == .dark ? 0.20 : 0.05),
            radius: 10,
            x: 0,
            y: 3
        )
    }

    // MARK: Page Switch Segment

    private func pageButton(page: JingPage, title: String, showAlertDot: Bool) -> some View {
        let isActive = activePage == page
        let isHovered = hoveredPage == page && !navigationDisabled
        let activeHighlight = scheme == .dark ? Color.white.opacity(0.11) : Color.white.opacity(0.76)

        return Button {
            guard !navigationDisabled, activePage != page else { return }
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
        let accent = JingTheme.accent(scheme)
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
            ctx.fill(path, with: .color(accent))
        }
        .frame(width: 18, height: 2.2)
        .allowsHitTesting(false)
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
