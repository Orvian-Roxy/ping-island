import SwiftUI

/// Custom mascot folder settings — per-provider GIF path configuration.
struct MascotSettingsView: View {
    @ObservedObject private var settings = AppSettingsStore.shared
    @State private var previewProvider: SessionProvider?

    var body: some View {
        Form {
            defaultFolderSection
            perProviderSection
            previewSection
        }
        .formStyle(.grouped)
    }

    // MARK: - Default Folder

    private var defaultFolderSection: some View {
        Section {
            FolderPathField(
                path: binding(for: nil),
                placeholder: "默认宠物文件夹路径"
            )
            gifFileBadges(for: settings.customMascotFolder)
        } header: {
            Label("默认文件夹", systemImage: "folder.fill")
        } footer: {
            Text("所有 Provider 的默认宠物。未单独覆盖的 Provider 将使用此路径。")
        }
    }

    // MARK: - Per-Provider

    private var perProviderSection: some View {
        Section {
            ForEach(SessionProvider.allCases, id: \.self) { provider in
                providerRow(provider)
            }
        } header: {
            Label("按 Provider 覆盖", systemImage: "person.2.fill")
        } footer: {
            Text("留空则使用默认文件夹。输入路径后回车确认。")
        }
    }

    private func providerRow(_ provider: SessionProvider) -> some View {
        let currentPath = settings.mascotFolder(for: provider)?.path ?? ""
        let isOverride = !currentPath.isEmpty && currentPath != (settings.customMascotFolder?.path ?? "")

        return HStack(spacing: 10) {
            // Provider icon + name
            providerIcon(provider)
                .frame(width: 20)

            Text(verbatim: provider.displayName)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 52, alignment: .leading)

            // Path field
            FolderPathField(
                path: providerBinding(for: provider),
                placeholder: "使用默认"
            )

            // Override indicator
            if isOverride {
                Button {
                    settings.setMascotFolder(nil, for: provider)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary.opacity(0.6))
                }
                .buttonStyle(.plain)
                .help("恢复使用默认文件夹")
            }
        }
    }

    private func providerIcon(_ provider: SessionProvider) -> some View {
        Group {
            switch provider {
            case .claude:
                Image(systemName: "brain.head.profile")
                    .foregroundColor(.orange)
            case .codex:
                Image(systemName: "terminal.fill")
                    .foregroundColor(.cyan)
            case .copilot:
                Image(systemName: "sparkles")
                    .foregroundColor(.mint)
            case .kimi:
                Image(systemName: "keyboard.fill")
                    .foregroundColor(.blue)
            case .gemini:
                Image(systemName: "star.fill")
                    .foregroundColor(.purple)
            }
        }
        .font(.system(size: 12, weight: .semibold))
    }

    // MARK: - Preview

    private var previewSection: some View {
        Section {
            // Provider switcher
            Picker("预览来源", selection: $previewProvider) {
                Text("默认").tag(nil as SessionProvider?)
                ForEach(SessionProvider.allCases, id: \.self) { provider in
                    Text(verbatim: provider.displayName).tag(provider as SessionProvider?)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            // 4-state GIF grid
            HStack(spacing: 16) {
                ForEach(MascotStatus.allCases, id: \.self) { status in
                    previewCard(status: status)
                }
            }
            .frame(maxWidth: .infinity)
        } header: {
            Label("实时预览", systemImage: "eye.fill")
        }
    }

    private func previewCard(status: MascotStatus) -> some View {
        let url = settings.gifURL(for: status, provider: previewProvider)
        let exists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        return VStack(spacing: 6) {
            AnimatedGIFView(
                fileURL: url,
                size: 48
            )
            .frame(width: 48, height: 48)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.white.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        exists ? Color.clear : Color.white.opacity(0.08),
                        lineWidth: 1
                    )
            )
            .overlay(alignment: .center) {
                if !exists {
                    Image(systemName: "photo")
                        .font(.system(size: 14))
                        .foregroundColor(.white.opacity(0.15))
                }
            }

            Text(statusDisplayName(status))
                .font(.system(size: 9, weight: .medium))
                .foregroundColor(.secondary.opacity(0.7))
        }
        .frame(maxWidth: .infinity)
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
                    let exists = FileManager.default.fileExists(atPath: fileURL.path)

                    HStack(spacing: 3) {
                        Circle()
                            .fill(exists ? Color.green : Color.red.opacity(0.6))
                            .frame(width: 5, height: 5)
                        Text(statusFileName(status))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(exists ? .secondary : .red.opacity(0.7))
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private func statusDisplayName(_ status: MascotStatus) -> String {
        switch status {
        case .idle: return "空闲"
        case .working: return "运行"
        case .warning: return "警告"
        case .dragging: return "拖曳"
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

// MARK: - FolderPathField

/// A compact text field for entering folder paths with inline validation.
private struct FolderPathField: View {
    @Binding var path: String
    let placeholder: String
    @State private var isEditing = false
    @State private var draft: String = ""

    var body: some View {
        HStack(spacing: 6) {
            if isEditing {
                TextField(placeholder, text: $draft, onCommit: {
                    path = draft
                    isEditing = false
                })
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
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
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.2))
                    } else {
                        Image(systemName: isValidFolder ? "folder.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(isValidFolder ? .secondary : .orange)
                        Text(verbatim: displayPath)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(.primary.opacity(0.8))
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
                            .font(.system(size: 11))
                            .foregroundColor(.secondary.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                    .help("在 Finder 中打开")
                    .disabled(!isValidFolder)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color.white.opacity(isEditing ? 0.06 : 0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(
                    isEditing ? Color.accentColor.opacity(0.4) : Color.white.opacity(0.06),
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
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private var settingsFolderURL: URL? {
        guard isValidFolder else { return nil }
        return URL(fileURLWithPath: path)
    }
}
