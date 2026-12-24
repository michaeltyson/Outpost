// Modified by Michael Tyson for Outpost.
// FILE: TurnToolbarContent.swift
// Purpose: Encapsulates the TurnView navigation toolbar and thread-path sheet.
// Layer: View Component
// Exports: TurnToolbarContent, TurnThreadNavigationContext,
//          TurnThreadActionsMenuButton, TurnThreadActionMenuItem

import SwiftUI
import UIKit

struct TurnThreadNavigationContext {
    let folderName: String
    let subtitle: String
    let fullPath: String

    init?(thread: CodexThread, projectlessRootPaths: [String] = []) {
        guard !SidebarThreadGrouping.isRootlessChatThread(thread, projectlessRootPaths: projectlessRootPaths),
              let path = thread.gitWorkingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        fullPath = path
        folderName = path.pathDisplayName
        subtitle = folderName
    }
}

// Native toolbar buttons can replace the symbol weight. Draw the configured
// symbol into a template image first, keeping toolbar tint and disabled states.
@MainActor
enum VerticalToolbarGlyph {
    static let sidebar = make("sidebar.left", width: 29)
    static let branch = make("arrow.triangle.branch", width: 26)
    static let returnArrow = make("arrow.uturn.backward", width: 26)
    static let folder = make("folder", width: 29)
    static let terminal = make("terminal", width: 29)
    static let terminalFill = make("terminal.fill", width: 29)

    private static func make(_ name: String, width: CGFloat) -> Image {
        let configuration = UIImage.SymbolConfiguration(pointSize: 22, weight: .light)
        guard let symbol = UIImage(systemName: name, withConfiguration: configuration) else {
            return Image(systemName: name)
        }
        let size = CGSize(width: width, height: width * symbol.size.height / symbol.size.width)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            symbol.draw(in: CGRect(origin: .zero, size: size))
        }
        return Image(uiImage: image).renderingMode(.template)
    }
}

@available(iOS 27.1, *)
struct VerticalSidebarToggle: ToolbarContent {
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: action) { VerticalToolbarGlyph.sidebar }
                .accessibilityLabel("Toggle sidebar")
        }
        .axisBehavior(.verticalPreferred)
    }
}

@available(iOS 27.1, *)
struct VerticalTerminalItem: ToolbarContent {
    var isDisabled = false
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: action) { VerticalToolbarGlyph.terminal }
                .accessibilityLabel("Terminal")
                .disabled(isDisabled)
        }
        .axisBehavior(.verticalPreferred)
    }
}

struct TurnToolbarContent: ToolbarContent {
    let usesVerticalToolbar: Bool
    let hidesTitle: Bool
    let isWorktreeProject: Bool
    let displayTitle: String
    let navigationContext: TurnThreadNavigationContext?
    let showsThreadActions: Bool
    let isOpeningOnDesktop: Bool
    let isStartingNewChat: Bool
    let canHandOffToWorktree: Bool
    let worktreeHandoffTitle: String
    let isCreatingGitWorktree: Bool
    let showsGitActions: Bool
    let isGitActionEnabled: Bool
    let disabledGitActions: Set<TurnGitActionKind>
    let isRunningGitAction: Bool
    let gitActionLoadingTitle: String?
    let showsDiscardRuntimeChangesAndSync: Bool
    let gitSyncState: String?
    var onOpenOnDesktop: (() -> Void)?
    var onTapWorktreeHandoff: (() -> Void)?
    var onTapNewChat: (() -> Void)?
    var onBrowseFiles: (() -> Void)?
    var onTapTerminal: (() -> Void)?
    var onTapRepoDiff: (() -> Void)?
    let onGitAction: (TurnGitActionKind) -> Void

    @Binding var isShowingPathSheet: Bool

    private var canTapWorktreeHandoff: Bool {
        onTapWorktreeHandoff != nil && canHandOffToWorktree && !isCreatingGitWorktree
    }

