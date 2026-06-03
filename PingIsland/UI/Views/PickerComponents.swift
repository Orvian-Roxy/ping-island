import AppKit
import Carbon.HIToolbox
import SwiftUI


struct ShortcutSettingsLine: View {
    let action: GlobalShortcutAction
    @Binding var shortcut: GlobalShortcut?

    var body: some View {
        ShortcutRecorderControl(
            action: action,
            shortcut: $shortcut,
            defaultShortcut: action.defaultShortcut
        )
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ShortcutRecorderControl: View {
    let action: GlobalShortcutAction
    @Binding var shortcut: GlobalShortcut?
    let defaultShortcut: GlobalShortcut?

    @State private var isRecording = false
    @State private var helperTextKey: String?
    @State private var eventMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(appLocalized: action.title)
                        .font(.system(
                            size: SettingsPanelTheme.Typography.rowTitleSize,
                            weight: SettingsPanelTheme.Typography.rowTitleWeight
                        ))
                        .foregroundColor(SettingsPanelTheme.primaryText)

                    Text(appLocalized: action.subtitle)
                        .font(.system(
                            size: SettingsPanelTheme.Typography.rowSubtitleSize,
                            weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                        ))
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 12)

                recordButton
            }

            HStack(alignment: .center, spacing: 8) {
                Text(appLocalized: "当前键位")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(SettingsPanelTheme.tertiaryText)

                if let shortcut {
                    ShortcutVisualLabel(
                        shortcut: shortcut,
                        fontSize: 11,
                        foregroundColor: SettingsPanelTheme.primaryText,
                        keyBackground: Color.black.opacity(0.06),
                        keyBorder: SettingsPanelTheme.cardStroke,
                        keyMinWidth: 24,
                        keyHorizontalPadding: 7,
                        keyVerticalPadding: 5,
                        keyCornerRadius: 10
                    )
                } else {
                    Text(appLocalized: "未设置")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(SettingsPanelTheme.tertiaryText)
                }

                Spacer(minLength: 12)

                if shortcut != nil {
                    Button {
                        shortcut = nil
                        helperTextKey = nil
                        stopRecording()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(ShortcutIconButtonStyle())
                    .help(AppLocalization.string("清空快捷键"))
                    .accessibilityLabel(Text(appLocalized: "清空快捷键"))
                }

                if defaultShortcut != nil {
                    Button {
                        shortcut = defaultShortcut
                        helperTextKey = nil
                        stopRecording()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(ShortcutIconButtonStyle())
                    .help(AppLocalization.string("恢复默认快捷键"))
                    .accessibilityLabel(Text(appLocalized: "恢复默认快捷键"))
                }
            }

            Text(appLocalized: helperTextKey ?? (isRecording ? "录制中，按 Esc 取消，Delete 清空" : "需要同时按下至少一个修饰键"))
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(isRecording ? TerminalColors.green.opacity(0.90) : SettingsPanelTheme.tertiaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDisappear {
            stopRecording()
        }
    }

    private var recordButton: some View {
        Button {
            toggleRecording()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isRecording ? "record.circle.fill" : "keyboard")
                    .font(.system(size: 11, weight: .medium))

                Text(appLocalized: isRecording ? "按下新快捷键" : "点击录制")
                    .font(.system(
                        size: SettingsPanelTheme.Typography.controlSize,
                        weight: SettingsPanelTheme.Typography.controlWeight
                    ))
            }
            .foregroundColor(isRecording ? .black : SettingsPanelTheme.primaryText)
            .padding(.horizontal, SettingsPanelTheme.Metrics.compactButtonHorizontalPadding)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.controlCornerRadius, style: .continuous)
                    .fill(isRecording ? TerminalColors.green.opacity(0.96) : SettingsPanelTheme.softControlBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.controlCornerRadius, style: .continuous)
                    .strokeBorder(
                        isRecording ? TerminalColors.green.opacity(0.9) : SettingsPanelTheme.cardStroke,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(AppLocalization.string(isRecording ? "停止录制快捷键" : "开始录制快捷键"))
        .accessibilityLabel(Text(appLocalized: isRecording ? "停止录制快捷键" : "开始录制快捷键"))
    }

    private func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        helperTextKey = nil
        isRecording = true

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            handleRecording(event)
            return nil
        }
    }

    private func stopRecording() {
        isRecording = false

        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }

    private func handleRecording(_ event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            helperTextKey = nil
            stopRecording()
            return
        }

        if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            shortcut = nil
            helperTextKey = nil
            stopRecording()
            return
        }

        guard let recordedShortcut = GlobalShortcut(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) else {
            helperTextKey = "需要同时按下至少一个修饰键"
            return
        }

        shortcut = recordedShortcut
        helperTextKey = nil
        stopRecording()
    }
}

