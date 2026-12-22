import AppKit
import QuartzCore
import SwiftUI

// MARK: - macOS 14+ Pointer Style Helpers

extension View {
    @ViewBuilder
    func jingLinkPointer() -> some View {
        if #available(macOS 15.0, *) {
            self.pointerStyle(.link)
        } else {
            self
        }
    }

    @ViewBuilder
    func jingDefaultPointer() -> some View {
        if #available(macOS 15.0, *) {
            self.pointerStyle(.default)
        } else {
            self
        }
    }
}

// MARK: - AppKit Anchored Popover (Never SwiftUI .popover)

extension View {
    /// Presents `content` in an AppKit `NSPopover` anchored once to a backing view for this
    /// view's bounds so the popover never drifts sideways in a long-running window.
    @MainActor
    func anchoredPopover<PopoverContent: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .bottom,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        modifier(
            JingAnchoredPopoverModifier(
                isPresented: isPresented,
                arrowEdge: arrowEdge,
                popoverContent: content
            )
        )
    }
}

@MainActor
private struct JingAnchoredPopoverModifier<PopoverContent: View>: ViewModifier {
    @Binding var isPresented: Bool
    let arrowEdge: Edge
    @ViewBuilder let popoverContent: () -> PopoverContent

    @State private var coordinator = JingAnchoredPopoverCoordinator()
    @State private var isAnchorMounted = false

    func body(content: Content) -> some View {
        content
            .background {
                if isAnchorMounted {
                    JingPopoverAnchorRepresentable(
                        coordinator: coordinator,
                        makeRoot: { AnyView(popoverContent()) }
                    )
                    .allowsHitTesting(false)
                    .focusable(false)
                    .accessibilityHidden(true)
                }
            }
            .onChange(of: isPresented, initial: true) { _, shown in
                coordinator.onDismiss = { isPresented = false }
                coordinator.onDidClose = {
                    if !isPresented {
                        isAnchorMounted = false
                    }
                }
                if shown {
                    if coordinator.isReopenFromClosingClick() {
                        isPresented = false
                        return
                    }
                    isAnchorMounted = true
                    coordinator.scheduleShow {
                        guard isPresented else {
                            coordinator.onDidClose?()
                            return
                        }
                        coordinator.show(
                            root: AnyView(popoverContent()),
                            arrowEdge: arrowEdge
                        )
                    }
                } else {
                    coordinator.close()
                }
            }
            .onDisappear {
                coordinator.close()
            }
    }
}

@MainActor
private final class JingPopoverAnchorView: NSView {
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }
    override var canBecomeKeyView: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
private struct JingPopoverAnchorRepresentable: NSViewRepresentable {
    let coordinator: JingAnchoredPopoverCoordinator
    let makeRoot: @MainActor () -> AnyView

    func makeNSView(context: Context) -> JingPopoverAnchorView {
        let view = JingPopoverAnchorView(frame: .zero)
        coordinator.anchorView = view
        return view
    }

    func updateNSView(_ nsView: JingPopoverAnchorView, context: Context) {
        coordinator.anchorView = nsView
        if coordinator.isShown {
            coordinator.update(makeRoot())
        }
    }
}