    var body: some ToolbarContent {
        if #available(iOS 27.1, *), usesVerticalToolbar {
            if !hidesTitle {
                ToolbarItem(placement: .title) { titleTapTarget }
                    .axisBehavior(.horizontalOnly)
            }
            if showsThreadActions, let onTapWorktreeHandoff {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onTapWorktreeHandoff) {
                        isWorktreeProject ? VerticalToolbarGlyph.returnArrow : VerticalToolbarGlyph.branch
                    }
                    .accessibilityLabel(Text(worktreeHandoffTitle))
                    .disabled(!canTapWorktreeHandoff)
                }
                .axisBehavior(.verticalPreferred)
            }
            if showsGitActions {
                ToolbarItem(placement: .topBarTrailing) { gitButton }
                    .axisBehavior(.verticalPreferred)
            }
            if let onBrowseFiles {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onBrowseFiles) { VerticalToolbarGlyph.folder }
                        .accessibilityLabel("Browse Files")
                }
                .axisBehavior(.verticalPreferred)
            }
            if showsThreadActions, let onTapTerminal {
                VerticalTerminalItem(action: onTapTerminal)
            }
        } else {
            horizontalToolbar
        }
    }

    private var gitButton: some View {
        TurnGitActionsToolbarButton(
            isEnabled: isGitActionEnabled,
            disabledActions: disabledGitActions,
            isRunningAction: isRunningGitAction,
            loadingTitle: gitActionLoadingTitle,
            showsDiscardRuntimeChangesAndSync: showsDiscardRuntimeChangesAndSync,
            gitSyncState: gitSyncState,
            onTapRepoDiff: onTapRepoDiff,
            onSelect: onGitAction,
            usesToolbarChrome: !usesVerticalToolbar
        )
    }

    @ToolbarContentBuilder
    private var horizontalToolbar: some ToolbarContent {
        let isThreadActionLoading = isOpeningOnDesktop || isStartingNewChat
        let threadActions = threadActionItems(
            canOpenOnDesktop: onOpenOnDesktop != nil && !isThreadActionLoading,
            canTapWorktreeHandoff: canTapWorktreeHandoff,
            canTapNewChat: onTapNewChat != nil && !isThreadActionLoading,
            canTapTerminal: onTapTerminal != nil
        )

        // Keep title + path as one leading-aligned control. Splitting them into
        // iOS 26 `.title` / `.subtitle` placements lets the system align each
        // row independently, which makes the stack look offset.
        if #available(iOS 26.0, *) {
            ToolbarItem(placement: .title) {
                titleTapTarget
            }
        } else {
            ToolbarItem(placement: .principal) {
                titleTapTarget
            }
        }

        if let onBrowseFiles {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Browse Files", systemImage: "folder", action: onBrowseFiles)
            }
        }

        // Order: git actions sit closest to the title, the ellipsis thread-
        // actions menu trails after them.
        //
        // iOS 26: emit two adjacent ToolbarItems with no ToolbarSpacer so the
        // system merges them into a single shared glass capsule. Wrapping both
        // buttons inside ONE ToolbarItem (e.g. via TurnToolbarActionCluster)
        // breaks the inner UIKit ellipsis button — iOS 26 treats the HStack
        // as a single control and the UIButton's menu/hit-testing regresses.
        //
        // iOS < 26: the system does not auto-merge adjacent ToolbarItems, so
        // TurnToolbarActionCluster renders both buttons inside a single shared
        // material capsule.
        if showsGitActions, showsThreadActions {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarTrailing) {
                    gitButton
                }
                ToolbarItem(placement: .topBarTrailing) {
                    TurnThreadActionsMenuButton(
                        isLoading: isThreadActionLoading,
                        actions: threadActions
                    )
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    TurnToolbarActionCluster(
                        isEnabled: isGitActionEnabled,
                        disabledActions: disabledGitActions,
                        isRunningAction: isRunningGitAction,
                        loadingTitle: gitActionLoadingTitle,
                        showsDiscardRuntimeChangesAndSync: showsDiscardRuntimeChangesAndSync,
                        gitSyncState: gitSyncState,
                        onTapRepoDiff: onTapRepoDiff,
                        onGitAction: onGitAction,
                        isThreadActionLoading: isThreadActionLoading,
                        threadActions: threadActions
                    )
                }
            }
        } else if showsGitActions {
            ToolbarItem(placement: .topBarTrailing) {
                gitButton
            }
        } else if showsThreadActions {
            ToolbarItem(placement: .topBarTrailing) {
                TurnThreadActionsMenuButton(
                    isLoading: isThreadActionLoading,
                    actions: threadActions
                )
            }
        }
    }

    // Hides worktree-only actions for rootless Quick Chat, where there is no real branch context.
    private func threadActionItems(
        canOpenOnDesktop: Bool,
        canTapWorktreeHandoff: Bool,
        canTapNewChat: Bool,
        canTapTerminal: Bool
    ) -> [TurnThreadActionMenuItem] {
        var actions: [TurnThreadActionMenuItem] = []
        if onOpenOnDesktop != nil {
            actions.append(TurnThreadActionMenuItem(
                title: "Open on Desktop",
                icon: .system("arrow.left.arrow.right"),
                isEnabled: canOpenOnDesktop
            ) {
                onOpenOnDesktop?()
            })
        }

        if onTapWorktreeHandoff != nil {
            actions.append(
                TurnThreadActionMenuItem(
                    title: isCreatingGitWorktree ? "Preparing worktree..." : worktreeHandoffTitle,
                    icon: .worktree,
                    isEnabled: canTapWorktreeHandoff
                ) {
                    onTapWorktreeHandoff?()
                }
            )
        }

        actions.append(contentsOf: [
            TurnThreadActionMenuItem(
                title: "New chat",
                icon: .system("square.and.pencil"),
                isEnabled: canTapNewChat
            ) {
                onTapNewChat?()
            },
            TurnThreadActionMenuItem(
                title: "Open Terminal Here",
                icon: .system("terminal"),
                isEnabled: canTapTerminal
            ) {
                onTapTerminal?()
            },
        ])

        return actions
    }

    @ViewBuilder
    private var titleTapTarget: some View {
        TurnChatToolbarTitleLabel(
            title: displayTitle,
            subtitle: navigationContext?.subtitle,
            onTap: navigationContext == nil ? nil : { isShowingPathSheet = true },
            accessibilityHint: navigationContext == nil ? nil : "Opens thread location"
        )
    }
}

