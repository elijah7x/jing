import AppKit
import Observation
import SwiftUI

// MARK: - Minimal Clear-Glass Settings View

@MainActor
struct JingSettingsView: View {
    let preferences: JingPreferences
    let permissions: PermissionCompanionController
    let protectedEntries: [JingProtectedEntry]
    @Binding var showingHushwood: Bool
    let onRemoveProtectedEntry: (JingProtectedEntry) -> Void
    let onBack: () -> Void
    private var updater: JingUpdater { JingUpdater.shared }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var permissionsExpanded = false
    @State private var permissionsHeaderHovered = false

    @State private var whitelistExpanded = false
    @State private var whitelistHeaderHovered = false

    @State private var isTotemHovering = false
    @State private var updatePrefsExpanded = false
    @State private var creditsExpanded = false

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(JingType.sectionTitle)
            .foregroundStyle(JingTheme.inkSecondary(scheme))
            .padding(.leading, 4)
    }

    var body: some View {
        @Bindable var preferences = preferences

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: 0)
                        .id("settingsScrollTop")

                    if showingHushwood {
                        VStack(alignment: .leading, spacing: 8) {
                            WhisperBackButton(title: "设置") {
                                runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                                    showingHushwood = false
                                }
                            }
                            .padding(.leading, -6)

                            HushwoodStudioPage()
                        }
                        .frame(maxWidth: 640, alignment: .leading)
                        .padding(.horizontal, 36)
                        .padding(.top, 44)
                        .padding(.bottom, 76)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .transition(reduceMotion ? .identity : .opacity)
                    } else {
                        VStack(alignment: .leading, spacing: 30) {
                            HStack(alignment: .center, spacing: 12) {
                                WhisperBackButton(action: onBack)
                                    .padding(.leading, -6)

                                Spacer(minLength: 12)

                                JingHushwoodHeaderButton {
                                    runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                                        showingHushwood = true
                                    }
                                }
                                .padding(.trailing, -8)
                            }
                            .padding(.bottom, -8)

                            appearanceSection(backdropOpacity: $preferences.backdropOpacity)

                            permissionsSection

                            whitelistSection

                            aboutSection
                        }
                        .frame(maxWidth: 500, alignment: .leading)
                        .padding(.horizontal, 36)
                        .padding(.top, 44)
                        .padding(.bottom, 76)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .transition(reduceMotion ? .identity : .opacity)
                    }
                }
            }
            .onChange(of: showingHushwood) { _, _ in
                proxy.scrollTo("settingsScrollTop", anchor: .top)
            }
        }
        .onAppear {
            permissions.refreshStatuses()
        }
    }

    private func appearanceSection(backdropOpacity: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("外观")

            JingFlatSettingsTray(padding: 0, cornerRadius: 16) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("窗口透明度")
                            .font(JingType.settingTitle)
                            .foregroundStyle(JingTheme.inkPrimary(scheme))

                        Text(
                            reduceTransparency
                                ? "系统已开启「降低透明度」，当前使用纯色背景"
                                : "调节窗口背景的通透程度"
                        )
                        .font(JingType.caption)
                        .foregroundStyle(JingTheme.inkSecondary(scheme))
                    }

                    Spacer(minLength: reduceTransparency ? 0 : 20)

                    JingOpacitySlider(
                        value: backdropOpacity,
                        defaultValue: JingPreferences.defaultBackdropOpacity,
                        disabled: reduceTransparency
                    )
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(minHeight: 58)
            }
        }
    }

    /// Collapsed by default once everything is granted: a single quiet summary row.
    private var permissionsShowRows: Bool {
        permissionsExpanded || !permissions.allGranted
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("权限")

            JingFlatSettingsTray(padding: 0, cornerRadius: 16) {
                VStack(spacing: 0) {
                    permissionsSummaryRow

                    if permissionsShowRows {
                        ForEach(JingPermissionKind.allCases) { kind in
                            Rectangle()
                                .fill(JingTheme.settingsHairline(scheme))
                                .frame(height: 0.5)
                                .padding(.leading, 16)

                            SettingsPermissionRow(
                                kind: kind,
                                granted: permissions.isGranted(kind),
                                onRequestPermission: {
                                    permissions.requestPermission(kind)
                                },
                                onOpenSystemSettings: {
                                    _ = NSWorkspace.shared.open(kind.systemSettingsURL)
                                }
                            )
                        }
                        .transition(reduceMotion ? .identity : .opacity)
                    }
                }
            }
        }
    }

    private var permissionsSummaryRow: some View {
        Button {
            guard permissions.allGranted else { return }
            runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                permissionsExpanded.toggle()
            }
        } label: {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("系统权限")
                        .font(JingType.settingTitle)
                        .foregroundStyle(JingTheme.inkPrimary(scheme))

                    Text(
                        permissions.allGranted
                            ? "完全磁盘访问、App 管理与访达控制均已授权"
                            : "仍有权限未开启，部分扫描或卸载将受限"
                    )
                    .font(JingType.caption)
                    .foregroundStyle(
                        permissions.allGranted ? JingTheme.inkSecondary(scheme) : JingTheme.amberText(scheme)
                    )
                    .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if permissions.allGranted {
                    HStack(spacing: 6) {
                        Text("已授权")
                            .font(JingType.caption)
                            .foregroundStyle(JingTheme.inkSecondary(scheme))

                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(
                                permissionsHeaderHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkTertiary(scheme)
                            )
                            .rotationEffect(.degrees(permissionsExpanded ? 90 : 0))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 58)
            .background(
                permissionsHeaderHovered && permissions.allGranted ? JingTheme.rowHover(scheme) : Color.clear
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { permissionsHeaderHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: permissionsHeaderHovered)
        .help(permissions.allGranted ? (permissionsExpanded ? "收起" : "展开查看各项权限") : "")
        .accessibilityLabel(permissions.allGranted ? "系统权限均已授权" : "系统权限未全部授权")
    }

    private var whitelistSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("保护清单")

            JingFlatSettingsTray(padding: 0, cornerRadius: 16) {
                VStack(spacing: 0) {
                    whitelistSummaryRow

                    if whitelistExpanded && !protectedEntries.isEmpty {
                        ForEach(protectedEntries) { entry in
                            Rectangle()
                                .fill(JingTheme.settingsHairline(scheme))
                                .frame(height: 0.5)
                                .padding(.leading, 16)

                            SettingsWhitelistRow(entry: entry) {
                                onRemoveProtectedEntry(entry)
                            }
                        }
                        .transition(reduceMotion ? .identity : .opacity)
                    }
                }
            }
        }
        .onChange(of: protectedEntries.isEmpty) { _, empty in
            if empty { whitelistExpanded = false }
        }
    }

    private var whitelistSummaryRow: some View {
        Button {
            runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                whitelistExpanded.toggle()
            }
        } label: {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("保留路径")
                        .font(JingType.settingTitle)
                        .foregroundStyle(JingTheme.inkPrimary(scheme))

                    Text(
                        protectedEntries.isEmpty
                            ? "暂无保护规则，可在扫描结果行右侧点击盾牌添加"
                            : "已保护 \(protectedEntries.count) 条规则，清理与卸载时将自动跳过"
                    )
                    .font(JingType.caption)
                    .monospacedDigit()
                    .foregroundStyle(
                        protectedEntries.isEmpty ? JingTheme.inkTertiary(scheme) : JingTheme.inkSecondary(scheme)
                    )
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !protectedEntries.isEmpty {
                    HStack(spacing: 6) {
                        Text("\(protectedEntries.count) 项")
                            .font(JingType.caption)
                            .monospacedDigit()
                            .foregroundStyle(JingTheme.inkSecondary(scheme))

                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(
                                whitelistHeaderHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkTertiary(scheme)
                            )
                            .rotationEffect(.degrees(whitelistExpanded ? 90 : 0))
                    }
                    .fixedSize()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 58)
            .background(
                whitelistHeaderHovered && !protectedEntries.isEmpty ? JingTheme.rowHover(scheme) : Color.clear
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(protectedEntries.isEmpty)
        .onHover { whitelistHeaderHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: whitelistHeaderHovered)
        .help(protectedEntries.isEmpty ? "" : (whitelistExpanded ? "收起" : "展开查看保护规则"))
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("关于")

            colophonHeaderRow

            VStack(alignment: .leading, spacing: 10) {
                ColophonMistDisclosureTray(
                    title: "更新偏好",
                    summary: preferences.autoUpdateEnabled ? "自动更新" : "手动检查",
                    isExpanded: updatePrefsExpanded,
                    onToggle: { updatePrefsExpanded.toggle() }
                ) {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动更新")
                                .font(JingType.settingTitle)
                                .foregroundStyle(JingTheme.inkPrimary(scheme))

                            Text(
                                preferences.autoUpdateEnabled
                                    ? "在后台检查新版本，并在 Jing 闲置时自动安装"
                                    : "仅在手动点击「检查更新」时检查并安装新版本"
                            )
                            .font(JingType.caption)
                            .foregroundStyle(JingTheme.inkSecondary(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Toggle("", isOn: Bindable(preferences).autoUpdateEnabled)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(JingTheme.inkPrimary(scheme).opacity(scheme == .dark ? 0.72 : 0.60))
                            .accessibilityLabel("自动更新")
                    }
                    .padding(.top, 2)
                }

                ColophonMistDisclosureTray(
                    title: "致谢与许可",
                    summary: "Mole · GPL-3.0 开源声明",
                    isExpanded: creditsExpanded,
                    onToggle: { creditsExpanded.toggle() }
                ) {
                    JingCreditsDisclosureContent()
                }
            }
        }
    }

    private var colophonHeaderRow: some View {
        HStack(alignment: .center, spacing: 16) {
            ColophonTotem(
                monochromeAsset: "FamilyTotemJing",
                colorAsset: "FamilyTotemJingColor",
                size: 56,
                isHovering: isTotemHovering
            )
            .onHover { hovering in
                guard isTotemHovering != hovering else { return }
                isTotemHovering = hovering
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "Jing")
                        .font(JingType.sheetTitle)
                        .foregroundStyle(JingTheme.inkPrimary(scheme))

                    Text(verbatim: normalizedVersion(updater.currentVersion))
                        .font(.system(size: 13.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(JingTheme.inkSecondary(scheme))

                    Text(verbatim: "(\(updater.currentBuild))")
                        .font(JingType.secondary)
                        .monospacedDigit()
                        .foregroundStyle(JingTheme.inkSecondary(scheme).opacity(0.7))
                }
                .lineLimit(1)

                colophonLiveStatusLine
                    .font(JingType.secondary)
                    .monospacedDigit()
            }

            Spacer(minLength: 12)

            colophonUpdateActionControl
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var colophonLiveStatusLine: some View {
        switch updater.phase {
        case .idle:
            Text("检查并安装新版本")
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .lineLimit(1)

        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                Text("正在检查更新…")
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .lineLimit(1)
            }

        case .upToDate:
            statusDotLine(color: JingTheme.statusSuccess(scheme), text: "已是最新版本")

        case .available(let release):
            statusDotLine(color: JingTheme.accent(scheme), text: availableUpdateText(release))

        case .downloading(let progress, let release):
            VStack(alignment: .leading, spacing: 6) {
                Text("正在下载 \(normalizedVersion(release.version)) · \(Int(round(min(max(progress, 0), 1) * 100)))%")
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .lineLimit(1)
                ColophonSlimProgressBar(progress: progress)
                    .frame(maxWidth: 180)
            }

        case .installing(let release):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 12, height: 12)
                Text("正在校验并安装 \(normalizedVersion(release.version))…")
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .lineLimit(1)
            }

        case .failed(let message):
            statusDotLine(color: JingTheme.amberText(scheme), text: message, lineLimit: 2)
        }
    }

    private func statusDotLine(color: Color, text: String, lineLimit: Int = 1) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
                .offset(y: -1)
                .accessibilityHidden(true)

            Text(text)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: lineLimit > 1)
        }
    }

    private func normalizedVersion(_ raw: String) -> String {
        if raw.hasPrefix("v") || raw.hasPrefix("V") {
            return String(raw.dropFirst())
        }
        return raw
    }

    private func availableUpdateText(_ release: JingReleaseUpdate) -> String {
        let version = normalizedVersion(release.version)
        if let size = release.expectedSize, size > 0 {
            let formattedSize = ByteCountFormatStyle(style: .file).format(size)
            return "发现新版本 \(version) · \(formattedSize)"
        }
        return "发现新版本 \(version)"
    }

    @ViewBuilder
    private var colophonUpdateActionControl: some View {
        switch updater.phase {
        case .idle, .upToDate:
            ColophonActionCapsuleButton("检查更新") {
                updater.checkForUpdates()
            }
        case .checking:
            ColophonActionCapsuleButton("检查中…", disabled: true) {}
        case .installing:
            ColophonActionCapsuleButton("安装中…", disabled: true) {}
        case .available:
            ColophonActionCapsuleButton("立即更新", prominent: true) {
                updater.installAvailableUpdate()
            }
        case .downloading:
            ColophonActionCapsuleButton("取消") {
                updater.cancelDownload()
            }
        case .failed:
            ColophonActionCapsuleButton("重试") {
                updater.checkForUpdates()
            }
        }
    }
}