@MainActor
private final class JingAnchoredPopoverCoordinator: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    private var host: NSHostingController<AnyView>?
    private var fixedSize: NSSize?
    private var fixedScrolls = false
    private var appearanceObservation: NSKeyValueObservation?
    private var closingPress: (windowID: ObjectIdentifier, timestamp: TimeInterval)?
    private var needsDismiss = false
    private var pendingShow: (@MainActor () -> Void)?
    private var lastAnchorRect: NSRect?
    private weak var lastWindow: NSWindow?

    weak var anchorView: NSView?
    var onDismiss: (() -> Void)?
    var onDidClose: (() -> Void)?

    var isShown: Bool { popover?.isShown == true }
    private var hasWindow: Bool { anchorView?.window != nil }

    private func ensurePopover() -> (popover: NSPopover, host: NSHostingController<AnyView>) {
        if let popover, let host { return (popover, host) }
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        let popover = NSPopover()
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        self.host = host
        self.popover = popover
        return (popover, host)
    }

    func isReopenFromClosingClick() -> Bool {
        guard let press = closingPress else { return false }
        closingPress = nil
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDown || event.type == .leftMouseUp,
              event.window.map(ObjectIdentifier.init) == press.windowID,
              event.timestamp >= press.timestamp,
              event.timestamp - press.timestamp < 1,
              let lastAnchorRect else { return false }
        return lastAnchorRect.contains(event.locationInWindow)
    }

    func scheduleShow(_ action: @escaping @MainActor () -> Void, attempts: Int = 6) {
        pendingShow = action
        runPendingShow(attempts: attempts)
    }

    private func runPendingShow(attempts: Int) {
        if hasWindow {
            let action = pendingShow
            pendingShow = nil
            action?()
            return
        }
        guard attempts > 0 else {
            pendingShow = nil
            onDismiss?()
            onDidClose?()
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.pendingShow != nil else { return }
                self.runPendingShow(attempts: attempts - 1)
            }
        }
    }

    func show(root: AnyView, arrowEdge: Edge) {
        guard !isShown else { return }
        guard let view = anchorView, let window = view.window else {
            onDismiss?()
            onDidClose?()
            return
        }

        let (popover, host) = ensurePopover()
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !NSApp.isHidden
            && window.isVisible
            && window.occlusionState.contains(.visible)
        popover.appearance = window.effectiveAppearance
        appearanceObservation = window.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let window = self.anchorView?.window else { return }
                self.popover?.appearance = window.effectiveAppearance
            }
        }

        var measured = NSHostingView(rootView: root).fittingSize
        if measured.width <= 0 || measured.height <= 0 {
            measured = NSSize(width: 280, height: 180)
        }
        let size = clampedSize(for: measured, in: window)

        closingPress = nil
        fixedScrolls = measured.height > size.height
        fixedSize = size
        host.rootView = wrapped(root, size: size, scrolls: fixedScrolls)
        popover.contentSize = size

        lastAnchorRect = view.convert(view.bounds, to: nil)
        lastWindow = window
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: Self.rectEdge(for: arrowEdge))
        needsDismiss = true
    }

    func update(_ root: AnyView) {
        guard let popover, popover.isShown, let host else { return }
        let size = fixedSize ?? popover.contentSize
        host.rootView = wrapped(root, size: size, scrolls: fixedScrolls)
    }

    func close() {
        pendingShow = nil
        if let popover, popover.isShown {
            popover.performClose(nil)
        } else {
            onDidClose?()
        }
    }

    func popoverWillClose(_ notification: Notification) {
        if let event = NSApp.currentEvent, event.type == .leftMouseDown,
           let lastWindow, event.window === lastWindow,
           let lastAnchorRect, lastAnchorRect.contains(event.locationInWindow) {
            closingPress = (ObjectIdentifier(lastWindow), event.timestamp)
        } else {
            closingPress = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        appearanceObservation = nil
        if popover?.isShown != true {
            host?.rootView = AnyView(EmptyView())
        }
        if needsDismiss {
            needsDismiss = false
            onDismiss?()
        }
        onDidClose?()
    }

    private func wrapped(_ root: AnyView, size: NSSize, scrolls: Bool) -> AnyView {
        if scrolls {
            return AnyView(
                ScrollView { root }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: size.width, height: size.height, alignment: .top)
            )
        }
        return AnyView(
            root
                .frame(width: size.width, height: size.height, alignment: .top)
                .clipped()
        )
    }

    private func clampedSize(for raw: CGSize, in window: NSWindow?) -> NSSize {
        let width = raw.width.rounded(.up)
        var height = raw.height.rounded(.up)
        if let visibleHeight = (window?.screen ?? NSScreen.main)?.visibleFrame.height, visibleHeight > 0 {
            height = min(height, (visibleHeight * 0.8).rounded(.down))
        }
        return NSSize(width: width, height: height)
    }

    private static func rectEdge(for edge: Edge) -> NSRectEdge {
        switch edge {
        case .top: .minY
        case .bottom: .maxY
        case .leading: .minX
        case .trailing: .maxX
        }
    }
}

// MARK: - Colophon Totem & Header Brand Entry

/// Frameless monochrome totem that crossfades smoothly to its color variant on hover.
@MainActor
struct ColophonTotem: View {
    let monochromeAsset: String
    let colorAsset: String
    let size: CGFloat
    let isHovering: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible

    private var animationsEnabled: Bool {
        !reduceMotion && isPageVisible && isWindowVisible
    }

    var body: some View {
        ZStack {
            Image(monochromeAsset)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.84))
                .opacity(isHovering ? 0 : 1)

            Image(colorAsset)
                .renderingMode(.original)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .opacity(isHovering ? 1 : 0)
        }
        .frame(width: size, height: size)
        .observingHushwoodWindowVisibility()
        .animation(animationsEnabled ? .easeInOut(duration: 0.22) : nil, value: isHovering)
        .accessibilityHidden(true)
    }
}

/// Top-right quiet Hushwood brand anchor for Jing's trayless Settings page.
@MainActor
struct JingHushwoodHeaderButton: View {
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible
    @State private var isHovering = false

    private var isSceneVisible: Bool {
        isPageVisible && isWindowVisible
    }

    private var animationsEnabled: Bool {
        !reduceMotion && isSceneVisible
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let foregroundOpacity: Double = isHovering ? 0.92 : 0.72

        Button(action: action) {
            HStack(spacing: 7) {
                Image("HushwoodBrandSeal")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 17, height: 17)

                Image("HushwoodWordmark")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(height: 12.5)
            }
            .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(foregroundOpacity))
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background {
                if isHovering {
                    shape.fill(JingTheme.overlay(scheme, 0.045))
                }
            }
            .contentShape(shape)
            .animation(animationsEnabled ? .easeOut(duration: 0.12) : nil, value: isHovering)
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .observingHushwoodWindowVisibility()
        .jingDefaultPointer()
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .onChange(of: isSceneVisible) { _, visible in
            if !visible, isHovering {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    isHovering = false
                }
            }
        }
        .onDisappear { isHovering = false }
        .accessibilityLabel("Hushwood 工作室")
    }
}

