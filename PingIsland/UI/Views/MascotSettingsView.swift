import SwiftUI

/// Client mascot settings page. Kept intentionally list-based so Settings does not
/// instantiate animated mascot previews while the menu is open.
struct MascotSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var selectionTarget: MascotSelectionTarget?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            mascotDefaultsSection
            clientOverridesSection
        }
        .sheet(item: $selectionTarget) { target in
            MascotSelectionSheet(
                target: target,
                currentSelection: currentSelection(for: target),
                defaultKind: defaultKind(for: target),
                onSelect: { selectedKind in
                    applySelection(selectedKind, for: target)
                    selectionTarget = nil
                },
                onDismiss: {
                    selectionTarget = nil
                }
            )
        }
    }

    private var mascotDefaultsSection: some View {
        LightweightSettingsSection(title: "默认宠物") {
            LightweightInfoLine(
                title: "默认宠物形象",
                subtitle: "没有活跃或待处理会话时，刘海和独立悬浮宠物使用的形象。"
            ) {
                MascotSelectionValueButton(
                    title: selectedKindTitle(settings.previewMascotKind),
                    width: 190
                ) {
                    selectionTarget = .defaultMascot
                }
            }
        }
    }

    private var clientOverridesSection: some View {
        LightweightSettingsSection(title: "客户端宠物") {
            ForEach(Array(MascotClient.allCases.enumerated()), id: \.element.id) { index, client in
                MascotClientSelectionLine(
                    client: client,
                    currentValue: clientSelectionTitle(for: client),
                    isCustomized: settings.hasCustomMascot(for: client)
                ) {
                    settings.setMascotOverride(nil, for: client)
                } chooseAction: {
                    selectionTarget = .client(client)
                }

                if index < MascotClient.allCases.count - 1 {
                    LightweightDivider()
                }
            }

            if settings.customizedMascotClientCount > 0 {
                LightweightDivider()

                Button {
                    settings.resetMascotOverrides()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12, weight: .medium))
                        Text(appLocalized: "恢复全部默认")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func currentSelection(for target: MascotSelectionTarget) -> MascotKind? {
        switch target {
        case .defaultMascot:
            return settings.previewMascotKind
        case .client(let client):
            return settings.mascotOverride(for: client)
        }
    }

    private func defaultKind(for target: MascotSelectionTarget) -> MascotKind? {
        switch target {
        case .defaultMascot:
            return nil
        case .client(let client):
            return client.defaultMascotKind
        }
    }

    private func applySelection(_ selectedKind: MascotKind?, for target: MascotSelectionTarget) {
        switch target {
        case .defaultMascot:
            if let selectedKind {
                settings.previewMascotKind = selectedKind
            }
        case .client(let client):
            settings.setMascotOverride(selectedKind, for: client)
        }
    }

    private func clientSelectionTitle(for client: MascotClient) -> String {
        if let override = settings.mascotOverride(for: client) {
            return selectedKindTitle(override)
        }
        return AppLocalization.format("默认 · %@", AppLocalization.string(client.defaultMascotKind.subtitle))
    }

    private func selectedKindTitle(_ kind: MascotKind) -> String {
        AppLocalization.format(
            "%@ · %@",
            AppLocalization.string(kind.subtitle),
            AppLocalization.string(kind.title)
        )
    }
}

enum MascotSelectionTarget: Identifiable, Equatable {
    case defaultMascot
    case client(MascotClient)

    var id: String {
        switch self {
        case .defaultMascot:
            return "default"
        case .client(let client):
            return "client.\(client.rawValue)"
        }
    }

    var title: String {
        switch self {
        case .defaultMascot:
            return "默认宠物形象"
        case .client(let client):
            return client.title
        }
    }
}

private struct MascotClientSelectionLine: View {
    let client: MascotClient
    let currentValue: String
    let isCustomized: Bool
    let resetAction: () -> Void
    let chooseAction: () -> Void

    var body: some View {
        LightweightInfoLine(
            title: client.title,
            subtitle: client.subtitle
        ) {
            HStack(spacing: 8) {
                if isCustomized {
                    Button(action: resetAction) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(AppLocalization.string("恢复这个客户端的默认宠物"))
                }

                MascotSelectionValueButton(
                    title: currentValue,
                    width: 190,
                    action: chooseAction
                )
            }
        }
    }
}

private struct MascotSelectionValueButton: View {
    let title: String
    let width: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(width: width, height: 26, alignment: .trailing)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.black.opacity(0.055))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(appLocalized: "宠物形象"))
    }
}

private struct MascotSelectionSheet: View {
    let target: MascotSelectionTarget
    let currentSelection: MascotKind?
    let defaultKind: MascotKind?
    let onSelect: (MascotKind?) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(appLocalized: target.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary)

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(appLocalized: "关闭"))
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    if let defaultKind {
                        MascotSelectionOptionRow(
                            title: AppLocalization.format("默认 · %@", AppLocalization.string(defaultKind.subtitle)),
                            subtitle: AppLocalization.string(defaultKind.title),
                            isSelected: currentSelection == nil
                        ) {
                            onSelect(nil)
                        }

                        LightweightDivider()
                    }

                    ForEach(Array(MascotKind.allCases.enumerated()), id: \.element.id) { index, kind in
                        MascotSelectionOptionRow(
                            title: AppLocalization.string(kind.subtitle),
                            subtitle: AppLocalization.string(kind.title),
                            isSelected: currentSelection == kind
                        ) {
                            onSelect(kind)
                        }

                        if index < MascotKind.allCases.count - 1 {
                            LightweightDivider()
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(red: 0.965, green: 0.965, blue: 0.975))
                )
            }
        }
        .padding(20)
        .frame(width: 360, height: 500)
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.light)
    }
}

private struct MascotSelectionOptionRow: View {
    let title: String
    let subtitle: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.primary)

                    Text(verbatim: subtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundColor(.secondary)
                }

                Spacer(minLength: 12)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(Color(red: 0.14, green: 0.55, blue: 0.96))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LightweightSettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(appLocalized: title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.primary)
                .padding(.bottom, 10)

            VStack(spacing: 0) {
                content
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(red: 0.965, green: 0.965, blue: 0.975))
            )
        }
    }
}

private struct LightweightInfoLine<Accessory: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 16) {
                Text(appLocalized: title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Spacer(minLength: 12)

                accessory
            }

            if let subtitle {
                Text(appLocalized: subtitle)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct LightweightDivider: View {
    var body: some View {
        Divider()
            .overlay(Color.black.opacity(0.055))
            .padding(.horizontal, 18)
    }
}

#Preview {
    MascotSettingsView()
        .frame(width: 536, height: 760)
}