// MARK: - Backdrop Opacity Slider

@MainActor
private struct JingOpacitySlider: View {
    @Binding var value: Double
    let defaultValue: Double
    let disabled: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var resetHovered = false

    private var showReset: Bool {
        !disabled && abs(value - defaultValue) >= 0.005
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if !disabled {
                ZStack {
                    Text("默认")
                        .font(JingType.micro)
                        .padding(.horizontal, 6)
                        .frame(height: 20)
                        .hidden()
                        .accessibilityHidden(true)

                    if showReset {
                        Button {
                            runAnimated(.easeOut(duration: 0.16), reduceMotion: reduceMotion) {
                                value = defaultValue
                            }
                        } label: {
                            Text("默认")
                                .font(JingType.micro)
                                .lineLimit(1)
                                .foregroundStyle(
                                    resetHovered
                                        ? JingTheme.inkPrimary(scheme)
                                        : JingTheme.inkTertiary(scheme)
                                )
                                .padding(.horizontal, 6)
                                .frame(height: 20)
                                .background(
                                    Capsule()
                                        .fill(resetHovered ? JingTheme.rowHover(scheme) : Color.clear)
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .onHover { resetHovered = $0 }
                        .onDisappear { resetHovered = false }
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: resetHovered)
                        .help("恢复默认")
                        .accessibilityLabel("恢复默认")
                        .transition(reduceMotion ? .identity : .opacity)
                    }
                }
            }

            Image(systemName: "circle.dotted")
                .font(JingType.secondary)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .help("更通透")

            Slider(value: $value, in: 0...1)
                .controlSize(.small)
                .tint(JingTheme.inkPrimary(scheme).opacity(scheme == .dark ? 0.72 : 0.60))
                .frame(width: 148)
                .accessibilityLabel("窗口透明度")

            Image(systemName: "circle.fill")
                .font(JingType.secondary)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .help("更厚实")
        }
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1.0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: showReset)
    }
}

