// Modified by Michael Tyson for Outpost.
// FILE: TurnGitActionsToolbar.swift
// Purpose: Encapsulates Git actions toolbar UI for bridge-triggered git operations.
// Layer: View Component
// Exports: TurnGitActionsToolbarButton
// Depends on: SwiftUI, UIKit, GitActionModels

import SwiftUI
import UIKit

extension TurnGitActionKind {
    func menuIcon(pointSize: CGFloat? = nil) -> UIImage {
        let pointSize = pointSize ?? AppMenuPresentation.glyphPointSize
        let cgSize = CGSize(width: pointSize, height: pointSize)
        switch self {
        case .initialize:
            return Self.resizedSymbol(named: "plus.circle", size: cgSize)
        case .syncNow:
            return Self.resizedSymbol(named: "arrow.trianglehead.2.clockwise.rotate.90", size: cgSize)
        case .commit:
            return Self.resizedAsset(named: "git-commit", size: cgSize)
        case .push:
            return Self.resizedSymbol(named: "arrow.up.circle", size: cgSize)
        case .commitAndPush:
            return Self.resizedAsset(named: "cloud-upload", size: cgSize)
        case .commitPushCreatePR:
            return Self.resizedAsset(named: "GitHub_Invertocat_Black", size: cgSize)
        case .createPR:
            return Self.resizedAsset(named: "GitHub_Invertocat_Black", size: cgSize)
        case .discardRuntimeChangesAndSync:
            return Self.resizedSymbol(named: "trash.circle", size: cgSize)
        }
    }

    private static func resizedAsset(named name: String, size: CGSize) -> UIImage {
        guard let original = UIImage(named: name)?.withRenderingMode(.alwaysTemplate) else {
            return UIImage()
        }
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            original.draw(in: CGRect(origin: .zero, size: size))
        }.withRenderingMode(.alwaysTemplate)
    }

    private static func resizedSymbol(named name: String, size: CGSize) -> UIImage {
        let config = UIImage.SymbolConfiguration(pointSize: size.height, weight: .regular)
        guard let symbol = OutpostIcon.uiImage(systemName: name, withConfiguration: config)?.withRenderingMode(.alwaysTemplate) else {
            return UIImage()
        }
        let renderer = UIGraphicsImageRenderer(size: size)
        let scale = min(size.width / symbol.size.width, size.height / symbol.size.height)
        let scaled = CGSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
        let origin = CGPoint(x: (size.width - scaled.width) / 2, y: (size.height - scaled.height) / 2)
        return renderer.image { _ in
            symbol.draw(in: CGRect(origin: origin, size: scaled))
        }.withRenderingMode(.alwaysTemplate)
    }
}

struct TurnGitActionsToolbarButton: View {
    let isEnabled: Bool
    let disabledActions: Set<TurnGitActionKind>
    let isRunningAction: Bool
    let loadingTitle: String?
    let showsDiscardRuntimeChangesAndSync: Bool
    let gitSyncState: String?
    let onTapRepoDiff: (() -> Void)?
    let onSelect: (TurnGitActionKind) -> Void
    var usesToolbarChrome: Bool = true

    private let minToolbarButtonSize: CGFloat = 28

    private var syncStatusColor: Color? {
        switch gitSyncState {
        case "not_initialized":
            return Color(.systemOrange)
        case "behind_only", "diverged", "dirty_and_behind":
            return Color(.systemGray2)
        default:
            return nil
        }
    }

    private var syncStatusAccessibilityValue: String? {
        switch gitSyncState {
        case "not_initialized":
            return "Git is not initialized"
        case "up_to_date":
            return "Repository up to date"
        case "ahead_only":
            return "Local branch ahead of remote"
        case "behind_only":
            return "Remote branch ahead of local branch"
        case "diverged":
            return "Local and remote branches diverged"
        case "dirty":
            return "Local repository has uncommitted changes"
        case "dirty_and_behind":
            return "Local changes exist and remote branch moved ahead"
        case "no_upstream":
            return "Branch not published yet"
        case "detached_head":
            return "Current branch unavailable"
        default:
            return nil
        }
    }

