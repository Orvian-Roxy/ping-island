import SwiftUI

// MARK: - Main Content

struct SoundSettingsContent: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var soundPacks = SoundPackCatalog.shared

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPanelMetrics.settingsSectionSpacing) {
            SettingsSectionCard(title: "通知") {
                SettingsToggleLine(
                    title: "启用提示音",
                    subtitle: "不同阶段可分别播放不同音效，适用于 Claude、Codex 等会话。",
                    isOn: $settings.soundEnabled
                )
                SettingsLineDivider()

                SettingsInfoLine(
                    title: "声音模式",
                    subtitle: "系统音适合快速配置；主题包兼容 OpenPeon / CESP 格式。"
                ) {
                    soundThemeModePicker
                }
                SettingsLineDivider()

                SettingsSliderLine(
                    title: "音量",
                    subtitle: "控制 Island 播放提示音时的音量大小",
                    value: $settings.soundVolume,
                    range: 0...1,
                    step: 0.05,
                    format: { "\(Int(($0 * 100).rounded()))%" },
                    showsTickMarks: true
                )
            }

            if settings.soundThemeMode == .builtIn {
                SoundEventSection(title: "阶段音效") {
                    ForEach(Array(NotificationEvent.allCases.enumerated()), id: \.element.id) { index, event in
                        SoundEventSettingsLine(
                            event: event,
                            isEnabled: soundEnabledBinding(for: event),
                            selectedSound: soundBinding(for: event)
                        ) {
                            AppSettings.playSound(for: event)
                        }

                        if index < NotificationEvent.allCases.count - 1 {
                            SettingsLineDivider()
                        }
                    }
                }
            } else if settings.soundThemeMode == .island8Bit {
                SoundEventSection(title: "阶段音效") {
                    // Client startup sound (inline, no icon)
                    SoundStartupLine {
                        AppSettings.playClientStartupSound()
                    }

                    ForEach(Array(NotificationEvent.allCases.enumerated()), id: \.element.id) { index, event in
                        SettingsLineDivider()

                        BundledSoundEventLine(
                            event: event,
                            isEnabled: soundEnabledBinding(for: event),
                            selectedSound: bundledSoundBinding(for: event)
                        ) {
                            AppSettings.playSound(for: event)
                        }
                    }
                }
            } else {
                SettingsSectionCard(title: "主题音效包") {
                    SoundPackSourceInfoLine {
                        soundPackPicker
                    }

                    SoundPackImportActionLine {
                        if soundPacks.importPack(), soundPacks.pack(for: settings.selectedSoundPackPath) == nil {
                            settings.selectedSoundPackPath = soundPacks.availablePacks.first?.rootURL.path ?? ""
                        }
                    } accessory: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                    }

                    if soundPacks.availablePacks.isEmpty {
                        SettingsValueLine(title: "可用主题包", value: "未发现")
                    } else {
                        SettingsValueLine(title: "可用主题包", value: "\(soundPacks.availablePacks.count)")
                    }
                }

                SoundEventSection(title: "阶段映射") {
                    ForEach(Array(NotificationEvent.allCases.enumerated()), id: \.element.id) { index, event in
                        SoundPackEventLine(
                            event: event,
                            isEnabled: Binding(
                                get: { AppSettings.isSoundEnabled(for: event) },
                                set: { AppSettings.setSoundEnabled($0, for: event) }
                            )
                        ) {
                            AppSettings.playSound(for: event)
                        }

                        if index < NotificationEvent.allCases.count - 1 {
                            SettingsLineDivider()
                        }
                    }
                }
            }
        }
        .onAppear {
            ensureValidSelectedSoundPack()
        }
        .onChange(of: soundPacks.availablePacks) { _, _ in
            ensureValidSelectedSoundPack()
        }
        .onChange(of: settings.soundThemeMode) { _, _ in
            ensureValidSelectedSoundPack()
        }
    }

    private var soundThemeModePicker: some View {
        Picker("声音模式", selection: $settings.soundThemeMode) {
            ForEach(SoundThemeMode.allCases) { mode in
                Text(appLocalized: mode.title).tag(mode)
            }
        }
        .labelsHidden()
        .settingsMenuPicker(width: 168)
    }

    private var soundPackPicker: some View {
        Picker("主题包", selection: $settings.selectedSoundPackPath) {
            if soundPacks.availablePacks.isEmpty {
                Text(appLocalized: "未发现").tag("")
            } else {
                ForEach(soundPacks.availablePacks) { pack in
                    Text(pack.displayName).tag(pack.rootURL.path)
                }
            }
        }
        .labelsHidden()
        .settingsMenuPicker(width: 204)
    }

    private func soundEnabledBinding(for event: NotificationEvent) -> Binding<Bool> {
        switch event {
        case .processingStarted:
            return $settings.processingStartSoundEnabled
        case .attentionRequired:
            return $settings.attentionRequiredSoundEnabled
        case .taskCompleted:
            return $settings.taskCompletedSoundEnabled
        case .taskError:
            return $settings.taskErrorSoundEnabled
        case .resourceLimit:
            return $settings.resourceLimitSoundEnabled
        }
    }

    private func soundBinding(for event: NotificationEvent) -> Binding<NotificationSound> {
        switch event {
        case .processingStarted:
            return $settings.processingStartSound
        case .attentionRequired:
            return $settings.attentionRequiredSound
        case .taskCompleted:
            return $settings.taskCompletedSound
        case .taskError:
            return $settings.taskErrorSound
        case .resourceLimit:
            return $settings.resourceLimitSound
        }
    }

    private func bundledSoundBinding(for event: NotificationEvent) -> Binding<Island8BitSound> {
        switch event {
        case .processingStarted:
            return $settings.island8BitProcessingStartSound
        case .attentionRequired:
            return $settings.island8BitAttentionRequiredSound
        case .taskCompleted:
            return $settings.island8BitTaskCompletedSound
        case .taskError:
            return $settings.island8BitTaskErrorSound
        case .resourceLimit:
            return $settings.island8BitResourceLimitSound
        }
    }

    private func ensureValidSelectedSoundPack() {
        guard settings.soundThemeMode == .soundPack else { return }
        if soundPacks.availablePacks.isEmpty {
            settings.selectedSoundPackPath = ""
        } else if soundPacks.pack(for: settings.selectedSoundPackPath) == nil {
            settings.selectedSoundPackPath = soundPacks.availablePacks.first?.rootURL.path ?? ""
        }
    }
}

