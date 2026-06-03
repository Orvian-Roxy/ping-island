import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

private struct SettingsPanelContentView: View {
    let presentation: SettingsPanelPresentation
    var onClose: (() -> Void)? = nil
    var onMinimize: (() -> Void)? = nil

    @StateObject private var viewModel = SettingsPanelViewModel()
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var screenSelector = ScreenSelector.shared
    @ObservedObject private var updateManager = UpdateManager.shared
    @ObservedObject private var remoteManager = RemoteConnectorManager.shared
    @State private var selectedCategory: SettingsCategory? = .general
    @State private var pendingHookReinstallProfile: ManagedHookClientProfile?
    @State private var pendingHookOptionsRequest: HookInstallOptionsRequest?
    @State private var showingUninstallAllHooksConfirmation = false
    @State private var showingCustomHookInstallSheet = false
    @State private var showingRemoteHostSheet = false
    @State private var remotePasswordPromptRequest: RemotePasswordPromptRequest?
    @State private var showingAnalyticsConsentPrompt = false
    @State private var consecutiveGeneralTapCount = 0
    @State private var isAccessibilityPollingActive = false
    @State private var arePreviewAnimationsActive = false
    @State private var loadingCategory: SettingsCategory?
    @State private var categoryRefreshTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                    .frame(width: sidebarWidth)
                    .frame(maxHeight: .infinity, alignment: .top)

                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.top, contentTopInset)
            .padding(.horizontal, SettingsPanelMetrics.outerPadding)
            .padding(.bottom, SettingsPanelMetrics.outerPadding)
            .frame(
                minWidth: minimumWidth,
                idealWidth: idealWidth,
                maxWidth: maximumWidth,
                minHeight: minimumHeight,
                idealHeight: idealHeight,
                maxHeight: maximumHeight,
                alignment: .topLeading
            )
        }
        .background(panelBackgroundColor)
        .preferredColorScheme(.light)
        .environment(\.mascotAnimationsEnabled, arePreviewAnimationsActive)
        .onAppear {
            viewModel.refreshInitialState()
            let isVisible = presentation == .popover || currentWindow?.isVisible == true
            isAccessibilityPollingActive = isVisible
            arePreviewAnimationsActive = isVisible

            scheduleCategoryRefresh(for: currentCategory)
            showAnalyticsConsentPromptIfNeeded()
        }
        .onDisappear {
            isAccessibilityPollingActive = false
            arePreviewAnimationsActive = false
            categoryRefreshTask?.cancel()
            categoryRefreshTask = nil
            loadingCategory = nil
        }
        .task(id: isAccessibilityPollingActive) {
            guard isAccessibilityPollingActive else { return }

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                viewModel.refreshAccessibilityStatus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsWindowVisibilityDidChange)) { notification in
            guard presentation == .window,
                  let isVisible = notification.userInfo?[SettingsWindowVisibilityNotification.isVisibleKey] as? Bool else {
                return
            }

            isAccessibilityPollingActive = isVisible
            arePreviewAnimationsActive = isVisible
            if isVisible {
                scheduleCategoryRefresh(for: currentCategory)
                showAnalyticsConsentPromptIfNeeded()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .settingsWindowCategorySelectionRequested)) { notification in
            guard presentation == .window,
                  let rawCategory = notification.userInfo?[SettingsWindowCategorySelectionRequest.categoryKey] as? String,
                  let category = SettingsCategory(rawValue: rawCategory) else {
                return
            }

            selectSidebarCategory(category)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            scheduleCategoryRefresh(for: currentCategory)
        }
        .onChange(of: settings.appLanguage) { _, _ in
            viewModel.refreshLocalizedState()
        }
        .alert(
            AppLocalization.string("帮助提升 Ping Island 体验？"),
            isPresented: $showingAnalyticsConsentPrompt
        ) {
            Button(AppLocalization.string("暂不开启"), role: .cancel) {
                settings.analyticsConsentPromptCompleted = true
            }
            Button(AppLocalization.string("同意开启")) {
                settings.analyticsEnabled = true
                settings.analyticsConsentPromptCompleted = true
            }
        } message: {
            Text(appLocalized: "仅发送匿名统计，用于了解启动、功能使用和 Hook 安装成功率。不会包含会话内容、代码、路径或主机信息。")
        }
        .alert(
            "重新安装 Hooks？",
            isPresented: Binding(
                get: { pendingHookReinstallProfile != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingHookReinstallProfile = nil
                    }
                }
            ),
            presenting: pendingHookReinstallProfile
        ) { profile in
            Button("取消", role: .cancel) {}
            Button("重新安装") {
                viewModel.reinstallHooks(for: profile)
                pendingHookReinstallProfile = nil
            }
        } message: { profile in
            Text(verbatim: AppLocalization.format(profile.reinstallDescriptionFormat, profile.title))
        }
        .alert(
            AppLocalization.string("一键卸载所有 Hooks 配置文件？"),
            isPresented: $showingUninstallAllHooksConfirmation
        ) {
            Button(AppLocalization.string("取消"), role: .cancel) {}
            Button(AppLocalization.string("一键卸载所有 Hooks 配置文件"), role: .destructive) {
                viewModel.uninstallAllHooks()
            }
        } message: {
            Text(appLocalized: "这会移除 Island 为所有本机集成写入的托管 Hooks 配置文件，包括自定义配置记录。")
        }
        .sheet(isPresented: $showingCustomHookInstallSheet) {
            CustomHookInstallSheet(viewModel: viewModel) {
                showingCustomHookInstallSheet = false
            }
        }
        .sheet(item: $pendingHookOptionsRequest) { request in
            HookInstallOptionsSheet(
                profile: request.profile,
                mode: request.mode,
                initialSelection: viewModel.currentHookSelection(for: request.profile),
                onConfirm: { selection in
                    switch request.mode {
                    case .install:
                        viewModel.installHooks(for: request.profile, selection: selection)
                    case .edit:
                        viewModel.reinstallHooks(for: request.profile, selection: selection)
                    }
                    pendingHookOptionsRequest = nil
                },
                onDismiss: {
                    pendingHookOptionsRequest = nil
                }
            )
        }
        .sheet(isPresented: $showingRemoteHostSheet) {
            AddRemoteHostSheet(remoteManager: remoteManager) {
                showingRemoteHostSheet = false
            }
        }
        .sheet(item: $remotePasswordPromptRequest) { request in
            RemotePasswordPromptSheet(request: request) { password in
                remotePasswordPromptRequest = nil
                switch request.action {
                case .connect:
                    remoteManager.connect(endpointID: request.endpoint.id, password: password)
                case .uninstallBridge:
                    remoteManager.uninstallBridge(endpointID: request.endpoint.id, password: password)
                }
            } onDismiss: {
                remotePasswordPromptRequest = nil
            }
        }
    }

    private var minimumWidth: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowMinSize.width
        case .popover:
            return SettingsPanelMetrics.popoverSize.width
        }
    }

    private var maximumWidth: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowMaxSize.width
        case .popover:
            return SettingsPanelMetrics.popoverSize.width
        }
    }

    private var idealWidth: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowSize.width
        case .popover:
            return SettingsPanelMetrics.popoverSize.width
        }
    }

    private var minimumHeight: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowMinSize.height
        case .popover:
            return SettingsPanelMetrics.popoverSize.height
        }
    }

    private var maximumHeight: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowMaxSize.height
        case .popover:
            return SettingsPanelMetrics.popoverSize.height
        }
    }

    private var idealHeight: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowSize.height
        case .popover:
            return SettingsPanelMetrics.popoverSize.height
        }
    }

    private var sidebarWidth: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowSidebarWidth
        case .popover:
            return SettingsPanelMetrics.popoverSidebarWidth
        }
    }

    private var panelBackgroundColor: Color {
        SettingsPanelTheme.windowBackground
    }

    private var contentTopInset: CGFloat {
        switch presentation {
        case .window:
            return SettingsPanelMetrics.windowContentTopInset
        case .popover:
            return SettingsPanelMetrics.popoverContentTopInset
        }
    }

    private var sidebarSections: [SettingsSidebarSection] {
        [
            SettingsSidebarSection(
                title: nil,
                categories: visibleCategories(in: [.general, .integration, .display, .sound, .analytics, .mascot])
            ),
            SettingsSidebarSection(
                title: "高级",
                categories: visibleCategories(in: [.shortcuts, .remote, .labs])
            ),
            SettingsSidebarSection(
                title: "Ping Island",
                categories: visibleCategories(in: [.about])
            )
        ].filter { !$0.categories.isEmpty }
    }

    private func visibleCategories(in preferredOrder: [SettingsCategory]) -> [SettingsCategory] {
        let visible = Set(SettingsCategory.visibleCategories(labsUnlocked: settings.labsSettingsUnlocked))
        return preferredOrder.filter { visible.contains($0) }
    }

    private var sidebar: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(sidebarSections) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        if let title = section.title {
                            Text(appLocalized: title)
                                .font(.system(
                                    size: SettingsPanelTheme.Typography.sidebarSectionSize,
                                    weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                                ))
                                .foregroundColor(SettingsPanelTheme.tertiaryText)
                                .padding(.horizontal, 12)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(section.categories) { category in
                                Button {
                                    selectSidebarCategory(category)
                                } label: {
                                    SidebarItemView(
                                        category: category,
                                        isSelected: selectedCategory == category,
                                        showsNoticeDot: category == .integration && viewModel.hasIntegrationNotice
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("settings.sidebar.\(category.rawValue)")
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 16)
        }
        .padding(8)
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 14,
                bottomLeadingRadius: 14,
                bottomTrailingRadius: 0,
                topTrailingRadius: 0,
                style: .continuous
            )
                .fill(SettingsPanelTheme.sidebarBackground)
        )
    }

    @ViewBuilder
    private var detail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 16) {
                categoryHeader

                if loadingCategory == currentCategory {
                    SettingsCategoryLoadingView(category: currentCategory)
                } else {
                    switch currentCategory {
                    case .general:
                        generalContent
                    case .shortcuts:
                        shortcutsContent
                    case .display:
                        displayContent
                    case .mascot:
                        mascotContent
                    case .sound:
                        soundContent
                    case .analytics:
                        analyticsContent
                    case .integration:
                        integrationContent
                    case .remote:
                        remoteContent
                    case .labs:
                        labsContent
                    case .about:
                        aboutContent
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(currentCategory)
        .accessibilityIdentifier("settings.detail.\(currentCategory.rawValue)")
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 14,
                topTrailingRadius: 14,
                style: .continuous
            )
                .fill(SettingsPanelTheme.contentBackground)
        )
    }

    private var categoryHeader: some View {
        Text(appLocalized: currentCategory.title)
            .font(.system(
                size: SettingsPanelTheme.Typography.headerSize,
                weight: SettingsPanelTheme.Typography.headerWeight
            ))
            .foregroundColor(SettingsPanelTheme.primaryText)
    }

    private var currentCategory: SettingsCategory {
        let category = selectedCategory ?? .general
        guard category != .labs || settings.labsSettingsUnlocked else {
            return .general
        }
        return category
    }

    private var currentWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow
    }

    private func selectSidebarCategory(_ category: SettingsCategory) {
        selectedCategory = category

        if !settings.labsSettingsUnlocked, category != .general {
            consecutiveGeneralTapCount = 0
        } else if !settings.labsSettingsUnlocked, category == .general {
            consecutiveGeneralTapCount += 1
        }

        if !settings.labsSettingsUnlocked, consecutiveGeneralTapCount >= 6 {
            settings.labsSettingsUnlocked = true
            selectedCategory = .labs
        }

        scheduleCategoryRefresh(for: category)
    }

    private func showAnalyticsConsentPromptIfNeeded() {
        guard !settings.analyticsConsentPromptCompleted,
              !settings.analyticsEnabled,
              !showingAnalyticsConsentPrompt else {
            return
        }
        showingAnalyticsConsentPrompt = true
    }

    private func scheduleCategoryRefresh(for category: SettingsCategory) {
        categoryRefreshTask?.cancel()
        categoryRefreshTask = nil

        categoryRefreshTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            viewModel.refresh(for: category)
        }
    }

    private var generalContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "系统") {
                SettingsInfoLine(
                    title: "语言",
                    subtitle: "默认跟随系统语言，也可以单独固定为简体中文或 English。"
                ) {
                    appLanguagePicker
                }
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "登录时打开",
                    subtitle: "启动 macOS 后自动显示 Island",
                    isOn: Binding(
                        get: { viewModel.launchAtLogin },
                        set: { viewModel.setLaunchAtLogin($0) }
                    )
                )
                SettingsLineDivider()

                SettingsInfoLine(title: "显示器", subtitle: "选择 Island 所在显示器") {
                    screenPicker
                }
            }

            SettingsSectionCard(title: "行为") {
                SettingsToggleLine(
                    title: "全屏时隐藏",
                    subtitle: "无刘海屏会在全屏时收起到顶部中央触发区；刘海屏会收缩为空白系统刘海，hover 后再展示 Island 内容",
                    isOn: $settings.hideInFullscreen
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "无活跃会话时自动隐藏",
                    subtitle: "当前没有正在运行或需要处理的会话时，自动隐藏 Island",
                    isOn: $settings.autoHideWhenIdle
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "智能抑制",
                    subtitle: "当前正在看终端时，不自动弹出通知面板",
                    isOn: $settings.smartSuppression
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "完成时自动展开会话",
                    subtitle: "消息完成后自动弹出结果面板；关闭后只保留刘海状态提示和提示音",
                    isOn: $settings.autoOpenCompletionPanel
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "上下文压缩时自动展开提醒",
                    subtitle: "上下文压缩后自动弹出提示；关闭后只保留刘海状态提示和提示音",
                    isOn: $settings.autoOpenCompactedNotificationPanel
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "鼠标离开时自动收起",
                    subtitle: "hover 展开的预览面板会在鼠标离开后自动关闭",
                    isOn: $settings.autoCollapseOnLeave
                )
            }

            SettingsSectionCard(title: "应用") {
                SettingsActionLine(
                    title: "退出应用",
                    subtitle: "立即关闭 Island"
                ) {
                    NSApplication.shared.terminate(nil)
                } accessory: {
                    Image(systemName: "power")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                }
            }
        }
    }

    private var displayContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "显示器") {
                SettingsInfoLine(
                    title: "当前显示器",
                    subtitle: "切换后会重新挂载 Island 窗口位置"
                ) {
                    screenPicker
                }
                SettingsLineDivider()

                if let selectedScreen = screenSelector.selectedScreen {
                    SettingsValueLine(
                        title: "当前输出",
                        value: selectedScreen.localizedName
                    )
                }
            }

            SettingsSectionCard(title: "面板") {
                IslandSurfaceModeSelector(mode: $settings.surfaceMode)
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "默认宠物形象",
                    subtitle: "设置展示模式示意图。"
                ) {
                    // Mascot folder is configured in 宠物 tab
                }

                if settings.surfaceMode == .notch {
                    SettingsLineDivider()
                    SettingsInfoLine(
                        title: "刘海拖拽引导",
                        subtitle: "重新演示老用户首次打开新版本时看到的刘海拖拽提示。"
                    ) {
                        HookManagementButton(
                            title: "重新演示",
                            tint: SettingsCategory.display.tint,
                            action: replayNotchDetachmentHint
                        )
                    }
                    SettingsLineDivider()
                    NotchDisplayModeSelector(mode: $settings.notchDisplayMode)
                    SettingsLineDivider()
                    SettingsInfoLine(
                        title: "右侧展示内容",
                        subtitle: "默认显示会话数量；检测到 Claude Code 或 Codex 的 7d 用量后，可改为展示其中一个客户端的 Token 剩余额度。"
                    ) {
                        ClosedNotchTrailingContentPicker(
                            mode: Binding(
                                get: { settings.closedNotchTrailingContentMode },
                                set: { settings.closedNotchTrailingContentMode = $0 }
                            ),
                            availability: viewModel.closedNotchUsageAvailability
                        )
                    }
                } else {
                    SettingsLineDivider()
                    FloatingPetPlacementInfoCard()
                    SettingsLineDivider()
                    SettingsInfoLine(
                        title: "宠物大小",
                        subtitle: "自动模式会根据当前显示器分辨率调整；也可以固定为标准尺寸或始终放大。"
                    ) {
                        FloatingPetSizeModePicker(mode: $settings.floatingPetSizeMode)
                    }
                }
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "显示代理活动详情",
                    subtitle: "在会话列表和 hover 预览里展示工具调用、思考与更细的状态描述",
                    isOn: $settings.showAgentDetail
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "显示用量",
                    subtitle: "在展开面板顶部显示 Claude 与 Codex 的限额占用率和重置时间",
                    isOn: $settings.showUsage
                )
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "用量显示方式",
                    subtitle: "切换显示已用量或剩余量；Claude 与 Codex 共用这组设置"
                ) {
                    UsageValueModePicker(
                        mode: Binding(
                            get: { settings.usageValueMode },
                            set: { settings.usageValueMode = $0 }
                        )
                    )
                    .disabled(!settings.showUsage)
                }
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "子 Agent 显示",
                    subtitle: "控制主列表里是否在主 Agent 下展示明确的子 Agent；当前会影响 Codex、Qoder 等带子会话的客户端"
                ) {
                    SubagentVisibilityPicker(
                        mode: Binding(
                            get: { settings.subagentVisibilityMode },
                            set: { settings.subagentVisibilityMode = $0 }
                        )
                    )
                }
                SettingsLineDivider()

                SettingsSliderLine(
                    title: "内容字号",
                    subtitle: "调整会话列表、hover 预览和结果视图的文字大小",
                    value: $settings.contentFontSize,
                    range: 11...17,
                    step: 1,
                    format: { "\($0.formatted(.number.precision(.fractionLength(0)))) pt" }
                )
                SettingsLineDivider()

                SettingsSliderLine(
                    title: "最大面板高度",
                    subtitle: "控制聊天面板和 hover 预览的最大展开高度",
                    value: $settings.maxPanelHeight,
                    range: 480...700,
                    step: 10,
                    format: { "\($0.formatted(.number.precision(.fractionLength(0)))) pt" }
                )
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "设置面板大小",
                    subtitle: "将设置面板恢复到默认宽高，适合窗口被拉大或缩小时快速回到推荐布局。"
                ) {
                    HookManagementButton(
                        title: "重置",
                        tint: SettingsCategory.display.tint,
                        action: resetSettingsPanelSize
                    )
                }
            }
        }
    }

    private func resetSettingsPanelSize() {
        guard presentation == .window else { return }
        SettingsWindowLayout.resetContentSize(of: currentWindow)
    }

    private func replayNotchDetachmentHint() {
        AppSettings.notchDetachmentHintPending = true
        AppSettings.floatingPetSettingsHintPending = true
        onClose?()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NotificationCenter.default.post(name: .pingIslandPresentNotchDetachmentHint, object: nil)
        }
    }

    private func replayFirstRunOnboardingDemo() {
        SettingsWindowController.shared.dismiss()
        AppSettings.notchDetachmentHintPending = false
        AppSettings.floatingPetSettingsHintPending = false

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            PresentationModeWelcomeWindowController.shared.present { selectedMode in
                AppSettings.surfaceMode = selectedMode
                AppSettings.presentationModeOnboardingPending = false
                AppSettings.notchDetachmentHintPending = false
                AppSettings.floatingPetSettingsHintPending = false

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                    HookWalkthroughDemoRunner.shared.start()
                }
            }
        }
    }

    private var shortcutsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "全局快捷键") {
                ShortcutSettingsLine(
                    action: .openSessionList,
                    shortcut: shortcutBinding(for: .openSessionList)
                )
            }

            SettingsSectionCard(title: "说明") {
                SettingsInfoLine(
                    title: "默认键位",
                    subtitle: "默认使用 Option + J 打开活跃会话，Option + L 展开会话列表。"
                ) {
                    EmptyView()
                }
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "录制规则",
                    subtitle: "录制状态下直接按新组合键即可；清空会关闭对应全局快捷键，重置按钮才会恢复默认。"
                ) {
                    EmptyView()
                }
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "列表键盘操作",
                    subtitle: "呼出会话列表后，可用 ↑ / ↓ 选中会话，按 Enter 打开对应窗口。"
                ) {
                    EmptyView()
                }
            }
        }
    }

    private var mascotContent: some View {
        MascotSettingsView()
    }

    private var soundContent: some View {
        SoundSettingsContent()
    }

    private var analyticsContent: some View {
        AgentUsageAnalyticsContent()
    }

    private var integrationContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "审批与提问") {
                SettingsToggleLine(
                    title: "保留终端中的提问与审批",
                    subtitle: "开启后 Ping Island 不再代答 Claude / Codex 等的工具审批和 AskUserQuestion，所有提问保留在终端中处理；状态指示仍会显示。",
                    isOn: $settings.routePromptsToTerminal
                )
                SettingsLineDivider()

                SettingsToggleLine(
                    title: "空闲时自动保留到终端",
                    subtitle: "键盘和鼠标静默达到设定时长后临时开启上方策略；恢复活跃后回到手动设置。",
                    isOn: $settings.autoRoutePromptsToTerminalWhenIdleEnabled
                )
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "静默时长",
                    subtitle: settings.idleAutoRoutePromptsToTerminalActive
                        ? "当前已进入空闲保护，后续新审批和提问会保留在终端。"
                        : "达到该时长后自动进入空闲保护。"
                ) {
                    AutoRoutePromptsIdleDelayPicker(delay: $settings.autoRoutePromptsIdleDelay)
                        .disabled(!settings.autoRoutePromptsToTerminalWhenIdleEnabled)
                        .opacity(settings.autoRoutePromptsToTerminalWhenIdleEnabled ? 1 : 0.45)
                }
            }

