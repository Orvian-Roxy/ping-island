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
        ZStack(alignment: .topLeading) {
            sidebar
                .frame(width: sidebarWidth)
                .frame(maxHeight: .infinity, alignment: .top)

            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, sidebarWidth)

            WindowDragHandle()
                .frame(height: 28)
                .frame(maxWidth: .infinity)
        }
        .ignoresSafeArea(.container, edges: .top)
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
        return GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(SettingsPanelTheme.sidebarBackground)
                    .padding(.top, SettingsPanelMetrics.sidebarOuterTopPadding)
                    .padding(.horizontal, SettingsPanelMetrics.sidebarOuterHorizontalPadding)
                    .padding(.bottom, SettingsPanelMetrics.sidebarOuterBottomPadding)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: SettingsPanelMetrics.sidebarSectionSpacing) {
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

                                VStack(alignment: .leading, spacing: SettingsPanelMetrics.sidebarItemSpacing) {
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
                    .padding(.top, SettingsPanelMetrics.sidebarContentTopPadding)
                    .padding(.horizontal, SettingsPanelMetrics.sidebarContentHorizontalPadding)
                    .padding(.bottom, SettingsPanelMetrics.sidebarContentBottomPadding)
                    .frame(minHeight: proxy.size.height, alignment: .topLeading)
                }
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                categoryHeader
                    .padding(.bottom, SettingsPanelMetrics.detailHeaderBottomPadding)

                if loadingCategory == currentCategory {
                    SettingsCategoryLoadingView(category: currentCategory)
                } else if currentCategory == .general {
                    SettingsGeneralTab(
                        viewModel: viewModel,
                        settings: settings,
                        screenSelector: screenSelector,
                        presentation: presentation,
                        onClose: onClose
                    )
                } else if currentCategory == .shortcuts {
                    SettingsShortcutsTab(settings: settings)
                } else if currentCategory == .display {
                    SettingsDisplayTab(
                        settings: settings,
                        screenSelector: screenSelector,
                        viewModel: viewModel,
                        presentation: presentation,
                        resetPanelSize: resetSettingsPanelSize
                    )
                } else if currentCategory == .mascot {
                    MascotSettingsView()
                } else if currentCategory == .sound {
                    SoundSettingsContent()
                } else if currentCategory == .analytics {
                    AgentUsageAnalyticsContent()
                } else if currentCategory == .integration {
                    SettingsIntegrationTab(
                        viewModel: viewModel,
                        settings: settings,
                        pendingHookReinstallProfile: $pendingHookReinstallProfile,
                        pendingHookOptionsRequest: $pendingHookOptionsRequest,
                        showingUninstallAllHooksConfirmation: $showingUninstallAllHooksConfirmation,
                        showingCustomHookInstallSheet: $showingCustomHookInstallSheet
                    )
                } else if currentCategory == .remote {
                    SettingsRemoteTab(
                        remoteManager: remoteManager,
                        showingRemoteHostSheet: $showingRemoteHostSheet,
                        remotePasswordPromptRequest: $remotePasswordPromptRequest
                    )
                } else if currentCategory == .labs {
                    SettingsLabsTab()
                } else if currentCategory == .about {
                    SettingsAboutTab(
                        viewModel: viewModel,
                        settings: settings,
                        updateManager: updateManager
                    )
                }
            }
            .padding(.horizontal, SettingsPanelMetrics.detailHorizontalPadding)
            .padding(.top, SettingsPanelMetrics.detailTopPadding)
            .padding(.bottom, SettingsPanelMetrics.detailBottomPadding)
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
        HStack(spacing: 10) {
            Image(systemName: currentCategory.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarIconCornerRadius, style: .continuous)
                        .fill(currentCategory.tint)
                )
                .clipShape(RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarIconCornerRadius, style: .continuous))

            Text(appLocalized: currentCategory.title)
                .font(.system(
                    size: SettingsPanelTheme.Typography.headerSize,
                    weight: SettingsPanelTheme.Typography.headerWeight
                ))
                .foregroundColor(SettingsPanelTheme.primaryText)
        }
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

    private func resetSettingsPanelSize() {
        guard presentation == .window else { return }
        SettingsWindowLayout.resetContentSize(of: currentWindow)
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

// MARK: - Window Drag Handle

private struct WindowDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> DragHandleNSView {
        DragHandleNSView()
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {}
}

private class DragHandleNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