@MainActor
private struct SettingsWhitelistRow: View {
    let entry: JingProtectedEntry
    let onRemove: () -> Void

    @Environment(\.colorScheme) private var scheme
    @State private var folderHovered = false

    private var displayPath: String {
        let home = NSHomeDirectory()
        guard entry.pattern == home || entry.pattern.hasPrefix(home + "/") else { return entry.pattern }
        return "~" + entry.pattern.dropFirst(home.count)
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(displayPath)
                    .font(JingType.monoPath)
                    .foregroundStyle(JingTheme.inkPrimary(scheme).opacity(0.86))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(entry.pattern)

                if entry.isGlob {
                    Text("通配")
                        .font(JingType.micro)
                        .foregroundStyle(JingTheme.inkTertiary(scheme))
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if entry.isGlob {
                Color.clear.frame(width: 24, height: 24)
            } else {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.pattern)])
                } label: {
                    Image(systemName: "folder")
                        .font(JingType.secondary)
                        .foregroundStyle(folderHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkTertiary(scheme))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { folderHovered = $0 }
                .help("在访达中显示")
                .accessibilityLabel("在访达中显示 \(displayPath)")
            }

            JingDestructiveHoverButton("移除", scale: .small, prominent: false) {
                onRemove()
            }
            .fixedSize()
            .accessibilityLabel("从保护清单移除 \(displayPath)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

// MARK: - Settings Permission Row

@MainActor
private struct SettingsPermissionRow: View {
    let kind: JingPermissionKind
    let granted: Bool
    let onRequestPermission: () -> Void
    let onOpenSystemSettings: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var openHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(JingTheme.settingsIconTileFill(scheme))

                Image(systemName: kind.symbolName)
                    .font(JingType.body)
                    .foregroundStyle(granted ? JingTheme.inkPrimary(scheme).opacity(0.78) : JingTheme.inkSecondary(scheme))
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                    .font(JingType.settingTitle)
                    .foregroundStyle(JingTheme.inkPrimary(scheme))

                Text(kind.rationale)
                    .font(JingType.caption)
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if granted {
                HStack(spacing: 6) {
                    grantedPill

                    Button(action: onOpenSystemSettings) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(
                                openHovered
                                    ? JingTheme.inkPrimary(scheme)
                                    : JingTheme.inkTertiary(scheme)
                            )
                            .frame(width: 24, height: 24)
                            .background(
                                Circle()
                                    .fill(openHovered ? JingTheme.rowHover(scheme) : Color.clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { openHovered = $0 }
                    .onDisappear { openHovered = false }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: openHovered)
                    .help("在系统设置中查看")
                    .accessibilityLabel("在系统设置中查看\(kind.title)")
                }
            } else {
                JingCapsuleButton("授权", scale: .small) {
                    onRequestPermission()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 56)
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
    }
}

// MARK: - Restrained Titlebar Controls

@MainActor
struct WhisperBackButton: View {
    static let height: CGFloat = 30
    let title: String
    let action: () -> Void

    init(title: String = "返回", action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .medium))

                Text(title)
                    .font(JingType.body)
                    .lineLimit(1)
            }
            .foregroundStyle(hovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme))
            .padding(.horizontal, 10)
            .frame(height: Self.height)
            .background(
                Capsule()
                    .fill(hovered ? JingTheme.rowHover(scheme) : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { hovered = $0 }
        .onDisappear { hovered = false }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .help(title == "返回" ? "返回 (Esc)" : "返回\(title) (Esc)")
        .accessibilityLabel(title == "返回" ? "返回主界面" : "返回\(title)")
    }
}
