// Modified by Michael Tyson for Outpost.
// FILE: SidebarHeaderView.swift
// Purpose: Top sidebar bar with a centered brand block — "Outpost" over the
//          paired computer's name with a live status dot — flanked by two
//          detached circle buttons: leading close hamburger (or the settings
//          gear when the sidebar is the navigation root and has no close
//          affordance) and the trailing overflow menu. All icon buttons route
//          through `SidebarToolbarIconButton` so they share one visual
//          treatment.
// Layer: View Component
// Exports: SidebarHeaderView, SidebarOverflowMenuActions
// Depends on: SwiftUI, UIKit, SidebarToolbarIconButton, OutpostIcon,
//             AdaptiveGlassModifier, UIKitMenuButton, HapticFeedback

import SwiftUI
import UIKit

struct SidebarOverflowMenuActions {
    var isEnabled: Bool
    var pendingAction: SidebarTopAction?
    var onNewChat: () -> Void
    var onQuickChat: () -> Void
    var onNewProject: () -> Void
    var onOpenTerminal: () -> Void
    var onOpenConnections: () -> Void
    var onOpenSettings: () -> Void
}

struct SidebarHeaderView: View {
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    @Binding var taskViewMode: SidebarTaskViewMode
    var showsCloseButton: Bool = true
    var onClose: () -> Void
    var overflowActions: SidebarOverflowMenuActions
    var onFinishReordering: (() -> Void)? = nil
    var onReorder: (() -> Void)? = nil
    var connectedComputerName: String? = nil
    var isConnected: Bool = false

    var body: some View {
        AdaptiveGlassContainer(spacing: 10) {
            // ZStack keeps the brand block centered on the bar regardless of
            // how wide the flanking circle buttons are.
            ZStack {
                titleBlock(showBrand: !usesVerticalToolbar)
                    .padding(.horizontal, 52)

                HStack {
                    if showsCloseButton {
                        hamburgerButton
                    } else {
                        settingsButton
                    }

                    Spacer(minLength: 0)

                    trailingControl
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, usesVerticalToolbar ? 4 : 12)
        .padding(.bottom, 4)
    }

    @available(iOS 27.1, *)
    @ToolbarContentBuilder
    var navigationItems: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { settingsButton }
            .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .principal) { titleBlock(showBrand: true) }
        ToolbarItem(placement: .topBarTrailing) { trailingControl }
            .sharedBackgroundVisibility(.hidden)
    }

    @ViewBuilder
    private var trailingControl: some View {
        if let onFinishReordering {
            Button("Done", action: onFinishReordering)
                .font(.body.bold())
        } else {
            overflowMenuButton
        }
    }