    var body: some View {
        UIKitGitActionsMenuButton(
            isEnabled: isEnabled,
            disabledActions: disabledActions,
            gitSyncState: gitSyncState,
            triggerImage: triggerUIImage,
            onTapRepoDiff: onTapRepoDiff,
            onSelect: onSelect
        )
        .frame(width: triggerIconSize, height: triggerIconSize)
        .overlay(alignment: .topTrailing) {
            // Skip the dot while a git action runs; the in-app toast already shows live progress.
            if !isRunningAction, let syncStatusColor {
                Circle()
                    .fill(syncStatusColor)
                    .frame(width: 8, height: 8)
                    .overlay {
                        Circle()
                            .stroke(Color(.systemBackground), lineWidth: 1.5)
                    }
                    .offset(x: 2, y: -2)
            }
        }
        .padding(.vertical, 4)
        .frame(minWidth: minToolbarButtonSize, minHeight: minToolbarButtonSize)
        .contentShape(Circle())
        .adaptiveToolbarItem(if: usesToolbarChrome, in: Circle())
        .accessibilityLabel("Git actions")
        .accessibilityValue(loadingTitle ?? syncStatusAccessibilityValue ?? "Repository status unavailable")
    }

    private let triggerIconSize: CGFloat = 24

    private var triggerUIImage: UIImage {
        let kind: TurnGitActionKind = gitSyncState == "not_initialized" ? .initialize : .commit
        return kind.menuIcon(pointSize: triggerIconSize)
    }
}

// MARK: - UIKit-backed menu button

private struct UIKitGitActionsMenuButton: UIViewRepresentable {
    let isEnabled: Bool
    let disabledActions: Set<TurnGitActionKind>
    let gitSyncState: String?
    let triggerImage: UIImage
    let onTapRepoDiff: (() -> Void)?
    let onSelect: (TurnGitActionKind) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        let button = UIButton(configuration: config)
        button.showsMenuAsPrimaryAction = true
        button.tintColor = .label
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .vertical)

        let coordinator = context.coordinator
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator] completion in
                guard let coordinator else {
                    completion([])
                    return
                }
                completion(AppMenuPresentation.style(coordinator.buildMenu()).children)
            },
        ])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        var config = button.configuration ?? UIButton.Configuration.plain()
        config.image = triggerImage.withRenderingMode(.alwaysTemplate)
        button.configuration = config

        context.coordinator.update(snapshot: GitMenuSnapshot(
            isEnabled: isEnabled,
            disabledActions: disabledActions,
            gitSyncState: gitSyncState,
            onTapRepoDiff: onTapRepoDiff,
            onSelect: onSelect
        ))
    }

    // Immutable per-update snapshot consumed by the Coordinator. Bundles the
    // full input set so diffing/logging future tweaks stay focused on a single
    // value, and avoids drift between caller-side parameter order and stored
    // state.
    struct GitMenuSnapshot {
        var isEnabled: Bool = true
        var disabledActions: Set<TurnGitActionKind> = []
        var gitSyncState: String?
        var onTapRepoDiff: (() -> Void)?
        var onSelect: (TurnGitActionKind) -> Void = { _ in }
    }

    final class Coordinator {
        private var snapshot = GitMenuSnapshot()

        func update(snapshot: GitMenuSnapshot) {
            self.snapshot = snapshot
        }

        func buildMenu() -> UIMenu {
            if snapshot.gitSyncState == "not_initialized" {
                let setup = UIMenu(title: "Setup", options: .displayInline, children: [
                    makeAction(for: .initialize),
                ])
                return UIMenu(title: "", children: [setup])
            }

            var sections: [UIMenuElement] = []

            if snapshot.onTapRepoDiff != nil {
                sections.append(
                    UIMenu(title: "Changes", options: .displayInline, children: [
                        changesElement(),
                    ])
                )
            }

            sections.append(
                UIMenu(title: "Write", options: .displayInline, children: [
                    makeAction(for: .commit),
                    makeAction(for: .push),
                    makeAction(for: .commitAndPush),
                    makeAction(for: .commitPushCreatePR),
                    makeAction(for: .createPR),
                ])
            )

            sections.append(
                UIMenu(title: "Update", options: .displayInline, children: [
                    makeAction(for: .syncNow),
                ])
            )

            return UIMenu(title: "", children: sections)
        }

        private func changesElement() -> UIAction {
            let onTap = snapshot.onTapRepoDiff
            return UIAction(title: "View Changes", image: OutpostIcon.menuUIImage(systemName: "outpost.changes")) { _ in
                HapticFeedback.shared.triggerImpactFeedback(style: .light)
                onTap?()
            }
        }

        private func makeAction(for kind: TurnGitActionKind) -> UIAction {
            let disabled = !snapshot.isEnabled || snapshot.disabledActions.contains(kind)
            let select = snapshot.onSelect
            return UIAction(
                title: kind.title,
                image: kind.menuIcon().withRenderingMode(.alwaysTemplate),
                attributes: disabled ? .disabled : []
            ) { _ in
                HapticFeedback.shared.triggerImpactFeedback()
                select(kind)
            }
        }
    }
}
