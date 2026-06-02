import SwiftUI

/// Custom mascot folder settings — select folders containing GIF files per provider.
struct MascotSettingsView: View {
    @ObservedObject private var settings = AppSettingsStore.shared
    @State private var previewProvider: SessionProvider?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                headerSection
                defaultFolderSection
                perProviderSection
                previewSection
                statusHelpSection
            }
            .padding(24)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(appLocalized: "自定义宠物")
                .font(.title2.bold())

            Text(appLocalized: "选择包含 GIF 动画的文件夹作为宠物形象。每个文件夹需要包含 idle.gif、working.gif、warning.gif、dragging.gif 四个文件。可以为不同 provider 设置不同的宠物。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Default Folder

    private var defaultFolderSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text(appLocalized: "默认宠物文件夹")
                    .font(.headline)

                Text(appLocalized: "所有 provider 的默认宠物。未单独设置的 provider 将使用此文件夹。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                folderPickerRow(
                    currentURL: settings.customMascotFolder,
                    onSelect: { settings.setCustomMascotFolder($0) },
                    onClear: { settings.setCustomMascotFolder(nil) }
                )

                if settings.hasCustomMascotFolder {
                    gifFileStatus(for: settings.customMascotFolder)
                }
            }
        }
    }

    // MARK: - Per-Provider Folders

    private var perProviderSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text(appLocalized: "按 Provider 设置")
                    .font(.headline)

                Text(appLocalized: "为不同的 AI provider 设置不同的宠物形象。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                ForEach(SessionProvider.allCases, id: \.self) { provider in
                    providerRow(provider)
                }
            }
        }
    }

    private func providerRow(_ provider: SessionProvider) -> some View {
        let folder = settings.mascotFolder(for: provider)
        let isOverride = folder != settings.customMascotFolder

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: provider.displayName)
                    .font(.subheadline.bold())

                if isOverride {
                    Text(appLocalized: "自定义")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange.opacity(0.2)))
                        .foregroundColor(.orange)
                }

                Spacer()

                if isOverride {
                    Button("恢复默认") {
                        settings.setMascotFolder(nil, for: provider)
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundColor(.white.opacity(0.5))
                }
            }

            folderPickerRow(
                currentURL: folder,
                onSelect: { settings.setMascotFolder($0, for: provider) },
                onClear: { settings.setMascotFolder(nil, for: provider) }
            )
        }
        .padding(.vertical, 4)
    }

    // MARK: - Folder Picker Row

    private func folderPickerRow(
        currentURL: URL?,
        onSelect: @escaping (URL) -> Void,
        onClear: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.canCreateDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.prompt = "选择"
                    let result = panel.runModal()
                    let selectedURL = result == .OK ? panel.url : nil
                    panel.close()
                    if let selectedURL {
                        onSelect(selectedURL)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(appLocalized: "选择文件夹")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor.opacity(0.25))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1)
                    )
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)

                if currentURL != nil {
                    Button("清除", action: onClear)
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundColor(.white.opacity(0.5))
                }

                Spacer()
            }

            if let url = currentURL {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 11))
                    Text(verbatim: url.path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    // MARK: - GIF File Status

    private func gifFileStatus(for folder: URL?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(MascotStatus.allCases, id: \.self) { status in
                let fileURL = folder?.appendingPathComponent("\(status.rawValue).gif")
                let exists = fileURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                HStack(spacing: 6) {
                    Image(systemName: exists ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundColor(exists ? .green : .red)
                        .font(.system(size: 10))
                    Text(verbatim: "\(status.rawValue).gif")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.top, 2)
    }

    // MARK: - Preview

    private var previewSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text(appLocalized: "状态预览")
                    .font(.headline)

                // Provider picker for preview
                Picker("预览 Provider", selection: $previewProvider) {
                    Text(appLocalized: "默认").tag(nil as SessionProvider?)
                    ForEach(SessionProvider.allCases, id: \.self) { provider in
                        Text(verbatim: provider.displayName).tag(provider as SessionProvider?)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 20) {
                    ForEach(MascotStatus.allCases, id: \.self) { status in
                        VStack(spacing: 6) {
                            AnimatedGIFView(
                                fileURL: settings.gifURL(for: status, provider: previewProvider),
                                size: 52
                            )
                            .frame(width: 52, height: 52)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.white.opacity(0.04))
                            )

                            Text(appLocalized: status.displayName)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Status Help

    private var statusHelpSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()

            Text(appLocalized: "状态说明")
                .font(.headline)

            StatusRow(icon: "moon.fill", color: .blue, name: "空闲中", description: "长时间无新消息或会话暂停时显示。")
            StatusRow(icon: "bolt.fill", color: .green, name: "运行中", description: "会话正在处理、调用工具或压缩上下文时显示。")
            StatusRow(icon: "exclamationmark.triangle.fill", color: .orange, name: "警告状态", description: "审批、提问或等待人工介入时显示。")
            StatusRow(icon: "hand.draw.fill", color: .purple, name: "拖曳中", description: "拖拽宠物时显示。")
        }
    }
}

// MARK: - StatusRow

private struct StatusRow: View {
    let icon: String
    let color: Color
    let name: String
    let description: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(appLocalized: name)
                    .font(.subheadline.bold())
                Text(appLocalized: description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