// MARK: - Host-Agnostic Hushwood Studio Page (Simplified Chinese)

/// Standalone, host-agnostic Hushwood studio page shared across all Hushwood apps.
@MainActor
struct HushwoodStudioPage: View {
    var isPageVisible: Bool = true

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hushwoodPageVisible) private var envPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible
    @Environment(\.openURL) private var openURL
    @State private var isBrandHovering = false
    @State private var isContactPopoverPresented = false

    private var isSceneVisible: Bool {
        isPageVisible && envPageVisible && isWindowVisible
    }

    private var animationsEnabled: Bool {
        isSceneVisible && !reduceMotion
    }

    private static let websiteURL = URL(string: "https://hushwood.io/")!
    private static let emailAddress = "desk@hushwood.io"
    private static let mailtoURL = URL(string: "mailto:desk@hushwood.io")!

    fileprivate struct PeerTool: Identifiable, Sendable {
        let id: String
        let name: String
        let detail: String
        let url: URL
        let monochromeAsset: String
        let colorAsset: String
    }

    private static let peerTools: [PeerTool] = [
        PeerTool(
            id: "tivano",
            name: "Tivano",
            detail: String(localized: "macOS 纯原生 ADE，让创造更舒心、更惬意"),
            url: URL(string: "https://hushwood.io/tivano/")!,
            monochromeAsset: "FamilyTotemTivano",
            colorAsset: "FamilyTotemTivanoColor"
        ),
        PeerTool(
            id: "beread",
            name: "BeRead",
            detail: String(localized: "AI 时代的阅读器，智能体创作，你专注阅读"),
            url: URL(string: "https://hushwood.io/beread/")!,
            monochromeAsset: "FamilyTotemBeRead",
            colorAsset: "FamilyTotemBeReadColor"
        ),
        PeerTool(
            id: "haustyle",
            name: "Haustyle",
            detail: String(localized: "沉淀与管理你的审美资产，让智能体懂你的设计理念"),
            url: URL(string: "https://hushwood.io/haustyle/")!,
            monochromeAsset: "FamilyTotemHaustyle",
            colorAsset: "FamilyTotemHaustyleColor"
        ),
        PeerTool(
            id: "token-taken",
            name: "Token Taken",
            detail: String(localized: "风格化的 Token 看板，回顾和分享你的投入"),
            url: URL(string: "https://hushwood.io/token-taken/")!,
            monochromeAsset: "FamilyTotemTokenTaken",
            colorAsset: "FamilyTotemTokenTakenColor"
        ),
        PeerTool(
            id: "jing",
            name: "Jing",
            detail: String(localized: "优雅、略带禅意的 macOS 清理与卸载工具"),
            url: URL(string: "https://hushwood.io/jing/")!,
            monochromeAsset: "FamilyTotemJing",
            colorAsset: "FamilyTotemJingColor"
        ),
        PeerTool(
            id: "markode",
            name: "Markode",
            detail: String(localized: "随时截取灵感暂存，稍后传递给你的 ADE"),
            url: URL(string: "https://hushwood.io/markode/")!,
            monochromeAsset: "FamilyTotemMarkode",
            colorAsset: "FamilyTotemMarkodeColor"
        ),
        PeerTool(
            id: "turna",
            name: "Turna",
            detail: String(localized: "常驻菜单栏，多模型服务商轻巧切号"),
            url: URL(string: "https://hushwood.io/turna/")!,
            monochromeAsset: "FamilyTotemTurna",
            colorAsset: "FamilyTotemTurnaColor"
        ),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HushwoodForestBackdrop(isPageVisible: isSceneVisible)
                .frame(maxWidth: .infinity)
                .frame(height: 104)
                .padding(.horizontal, -12)

            headerRow
                .padding(.top, -10)

            Text("一间专注打磨小而美工具的开源工作室，愿让日常创作更简单、更惬意。")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.82))
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 16)

            Text("开源作品")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .padding(.top, 28)
                .padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 2) {
                ForEach(Self.peerTools) { tool in
                    HushwoodPeerToolRow(tool: tool, animationsEnabled: animationsEnabled) {
                        openURL(tool.url)
                    }
                }
            }
            .padding(.horizontal, -10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .observingHushwoodWindowVisibility()
        .onChange(of: isSceneVisible) { _, visible in
            if !visible, isBrandHovering {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    isBrandHovering = false
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 12) {
            Button {
                openURL(Self.websiteURL)
            } label: {
                HStack(spacing: 11) {
                    Image("HushwoodBrandSeal")
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 28, height: 28)

                    Image("HushwoodWordmark")
                        .renderingMode(.template)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(height: 21)
                }
                .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(isBrandHovering ? 1.0 : 0.90))
                .contentShape(Rectangle())
                .animation(animationsEnabled ? .easeOut(duration: 0.12) : nil, value: isBrandHovering)
            }
            .buttonStyle(.plain)
            .jingLinkPointer()
            .onHover { hovering in
                guard isBrandHovering != hovering else { return }
                isBrandHovering = hovering
            }
            .help(Text(verbatim: "hushwood.io"))
            .accessibilityLabel("访问 Hushwood 官网")
            .accessibilityAddTraits(.isLink)

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                ColophonSketchPillButton(
                    title: String(localized: "访问官网"),
                    iconAsset: "HushwoodCircleGo",
                    isActive: false,
                    isLink: true,
                    sketchVariant: 0,
                    animationsEnabled: animationsEnabled
                ) {
                    openURL(Self.websiteURL)
                }
                .help(Text(verbatim: "hushwood.io"))

                ColophonSketchPillButton(
                    title: String(localized: "联系作者"),
                    iconAsset: "HushwoodCircleMail",
                    isActive: isContactPopoverPresented,
                    isLink: false,
                    sketchVariant: 1,
                    animationsEnabled: animationsEnabled
                ) {
                    isContactPopoverPresented.toggle()
                }
                .help(Text(verbatim: Self.emailAddress))
                .anchoredPopover(isPresented: $isContactPopoverPresented, arrowEdge: .bottom) {
                    HushwoodContactPopover(
                        emailAddress: Self.emailAddress,
                        mailtoURL: Self.mailtoURL,
                        onDismiss: { isContactPopoverPresented = false }
                    )
                }
            }
        }
    }
}

