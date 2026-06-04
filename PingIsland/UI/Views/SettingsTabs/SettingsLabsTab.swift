import SwiftUI

struct SettingsLabsTab: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCard(title: "实验室") {
                LabsEmptyStateView()
            }
        }
    }
}