    // Brand title with the paired computer underneath so users can tell at a
    // glance which machine the app is talking to. Hidden when no pair exists.
    private func titleBlock(showBrand: Bool) -> some View {
        VStack(spacing: 2) {
            if showBrand || connectedComputerName == nil {
                Text("Outpost")
                    .font(AppFont.title3(weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            if let connectedComputerName {
                HStack(spacing: 4) {
                    Circle()
                        .fill(isConnected ? Color.green : Color(.tertiaryLabel))
                        .frame(width: 6, height: 6)

                    OutpostIcon.image(systemName: "laptopcomputer", size: 11, weight: .medium)
                        .foregroundStyle(.secondary)

                    Text(connectedComputerName)
                        .font(AppFont.caption(weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityTitleLabel)
    }

    private var accessibilityTitleLabel: String {
        guard let connectedComputerName else { return "Outpost" }
        let status = isConnected ? "connected to" : "paired with"
        return "Outpost, \(status) \(connectedComputerName)"
    }

    // Close affordance kept inside the sidebar so both drawer and full-width
    // presentations share the same dismissal target.
    private var hamburgerButton: some View {
        SidebarToolbarIconButton(
            icon: .custom { TwoLineHamburgerIcon() },
            accessibilityLabel: "Close menu",
            action: onClose
        )
    }

    // Occupies the leading slot when the sidebar is the navigation root: there
    // is no close action there, and Settings keeps its one-tap access.
    private var settingsButton: some View {
        SidebarToolbarIconButton(
            icon: .systemImage("gearshape"),
            accessibilityLabel: "Settings",
            action: overflowActions.onOpenSettings
        )
    }

    private var overflowMenuButton: some View {
        // Routed through `UIKitMenuButton` so the leading glyphs render
        // through `OutpostIcon.menuUIImage` at the SF Symbol menu glyph
        // metric, matching the rest of the sidebar's UIKit-rendered menus.
        UIKitMenuButton(
            label: {
                // Reuses the same toolbar button shell so the ellipsis trigger
                // matches the surrounding header glyphs exactly.
                SidebarToolbarIconButton(
                    icon: .systemImage("ellipsis"),
                    accessibilityLabel: "More actions",
                    action: {}
                )
                .allowsHitTesting(false)
            },
            menu: { buildOverflowMenu() }
        )
        .accessibilityLabel("More actions")
    }

    private func buildOverflowMenu() -> UIMenu {
        var sections: [UIMenuElement] = [
            UIMenu(
                title: "View",
                options: [.displayInline, .singleSelection],
                children: SidebarTaskViewMode.allCases.map { mode in
                    UIAction(
                        title: mode.title,
                        image: OutpostIcon.menuUIImage(systemName: mode.iconSystemName),
                        state: taskViewMode == mode ? .on : .off
                    ) { _ in
                        HapticFeedback.shared.triggerImpactFeedback(style: .light)
                        taskViewMode = mode
                    }
                }
            ),
            UIMenu(
                title: "",
                options: [.displayInline],
                children: [
                    overflowAction(
                        title: "New Chat",
                        systemName: "square.and.pencil",
                        isEnabled: overflowActions.isEnabled
                    ) {
                        overflowActions.onNewChat()
                    },
                    overflowAction(
                        title: "Quick Chat",
                        systemName: "message",
                        isEnabled: overflowActions.isEnabled
                    ) {
                        overflowActions.onQuickChat()
                    },
                    overflowAction(
                        title: "New Project",
                        systemName: "folder.badge.plus",
                        isEnabled: overflowActions.isEnabled
                    ) {
                        overflowActions.onNewProject()
                    },
                ]
            ),
            UIMenu(
                title: "",
                options: [.displayInline],
                children: [
                    overflowAction(title: "Connections", systemName: "globe") {
                        overflowActions.onOpenConnections()
                    },
                ]
            ),
        ]

        if let onReorder {
            sections.insert(overflowAction(
                title: "Reorder Projects",
                systemName: "arrow.up.arrow.down",
                handler: onReorder
            ), at: 1)
        }

        // The leading slot hosts the hamburger in this configuration, so
        // Settings moves into the menu to stay reachable.
        if showsCloseButton {
            sections.append(
                UIMenu(
                    title: "",
                    options: [.displayInline],
                    children: [
                        overflowAction(title: "Settings", systemName: "gearshape") {
                            overflowActions.onOpenSettings()
                        },
                    ]
                )
            )
        }

        return UIMenu(title: "", children: sections)
    }

    private func overflowAction(
        title: String,
        systemName: String,
        isEnabled: Bool = true,
        handler: @escaping () -> Void
    ) -> UIAction {
        UIAction(
            title: title,
            image: OutpostIcon.menuUIImage(systemName: systemName),
            attributes: isEnabled ? [] : .disabled
        ) { _ in
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            handler()
        }
    }
}

#if DEBUG
#Preview {
    @Previewable @State var taskViewMode: SidebarTaskViewMode = .projects
    SidebarHeaderView(
        taskViewMode: $taskViewMode,
        onClose: {},
        overflowActions: SidebarOverflowMenuActions(
            isEnabled: true,
            pendingAction: nil,
            onNewChat: {},
            onQuickChat: {},
            onNewProject: {},
            onOpenTerminal: {},
            onOpenConnections: {},
            onOpenSettings: {}
        ),
        connectedComputerName: "MacBook-Pro-di-Emanuele.local",
        isConnected: true
    )
}
#endif
