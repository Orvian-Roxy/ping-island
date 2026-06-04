import SwiftUI

/// Trailing action buttons for session rows (approval, focus, archive, terminate).
struct SessionTrailingActions: View {
    let session: SessionState
    let isWaitingForApproval: Bool
    let isYabaiAvailable: Bool
    let interactionLabel: String
    let onOpenClient: () -> Void
    let onFocus: () -> Void
    let onArchive: () -> Void
    let onTerminate: () -> Void
    let onApprove: () -> Void
    let onApproveForSession: () -> Void
    let onReject: () -> Void

    var body: some View {
        if session.needsQuestionResponse {
            questionResponseActions
        } else if isWaitingForApproval {
            InlineApprovalButtons(
                sessionAction: session.scopedApprovalAction,
                onApprove: onApprove,
                onApproveForSession: onApproveForSession,
                onReject: onReject
            )
        } else {
            standardActions
        }
    }

    @ViewBuilder
    private var questionResponseActions: some View {
        HStack(spacing: 6) {
            if session.clientInfo.prefersAnsweredQuestionFollowupAction {
                Button {
                    onOpenClient()
                } label: {
                    Text(verbatim: AppLocalization.format("打开 %@", interactionLabel))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(IslandTheme.textPrimary)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            if session.isInTmux && isYabaiAvailable {
                IconButton(icon: "terminal") {
                    onFocus()
                }
            }
        }
    }

    @ViewBuilder
    private var standardActions: some View {
        HStack(spacing: 6) {
            if session.isInTmux && isYabaiAvailable {
                IconButton(icon: "eye") {
                    onFocus()
                }
            }

            if session.shouldShowTerminateActionInPrimaryUI {
                IconButton(icon: "stop.circle") {
                    onTerminate()
                }
            }

            if session.shouldShowArchiveActionInPrimaryUI {
                IconButton(icon: "archivebox") {
                    onArchive()
                }
            }
        }
    }
}
