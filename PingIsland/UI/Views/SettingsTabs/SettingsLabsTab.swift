import SwiftUI

struct SettingsLabsTab: View {
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsPanelMetrics.settingsSectionSpacing) {
            SettingsSectionCard(title: "实验室") {
                LabsEmptyStateView()
            }
        }
    }
}
