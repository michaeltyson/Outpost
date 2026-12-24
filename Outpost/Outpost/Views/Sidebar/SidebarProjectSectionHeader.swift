// Modified by Michael Tyson for Outpost.
// FILE: SidebarProjectSectionHeader.swift
// Purpose: Tappable header for a project section. Hosts the project glyph and
//          label-side expansion chevron on the leading edge and a trailing
//          "new chat in project" composer button. Exposes context-menu hooks
//          for archive/delete. Built on top of the shared `SidebarSectionHeader`
//          so the leading icon, label, and trailing slot share the same slot
//          grid used by every other sidebar section (Pinned, rootless Chats, ...).
// Layer: View Component
// Exports: SidebarProjectSectionHeader
// Depends on: SwiftUI, UIKit, SidebarSectionHeader, HapticButton,
//             SidebarSectionExpansionChevron, SidebarThreadGroup, OutpostIcon,
//             CodexWorktreeIcon, AppFont, HapticFeedback

import SwiftUI
import UIKit

struct SidebarProjectSectionHeader: View {
    let group: SidebarThreadGroup
    let isExpanded: Bool
    var showRunningIndicator = false
    let isConnected: Bool
    let isCreatingThread: Bool
    let onToggle: () -> Void
    let onCreate: () -> Void
    var onRenameProject: (() -> Void)? = nil
    var onRelocateFolder: (() -> Void)? = nil
    var onRemoveProject: (() -> Void)? = nil
    var onArchive: (() -> Void)? = nil
    var onDelete: (() -> Void)? = nil
    var onManageWorktrees: (() -> Void)? = nil

    var body: some View {
        SidebarSectionHeader(
            label: group.label,
            onToggle: onToggle,
            leadingIcon: { leadingIcon },
            labelAccessory: {
                SidebarSectionExpansionChevron(isExpanded: isExpanded)
                if showRunningIndicator {
                    SidebarThreadRunBadgeView(state: .running)
                }
            },
            trailing: { if !group.isThreadSection { composeButton } },
            contextMenu: !group.isThreadSection && hasContextMenu ? { buildContextMenu() } : nil
        )
    }

    @ViewBuilder
    private var leadingIcon: some View {
        if group.iconSystemName == "outpost.worktree" {
            // The split-arrow artwork has a narrower intrinsic drawing than
            // the folder asset, so 17pt gives both project glyphs equal visual weight.
            CodexWorktreeIcon(pointSize: 17, weight: .medium)
                .foregroundStyle(.primary)
        } else {
            OutpostIcon.image(systemName: resolvedIconName)
                .font(AppFont.body(weight: .medium))
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
        }
    }

    private var composeButton: some View {
        // The inner `.frame(width: 30, height: 30)` is what gives the
        // button a real 30pt tap surface (SwiftUI `.frame(...)` only
        // resizes the bounding box of a view, it does not extend the
        // button's content-shape tap area). The shared header wraps the
        // result in the same 30pt slot, so the visual frame matches every
        // other section trailing affordance — but the tap target lives on
        // the button itself.
        HapticButton(hapticStyle: .medium, action: onCreate) {
            OutpostIcon.image(systemName: group.kind == .chat ? "plus" : "square.and.pencil", size: 18, weight: .medium)
                .foregroundStyle(.secondary)
                .frame(
                    width: SidebarSectionHeaderTrailingSlotSize.length,
                    height: SidebarSectionHeaderTrailingSlotSize.length
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New chat in \(group.label)")
        .disabled(!isConnected || isCreatingThread)
    }

    private var hasContextMenu: Bool {
        onRelocateFolder != nil || onRenameProject != nil || onRemoveProject != nil || onArchive != nil || onDelete != nil || onManageWorktrees != nil
    }

    private func buildContextMenu() -> UIMenu {
        var children: [UIMenuElement] = []

        if let onRenameProject {
            children.append(UIAction(title: "Rename Project", image: UIImage(systemName: "pencil")) { _ in
                onRenameProject()
            })
        }
        if let onRelocateFolder {
            children.append(UIAction(title: "Relocate Folder…", image: UIImage(systemName: "folder.badge.arrow.right")) { _ in
                onRelocateFolder()
            })
        }
        if let onRemoveProject {
            children.append(UIAction(title: group.project == nil ? "Hide Folder" : "Remove from Codex Projects", image: UIImage(systemName: "folder.badge.minus"),
                                     attributes: .destructive) { _ in onRemoveProject() })
        }
        if let onManageWorktrees {
            children.append(
                UIAction(
                    title: "Manage Worktrees",
                    image: OutpostIcon.menuUIImage(systemName: "square.stack.3d.up")
                ) { _ in
                    HapticFeedback.shared.triggerImpactFeedback(style: .light)
                    onManageWorktrees()
                }
            )
        }

        if let onArchive {
            children.append(
                UIAction(
                    title: "Archive Project",
                    image: OutpostIcon.menuUIImage(systemName: "archivebox")
                ) { _ in
                    HapticFeedback.shared.triggerImpactFeedback(style: .light)
                    onArchive()
                }
            )
        }

        if let onDelete {
            children.append(
                UIAction(
                    title: "Remove from Phone",
                    image: OutpostIcon.menuUIImage(systemName: "trash"),
                    attributes: .destructive
                ) { _ in
                    HapticFeedback.shared.triggerImpactFeedback(style: .light)
                    onDelete()
                }
            )
        }

        return UIMenu(title: "", options: [.displayInline], children: children)
    }

    private var resolvedIconName: String {
        if isExpanded, group.iconSystemName == "folder" {
            return "folder.fill"
        }
        return group.iconSystemName
    }
}