#if APP_STORE
            SettingsSectionCard(title: "App Store 沙箱") {
                SettingsInfoLine(
                    title: "需要手动授权目录",
                    subtitle: "App Store 版本不会默认写入 ~/.claude、~/.codex 等配置。安装或重装 Hooks 时，请在系统弹窗中授权用户主目录。"
                ) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(TerminalColors.amber)
                }

                SettingsLineDivider()

                SettingsInfoLine(
                    title: "Bridge 链路自检",
                    subtitle: viewModel.bridgeHealthStatus.message
                ) {
                    HStack(spacing: 10) {
                        Text(appLocalized: viewModel.bridgeHealthStatus.isHealthy ? "正常" : "异常")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(viewModel.bridgeHealthStatus.isHealthy ? TerminalColors.green : TerminalColors.amber)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                Capsule(style: .continuous)
                                    .fill((viewModel.bridgeHealthStatus.isHealthy ? TerminalColors.green : TerminalColors.amber).opacity(0.16))
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder((viewModel.bridgeHealthStatus.isHealthy ? TerminalColors.green : TerminalColors.amber).opacity(0.28), lineWidth: 1)
                            )

                        HookManagementButton(
                            title: "重新检测",
                            tint: TerminalColors.blue,
                            action: {
                                viewModel.refreshBridgeHealthStatus()
                            }
                        )
                    }
                }
            }