struct ShortcutIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(SettingsPanelTheme.primaryText.opacity(configuration.isPressed ? 0.76 : 0.88))
            .frame(width: 28, height: 28)
            .background(
                RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarIconCornerRadius, style: .continuous)
                    .fill(configuration.isPressed ? SettingsPanelTheme.softControlPressedBackground : SettingsPanelTheme.softControlBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.sidebarIconCornerRadius, style: .continuous)
                    .strokeBorder(SettingsPanelTheme.cardStroke, lineWidth: 1)
            )
    }
}

struct SubagentVisibilityPicker: View {
    @Binding var mode: SubagentVisibilityMode

    var body: some View {
        Picker("", selection: $mode) {
            ForEach(SubagentVisibilityMode.allCases) { candidate in
                Text(candidate.title).tag(candidate)
            }
        }
        .labelsHidden()
        .accessibilityLabel(Text(appLocalized: "子 Agent 显示"))
        .settingsMenuPicker(width: 168)
    }
}

struct UsageValueModePicker: View {
    @Binding var mode: UsageValueMode

    var body: some View {
        Picker("", selection: $mode) {
            ForEach(UsageValueMode.allCases) { candidate in
                Text(appLocalized: candidate.title).tag(candidate)
            }
        }
        .labelsHidden()
        .accessibilityLabel(Text(appLocalized: "用量显示方式"))
        .settingsMenuPicker(width: 168)
    }
}

struct AutoRoutePromptsIdleDelayPicker: View {
    @Binding var delay: AutoRoutePromptsIdleDelay

    var body: some View {
        Picker("", selection: $delay) {
            ForEach(AutoRoutePromptsIdleDelay.allCases) { candidate in
                Text(appLocalized: candidate.title).tag(candidate)
            }
        }
        .labelsHidden()
        .accessibilityLabel(Text(appLocalized: "静默时长"))
        .settingsMenuPicker(width: 132)
    }
}

struct ClosedNotchTrailingContentPicker: View {
    @Binding var mode: ClosedNotchTrailingContentMode
    let availability: ClosedNotchUsageAvailability

    var body: some View {
        Picker("", selection: $mode) {
            ForEach(ClosedNotchTrailingContentMode.allCases) { candidate in
                Text(appLocalized: candidate.title)
                    .tag(candidate)
                    .disabled(!availability.supports(candidate))
            }
        }
        .labelsHidden()
        .accessibilityLabel(Text(appLocalized: "右侧展示内容"))
        .settingsMenuPicker(width: 190)
    }
}

struct FloatingPetSizeModePicker: View {
    @Binding var mode: FloatingPetSizeMode

    var body: some View {
        Picker("", selection: $mode) {
            ForEach(FloatingPetSizeMode.allCases) { candidate in
                Text(appLocalized: candidate.title).tag(candidate)
            }
        }
        .labelsHidden()
        .accessibilityLabel(Text(appLocalized: "宠物大小"))
        .settingsMenuPicker(width: 132)
        .help(AppLocalization.string(mode.subtitle))
    }
}