/// Transparent-ground studio action framed by a delicate hand-sketched graphite/ink loop
/// matching the pine horizon's brushwork (zero heavy solid pill blocks).
@MainActor
private struct ColophonSketchPillButton: View {
    let title: String
    let iconAsset: String
    let isActive: Bool
    let isLink: Bool
    let sketchVariant: Int
    let animationsEnabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible
    @State private var isHovering = false

    private var isSceneVisible: Bool { isPageVisible && isWindowVisible }
    private var isHighlighted: Bool { isHovering || isActive }

    var body: some View {
        let shape = Capsule(style: .continuous)
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(isHighlighted ? 0.96 : 0.82))
                    .fixedSize(horizontal: true, vertical: false)

                Image(iconAsset)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 14.5, height: 14.5)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(isHighlighted ? 0.78 : 0.46))
                    .accessibilityHidden(true)
            }
            .padding(.leading, 13)
            .padding(.trailing, 9)
            .frame(height: 29)
            .background {
                if isHighlighted {
                    shape.fill(JingTheme.overlay(scheme, 0.042))
                }
            }
            .overlay {
                SketchPillOutline(variant: sketchVariant, isHighlighted: isHighlighted)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .animation(animationsEnabled ? .easeOut(duration: 0.12) : nil, value: isHighlighted)
        }
        .buttonStyle(.plain)
        .jingDefaultPointer()
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .onChange(of: isSceneVisible) { _, visible in
            if !visible, isHovering {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    isHovering = false
                }
            }
        }
        .onDisappear { isHovering = false }
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityAddTraits(isLink ? .isLink : [])
    }
}

/// Delicate double-pass hand-sketched ink loop with subtle organic wobble and tapered overlap,
/// evoking a fine pencil or fountain-pen flourish rather than a machined capsule border.
@MainActor
private struct SketchPillOutline: View {
    let variant: Int
    let isHighlighted: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let isIncreased = colorSchemeContrast == .increased
        let primaryInk = JingTheme.inkPrimary(scheme).opacity(
            isIncreased
                ? (isHighlighted ? 0.60 : 0.36)
                : (isHighlighted ? 0.44 : 0.23)
        )
        let secondaryInk = JingTheme.inkPrimary(scheme).opacity(
            isIncreased
                ? (isHighlighted ? 0.28 : 0.15)
                : (isHighlighted ? 0.20 : 0.09)
        )