#endif

            let hookProfiles = viewModel.visibleHookProfiles
            if !hookProfiles.isEmpty {
                SettingsSectionCard(title: "CLI Hooks") {
                    let profiles = hookProfiles
                    ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                        HookManagementLine(
                            profile: profile,
                            isInstalled: viewModel.isHookInstalled(profile),
                            isReinstalling: viewModel.isReinstallingHooks(for: profile),
                            reinstallFeedback: viewModel.hookReinstallFeedback(for: profile),
                            noticeMessage: viewModel.hookNotice(for: profile),
                            supportsEventSelection: profile.supportsEventSelection,
                            installAction: {
                                if profile.supportsEventSelection {
                                    pendingHookOptionsRequest = HookInstallOptionsRequest(
                                        profile: profile,
                                        mode: .install
                                    )
                                } else {
                                    viewModel.installHooks(for: profile)
                                }
                            },
                            configureAction: {
                                pendingHookOptionsRequest = HookInstallOptionsRequest(
                                    profile: profile,
                                    mode: .edit
                                )
                            },
                            openConfigurationDirectoryAction: {
                                viewModel.openHookConfigurationDirectory(for: profile)
                            },
                            reinstallAction: { pendingHookReinstallProfile = profile },
                            uninstallAction: { viewModel.uninstallHooks(for: profile) }
                        )

                        if index < profiles.count - 1
                            || !viewModel.customHookInstallations.isEmpty {
                            SettingsLineDivider()
                        }
                    }

                    let customInstallations = viewModel.customHookInstallations
                    ForEach(Array(customInstallations.enumerated()), id: \.element.id) { index, installation in
                        CustomHookInstallationLine(
                            installation: installation,
                            uninstallAction: { viewModel.uninstallCustomHook(id: installation.id) }
                        )

                        if index < customInstallations.count - 1 {
                            SettingsLineDivider()
                        }
                    }

                    SettingsLineDivider()

                    HStack {
                        Spacer()
                        Button(action: { showingCustomHookInstallSheet = true }) {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                Text(appLocalized: "添加自定义配置")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    .padding(.vertical, 12)
                }
            }

            let ideProfiles = viewModel.visibleIDEExtensionProfiles
            if !ideProfiles.isEmpty {
                SettingsSectionCard(title: "IDE 扩展") {
                    let profiles = ideProfiles
                    ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                        IDEExtensionManagementLine(
                            profile: profile,
                            isInstalled: viewModel.isIDEExtensionInstalled(profile),
                            installAction: { viewModel.installIDEExtension(for: profile) },
                            reinstallAction: { viewModel.reinstallIDEExtension(for: profile) },
                            authorizeAction: { viewModel.authorizeIDEExtension(for: profile) },
                            uninstallAction: { viewModel.uninstallIDEExtension(for: profile) }
                        )

                        if index < profiles.count - 1 {
                            SettingsLineDivider()
                        }
                    }
                }
            }

            SettingsSectionCard(title: "演示") {
                SettingsActionLine(
                    title: "重新体验首次引导",
                    subtitle: "手动打开形态选择引导；选择刘海屏或独立悬浮宠物后，会继续进入 Hooks 演示。"
                ) {
                    replayFirstRunOnboardingDemo()
                } accessory: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(SettingsCategory.integration.tint.opacity(0.95))
                }
                SettingsLineDivider()

                SettingsActionLine(
                    title: "体验 Hooks 演示",
                    subtitle: "启动一轮可交互案例：干净桌面背景、审批提交、处理完成、完成提醒。顶部 Island 与独立悬浮宠物都支持。"
                ) {
                    SettingsWindowController.shared.dismiss()
                    HookWalkthroughDemoRunner.shared.start()
                } accessory: {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(TerminalColors.blue.opacity(0.95))
                }
            }