// MARK: - Sound Pack Source

struct SoundPackSourceInfoLine<Accessory: View>: View {
    @ViewBuilder let accessory: Accessory

    private let sourcePaths = [
        "~/.openpeon/packs",
        ".claude/hooks/peon-ping/packs"
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 16) {
                Text(appLocalized: "当前主题包")
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowTitleSize,
                        weight: SettingsPanelTheme.Typography.rowTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.primaryText)

                Spacer(minLength: 12)

                accessory
            }

            Text(appLocalized: "自动扫描以下目录，也支持手动导入本地目录。")
                .font(.system(
                    size: SettingsPanelTheme.Typography.rowSubtitleSize,
                    weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(sourcePaths, id: \.self) { path in
                    SettingsCodeCapsule(text: path, systemImage: "folder")
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SoundPackImportActionLine<Accessory: View>: View {
    let action: () -> Void
    @ViewBuilder let accessory: Accessory

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 16) {
                    Text(appLocalized: "导入本地主题包")
                        .font(.system(
                            size: SettingsPanelTheme.Typography.rowTitleSize,
                            weight: SettingsPanelTheme.Typography.rowTitleWeight
                        ))
                        .foregroundColor(SettingsPanelTheme.primaryText)

                    Spacer(minLength: 12)

                    accessory
                }

                Text(appLocalized: "选择一个本地目录，导入后会加入可选列表。")
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowSubtitleSize,
                        weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 5) {
                    Text(appLocalized: "目录内需要包含以下清单文件")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(SettingsPanelTheme.tertiaryText)

                    SettingsCodeCapsule(text: "openpeon.json", systemImage: "doc.text")
                }
            }
            .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
            .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Event Section & Lines

struct SoundEventSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        SettingsSectionCard(title: title) {
            VStack(spacing: 0) {
                content
            }
        }
    }
}

