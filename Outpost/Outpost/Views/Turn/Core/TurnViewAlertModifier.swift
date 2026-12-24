// Modified by Michael Tyson for Outpost.
// FILE: TurnViewAlertModifier.swift
// Purpose: Centralizes TurnView approval + git alerts so TurnView stays focused on orchestration.
// Layer: View Modifier
// Exports: turnViewAlerts
// Depends on: SwiftUI, CodexApprovalRequest, GitActionModels

import SwiftUI

private struct TurnViewAlertModifier: ViewModifier {
    @Binding var alertApprovalRequest: CodexApprovalRequest?
    @Binding var isApprovalAlertPresented: Bool
    @Binding var isShowingNothingToCommitAlert: Bool
    @Binding var gitSyncAlert: TurnGitSyncAlert?
    @Binding var openOnDesktopErrorMessage: String?

    let onDeclineApproval: (CodexApprovalRequest) -> Void
    let onApproveApproval: (CodexApprovalRequest) -> Void
    let onApproveForSession: ((CodexApprovalRequest) -> Void)?
    let onConfirmGitSyncAction: (TurnGitSyncAlertAction) -> Void
    let onDismissGitSyncAlert: () -> Void

    func body(content: Content) -> some View {
        content
            .alert(
                "Approval request",
                isPresented: $isApprovalAlertPresented,
                presenting: alertApprovalRequest
            ) { request in
                Button("Decline", role: .destructive) {
                    onDeclineApproval(request)
                }
                Button("Approve") {
                    onApproveApproval(request)
                }
                if let onApproveForSession,
                   (request.method == "item/commandExecution/requestApproval"
                    || request.method == "item/command_execution/request_approval") {
                    Button("Always allow this pattern") {
                        onApproveForSession(request)
                    }
                }
                Button("Cancel", role: .cancel) {
                    // A dismissed permission request still blocks the agent.
                    onDeclineApproval(request)
                }
            } message: { request in
                Text(approvalAlertMessage(for: request))
            }
            .alert("Nothing to Commit", isPresented: $isShowingNothingToCommitAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("There are no changes to commit.")
            }
            .alert(
                gitSyncAlert?.title ?? "Git",
                isPresented: gitSyncAlertIsPresented,
                presenting: gitSyncAlert
            ) { alert in
                // Renders alert buttons from the shared model so new Git prompts do not add more switch cases here.
                ForEach(alert.buttons) { alertButton in
                    Button(alertButton.title, role: buttonRole(for: alertButton.role)) {
                        let action = alertButton.action
                        if action == .dismissOnly {
                            onDismissGitSyncAlert()
                        } else {
                            onConfirmGitSyncAction(action)
                        }
                    }
                }
            } message: { alert in
                Text(alert.message)
            }
            .alert(
                "Couldn't Open on Desktop",
                isPresented: openOnDesktopErrorIsPresented
            ) {
                Button("OK", role: .cancel) {
                    openOnDesktopErrorMessage = nil
                }
            } message: {
                Text(openOnDesktopErrorMessage ?? "Could not open this chat on your computer.")
            }
    }

    private var gitSyncAlertIsPresented: Binding<Bool> {
        Binding(
            get: { gitSyncAlert != nil },
            set: { isPresented in
                if !isPresented {
                    onDismissGitSyncAlert()
                }
            }
        )
    }

    private var openOnDesktopErrorIsPresented: Binding<Bool> {
        Binding(
            get: { openOnDesktopErrorMessage != nil },
            set: { isPresented in
                if !isPresented {
                    openOnDesktopErrorMessage = nil
                }
            }
        )
    }

    private func approvalAlertMessage(for request: CodexApprovalRequest) -> String {
        var lines: [String] = []

        if let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reason.isEmpty {
            lines.append(reason)
        }

        if let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines),
           !command.isEmpty {
            lines.append("Command: \(command)")
        }

        if lines.isEmpty {
            return "Codex is requesting permission to continue."
        }

        return lines.joined(separator: "\n\n")
    }

    private func buttonRole(for role: TurnGitSyncAlertButtonRole?) -> ButtonRole? {
        switch role {
        case .cancel:
            return .cancel
        case .destructive:
            return .destructive
        case nil:
            return nil
        }
    }
}

extension View {
    func turnViewAlerts(
        alertApprovalRequest: Binding<CodexApprovalRequest?>,
        isApprovalAlertPresented: Binding<Bool>,
        isShowingNothingToCommitAlert: Binding<Bool>,
        gitSyncAlert: Binding<TurnGitSyncAlert?>,
        openOnDesktopErrorMessage: Binding<String?>,
        onDeclineApproval: @escaping (CodexApprovalRequest) -> Void,
        onApproveApproval: @escaping (CodexApprovalRequest) -> Void,
        onApproveForSession: ((CodexApprovalRequest) -> Void)? = nil,
        onConfirmGitSyncAction: @escaping (TurnGitSyncAlertAction) -> Void,
        onDismissGitSyncAlert: @escaping () -> Void
    ) -> some View {
        modifier(
            TurnViewAlertModifier(
                alertApprovalRequest: alertApprovalRequest,
                isApprovalAlertPresented: isApprovalAlertPresented,
                isShowingNothingToCommitAlert: isShowingNothingToCommitAlert,
                gitSyncAlert: gitSyncAlert,
                openOnDesktopErrorMessage: openOnDesktopErrorMessage,
                onDeclineApproval: onDeclineApproval,
                onApproveApproval: onApproveApproval,
                onApproveForSession: onApproveForSession,
                onConfirmGitSyncAction: onConfirmGitSyncAction,
                onDismissGitSyncAlert: onDismissGitSyncAlert
            )
        )
    }
}