        Canvas { context, size in
            guard size.width > 12, size.height > 12 else { return }

            let primaryPath = sketchedLoop(
                in: CGRect(origin: .zero, size: size).insetBy(dx: 1.2, dy: 1.2),
                seed: variant == 0 ? 17 : 53,
                amplitude: 0.55,
                overshoot: 0.055
            )
            let echoPath = sketchedLoop(
                in: CGRect(origin: .zero, size: size).insetBy(dx: 1.9, dy: 1.7),
                seed: variant == 0 ? 89 : 131,
                amplitude: 0.75,
                overshoot: 0.025
            )

            context.stroke(
                primaryPath,
                with: .color(primaryInk),
                style: StrokeStyle(lineWidth: 0.9, lineCap: .round, lineJoin: .round)
            )
            context.stroke(
                echoPath,
                with: .color(secondaryInk),
                style: StrokeStyle(lineWidth: 0.55, lineCap: .round, lineJoin: .round)
            )
        }
    }

    private func sketchedLoop(
        in rect: CGRect,
        seed: Int,
        amplitude: CGFloat,
        overshoot: CGFloat
    ) -> Path {
        let r = min(rect.height * 0.5, rect.width * 0.5)
        let straight = max(0, rect.width - 2 * r)
        let arcLen = CGFloat.pi * r
        let perimeter = 2 * straight + 2 * arcLen
        guard perimeter > 1 else { return Path() }

        let steps = 56
        let total = 1.0 + overshoot
        let startOffset: CGFloat = variant == 0 ? 0.08 : 0.56
        let s = CGFloat(seed)

        func pointOnCapsule(u rawU: CGFloat) -> (CGPoint, CGPoint) {
            let u = rawU.truncatingRemainder(dividingBy: 1.0)
            var d = (u < 0 ? u + 1.0 : u) * perimeter
            let cxL = rect.minX + r
            let cxR = rect.maxX - r
            let cy = rect.midY

            if d <= straight {
                let x = cxL + d
                return (CGPoint(x: x, y: rect.minY), CGPoint(x: 0, y: -1))
            }
            d -= straight
            if d <= arcLen {
                let a = -CGFloat.pi * 0.5 + (d / arcLen) * CGFloat.pi
                return (CGPoint(x: cxR + cos(a) * r, y: cy + sin(a) * r), CGPoint(x: cos(a), y: sin(a)))
            }
            d -= arcLen
            if d <= straight {
                let x = cxR - d
                return (CGPoint(x: x, y: rect.maxY), CGPoint(x: 0, y: 1))
            }
            d -= straight
            let a = CGFloat.pi * 0.5 + (d / arcLen) * CGFloat.pi
            return (CGPoint(x: cxL + cos(a) * r, y: cy + sin(a) * r), CGPoint(x: cos(a), y: sin(a)))
        }

        var path = Path()
        for i in 0...steps {
            let frac = CGFloat(i) / CGFloat(steps)
            let u = startOffset + frac * total
            let (pt, normal) = pointOnCapsule(u: u)
            let w1 = sin(frac * 6.28318 * 2.0 + s * 0.7) * 0.55
            let w2 = cos(frac * 6.28318 * 5.0 + s * 1.3) * 0.28
            let endLift = frac > 0.88 ? (frac - 0.88) * 3.8 : 0
            let offset = (w1 + w2) * amplitude + endLift * (variant == 0 ? 0.55 : -0.55)
            let p = CGPoint(x: pt.x + normal.x * offset, y: pt.y + normal.y * offset)
            if i == 0 {
                path.move(to: p)
            } else {
                path.addLine(to: p)
            }
        }
        return path
    }
}

@MainActor
private struct HushwoodContactPopover: View {
    let emailAddress: String
    let mailtoURL: URL
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var didCopy = false
    @State private var copyResetTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("工作室邮箱")
                    .font(JingType.caption)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))

                Text(verbatim: emailAddress)
                    .font(JingType.settingTitle)
                    .monospacedDigit()
                    .foregroundStyle(JingTheme.inkPrimary(scheme))
                    .textSelection(.enabled)
            }

            HStack(spacing: 8) {
                JingCapsuleButton(String(localized: "写信"), scale: .regular, prominent: true) {
                    openURL(mailtoURL)
                    onDismiss()
                }

                JingCapsuleButton(didCopy ? String(localized: "已复制") : String(localized: "复制地址"), scale: .regular) {
                    copyAddress()
                }
            }
        }
        .padding(14)
        .frame(minWidth: 248, alignment: .leading)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            didCopy = false
        }
    }

    private func copyAddress() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(emailAddress, forType: .string)
        didCopy = true
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            didCopy = false
            copyResetTask = nil
        }
    }
}

@MainActor
private struct HushwoodPeerToolRow: View {
    let tool: HushwoodStudioPage.PeerTool
    let animationsEnabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible
    @State private var isHovering = false

    private var isSceneVisible: Bool { isPageVisible && isWindowVisible }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        Button(action: action) {
            HStack(alignment: .center, spacing: 10) {
                ColophonTotem(
                    monochromeAsset: tool.monochromeAsset,
                    colorAsset: tool.colorAsset,
                    size: 24,
                    isHovering: isHovering
                )

                Text(verbatim: tool.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(JingTheme.inkPrimary(scheme))
                    .lineLimit(1)
                    .frame(width: 100, alignment: .leading)

                Text(tool.detail)
                    .font(JingType.rowTitle)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Image("HushwoodCircleGo")
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(isHovering ? 0.64 : 0.18))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isHovering {
                    shape.fill(JingTheme.overlay(scheme, 0.05))
                }
            }
            .contentShape(shape)
            .animation(animationsEnabled ? .easeOut(duration: 0.12) : nil, value: isHovering)
        }
        .buttonStyle(.plain)
        .jingLinkPointer()
        .onHover { hovering in
            guard isHovering != hovering else { return }
            isHovering = hovering
        }
        .onChange(of: isSceneVisible) { _, visible in
            if !visible, isHovering {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    isHovering = false
                }
            }
        }
        .onDisappear { isHovering = false }
        .help(Text(verbatim: tool.url.absoluteString.replacingOccurrences(of: "https://", with: "")))
        .accessibilityAddTraits(.isLink)
    }
}

// MARK: - Mist Disclosure Tray & Height Reveal

