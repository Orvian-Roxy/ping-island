import SwiftUI

struct SettingsDisplayTab: View {
    @ObservedObject var settings: AppSettingsStore
    @ObservedObject var screenSelector: ScreenSelector
    @ObservedObject var viewModel: SettingsPanelViewModel
    let presentation: SettingsPanelPresentation
    let resetPanelSize: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPanelMetrics.settingsSectionSpacing) {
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

                if settings.surfaceMode == .notch {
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
                    subtitle: "控制展开面板的最大高度",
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
                        action: resetPanelSize
                    )
                }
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

    private func screenToken(for screen: NSScreen) -> String {
        let identifier = ScreenIdentifier(screen: screen)
        return "\(identifier.displayID ?? 0)-\(identifier.localizedName)"
    }
}