#if !APP_STORE
            SettingsSectionCard(title: "系统权限") {
                SettingsStatusLine(
                    title: "辅助功能",
                    subtitle: viewModel.accessibilityEnabled ? "已授权，可进行窗口聚焦与前台检测" : "未授权，部分自动聚焦能力不可用",
                    status: viewModel.accessibilityEnabled ? "已开启" : "待开启",
                    statusColor: viewModel.accessibilityEnabled ? TerminalColors.green : TerminalColors.amber
                ) {
                    if !viewModel.accessibilityEnabled {
                        viewModel.openAccessibilitySettings()
                    }
                }
            }
#endif

            Button(action: { showingUninstallAllHooksConfirmation = true }) {
                HStack(spacing: 7) {
                    Image(systemName: "trash")
                        .font(.system(size: 12, weight: .semibold))
                    Text(appLocalized: "一键卸载所有 Hooks 配置文件")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundColor(TerminalColors.red)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(appLocalized: "一键卸载所有 Hooks 配置文件"))
        }
    }

    private var labsContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "实验室") {
                LabsEmptyStateView()
            }
        }
    }

    private var aboutContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "应用信息") {
                SettingsValueLine(title: "版本", value: appVersion)
                SettingsLineDivider()
                SettingsValueLine(title: "构建", value: appBuild)
                SettingsLineDivider()
                SettingsValueLine(title: "安装时间", value: versionMetadata)
                SettingsLineDivider()
                SettingsValueLine(title: "之前版本", value: previousVersion)
            }

            SettingsSectionCard(title: "隐私与分析") {
                SettingsToggleLine(
                    title: "匿名使用统计",
                    subtitle: "匿名统计启动、功能使用、Hook 安装和会话状态；不包含内容、代码、路径或主机信息。",
                    isOn: $settings.analyticsEnabled
                )
                SettingsLineDivider()
                SettingsInfoLine(
                    title: "采集范围",
                    subtitle: "未同意前不上传；开启后有每日上限，可随时关闭。"
                ) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                }
            }

            SettingsSectionCard(title: "更新") {
                SettingsToggleLine(
                    title: "自动检查更新",
                    subtitle: "启动时和空闲时自动检查、下载并安装更新；关闭后仅在手动检查时更新",
                    isOn: $settings.automaticUpdateChecksEnabled
                )
                SettingsLineDivider()

                SettingsActionLine(
                    title: updateTitle,
                    subtitle: updateSubtitle
                ) {
                    handleUpdateAction()
                } accessory: {
                    updateAccessory
                }

                if updateManager.canShowReleaseNotes {
                    SettingsLineDivider()

                    SettingsActionLine(
                        title: updateManager.releaseNotesActionTitle,
                        subtitle: updateManager.releaseNotesActionSubtitle
                    ) {
                        updateManager.showReleaseNotes()
                    } accessory: {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                    }
                }
            }

            SettingsSectionCard(title: "链接") {
                SettingsActionLine(title: "GitHub", subtitle: "打开 Issues 页面反馈问题") {
                    if let url = URL(string: "https://github.com/erha19/ping-island/issues") {
                        NSWorkspace.shared.open(url)
                    }
                } accessory: {
                    Image(systemName: "arrow.up.right.square")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                }

                SettingsLineDivider()

                SettingsActionLine(
                    title: "导出诊断日志",
                    subtitle: viewModel.logExportStatus
                ) {
                    viewModel.exportLogs()
                } accessory: {
                    if viewModel.isExportingLogs {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white.opacity(0.8))
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                    }
                }
            }
        }
    }

    private var remoteContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "远程主机") {
                if remoteManager.endpoints.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(appLocalized: "还没有添加任何远程主机")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(SettingsPanelTheme.primaryText)
                        Text(appLocalized: "添加后，Island 会通过 SSH 安装远程 bridge、改写远程 hooks，并建立一个双向转发通道。")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 18)
                    .padding(.bottom, 8)
                } else {
                    let endpoints = remoteManager.endpoints
                    ForEach(Array(endpoints.enumerated()), id: \.element.id) { index, endpoint in
                        RemoteHostManagementLine(
                            endpoint: endpoint,
                            runtimeState: remoteManager.runtimeStates[endpoint.id] ?? RemoteEndpointRuntimeState(),
                            hasReusablePassword: remoteManager.hasReusablePassword(for: endpoint.id),
                            connectAction: { password in
                                remoteManager.connect(endpointID: endpoint.id, password: password)
                            },
                            requestConnectPasswordAction: {
                                remotePasswordPromptRequest = RemotePasswordPromptRequest(
                                    endpoint: endpoint,
                                    action: .connect
                                )
                            },
                            disconnectAction: { remoteManager.disconnect(endpointID: endpoint.id) },
                            uninstallAction: { password in
                                remoteManager.uninstallBridge(endpointID: endpoint.id, password: password)
                            },
                            requestUninstallPasswordAction: {
                                remotePasswordPromptRequest = RemotePasswordPromptRequest(
                                    endpoint: endpoint,
                                    action: .uninstallBridge
                                )
                            },
                            removeAction: { remoteManager.removeEndpoint(id: endpoint.id) }
                        )

                        if index < endpoints.count - 1 {
                            SettingsLineDivider()
                        }
                    }
                }

                SettingsLineDivider()

                HStack {
                    Spacer()
                    Button(action: { showingRemoteHostSheet = true }) {
                        HStack(spacing: 6) {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text(appLocalized: "添加远程主机")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.vertical, 12)
            }

            VStack(alignment: .leading, spacing: 12) {
                Text(appLocalized: "说明")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(SettingsPanelTheme.primaryText)

                VStack(alignment: .leading, spacing: 10) {
                    Text(appLocalized: "添加远程主机后，Island 会通过 SSH 检查环境、安装远程 bridge，并配置 Hooks。")
                    Text(appLocalized: "连接成功后，远程会话会回传到本机显示；如果密码连接失败，需要重新输入密码。")
                    Text(appLocalized: "如果不再需要远端集成，可在这里直接卸载 bridge；这会删除远端 `~/.ping-island` 并撤回 Island 托管的 hooks。")
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(SettingsPanelTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var screenPicker: some View {
        Picker("显示器", selection: screenSelectionBinding) {
            Text(appLocalized: "自动").tag("automatic")
            ForEach(screenSelector.availableScreens, id: \.self) { screen in
                Text(screen.localizedName).tag(screenToken(for: screen))
            }
        }
        .labelsHidden()
        .settingsMenuPicker(width: 168)
    }

    private var appLanguagePicker: some View {
        Picker("语言", selection: $settings.appLanguage) {
            ForEach(AppLanguage.allCases) { language in
                Text(appLocalized: language.title).tag(language)
            }
        }
        .labelsHidden()
        .settingsMenuPicker(width: 168)
    }

    private var screenSelectionBinding: Binding<String> {
        Binding(
            get: {
                if screenSelector.selectionMode == .automatic {
                    return "automatic"
                }
                if let selected = screenSelector.selectedScreen {
                    return screenToken(for: selected)
                }
                return "automatic"
            },
            set: { token in
                if token == "automatic" {
                    screenSelector.selectAutomatic()
                } else if let screen = screenSelector.availableScreens.first(where: { screenToken(for: $0) == token }) {
                    screenSelector.selectScreen(screen)
                }
                NotificationCenter.default.post(
                    name: NSApplication.didChangeScreenParametersNotification,
                    object: nil
                )
            }
        )
    }

    private func shortcutBinding(for action: GlobalShortcutAction) -> Binding<GlobalShortcut?> {
        Binding(
            get: { settings.shortcut(for: action) },
            set: { settings.setShortcut($0, for: action) }
        )
    }

    private func screenToken(for screen: NSScreen) -> String {
        let identifier = ScreenIdentifier(screen: screen)
        return "\(identifier.displayID ?? 0)-\(identifier.localizedName)"
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    private var versionMetadata: String {
        guard let metadata = HookInstaller.getVersionMetadata(),
              let installedAt = metadata["installedAt"] as? String else {
            return AppLocalization.string("首次安装")
        }

        // Format the date
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: installedAt) {
            let displayFormatter = DateFormatter()
            displayFormatter.dateStyle = .medium
            displayFormatter.timeStyle = .short
            return displayFormatter.string(from: date)
        }

        return installedAt
    }

    private var previousVersion: String {
        guard let metadata = HookInstaller.getVersionMetadata(),
              let previous = metadata["previousVersion"] as? String,
              !previous.isEmpty else {
            return AppLocalization.string("无")
        }
        return previous
    }

    private var updateTitle: String {
        switch updateManager.state {
        case .idle, .upToDate:
            return AppLocalization.string("检查更新")
        case .checking:
            return AppLocalization.string("检查中...")
        case .found, .downloading, .extracting, .readyToInstall, .installing:
            return AppLocalization.string("静默更新中")
        case .error:
            return AppLocalization.string("重试更新")
        }
    }

    private var updateSubtitle: String {
        switch updateManager.state {
        case .idle:
            return updateManager.isConfigured
                ? AppLocalization.string(
                    settings.automaticUpdateChecksEnabled
                        ? "启动时和空闲时自动检查、下载并安装更新"
                        : "自动更新已关闭，可随时手动检查"
                )
                : updateManager.configurationStatus.message
        case .upToDate:
            return AppLocalization.string("当前已经是最新版本")
        case .checking:
            return AppLocalization.string("正在后台检查更新")
        case .found(let version, _):
            return AppLocalization.format("发现新版本 v%@，将静默下载并安装", version)
        case .downloading:
            return AppLocalization.string("正在后台下载更新")
        case .extracting:
            return AppLocalization.string("正在准备安装更新")
        case .readyToInstall(let version):
            return AppLocalization.format("v%@ 已就绪，空闲时自动重启安装", version)
        case .installing:
            return AppLocalization.string("正在静默安装并重启")
        case .error:
            return AppLocalization.string("后台更新失败，点击后重新检查")
        }
    }

    @ViewBuilder
    private var updateAccessory: some View {
        switch updateManager.state {
        case .checking, .downloading, .extracting, .installing:
            ProgressView()
                .controlSize(.small)
        case .upToDate:
            Text(appLocalized: "最新")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(TerminalColors.green)
        case .found(let version, _), .readyToInstall(let version):
            Text("v\(version)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(TerminalColors.green)
        case .idle, .error:
            Image(systemName: "arrow.right.circle.fill")
                .font(.system(size: 18))
                .foregroundColor(SettingsPanelTheme.secondaryText)
        }
    }

    private func handleUpdateAction() {
        switch updateManager.state {
        case .idle, .upToDate, .error:
            updateManager.checkForUpdates()
        case .checking, .found, .downloading, .extracting, .readyToInstall, .installing:
            break
        }
    }
}

struct SettingsWindowView: View {
    var onClose: (() -> Void)? = nil
    var onMinimize: (() -> Void)? = nil

    var body: some View {
        AppLocalizedRootView {
            SettingsPanelContentView(
                presentation: .window,
                onClose: onClose,
                onMinimize: onMinimize
            )
            .accessibilityIdentifier("settings.root")
        }
    }
}

struct NotchSettingsPopoverView: View {
    var body: some View {
        AppLocalizedRootView {
            SettingsPanelContentView(presentation: .popover)
                .frame(width: SettingsPanelMetrics.popoverSize.width, height: SettingsPanelMetrics.popoverSize.height)
        }
    }
}

private struct SidebarItemView: View {
    let category: SettingsCategory
    let isSelected: Bool
    var showsNoticeDot: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: category.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarIconCornerRadius, style: .continuous)
                            .fill(category.tint)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarIconCornerRadius, style: .continuous))

                if showsNoticeDot {
                    Circle()
                        .fill(TerminalColors.amber)
                        .frame(width: 7, height: 7)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.black.opacity(0.42), lineWidth: 1)
                        )
                        .offset(x: 2, y: -2)
                        .accessibilityLabel("有需要注意的集成提示")
                }
            }

            Text(appLocalized: category.title)
                .font(.system(
                    size: SettingsPanelTheme.Typography.sidebarTitleSize,
                    weight: SettingsPanelTheme.Typography.rowTitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.primaryText)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarSelectionCornerRadius, style: .continuous)
                .fill(isSelected ? SettingsPanelTheme.selectedRowBackground : Color.clear)
        )
        .contentShape(RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarSelectionCornerRadius, style: .continuous))
    }
}