struct SoundStartupLine: View {
    let preview: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SoundEventTextBlock(
                title: "客户端启动音",
                subtitle: "应用启动时自动播放内置 8-bit 旋律。"
            )

            Spacer(minLength: 8)

            SoundPreviewButton(isEnabled: true, action: preview)
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SoundEventTextBlock: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPanelTheme.Metrics.rowSpacing) {
            Text(appLocalized: title)
                .font(.system(
                    size: SettingsPanelTheme.Typography.rowTitleSize,
                    weight: SettingsPanelTheme.Typography.rowTitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.primaryText)
                .lineLimit(1)

            Text(appLocalized: subtitle)
                .font(.system(
                    size: SettingsPanelTheme.Typography.rowSubtitleSize,
                    weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)
    }
}

struct SoundPreviewButton: View {
    let isEnabled: Bool
    var size: CGFloat = 20
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 8, weight: .bold))
                .foregroundColor(isEnabled ? .white : .white.opacity(0.42))
                .offset(x: 1)
                .frame(width: size, height: size)
                .background(
                    Circle()
                        .fill(isEnabled ? SettingsPanelTheme.previewButtonBackground : Color.black.opacity(0.10))
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(isEnabled ? 0.16 : 0.06), lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .help("试听")
    }
}

struct SoundControlCluster<PickerContent: View>: View {
    @Binding var isEnabled: Bool
    let pickerWidth: CGFloat
    let preview: () -> Void
    @ViewBuilder let picker: PickerContent

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            picker
                .settingsMenuPicker(width: pickerWidth)
                .disabled(!isEnabled)
                .frame(width: pickerWidth, alignment: .trailing)

            SoundPreviewButton(isEnabled: isEnabled, action: preview)
        }
        .frame(width: pickerWidth + 26, alignment: .trailing)
    }
}

struct SoundEventSettingsLine: View {
    let event: NotificationEvent
    @Binding var isEnabled: Bool
    @Binding var selectedSound: NotificationSound
    let preview: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SoundEventTextBlock(title: event.title, subtitle: event.subtitle)

            Spacer(minLength: 8)

            SoundControlCluster(isEnabled: $isEnabled, pickerWidth: 140, preview: preview) {
                Picker(event.title, selection: $selectedSound) {
                    ForEach(NotificationSound.allCases, id: \.self) { sound in
                        Text(sound.rawValue).tag(sound)
                    }
                }
                .id(selectedSound)
                .labelsHidden()
            }
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
    }
}

struct SoundPackEventLine: View {
    let event: NotificationEvent
    @Binding var isEnabled: Bool
    let preview: () -> Void

    private var categorySummary: String {
        event.cespCategories.joined(separator: ", ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: SettingsPanelTheme.Metrics.rowSpacing) {
                SoundEventTextBlock(title: event.title, subtitle: event.subtitle)

                Text(categorySummary)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(SettingsPanelTheme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .layoutPriority(1)

            Spacer(minLength: 8)

            SoundPreviewButton(isEnabled: isEnabled, action: preview)
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
    }
}

struct BundledSoundEventLine: View {
    let event: NotificationEvent
    @Binding var isEnabled: Bool
    @Binding var selectedSound: Island8BitSound
    let preview: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            SoundEventTextBlock(title: event.title, subtitle: event.subtitle)

            Spacer(minLength: 8)

            SoundControlCluster(isEnabled: $isEnabled, pickerWidth: 140, preview: preview) {
                Picker(event.title, selection: $selectedSound) {
                    ForEach(Island8BitSound.allOrdered) { sound in
                        Text(sound.label).tag(sound)
                    }
                }
                .id(selectedSound)
                .labelsHidden()
            }
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
    }
}