struct TurnToolbarActionCluster: View {
    let isEnabled: Bool
    let disabledActions: Set<TurnGitActionKind>
    let isRunningAction: Bool
    let loadingTitle: String?
    let showsDiscardRuntimeChangesAndSync: Bool
    let gitSyncState: String?
    let onTapRepoDiff: (() -> Void)?
    let onGitAction: (TurnGitActionKind) -> Void
    let isThreadActionLoading: Bool
    let threadActions: [TurnThreadActionMenuItem]

    var body: some View {
        HStack(spacing: Self.iconGap) {
            TurnGitActionsToolbarButton(
                isEnabled: isEnabled,
                disabledActions: disabledActions,
                isRunningAction: isRunningAction,
                loadingTitle: loadingTitle,
                showsDiscardRuntimeChangesAndSync: showsDiscardRuntimeChangesAndSync,
                gitSyncState: gitSyncState,
                onTapRepoDiff: onTapRepoDiff,
                onSelect: onGitAction,
                usesToolbarChrome: false
            )

            TurnThreadActionsMenuButton(
                isLoading: isThreadActionLoading,
                actions: threadActions,
                usesToolbarChrome: false
            )
        }
        .padding(.horizontal, Self.horizontalInset)
        .frame(minHeight: Self.minHeight)
        .contentShape(Capsule())
        .adaptiveToolbarItem(in: Capsule())
        .accessibilityElement(children: .contain)
    }

    private static let iconGap: CGFloat = 28
    private static let horizontalInset: CGFloat = 12
    private static let minHeight: CGFloat = 36
}

struct TurnThreadActionsMenuButton: View {
    let isLoading: Bool
    var isEnabled: Bool = true
    let actions: [TurnThreadActionMenuItem]
    var usesToolbarChrome: Bool = true

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .contentShape(Circle())
                    .adaptiveToolbarItem(if: usesToolbarChrome, in: Circle())
            } else {
                UIKitThreadActionsToolbarButton(
                    isEnabled: isEnabled,
                    actions: actions,
                    triggerImage: Self.triggerImage
                )
                .frame(width: Self.triggerIconSize, height: Self.triggerIconSize)
                .padding(.vertical, 4)
                .frame(minWidth: Self.minToolbarButtonSize, minHeight: Self.minToolbarButtonSize)
                .contentShape(Circle())
                .adaptiveToolbarItem(if: usesToolbarChrome, in: Circle())
            }
        }
        .opacity(isEnabled ? 1 : 0.45)
        .disabled(!isEnabled)
        .accessibilityLabel("Thread actions")
    }

    private static let triggerIconSize: CGFloat = 24
    private static let minToolbarButtonSize: CGFloat = 28

    private static var triggerImage: UIImage {
        UIImage(systemName: "ellipsis") ?? UIImage()
    }
}