/// Divider-free, flat shadowless settings disclosure tray shared by About Colophon sections.
@MainActor
struct ColophonMistDisclosureTray<Content: View>: View {
    let title: String
    let summary: String
    let isExpanded: Bool
    let onToggle: () -> Void
    private let content: () -> Content

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible
    @State private var isHeaderHovering = false

    init(
        title: String,
        summary: String = "",
        isExpanded: Bool,
        onToggle: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.summary = summary
        self.isExpanded = isExpanded
        self.onToggle = onToggle
        self.content = content
    }

    private var showsBorder: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    private var isSceneVisible: Bool {
        isPageVisible && isWindowVisible
    }

    private var animationsEnabled: Bool {
        isSceneVisible && !reduceMotion
    }

    private var hoverAnimation: Animation? {
        animationsEnabled ? .easeOut(duration: 0.12) : nil
    }

    private var revealAnimation: Animation? {
        animationsEnabled ? .easeInOut(duration: 0.2) : nil
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let fillAlpha: Double = isHeaderHovering
            ? (colorSchemeContrast == .increased ? 0.08 : 0.048)
            : 0.032

        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(alignment: .center, spacing: 12) {
                    Text(title)
                        .font(JingType.settingTitle)
                        .foregroundStyle(JingTheme.inkPrimary(scheme))
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 12)

                    if !summary.isEmpty {
                        Text(summary)
                            .font(JingType.secondary)
                            .monospacedDigit()
                            .foregroundStyle(
                                isHeaderHovering
                                    ? JingTheme.inkPrimary(scheme)
                                    : JingTheme.inkSecondary(scheme)
                            )
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            isHeaderHovering
                                ? JingTheme.inkPrimary(scheme)
                                : JingTheme.inkSecondary(scheme)
                        )
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(revealAnimation, value: isExpanded)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                guard isHeaderHovering != hovering else { return }
                if let hoverAnimation {
                    withAnimation(hoverAnimation) {
                        isHeaderHovering = hovering
                    }
                } else {
                    isHeaderHovering = hovering
                }
            }
            .onChange(of: isSceneVisible) { _, visible in
                if !visible, isHeaderHovering {
                    var tx = Transaction(animation: nil)
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        isHeaderHovering = false
                    }
                }
            }
            .onDisappear { isHeaderHovering = false }
            .onKeyPress(.leftArrow) {
                guard isExpanded else { return .ignored }
                onToggle()
                return .handled
            }
            .onKeyPress(.rightArrow) {
                guard !isExpanded else { return .ignored }
                onToggle()
                return .handled
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(isExpanded ? String(localized: "已展开") : String(localized: "已收起"))

            ColophonHeightReveal(isExpanded: isExpanded, reduceMotion: !animationsEnabled) {
                content()
                    .padding(.horizontal, 16)
                    .padding(.top, 2)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .clipped()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .observingHushwoodWindowVisibility()
        .background {
            shape.fill(JingTheme.overlay(scheme, fillAlpha))
                .animation(hoverAnimation, value: isHeaderHovering)
        }
        .clipShape(shape)
        .overlay {
            if showsBorder {
                shape.strokeBorder(JingTheme.settingsHairline(scheme), lineWidth: reduceTransparency ? 1 : 0.5)
            }
        }
    }
}

private struct ColophonRevealLayout: Layout {
    var fraction: CGFloat

    var animatableData: CGFloat {
        get { fraction }
        set { fraction = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let natural = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: natural.width, height: natural.height * min(max(fraction, 0), 1))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        child.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }
}

@MainActor
private struct ColophonHeightReveal<Content: View>: View {
    let isExpanded: Bool
    let reduceMotion: Bool
    private let content: () -> Content

    @State private var keepMountedWhileCollapsing: Bool

    init(
        isExpanded: Bool,
        reduceMotion: Bool,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.reduceMotion = reduceMotion
        self.content = content
        self._keepMountedWhileCollapsing = State(initialValue: isExpanded)
    }

    var body: some View {
        let shouldMount = isExpanded || (!reduceMotion && keepMountedWhileCollapsing)
        ColophonRevealLayout(fraction: isExpanded ? 1 : 0) {
            if shouldMount {
                content()
                    .allowsHitTesting(isExpanded)
                    .accessibilityHidden(!isExpanded)
                    .transition(.identity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isExpanded)
        .onChange(of: isExpanded) { _, expanded in
            if expanded {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    keepMountedWhileCollapsing = true
                }
            } else if reduceMotion {
                keepMountedWhileCollapsing = false
            }
        }
        .onChange(of: reduceMotion) { _, disabled in
            if disabled, !isExpanded, keepMountedWhileCollapsing {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    keepMountedWhileCollapsing = false
                }
            }
        }
        .task(id: isExpanded) {
            guard !isExpanded, keepMountedWhileCollapsing else { return }
            if !reduceMotion {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard !Task.isCancelled, !isExpanded else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                keepMountedWhileCollapsing = false
            }
        }
    }
}

// MARK: - About Colophon Update Primitives

