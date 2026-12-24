// Modified by Michael Tyson for Outpost.
// FILE: TurnComposerSecondaryBar.swift
// Purpose: Owns the secondary composer accessories above the main input card: file changes, goals and plans.
// Layer: View Component
// Exports: TurnComposerSecondaryBar
// Depends on: SwiftUI, PlanAccessoryCard

import SwiftUI

struct TurnComposerSecondaryBar: View {
    var activeFileChangeStatus: FileChangeStatusSnapshot? = nil
    var threadGoal: CodexThreadGoal? = nil
    var isThreadRunning = false
    var onEditGoal: () -> Void = {}
    var onRemoveGoal: () -> Void = {}
    var onResumeGoal: () -> Void = {}
    var onPauseGoal: () -> Void = {}

    @Environment(\.pinnedPlanAccessory) private var pinnedPlanAccessory
    @State private var displayedFileChangeStatus: FileChangeStatusSnapshot?
    // Center-anchored scroll position. While this points at .goal, the scroll
    // view keeps the goal centered through its own width change (pill -> card)
    // and through sibling insertions/removals, so expansion and recentering
    // run as one animation instead of a scrollTo racing the layout pass.
    @State private var centeredAccessoryID: AccessoryID?

    private enum AccessoryID: Hashable {
        case fileChanges
        case goal
        case plan
    }

    // Presence is decided by the call site (TurnComposerView) so the parent
    // VStack never hosts an empty child that could leave stray spacing.
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .bottom, spacing: 8) {
                if let displayedFileChangeStatus {
                    FileChangeStatusCapsule(snapshot: displayedFileChangeStatus)
                        .id(AccessoryID.fileChanges)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                // Goal follows file changes and uses the same compact pill language.
                if let threadGoal {
                    GoalStatusChip(
                        goal: threadGoal,
                        isThreadRunning: isThreadRunning,
                        onEdit: onEditGoal,
                        onRemove: onRemoveGoal,
                        onResume: onResumeGoal,
                        onPause: onPauseGoal,
                        onExpansionChange: { isExpanded in
                            // Same spring as the chip's card reveal so the
                            // recenter and the expansion read as one motion.
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                centeredAccessoryID = isExpanded ? .goal : nil
                            }
                        }
                    )
                    .id(AccessoryID.goal)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                if let pinnedPlanAccessory {
                    PlanAccessoryCard(
                        snapshot: pinnedPlanAccessory.snapshot,
                        onTap: pinnedPlanAccessory.onTap
                    )
                    .id(AccessoryID.plan)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .scrollTargetLayout()
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollPosition(id: $centeredAccessoryID, anchor: .center)
        .scrollBounceBehavior(.basedOnSize)
        // Let the capsules' glass shadows breathe past the scroll bounds.
        .scrollClipDisabled()
        // Never leave the position pinned to a goal that just disappeared.
        .onChange(of: threadGoal != nil) { _, isPresent in
            if !isPresent, centeredAccessoryID == .goal {
                centeredAccessoryID = nil
            }
        }
        .frame(maxWidth: .infinity)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        // Animate structural insertions/removals only. Count, status and timer
        // updates should not re-animate and reflow the entire accessory strip.
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: displayedFileChangeStatus != nil)
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: threadGoal != nil)
        .task(id: activeFileChangeStatus) {
            if let activeFileChangeStatus {
                // Count and label changes stay live without rebuilding the row.
                displayedFileChangeStatus = activeFileChangeStatus
                return
            }

            // App-server refreshes can briefly publish nil between two snapshots.
            // Keep the slot stable across that gap to avoid remove/reinsert reflow.
            do {
                try await Task.sleep(for: .milliseconds(220))
            } catch {
                return
            }
            displayedFileChangeStatus = nil
        }
    }
}
