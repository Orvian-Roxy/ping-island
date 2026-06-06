import AppKit
import SwiftUI

// MARK: - Presentation & Metrics

enum SettingsPanelPresentation {
    case window
    case popover
}

enum SettingsPanelMetrics {
    static let windowSize = AppSettings.defaultSettingsWindowSize
    static let windowMinSize = AppSettings.minimumSettingsWindowSize
    static let windowMaxSize = AppSettings.maximumSettingsWindowSize
    static let popoverSize = CGSize(width: 760, height: 620)
    static let windowSidebarWidth: CGFloat = SettingsWindowDefaults.sidebarWidth
    static let popoverSidebarWidth: CGFloat = 212
    static let windowContentTopInset: CGFloat = 28
    static let popoverContentTopInset: CGFloat = 0
    static let outerPadding: CGFloat = 0
    static let sidebarOuterTopPadding: CGFloat = 8
    static let sidebarOuterHorizontalPadding: CGFloat = 10
    static let sidebarOuterBottomPadding: CGFloat = 8
    static let sidebarContentTopPadding: CGFloat = 68
    static let sidebarContentHorizontalPadding: CGFloat = 14
    static let sidebarContentBottomPadding: CGFloat = 12
    static let sidebarSectionSpacing: CGFloat = 18
    static let sidebarItemSpacing: CGFloat = 5
    static let detailHorizontalPadding: CGFloat = 20
    static let detailTopPadding: CGFloat = 18
    static let detailBottomPadding: CGFloat = 16
    static let detailHeaderBottomPadding: CGFloat = 18
    static let settingsSectionSpacing: CGFloat = 22
}

struct SettingsSidebarSection: Identifiable {
    let title: String?
    let categories: [SettingsCategory]

    var id: String { title ?? categories.map(\.rawValue).joined(separator: "-") }
}

// MARK: - Glass Surface

struct SettingsGlassSurface: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.state = state
    }
}

// MARK: - Loading View

struct SettingsCategoryLoadingView: View {
    let category: SettingsCategory

    var body: some View {
        SettingsSectionCard(title: category.title) {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                    .tint(.white.opacity(0.82))

                Text(verbatim: loadingTitle)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.sectionTitleSize,
                        weight: SettingsPanelTheme.Typography.sectionTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)

                Text(verbatim: loadingSubtitle)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowTitleSize,
                        weight: SettingsPanelTheme.Typography.rowTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 180)
            .padding(.horizontal, 24)
            .padding(.vertical, 24)
        }
    }

    private var loadingTitle: String {
        AppLocalization.format("正在加载%@设置…", AppLocalization.string(category.title))
    }

    private var loadingSubtitle: String {
        switch category {
        case .display:
            return AppLocalization.string("正在刷新显示器与用量展示状态")
        case .sound:
            return AppLocalization.string("正在扫描可用声音主题包")
        case .integration:
            return AppLocalization.string("正在检查 Hooks、IDE 扩展与客户端安装状态")
        case .general, .shortcuts, .mascot, .analytics, .remote, .labs, .about:
            return AppLocalization.string("马上就好")
        }
    }
}

// MARK: - Section Card

struct SettingsSectionCard<Content: View>: View {
    let title: String
    private let titleAccessory: AnyView?
    private let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.titleAccessory = nil
        self.content = content()
    }

    init<Accessory: View>(
        title: String,
        @ViewBuilder titleAccessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.titleAccessory = AnyView(titleAccessory())
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Text(appLocalized: title)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.sectionTitleSize,
                        weight: SettingsPanelTheme.Typography.sectionTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.primaryText)

                Spacer(minLength: 12)

                if let titleAccessory {
                    titleAccessory
                }
            }
            .padding(.leading, 8)
            .padding(.bottom, 7)

            VStack(spacing: 0) {
                content
            }
            .background(
                RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.groupCornerRadius, style: .continuous)
                    .fill(SettingsPanelTheme.groupBackground)
            )
            .clipShape(RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.groupCornerRadius, style: .continuous))
        }
    }
}

// MARK: - Divider

struct SettingsLineDivider: View {
    var body: some View {
        Divider()
            .overlay(SettingsPanelTheme.rowDivider)
            .padding(.horizontal, 20)
    }
}

// MARK: - Toggle Line

struct SettingsToggleLine: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPanelTheme.Metrics.rowSpacing) {
            HStack(alignment: .center, spacing: 16) {
                Text(appLocalized: title)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowTitleSize,
                        weight: SettingsPanelTheme.Typography.rowTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.primaryText)

                Spacer(minLength: 12)

                Toggle("", isOn: $isOn)
                    .labelsHidden()
                    .settingsCompactSwitch()
            }

            if let subtitle {
                Text(appLocalized: subtitle)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowSubtitleSize,
                        weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.clear)
    }
}

// MARK: - View Extensions

extension View {
    func settingsCompactSwitch(scale: CGFloat = 0.84) -> some View {
        self
            .toggleStyle(.switch)
            .controlSize(.small)
            .scaleEffect(scale)
            .frame(width: 44, height: 24)
    }