/// 3pt slim capsule progress bar for live update downloads (60 FPS cap, pauses when hidden/occluded).
@MainActor
struct ColophonSlimProgressBar: View {
    let progress: Double

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible

    @State private var displayedProgress: Double
    @State private var lastStepTime: CFTimeInterval = 0
    @State private var trailingTask: Task<Void, Never>?

    init(progress: Double) {
        self.progress = progress
        let initial = progress.isFinite ? min(max(progress, 0), 1) : 0
        self._displayedProgress = State(initialValue: initial)
    }

    private var clampedTarget: Double {
        progress.isFinite ? min(max(progress, 0), 1) : 0
    }

    private var isSceneVisible: Bool {
        isPageVisible && isWindowVisible
    }

    private var animationsEnabled: Bool {
        isSceneVisible && !reduceMotion
    }

    var body: some View {
        let shown = min(max(displayedProgress, 0), 1)
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(JingTheme.overlay(scheme, 0.10))

                Capsule(style: .continuous)
                    .fill(JingTheme.accent(scheme))
                    .frame(width: max(shown > 0 ? 3 : 0, proxy.size.width * shown))
                    .animation(animationsEnabled ? .easeOut(duration: 0.18) : nil, value: shown)
            }
        }
        .frame(height: 3)
        .observingHushwoodWindowVisibility()
        .onChange(of: clampedTarget) { _, target in
            syncDisplayedProgress(to: target)
        }
        .onChange(of: isSceneVisible) { _, visible in
            trailingTask?.cancel()
            trailingTask = nil
            if visible {
                var tx = Transaction(animation: nil)
                tx.disablesAnimations = true
                withTransaction(tx) {
                    displayedProgress = clampedTarget
                }
                lastStepTime = CACurrentMediaTime()
            }
        }
        .onDisappear {
            trailingTask?.cancel()
            trailingTask = nil
        }
        .accessibilityLabel("下载进度")
        .accessibilityValue("\(Int(round(clampedTarget * 100)))%")
    }

    private func syncDisplayedProgress(to target: Double) {
        guard isSceneVisible else {
            trailingTask?.cancel()
            trailingTask = nil
            return
        }
        let now = CACurrentMediaTime()
        let interval = HushwoodForestBackdrop.maxFrameInterval
        let elapsed = now - lastStepTime
        if elapsed >= interval || target <= 0 || target >= 1 {
            trailingTask?.cancel()
            trailingTask = nil
            lastStepTime = now
            applyDisplayedProgress(target)
        } else if trailingTask == nil {
            let remaining = max(0.001, interval - elapsed)
            trailingTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled, isSceneVisible else { return }
                trailingTask = nil
                lastStepTime = CACurrentMediaTime()
                applyDisplayedProgress(clampedTarget)
            }
        }
    }

    private func applyDisplayedProgress(_ value: Double) {
        if reduceMotion {
            var tx = Transaction(animation: nil)
            tx.disablesAnimations = true
            withTransaction(tx) {
                displayedProgress = value
            }
        } else {
            displayedProgress = value
        }
    }
}

/// Colophon update action capsule reusing Jing's high-contrast `JingCapsuleButton` palette (>= 4.5:1).
@MainActor
struct ColophonActionCapsuleButton: View {
    let title: String
    let prominent: Bool
    let disabled: Bool
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hushwoodPageVisible) private var isPageVisible
    @Environment(\.hushwoodWindowVisible) private var isWindowVisible

    init(
        _ title: String,
        prominent: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.prominent = prominent
        self.disabled = disabled
        self.action = action
    }

    private var animationsEnabled: Bool {
        !reduceMotion && isPageVisible && isWindowVisible
    }

    var body: some View {
        JingCapsuleButton(
            title,
            scale: .regular,
            prominent: prominent,
            disabled: disabled,
            action: action
        )
        .observingHushwoodWindowVisibility()
        .transaction { tx in
            if !animationsEnabled {
                tx.animation = nil
                tx.disablesAnimations = true
            }
        }
    }
}

// MARK: - Credits & Licenses Disclosure Content

/// Borderless, divider-free upstream attribution and bundled licenses
/// designed to expand directly inside a `ColophonMistDisclosureTray` on Jing's About section.
@MainActor
struct JingCreditsDisclosureContent: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            JingSourceRepositoryRow()

            JingUpstreamAttributionRow()

            Text("「Mole」名称与标识为 Mole 项目商标。Jing 为独立开源项目，遵循 GPL-3.0-only 许可协议。")
                .font(JingType.caption)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
private struct JingSourceRepositoryRow: View {
    private static let repositoryURL = URL(string: "https://github.com/elijah7x/jing")!

    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("开源代码")
                .font(JingType.caption)
                .foregroundStyle(JingTheme.inkSecondary(scheme))

            Button {
                openURL(Self.repositoryURL)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(verbatim: "elijah7x/jing · https://github.com/elijah7x/jing")
                        .font(JingType.secondary)
                        .underline(isHovering)

                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .medium))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(isHovering ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .jingLinkPointer()
            .onHover { isHovering = $0 }
            .onDisappear { isHovering = false }
            .help(Text(verbatim: "https://github.com/elijah7x/jing"))
            .accessibilityLabel("访问 Jing 源代码仓库 https://github.com/elijah7x/jing")
            .accessibilityAddTraits(.isLink)
        }
    }
}

