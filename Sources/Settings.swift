import AppKit
import ServiceManagement
import SwiftUI

/// Owns the one ordinary settings window used by DI's menu-bar entry.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let model: SettingsModel

    init(state: AppState, updateManager: UpdateManager? = nil) {
        let model = SettingsModel(state: state, updateManager: updateManager)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 540),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false)
        window.title = DIAppEnvironment.isDevelopment ? "DI Dev 设置" : "设置"
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 720, height: 480)
        window.setFrameAutosaveName(
            DIAppEnvironment.isDevelopment ? "DIDevSettingsCenter" : "DISettingsCenter")
        window.contentView = NSHostingView(rootView: SettingsCenterView(model: model))

        self.model = model
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        guard let window else { return }
        if !window.isVisible { showWindow(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        model.refreshLaunchAtLogin()
        model.refreshAutomaticUpdates()
        model.refreshAnonymousUsage()
        model.refreshPermissions()
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    @Published private(set) var launchesAtLogin: Bool
    @Published private(set) var launchAtLoginMessage: String?
    @Published private(set) var automaticUpdatesEnabled: Bool
    @Published private(set) var anonymousUsageEnabled: Bool
    /// The permissions page reports what DI actually has, not what the system's list shows:
    /// an entry left behind by a previous build still appears switched on there.
    @Published private(set) var accessibilityTrusted = NeteaseLike.isTrusted
    @Published private(set) var accessibilityGrantIsStale = false
    @Published private(set) var systemAudioBlocked = false

    let isDevelopment = DIAppEnvironment.isDevelopment
    let allowsLaunchAtLogin = DIAppEnvironment.launchAtLoginEnabled
    let allowsAutomaticUpdates = DIAppEnvironment.updatesEnabled
    let allowsAnonymousUsage = DIAppEnvironment.usageTelemetryEnabled

    private weak var state: AppState?
    private weak var updateManager: UpdateManager?

    init(state: AppState, updateManager: UpdateManager? = nil) {
        self.state = state
        self.updateManager = updateManager
        launchesAtLogin = DIAppEnvironment.launchAtLoginEnabled
            && SMAppService.mainApp.status == .enabled
        launchAtLoginMessage = nil
        automaticUpdatesEnabled = DIAppEnvironment.updatesEnabled
            && (updateManager?.automaticUpdatesEnabled ?? false)
        anonymousUsageEnabled = UsageTelemetry.shared.isEnabled
        accessibilityTrusted = NeteaseLike.isTrusted
        accessibilityGrantIsStale = state.accessibilityGrantIsStale
        systemAudioBlocked = state.systemAudioBlocked
    }

    /// Both permissions are read fresh every time the window opens: they are changed in
    /// System Settings, which tells DI nothing.
    func refreshPermissions() {
        accessibilityTrusted = NeteaseLike.isTrusted
        accessibilityGrantIsStale = state?.accessibilityGrantIsStale ?? false
        systemAudioBlocked = state?.systemAudioBlocked ?? false
    }

    func refreshLaunchAtLogin() {
        launchesAtLogin = DIAppEnvironment.launchAtLoginEnabled
            && SMAppService.mainApp.status == .enabled
    }

    func setLaunchesAtLogin(_ value: Bool) {
        guard DIAppEnvironment.launchAtLoginEnabled else {
            launchesAtLogin = false
            return
        }
        launchAtLoginMessage = nil

        do {
            if value {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLogin()

            if value && !launchesAtLogin {
                launchAtLoginMessage =
                    "请在“系统设置 → 通用 → 登录项”中允许 DI 开机启动。"
            }
        } catch {
            refreshLaunchAtLogin()
            launchAtLoginMessage =
                "macOS 没有接受这项设置，请在“系统设置 → 通用 → 登录项”中检查 DI。"
            NSLog("DI: launch-at-login change failed: %@", error.localizedDescription)
        }
    }

    func refreshAutomaticUpdates() {
        automaticUpdatesEnabled = DIAppEnvironment.updatesEnabled
            && (updateManager?.automaticUpdatesEnabled ?? false)
    }

    func setAutomaticUpdatesEnabled(_ value: Bool) {
        guard DIAppEnvironment.updatesEnabled else {
            automaticUpdatesEnabled = false
            return
        }
        updateManager?.setAutomaticUpdatesEnabled(value)
        automaticUpdatesEnabled = updateManager?.automaticUpdatesEnabled ?? value
    }

    func refreshAnonymousUsage() {
        anonymousUsageEnabled = UsageTelemetry.shared.isEnabled
    }

    func setAnonymousUsageEnabled(_ value: Bool) {
        guard DIAppEnvironment.usageTelemetryEnabled else {
            anonymousUsageEnabled = false
            return
        }
        UsageTelemetry.shared.setEnabled(value)
        anonymousUsageEnabled = UsageTelemetry.shared.isEnabled
    }
}

struct SettingsCenterView: View {
    enum Section: String, CaseIterable, Identifiable {
        case general
        case permissions
        case about

        var id: Self { self }

        var title: String {
            switch self {
            case .general: return "通用"
            case .permissions: return "权限"
            case .about: return "关于 DI"
            }
        }

        var subtitle: String {
            switch self {
            case .general: return "启动与应用行为"
            case .permissions: return "管理音乐波纹、App 音量、网易云红心和亮度键需要的系统权限"
            case .about: return "版本与项目说明"
            }
        }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .permissions: return "lock.shield"
            case .about: return "info.circle"
            }
        }
    }

    @ObservedObject private var model: SettingsModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var selection: Section = .general

    init(model: SettingsModel, initialSection: Section = .general) {
        _model = ObservedObject(wrappedValue: model)
        _selection = State(initialValue: initialSection)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            detail
        }
        .frame(minWidth: 720, idealWidth: 780, minHeight: 480, idealHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                appIcon(size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(DIAppEnvironment.displayName)
                        .font(.system(size: 16, weight: .semibold))
                    Text(model.isDevelopment ? "开发构建 · 独立数据" : "灵动岛工具")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)
            .padding(.bottom, 24)

            Text("设置")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.bottom, 8)

            VStack(spacing: 3) {
                ForEach(Section.allCases) { section in
                    sidebarButton(section)
                }
            }
            .padding(.horizontal, 9)

            Spacer(minLength: 20)
        }
        .frame(width: 190)
        .background(sidebarBackground)
    }

    private var sidebarBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.04)
            : Color.black.opacity(0.04)
    }

    private func sidebarButton(_ section: Section) -> some View {
        Button {
            selection = section
        } label: {
            Label(sectionTitle(section), systemImage: section.icon)
                .font(.system(size: 13))
                .foregroundStyle(selection == section ? Color.accentColor : .primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    selection == section
                        ? Color.accentColor.opacity(0.14)
                        : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(sectionTitle(selection))
                    .font(.system(size: 25, weight: .semibold))
                Text(selection.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28)
            .padding(.top, 26)
            .padding(.bottom, 21)

            Divider()

            pageContainer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func sectionTitle(_ section: Section) -> String {
        if section == .about, model.isDevelopment { return "关于 DI Dev" }
        return section.title
    }

    @ViewBuilder
    private var pageContainer: some View {
        VStack(alignment: .leading, spacing: 22) {
            page
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private var page: some View {
        switch selection {
        case .general:
            generalPage
        case .permissions:
            permissionsPage
        case .about:
            aboutPage
        }
    }

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            if model.isDevelopment {
                settingsNote(
                    icon: "hammer.fill",
                    text: "开发模式使用独立偏好和诊断日志；自动更新、开机启动和匿名统计均固定关闭。")
            }

            settingsGroup("启动") {
                SettingsRow(
                    title: "开机自启",
                    description: model.allowsLaunchAtLogin
                        ? "登录 macOS 后自动启动 DI"
                        : "开发版不注册登录项") {
                    HUDToggle(isOn: Binding(
                        get: { model.launchesAtLogin },
                        set: { model.setLaunchesAtLogin($0) }))
                        .accessibilityLabel("开机自启")
                        .disabled(!model.allowsLaunchAtLogin)
                }
            }

            settingsGroup("更新") {
                SettingsRow(
                    title: "自动更新",
                    description: model.allowsAutomaticUpdates
                        ? "始终自动检查；开启后自动下载安装并重启，更新内容会在重启后的灵动岛中显示"
                        : "开发版不连接 Sparkle 更新源") {
                    HUDToggle(isOn: Binding(
                        get: { model.automaticUpdatesEnabled },
                        set: { model.setAutomaticUpdatesEnabled($0) }))
                        .accessibilityLabel("自动更新")
                        .disabled(!model.allowsAutomaticUpdates)
                }
            }

            settingsGroup("隐私") {
                SettingsRow(
                    title: "匿名使用统计",
                    description: model.allowsAnonymousUsage
                        ? "发送你的使用信息数据以帮助我们，我们将尽最大可能保护你的隐私"
                        : "开发版不发送使用数据") {
                    HUDToggle(isOn: Binding(
                        get: { model.anonymousUsageEnabled },
                        set: { model.setAnonymousUsageEnabled($0) }))
                        .accessibilityLabel("匿名使用统计")
                        .disabled(!model.allowsAnonymousUsage)
                }
            }

            if let launchAtLoginMessage = model.launchAtLoginMessage {
                settingsNote(icon: "info.circle", text: launchAtLoginMessage)
            }

            if !model.isDevelopment {
                settingsNote(
                    icon: "sparkles",
                    text: "DI 会在你登录 macOS 后自动启动，并保持灵动岛和菜单栏入口可用。")
            }
        }
    }

    /// Three different sentences, because the fix is different in each case: allow DI,
    /// repair an entry an update left behind, or nothing at all.
    private var accessibilityDescription: String {
        if model.accessibilityTrusted {
            return "已允许。网易云红心只读取和按下“控制”菜单里的“喜欢歌曲”;开启亮度键后,指针在外接屏上时由 DI 接管亮度键"
        }
        if model.accessibilityGrantIsStale {
            return "更新后失效,请在列表里删掉 DI 再重新添加"
        }
        return "网易云红心只读取和按下“控制”菜单里的“喜欢歌曲”;亮度键调外接屏也需要它"
    }

    private var permissionsPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            settingsGroup("音乐波纹与 App 音量") {
                SettingsRow(
                    title: "系统音频",
                    description: model.systemAudioBlocked
                        ? "上次读取没能开始,岛上的波纹会保持安静"
                        : "读取音乐 App 的声音驱动波纹;你调过音量或输出设备的 App 也靠它接管") {
                        Button("打开系统设置") {
                            openSystemSettings(anchor: "Privacy_ScreenCapture")
                        }
                        .buttonStyle(.bordered)
                    }
            }

            settingsGroup("网易云红心与亮度键") {
                SettingsRow(
                    title: "辅助功能",
                    description: accessibilityDescription) {
                        Button("打开系统设置") {
                            openSystemSettings(anchor: "Privacy_Accessibility")
                        }
                        .buttonStyle(.bordered)
                    }
            }

            settingsNote(
                icon: "info.circle",
                text: "DI 不再采集屏幕画面或麦克风。macOS 将系统音频访问归在“屏幕与系统音频录制”权限中，这里只用于音乐波纹和 App 音量。")

            settingsNote(
                icon: "exclamationmark.triangle",
                text: "这两项权限按签名认 App。如果系统设置里明明已经打开、DI 却仍然用不了，请在列表里删掉 DI 再重新添加。")
        }
    }

    private var aboutPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            settingsGroup(DIAppEnvironment.displayName) {
                HStack(spacing: 16) {
                    appIcon(size: 64)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(DIAppEnvironment.displayName)
                            .font(.system(size: 20, weight: .semibold))
                        Text("让刘海真正活起来")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }

            settingsGroup("版本") {
                SettingsRow(title: "版本", description: "") {
                    Text(versionLabel).foregroundStyle(.secondary)
                }
                Divider().padding(.leading, 16)
                SettingsRow(title: "构建", description: "原生 macOS 应用") {
                    Text(model.isDevelopment ? "Development · macOS 15+" : "macOS 15+")
                        .foregroundStyle(.secondary)
                }
            }

            settingsGroup("许可证") {
                SettingsRow(title: "DI 自有代码", description: "GNU GPL-3.0-only") {
                    Text("GPL-3.0-only").foregroundStyle(.secondary)
                }
                Divider().padding(.leading, 16)
                SettingsRow(title: "Folia 舞台", description: "独立的全屏歌词组件") {
                    Text("AGPL-3.0").foregroundStyle(.secondary)
                }
            }

            settingsNote(
                icon: "sparkles",
                text: "DI 以刘海灵动岛为中心，让音乐与后续功能自然地住进刘海。许可证和第三方声明随 App 一起提供。")
        }
    }

    @ViewBuilder
    private func settingsGroup<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)

            VStack(spacing: 0, content: content)
                .background(
                    Color(nsColor: .controlBackgroundColor),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
                }
        }
    }

    private func settingsNote(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    private var versionLabel: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private func appIcon(size: CGFloat) -> some View {
        Group {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
                    .fill(Color.primary.opacity(0.12))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2, style: .continuous))
    }

    private func openSystemSettings(anchor: String) {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
        else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    let description: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 18) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 13))
                if !description.isEmpty {
                    Text(description)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
