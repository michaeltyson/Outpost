// Modified by Michael Tyson for Outpost.
// FILE: QueuedDraftsPanel.swift
// Purpose: Shows queued prompts and per-message actions above the composer.

import SwiftUI

struct QueuedDraftsPanel: View {
    let drafts: [QueuedTurnDraft]
    let canSteerDrafts: Bool
    let canRestoreDrafts: Bool
    let steeringDraftID: String?
    let onRestore: (String) -> Void
    let onSteer: (String) -> Void
    let onRemove: (String) -> Void

    static let composerOverlap: CGFloat = 16
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var stackHeight: CGFloat?

    var body: some View {
        let limit: CGFloat = verticalSizeClass == .compact ? 72 : 192
        ScrollView {
            bubbles
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    stackHeight = height
                }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(stackHeight ?? (44 + Self.composerOverlap), limit))
    }

    private var bubbles: some View {
        VStack(spacing: 4) {
            ForEach(drafts) { draft in
                HStack(spacing: 4) {
                    Text(verbatim: preview(for: draft))
                        .font(AppFont.system(size: 14, weight: .regular))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Menu {
                        Button("Steer", systemImage: "arrow.turn.up.right") {
                            onSteer(draft.id)
                        }
                        .disabled(!canSteerDrafts || steeringDraftID != nil)

                        Button("Edit", systemImage: "pencil") {
                            onRestore(draft.id)
                        }
                        .disabled(!canRestoreDrafts)

                        Button("Cancel", systemImage: "xmark", role: .destructive) {
                            onRemove(draft.id)
                        }
                        .disabled(steeringDraftID == draft.id)
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(AppFont.system(size: 16, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Queued message actions")
                }
                .padding(.leading, 16)
                .padding(.bottom, draft.id == drafts.last?.id ? Self.composerOverlap : 0)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
            }
        }
    }

    private func preview(for draft: QueuedTurnDraft) -> String {
        let prompt = draft.rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prompt.isEmpty { return prompt }
        if !draft.text.isEmpty { return draft.text }
        return draft.attachments.isEmpty ? "Queued message" : "Image attachment"
    }
}

// MARK: - Preview

#Preview("Queued Draft Row") {
    QueuedDraftsPanel(
        drafts: [
            QueuedTurnDraft(
                id: "draft-1",
                text: "Refine the active run to focus only on failing tests first",
                attachments: [],
                skillMentions: [],
                collaborationMode: nil,
                createdAt: .now
            ),
            QueuedTurnDraft(
                id: "draft-2",
                text: "Then summarize the regression risk in the networking layer",
                attachments: [],
                skillMentions: [],
                collaborationMode: nil,
                createdAt: .now
            ),
        ],
        canSteerDrafts: true,
        canRestoreDrafts: true,
        steeringDraftID: nil,
        onRestore: { _ in },
        onSteer: { _ in },
        onRemove: { _ in }
    )
}

#Preview("Queued Draft Row - Steering") {
    QueuedDraftsPanel(
        drafts: [
            QueuedTurnDraft(
                id: "draft-1",
                text: "Refine the active run to focus only on failing tests first",
                attachments: [],
                skillMentions: [],
                collaborationMode: nil,
                createdAt: .now
            ),
            QueuedTurnDraft(
                id: "draft-2",
                text: "Then summarize the regression risk in the networking layer",
                attachments: [],
                skillMentions: [],
                collaborationMode: nil,
                createdAt: .now
            ),
        ],
        canSteerDrafts: true,
        canRestoreDrafts: false,
        steeringDraftID: "draft-1",
        onRestore: { _ in },
        onSteer: { _ in },
        onRemove: { _ in }
    )
}