@MainActor
private struct JingUpstreamAttributionRow: View {
    private static let upstreamURL = URL(string: "https://github.com/tw93/Mole")!

    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @State private var isLicensePopoverPresented = false
    @State private var isUpstreamHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("上游开源基座")
                    .font(JingType.caption)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))

                Text(verbatim: "Mole")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(JingTheme.inkPrimary(scheme))

                Button {
                    openURL(Self.upstreamURL)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: "tw93/Mole · https://github.com/tw93/Mole")
                            .font(JingType.secondary)
                            .underline(isUpstreamHovering)

                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(isUpstreamHovering ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .jingLinkPointer()
                .onHover { isUpstreamHovering = $0 }
                .onDisappear { isUpstreamHovering = false }
                .help(Text(verbatim: "https://github.com/tw93/Mole"))
                .accessibilityLabel("访问上游 Mole 仓库 https://github.com/tw93/Mole")
                .accessibilityAddTraits(.isLink)

                Text("Jing 包含基于 GPL-3.0 协议的 Mole 修改版源码子集，具体修改说明见 Vendor/README.md。")
                    .font(JingType.secondary)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
            }
            .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 12)

            JingCapsuleButton(String(localized: "查看"), scale: .small) {
                isLicensePopoverPresented.toggle()
            }
            .accessibilityLabel("查看 Vendor/README.md 修改说明与开源许可协议")
            .accessibilityAddTraits(isLicensePopoverPresented ? .isSelected : [])
            .anchoredPopover(isPresented: $isLicensePopoverPresented, arrowEdge: .bottom) {
                JingLicenseNoticesPopover()
            }
        }
    }
}

@MainActor
private struct JingLicenseNoticesPopover: View {
    @Environment(\.colorScheme) private var scheme

    private struct NoticeDocument: Identifiable, Sendable {
        let id: String
        let title: String
        let body: String
    }

    private static let documents: [NoticeDocument] = [
        NoticeDocument(
            id: "vendor-readme",
            title: String(localized: "Mole 修改子集说明（Vendor/README.md）"),
            body: loadText(
                url: Bundle.main.url(forResource: "README", withExtension: "md", subdirectory: "Vendor")
                    ?? Bundle.main.resourceURL?.appendingPathComponent("Vendor/README.md"),
                fallbackName: "Vendor/README.md"
            )
        ),
        NoticeDocument(
            id: "license",
            title: String(localized: "Jing 许可协议（GPL-3.0-only）"),
            body: loadText(
                url: Bundle.main.url(forResource: "LICENSE", withExtension: nil)
                    ?? Bundle.main.resourceURL?.appendingPathComponent("LICENSE"),
                fallbackName: "LICENSE"
            )
        ),
        NoticeDocument(
            id: "trademark",
            title: String(localized: "上游商标声明（Mole）"),
            body: loadText(
                url: Bundle.main.url(forResource: "TRADEMARK", withExtension: "md", subdirectory: "Vendor/Mole")
                    ?? Bundle.main.resourceURL?.appendingPathComponent("Vendor/Mole/TRADEMARK.md"),
                fallbackName: "Vendor/Mole/TRADEMARK.md"
            )
        ),
    ]

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 20) {
                ForEach(Self.documents) { doc in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(doc.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(JingTheme.inkPrimary(scheme))

                        Text(verbatim: doc.body)
                            .font(JingType.secondary)
                            .foregroundStyle(JingTheme.inkSecondary(scheme))
                            .lineSpacing(3.5)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 480, height: 440)
    }

    private static func loadText(url: URL?, fallbackName: String) -> String {
        guard let url, let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return String(localized: "当前应用包内未找到 \(fallbackName) 文件。")
        }
        return unwrapped(raw)
    }

    private static func unwrapped(_ text: String) -> String {
        func standsAlone(_ line: Substring) -> Bool {
            let trimmed = line.drop(while: { $0 == " " })
            if trimmed.isEmpty || line.hasPrefix("  ") || line.hasPrefix("\t") { return true }
            if trimmed.hasPrefix("#") || trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ")
                || trimmed.hasPrefix("|") || trimmed.hasPrefix("```") || trimmed.hasPrefix("Copyright") {
                return true
            }
            if trimmed.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "_" }) { return true }
            if let dot = trimmed.firstIndex(of: "."), dot > trimmed.startIndex,
               trimmed[..<dot].allSatisfy(\.isNumber) {
                return true
            }
            return false
        }
        func closes(_ line: Substring) -> Bool {
            let trimmed = line.drop(while: { $0 == " " })
            return trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("|")
                || trimmed.hasPrefix("```")
                || trimmed.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "_" })
        }

        var out: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if let last = out.last, !standsAlone(line), !closes(Substring(last)) {
                out[out.count - 1] = last + " " + line
            } else {
                out.append(String(line))
            }
        }
        return out.joined(separator: "\n")
    }
}
