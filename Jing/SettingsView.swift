import AppKit
import AppUpdateKit
import Observation
import SwiftUI

// MARK: - Minimal Clear-Glass Settings View

@MainActor
struct JingSettingsView: View {
    let preferences: JingPreferences
    let permissions: PermissionCompanionController
    let protectedEntries: [JingProtectedEntry]
    @Binding var showingHushwood: Bool
    let canInstallUpdate: @MainActor () -> Bool
    let onRemoveProtectedEntry: (JingProtectedEntry) -> Void
    let onBack: () -> Void

    init(
        preferences: JingPreferences,
        permissions: PermissionCompanionController,
        protectedEntries: [JingProtectedEntry],
        showingHushwood: Binding<Bool>,
        canInstallUpdate: @escaping @MainActor () -> Bool = { true },
        onRemoveProtectedEntry: @escaping (JingProtectedEntry) -> Void,
        onBack: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.permissions = permissions
        self.protectedEntries = protectedEntries
        self._showingHushwood = showingHushwood
        self.canInstallUpdate = canInstallUpdate
        self.onRemoveProtectedEntry = onRemoveProtectedEntry
        self.onBack = onBack
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var permissionsExpanded = false
    @State private var permissionsHeaderHovered = false

    @State private var whitelistExpanded = false
    @State private var whitelistHeaderHovered = false

    @State private var isTotemHovering = false
    @State private var updateNotesExpanded = false
    @State private var updatePrefsExpanded = false
    @State private var creditsExpanded = false
    @State private var installDeferredNoteVisible = false

    private func accessibleWarningText(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? JingTheme.amberText(scheme)
            : Color(.sRGB, red: 126 / 255.0, green: 78 / 255.0, blue: 14 / 255.0)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(JingType.sectionTitle)
            .foregroundStyle(JingTheme.inkSecondary(scheme))
            .padding(.leading, 4)
            .accessibilityAddTraits(.isHeader)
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
                            WhisperBackButton(destination: .settings) {
                                runAnimated(.easeOut(duration: 0.18), reduceMotion: reduceMotion) {
                                    showingHushwood = false
                                }
                            }
                            .padding(.leading, -6)

                            HushwoodStudioPage(isPageVisible: showingHushwood)
                        }
                        .environment(\.hushwoodPageVisible, showingHushwood)
                        .frame(maxWidth: 640, alignment: .leading)
                        .padding(.horizontal, 36)
                        .padding(.top, 44)
                        .padding(.bottom, 76)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .transition(reduceMotion ? .identity : .opacity)
                    } else {
                        VStack(alignment: .leading, spacing: 30) {
                            HStack(alignment: .center, spacing: 12) {
                                WhisperBackButton(destination: .workspace, action: onBack)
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
                        .environment(\.hushwoodPageVisible, !showingHushwood)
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
        .observingHushwoodWindowVisibility()
        .onChange(of: JingUpdates.updater.phase) { _, _ in
            installDeferredNoteVisible = false
        }
        .onAppear {
            permissions.refreshStatuses()
        }
    }

    private func appearanceSection(backdropOpacity: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(String(localized: "外观"))

            JingFlatSettingsTray(padding: 0, cornerRadius: 16) {
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("窗口透明度")
                            .font(JingType.settingTitle)
                            .foregroundStyle(JingTheme.inkPrimary(scheme))

                        Text(
                            reduceTransparency
                                ? String(localized: "系统已开启「降低透明度」，当前使用纯色背景")
                                : String(localized: "调节窗口背景的通透程度")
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
            sectionTitle(String(localized: "权限"))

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
                            ? String(localized: "完全磁盘访问、App 管理与访达控制均已授权")
                            : String(localized: "仍有权限未开启，部分扫描或卸载将受限")
                    )
                    .font(JingType.caption)
                    .foregroundStyle(
                        permissions.allGranted ? JingTheme.inkSecondary(scheme) : accessibleWarningText(scheme)
                    )
                    .fixedSize(horizontal: false, vertical: true)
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
                                permissionsHeaderHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme)
                            )
                            .rotationEffect(.degrees(permissionsExpanded ? 90 : 0))
                            .accessibilityHidden(true)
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
        .disabled(!permissions.allGranted)
        .onHover { permissionsHeaderHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: permissionsHeaderHovered)
        .help(permissions.allGranted ? (permissionsExpanded ? String(localized: "收起") : String(localized: "展开查看各项权限")) : "")
        .accessibilityLabel(permissions.allGranted ? String(localized: "系统权限均已授权") : String(localized: "系统权限未全部授权"))
        .accessibilityValue(permissions.allGranted ? (permissionsExpanded ? String(localized: "已展开") : String(localized: "已收起")) : String(localized: "有权限未开启"))
    }

    private var whitelistSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(String(localized: "保护清单"))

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
                            ? String(localized: "暂无保护规则，可在扫描结果行右侧点击盾牌添加")
                            : String(localized: "已保护 \(protectedEntries.count) 条规则，清理与卸载时将自动跳过")
                    )
                    .font(JingType.caption)
                    .monospacedDigit()
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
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
                                whitelistHeaderHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme)
                            )
                            .rotationEffect(.degrees(whitelistExpanded ? 90 : 0))
                            .accessibilityHidden(true)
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
        .help(protectedEntries.isEmpty ? "" : (whitelistExpanded ? String(localized: "收起") : String(localized: "展开查看保护规则")))
        .accessibilityElement(children: .combine)
        .accessibilityValue(protectedEntries.isEmpty ? String(localized: "暂无规则") : (whitelistExpanded ? String(localized: "已展开") : String(localized: "已收起")))
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle(String(localized: "关于"))

            colophonHeaderRow

            VStack(alignment: .leading, spacing: 10) {
                releaseNotesTray

                ColophonMistDisclosureTray(
                    title: String(localized: "更新偏好"),
                    summary: "\(preferences.autoUpdateEnabled ? String(localized: "自动更新") : String(localized: "手动检查")) · \(JingUpdates.checker.channel.title)",
                    isExpanded: updatePrefsExpanded,
                    onToggle: { updatePrefsExpanded.toggle() }
                ) {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(alignment: .center, spacing: 16) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("自动更新")
                                    .font(JingType.settingTitle)
                                    .foregroundStyle(JingTheme.inkPrimary(scheme))

                                Text(
                                    preferences.autoUpdateEnabled
                                        ? String(localized: "在后台下载新版本，并在退出 Jing 或窗口关闭且空闲时安装")
                                        : String(localized: "仅在点击「检查更新」时查询新版本，由你决定何时下载和安装")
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

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .center, spacing: 16) {
                                Text("更新通道")
                                    .font(JingType.settingTitle)
                                    .foregroundStyle(JingTheme.inkPrimary(scheme))
                                Spacer(minLength: 12)
                                JingSegmentedPicker(
                                    selection: Binding(
                                        get: { JingUpdates.checker.channel },
                                        set: { JingUpdates.channel = $0 }
                                    ),
                                    options: UpdateChannel.allCases.map { ($0, $0.title) }
                                )
                                .frame(width: 210)
                                .disabled(updateInProgress)
                            }
                            Text("预览版和测试版会更早收到新功能，但可能不够稳定")
                                .font(JingType.caption)
                                .foregroundStyle(JingTheme.inkSecondary(scheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 2)
                }

                ColophonMistDisclosureTray(
                    title: String(localized: "致谢与许可"),
                    summary: String(localized: "Mole · GPL-3.0 开源声明"),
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

                    Text(verbatim: JingUpdates.installedVersion)
                        .font(.system(size: 13.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(JingTheme.inkSecondary(scheme))

                    Text(verbatim: "(\(JingUpdates.installedBuild))")
                        .font(JingType.secondary)
                        .monospacedDigit()
                        .foregroundStyle(JingTheme.inkSecondary(scheme))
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

    private var updateInProgress: Bool {
        switch JingUpdates.updater.phase {
        case .downloading, .verifying, .installing: true
        case .idle, .ready, .failed: false
        }
    }

    @ViewBuilder
    private var releaseNotesTray: some View {
        let language = Bundle.main.preferredLocalizations.first ?? "en"
        if let notes = JingUpdates.releaseNotes(languageCode: language) {
            ColophonMistDisclosureTray(
                title: String(localized: "更新内容"),
                summary: notes.version,
                isExpanded: updateNotesExpanded,
                onToggle: { updateNotesExpanded.toggle() }
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(notes.digest.sections) { section in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(section.category.title)
                                .font(JingType.settingTitle)
                                .foregroundStyle(JingTheme.inkPrimary(scheme))
                            ForEach(Array(section.bullets.enumerated()), id: \.offset) { _, bullet in
                                HStack(alignment: .firstTextBaseline, spacing: 7) {
                                    Text(verbatim: "·").accessibilityHidden(true)
                                    Text(verbatim: bullet)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .font(JingType.caption)
                                .foregroundStyle(JingTheme.inkSecondary(scheme))
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private var colophonLiveStatusLine: some View {
        switch JingUpdates.status {
        case .idle:
            if let notice = JingUpdates.updater.justUpdated {
                statusDotLine(color: JingTheme.statusSuccess(scheme), text: String(localized: "已更新到 \(notice.version)"))
            } else {
                Text("检查并安装新版本")
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .checking:
            activityLine(String(localized: "正在检查更新…"))

        case .upToDate:
            statusDotLine(color: JingTheme.statusSuccess(scheme), text: String(localized: "已是最新版本"))

        case .available(let update):
            statusDotLine(color: JingTheme.accent(scheme), text: availableUpdateText(update))

        case .downloading(let fraction):
            VStack(alignment: .leading, spacing: 6) {
                Text("正在下载更新 · \(Int(round(min(max(fraction, 0), 1) * 100)))%")
                    .foregroundStyle(JingTheme.inkSecondary(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                ColophonSlimProgressBar(progress: fraction)
                    .frame(maxWidth: 180)
            }

        case .verifying:
            activityLine(String(localized: "正在校验更新…"))

        case .ready(let update):
            VStack(alignment: .leading, spacing: 3) {
                statusDotLine(
                    color: JingTheme.statusSuccess(scheme),
                    text: String(localized: "\(update.version.releaseVersionString) 已就绪，重启后生效")
                )
                if installDeferredNoteVisible {
                    Text("请先等待当前操作完成后再安装更新")
                        .font(JingType.caption)
                        .foregroundStyle(accessibleWarningText(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        case .installing:
            activityLine(String(localized: "正在安装更新…"))

        case .failed(let error):
            statusDotLine(color: accessibleWarningText(scheme), text: error.message, lineLimit: 5)

        case .unsupported:
            Text("当前版本不支持应用内更新")
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func activityLine(_ text: String) -> some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
                .frame(width: 12, height: 12)
            Text(text)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func statusDotLine(color: Color, text: String, lineLimit: Int = 2) -> some View {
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

    private func availableUpdateText(_ update: AvailableUpdate) -> String {
        let version = update.version.releaseVersionString
        let formattedSize = ByteCountFormatStyle(style: .file).format(update.feed.size)
        return String(localized: "发现新版本 \(version) · \(formattedSize)")
    }

    @ViewBuilder
    private var colophonUpdateActionControl: some View {
        switch JingUpdates.status {
        case .idle, .upToDate:
            ColophonActionCapsuleButton(String(localized: "检查更新")) {
                JingUpdates.checkNow()
            }
        case .checking:
            ColophonActionCapsuleButton(String(localized: "检查中…"), disabled: true) {}
        case .downloading:
            ColophonActionCapsuleButton(String(localized: "下载中…"), disabled: true) {}
        case .verifying, .installing:
            ColophonActionCapsuleButton(String(localized: "安装中…"), disabled: true) {}
        case .available:
            ColophonActionCapsuleButton(String(localized: "下载更新"), prominent: true) {
                JingUpdates.download()
            }
        case .ready:
            ColophonActionCapsuleButton(String(localized: "重启并更新"), prominent: true) {
                if canInstallUpdate() {
                    installDeferredNoteVisible = false
                    JingUpdates.installAndRelaunch()
                } else {
                    installDeferredNoteVisible = true
                }
            }
        case .failed(let error):
            if error.needsManualDownload {
                ColophonActionCapsuleButton(String(localized: "打开下载页面"), prominent: true) {
                    NSWorkspace.shared.open(JingUpdates.releasesURL)
                }
            } else {
                ColophonActionCapsuleButton(String(localized: "重试")) {
                    JingUpdates.retry()
                }
            }
        case .unsupported:
            ColophonActionCapsuleButton(String(localized: "检查更新"), disabled: true) {}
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
                                        : JingTheme.inkSecondary(scheme)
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
                .accessibilityHidden(true)

            Slider(value: $value, in: 0...1)
                .controlSize(.small)
                .tint(JingTheme.inkPrimary(scheme).opacity(scheme == .dark ? 0.72 : 0.60))
                .frame(width: 148)
                .accessibilityLabel("窗口透明度")

            Image(systemName: "circle.fill")
                .font(JingType.secondary)
                .foregroundStyle(JingTheme.inkSecondary(scheme))
                .help("更厚实")
                .accessibilityHidden(true)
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
                        .foregroundStyle(JingTheme.inkSecondary(scheme))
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
                        .foregroundStyle(folderHovered ? JingTheme.inkPrimary(scheme) : JingTheme.inkSecondary(scheme))
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { folderHovered = $0 }
                .help("在访达中显示")
                .accessibilityLabel("在访达中显示 \(displayPath)")
            }

            JingDestructiveHoverButton(String(localized: "移除"), scale: .small, prominent: false) {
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
                HStack(spacing: 6) {
                    grantedPill

                    Button(action: onOpenSystemSettings) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(
                                openHovered
                                    ? JingTheme.inkPrimary(scheme)
                                    : JingTheme.inkSecondary(scheme)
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
                JingCapsuleButton(String(localized: "授权"), scale: .small) {
                    onRequestPermission()
                }
                .accessibilityLabel("授权\(kind.title)")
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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("已授权")
    }
}

// MARK: - Restrained Titlebar Controls

@MainActor
struct WhisperBackButton: View {
    enum Destination: Equatable, Sendable {
        case workspace
        case settings

        var title: String {
            switch self {
            case .workspace: String(localized: "返回")
            case .settings: String(localized: "设置")
            }
        }

        var helpText: String {
            switch self {
            case .workspace: String(localized: "返回 (Esc)")
            case .settings: String(localized: "返回设置 (Esc)")
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .workspace: String(localized: "返回主界面")
            case .settings: String(localized: "返回设置")
            }
        }
    }

    static let height: CGFloat = 30
    let destination: Destination
    let action: () -> Void

    init(destination: Destination = .workspace, action: @escaping () -> Void) {
        self.destination = destination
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
                    .accessibilityHidden(true)

                Text(destination.title)
                    .font(JingType.body)
                    .fixedSize(horizontal: true, vertical: false)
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
        .help(destination.helpText)
        .accessibilityLabel(destination.accessibilityLabel)
    }
}
