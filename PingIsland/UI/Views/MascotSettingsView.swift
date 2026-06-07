import SwiftUI

/// Custom mascot folder settings — per-provider GIF path configuration.
struct MascotSettingsView: View {
    @ObservedObject private var settings = AppSettingsStore.shared
    @State private var cachedFileExists: [String: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            defaultFolderSection
            perProviderSection
        }
    }

    // MARK: - Default Folder

    private var defaultFolderSection: some View {
        MascotSettingsSection(
            title: "默认文件夹",
            footer: "所有 Provider 的默认宠物。未单独覆盖的 Provider 将使用此路径。"
        ) {
            FolderPathField(
                path: binding(for: nil),
                placeholder: "默认宠物文件夹路径"
            )
            gifFileBadges(for: settings.customMascotFolder)
        }
    }

    // MARK: - Per-Provider

    private var perProviderSection: some View {
        MascotSettingsSection(
            title: "按 Provider 覆盖",
            footer: "留空则使用默认文件夹。输入路径后回车确认。"
        ) {
            VStack(spacing: 0) {
                ForEach(Array(SessionProvider.allCases.enumerated()), id: \.element) { index, provider in
                    providerRow(provider)
                    if index < SessionProvider.allCases.count - 1 {
                        MascotSettingsDivider()
                    }
                }
            }
        }
    }

    private func providerRow(_ provider: SessionProvider) -> some View {
        let currentPath = settings.mascotFolder(for: provider)?.path ?? ""
        let isOverride = !currentPath.isEmpty && currentPath != (settings.customMascotFolder?.path ?? "")

        return HStack(spacing: 10) {
            Text(verbatim: provider.displayName)
                .font(.system(
                    size: SettingsPanelTheme.Typography.rowTitleSize,
                    weight: SettingsPanelTheme.Typography.rowTitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.primaryText)
                .frame(width: 72, alignment: .leading)

            FolderPathField(
                path: providerBinding(for: provider),
                placeholder: "使用默认"
            )

            if isOverride {
                Button {
                    settings.setMascotFolder(nil, for: provider)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .help("恢复使用默认文件夹")
            }
        }
    }

    // MARK: - Helpers

    private func binding(for provider: SessionProvider?) -> Binding<String> {
        Binding(
            get: { settings.customMascotFolder?.path ?? "" },
            set: { newPath in
                let trimmed = newPath.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    settings.setCustomMascotFolder(nil)
                } else {
                    let url = URL(fileURLWithPath: trimmed)
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        settings.setCustomMascotFolder(url)
                    }
                }
            }
        )
    }

    private func providerBinding(for provider: SessionProvider) -> Binding<String> {
        Binding(
            get: { settings.mascotFolder(for: provider)?.path ?? "" },
            set: { newPath in
                let trimmed = newPath.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    settings.setMascotFolder(nil, for: provider)
                } else {
                    let url = URL(fileURLWithPath: trimmed)
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        settings.setMascotFolder(url, for: provider)
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func gifFileBadges(for folder: URL?) -> some View {
        if let folder {
            HStack(spacing: 8) {
                ForEach(MascotStatus.allCases, id: \.self) { status in
                    let fileURL = folder.appendingPathComponent("\(status.rawValue).gif")
                    let cacheKey = fileURL.path
                    let exists = cachedFileExists[cacheKey] ?? {
                        let result = FileManager.default.fileExists(atPath: cacheKey)
                        cachedFileExists[cacheKey] = result
                        return result
                    }()

                    HStack(spacing: 3) {
                        Circle()
                            .fill(exists ? Color.green : Color.red.opacity(0.6))
                            .frame(width: 5, height: 5)
                        Text(statusFileName(status))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(exists ? SettingsPanelTheme.secondaryText : .red.opacity(0.72))
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private func statusFileName(_ status: MascotStatus) -> String {
        switch status {
        case .idle: return "idle"
        case .working: return "working"
        case .warning: return "warning"
        case .dragging: return "dragging"
        }
    }
}

private struct MascotSettingsSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder let content: Content

    init(title: String, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(appLocalized: title)
                .font(.system(
                    size: SettingsPanelTheme.Typography.sectionTitleSize,
                    weight: SettingsPanelTheme.Typography.sectionTitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.primaryText)
                .padding(.leading, 8)

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
            .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.groupCornerRadius, style: .continuous)
                    .fill(SettingsPanelTheme.groupBackground)
            )
            .clipShape(RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.groupCornerRadius, style: .continuous))

            if let footer {
                Text(appLocalized: footer)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowSubtitleSize,
                        weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
            }
        }
    }
}

private struct MascotSettingsDivider: View {
    var body: some View {
        Divider()
            .overlay(SettingsPanelTheme.rowDivider)
            .padding(.vertical, 8)
    }
}

// MARK: - FolderPathField

/// A compact text field for entering folder paths with inline validation.
private struct FolderPathField: View {
    @Binding var path: String
    let placeholder: String
    @State private var isEditing = false
    @State private var draft: String = ""
    @State private var cachedValidFolder: [String: Bool] = [:]

    var body: some View {
        HStack(spacing: 6) {
            if isEditing {
                TextField(placeholder, text: $draft, onCommit: {
                    path = draft
                    isEditing = false
                })
                .textFieldStyle(.plain)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .onExitCommand {
                    draft = path
                    isEditing = false
                }

                Button {
                    path = draft
                    isEditing = false
                } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.green)
                }
                .buttonStyle(.plain)
                .help("确认")

                Button {
                    draft = path
                    isEditing = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("取消")
            } else {
                // Display mode
                HStack(spacing: 4) {
                    if path.isEmpty {
                        Text(placeholder)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(SettingsPanelTheme.tertiaryText)
                    } else {
                        Image(systemName: isValidFolder ? "folder.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(isValidFolder ? SettingsPanelTheme.secondaryText : .orange)
                        Text(verbatim: displayPath)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundColor(SettingsPanelTheme.primaryText.opacity(0.86))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    draft = path
                    isEditing = true
                }

                if !path.isEmpty {
                    // Reveal in Finder
                    Button {
                        if let url = settingsFolderURL {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Image(systemName: "arrow.forward.circle")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .help("在 Finder 中打开")
                    .disabled(!isValidFolder)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color.white.opacity(isEditing ? 0.96 : 0.70))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    isEditing ? TerminalColors.blue.opacity(0.55) : SettingsPanelTheme.cardStroke,
                    lineWidth: 1
                )
        )
        .animation(.easeInOut(duration: 0.15), value: isEditing)
    }

    private var displayPath: String {
        if path.isEmpty { return "" }
        // Show ~ for home directory
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private var isValidFolder: Bool {
        guard !path.isEmpty else { return false }
        if let cached = cachedValidFolder[path] { return cached }
        var isDir: ObjCBool = false
        let result = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        cachedValidFolder[path] = result
        return result
    }

    private var settingsFolderURL: URL? {
        guard isValidFolder else { return nil }
        return URL(fileURLWithPath: path)
    }
}