struct TurnThreadActionMenuItem {
    enum Icon {
        case system(String)
        case worktree

        var uiImage: UIImage? {
            switch self {
            case .system(let systemName):
                OutpostIcon.menuUIImage(systemName: systemName)
            case .worktree:
                CodexWorktreeIcon.toolbarMenuUIImage()
            }
        }
    }

    let title: String
    let icon: Icon
    var isEnabled: Bool = true
    let handler: () -> Void

    func uiAction() -> UIAction {
        let attributes: UIMenuElement.Attributes = isEnabled ? [] : .disabled
        return UIAction(
            title: title,
            image: icon.uiImage,
            attributes: attributes
        ) { _ in
            guard isEnabled else { return }
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            handler()
        }
    }
}

private struct UIKitThreadActionsToolbarButton: UIViewRepresentable {
    let isEnabled: Bool
    let actions: [TurnThreadActionMenuItem]
    let triggerImage: UIImage

    func makeCoordinator() -> Coordinator {
        Coordinator(actions: actions)
    }

    func makeUIView(context: Context) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)

        let button = UIButton(configuration: config)
        button.showsMenuAsPrimaryAction = true
        button.tintColor = .label
        button.accessibilityLabel = "Thread actions"
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .vertical)

        let coordinator = context.coordinator
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak coordinator] completion in
                completion(coordinator?.makeMenu().children ?? [])
            },
        ])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        var config = button.configuration ?? UIButton.Configuration.plain()
        config.image = triggerImage.withRenderingMode(.alwaysTemplate)
        button.configuration = config
        button.isEnabled = isEnabled
        button.accessibilityLabel = "Thread actions"
        context.coordinator.actions = actions
    }

    final class Coordinator {
        var actions: [TurnThreadActionMenuItem]

        init(actions: [TurnThreadActionMenuItem]) {
            self.actions = actions
        }

        // Builds fresh rows at presentation time so disabled/loading state stays current.
        func makeMenu() -> UIMenu {
            AppMenuPresentation.style(UIMenu(
                title: "",
                options: [.displayInline],
                children: actions.map { $0.uiAction() }
            ))
        }
    }
}

struct TurnThreadPathSheet: View {
    let context: TurnThreadNavigationContext
    let threadTitle: String
    var onRenameThread: ((String) -> Void)? = nil

    @State private var renamePrompt = ThreadRenamePromptState()
    @State private var didCopyPath = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if onRenameThread != nil {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Thread")
                                .font(AppFont.caption(weight: .semibold))
                                .foregroundStyle(.secondary)

                            HStack(alignment: .center, spacing: 12) {
                                Text(threadTitle)
                                    .font(AppFont.body(weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Button {
                                    HapticFeedback.shared.triggerImpactFeedback(style: .light)
                                    renamePrompt.present(currentTitle: threadTitle)
                                } label: {
                                    OutpostIcon.image(systemName: "pencil")
                                        .font(AppFont.system(size: 14, weight: .semibold))
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Rename conversation")
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("Path")
                                .font(AppFont.caption(weight: .semibold))
                                .foregroundStyle(.secondary)

                            Button {
                                HapticFeedback.shared.triggerImpactFeedback(style: .light)
                                copyPathToPasteboard()
                            } label: {
                                Group {
                                    if didCopyPath {
                                        OutpostIcon.image(systemName: "checkmark")
                                            .font(AppFont.system(size: 12, weight: .semibold))
                                    } else {
                                        Image("copy")
                                            .renderingMode(.template)
                                            .resizable()
                                            .scaledToFit()
                                    }
                                }
                                .frame(width: 16, height: 16)
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(didCopyPath ? "Path copied" : "Copy path")
                        }

                        Text(context.fullPath)
                            .font(AppFont.mono(.callout))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .navigationTitle(context.folderName)
            .navigationBarTitleDisplayMode(.inline)
            .adaptiveNavigationBar()
        }
        .presentationDetents([.fraction(0.4), .medium])
        .threadRenamePrompt(state: $renamePrompt) { newTitle in
            onRenameThread?(newTitle)
        }
    }

    // Copies the full local project path while keeping the sheet visible.
    private func copyPathToPasteboard() {
        UIPasteboard.general.string = context.fullPath
        withAnimation(.easeInOut(duration: 0.15)) {
            didCopyPath = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.15)) {
                didCopyPath = false
            }
        }
    }
}