    func settingsMenuPicker(width: CGFloat) -> some View {
        self
            .pickerStyle(.menu)
            .controlSize(.small)
            .frame(width: width, alignment: .trailing)
            .font(.system(
                size: SettingsPanelTheme.Typography.controlSize,
                weight: SettingsPanelTheme.Typography.controlWeight
            ))
            .tint(SettingsPanelTheme.primaryText)
    }
}

// MARK: - Info Line

struct SettingsInfoLine<Accessory: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPanelTheme.Metrics.rowSpacing) {
            HStack(alignment: .center, spacing: 16) {
                Text(appLocalized: title)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowTitleSize,
                        weight: SettingsPanelTheme.Typography.rowTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.primaryText)

                Spacer(minLength: 12)

                accessory
            }

            if let subtitle {
                Text(appLocalized: subtitle)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowSubtitleSize,
                        weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Action Line

struct SettingsActionLine<Accessory: View>: View {
    let title: String
    let subtitle: String?
    let action: () -> Void
    @ViewBuilder let accessory: Accessory

    var body: some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(appLocalized: title)
                        .font(.system(
                            size: SettingsPanelTheme.Typography.rowTitleSize,
                            weight: SettingsPanelTheme.Typography.rowTitleWeight
                        ))
                        .foregroundColor(SettingsPanelTheme.primaryText)

                    if let subtitle {
                        Text(appLocalized: subtitle)
                            .font(.system(
                                size: SettingsPanelTheme.Typography.rowSubtitleSize,
                                weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                            ))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)

                accessory
                    .frame(
                        minWidth: SettingsPanelTheme.Metrics.lineAccessoryMinWidth,
                        minHeight: SettingsPanelTheme.Metrics.lineAccessoryMinWidth,
                        alignment: .center
                    )
            }
            .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
            .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Code Capsule

struct SettingsCodeCapsule: View {
    let text: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(SettingsPanelTheme.tertiaryText)

            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(SettingsPanelTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.groupCornerRadius, style: .continuous)
                .fill(Color.black.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: SettingsPanelTheme.Metrics.groupCornerRadius, style: .continuous)
                .strokeBorder(SettingsPanelTheme.cardStroke, lineWidth: 1)
        )
    }
}

// MARK: - Value Line

struct SettingsValueLine: View {
    let title: String
    let value: String

    var body: some View {
        HStack(spacing: 16) {
            Text(appLocalized: title)
                .font(.system(
                    size: SettingsPanelTheme.Typography.rowTitleSize,
                    weight: SettingsPanelTheme.Typography.rowTitleWeight
                ))
                .foregroundColor(SettingsPanelTheme.primaryText)

            Spacer(minLength: 12)

            Text(value)
                .font(.system(
                    size: SettingsPanelTheme.Typography.valueSize,
                    weight: SettingsPanelTheme.Typography.valueWeight
                ))
                .foregroundColor(SettingsPanelTheme.secondaryText)
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, SettingsPanelTheme.Metrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Slider Line

struct SettingsSliderLine: View {
    let title: String
    let subtitle: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: (Double) -> String
    var showsTickMarks = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(appLocalized: title)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowTitleSize,
                        weight: SettingsPanelTheme.Typography.rowTitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.primaryText)

                Spacer(minLength: 12)

                Text(format(value))
                    .font(.system(
                        size: SettingsPanelTheme.Typography.controlSize,
                        weight: SettingsPanelTheme.Typography.controlWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.white.opacity(0.74))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(SettingsPanelTheme.cardStroke, lineWidth: 1)
                    )
            }

            if let subtitle {
                Text(appLocalized: subtitle)
                    .font(.system(
                        size: SettingsPanelTheme.Typography.rowSubtitleSize,
                        weight: SettingsPanelTheme.Typography.rowSubtitleWeight
                    ))
                    .foregroundColor(SettingsPanelTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Slider(value: $value, in: range, step: step)
                .tint(TerminalColors.blue)

            if showsTickMarks {
                HStack(spacing: 0) {
                    ForEach(0..<17, id: \.self) { _ in
                        Capsule()
                            .fill(Color.black.opacity(0.18))
                            .frame(width: 1, height: 6)

                        Spacer(minLength: 0)
                    }

                    Capsule()
                        .fill(Color.black.opacity(0.18))
                        .frame(width: 1, height: 6)
                }
                .padding(.horizontal, 6)
                .padding(.top, -7)
            }
        }
        .padding(.horizontal, SettingsPanelTheme.Metrics.rowHorizontalPadding)
        .padding(.vertical, 14)
    }
}

// MARK: - Status Line

struct SettingsStatusLine: View {
    let title: String
    let subtitle: String?
    let status: String
    let statusColor: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 16) {
                    Text(appLocalized: title)
                        .font(.system(
                            size: SettingsPanelTheme.Typography.rowTitleSize,
                            weight: SettingsPanelTheme.Typography.rowTitleWeight
                        ))
                        .foregroundColor(SettingsPanelTheme.primaryText)

                    Spacer(minLength: 12)

                    HStack(spacing: 10) {
                        Text(appLocalized: status)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(statusColor)

                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(SettingsPanelTheme.secondaryText)
                    }
                }

                if let subtitle {
                    Text(appLocalized: subtitle)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundColor(SettingsPanelTheme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
