// Modified by Michael Tyson for Outpost.
// FILE: NewChatDraftView.swift
// Purpose: Compose-first New Chat surface that lets users pick a local folder
//          before the first send creates the real runtime thread.
// Layer: View
// Exports: NewChatDraftRoute, NewChatDraftView
// Depends on: SwiftUI, PhotosUI, CodexService, TurnComposerHostView,
//             SidebarNewChatProjectPickerSheet, SidebarLocalFolderBrowserSheet

import AVFoundation
import PhotosUI
import SwiftUI
import UIKit

struct NewChatDraftRoute: Hashable {
    let id: String
    let preferredProjectPath: String?
    let projectID: String?
    let source: NewChatDraftSource
    let preferredRuntimeProvider: CodexRuntimeProvider?

    init(
        id: String,
        preferredProjectPath: String?,
        source: NewChatDraftSource,
        preferredRuntimeProvider: CodexRuntimeProvider? = nil,
        projectID: String? = nil
    ) {
        self.id = id
        self.projectID = projectID
        self.preferredProjectPath = preferredProjectPath
        self.source = source
        self.preferredRuntimeProvider = preferredRuntimeProvider
    }

    var isFromGeneralChat: Bool {
        source == .generalChat
    }
}

// Tracks which sidebar affordance opened the draft. UI experiments can branch
// on `route.isFromGeneralChat` while keeping thread creation logic shared.
enum NewChatDraftSource: Hashable {
    case generalChat
    case folderChat
}

// Picks which leading toolbar affordance the New Chat surface should show.
// Pushed routes fall back to the system back chevron (same as the rest of the
// chats); drawer mode swaps in the hamburger so the sidebar stays one tap away.
enum NewChatDraftLeadingControl {
    case back
    case hamburger(action: () -> Void)
}

// Where the first send materializes the thread: the local checkout itself, or a
// managed worktree created at send time (mirrors Codex Desktop's draft mode —
// nothing is created on disk until the first message goes out).
private enum NewChatDraftRuntimeMode {
    case local
    case newWorktree
}

struct NewChatDraftView: View {
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    @Environment(CodexService.self) private var codex
    @Environment(\.openURL) private var openURL
    @Environment(\.reconnectAction) private var reconnectAction
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let route: NewChatDraftRoute
    var leadingControl: NewChatDraftLeadingControl = .back
    var onOpenTerminal: ((String?) -> Void)? = nil
    let onOpenThread: @MainActor @Sendable (CodexThread) -> Void

    @State private var viewModel = TurnViewModel()
    @State private var requestedVoice = false
    @State private var confirmVoice = false
    @State private var creatingVoiceChat: UUID?
    @State private var voiceError: String?
    @State private var isInputFocused = false
    @State private var terminalToggle = 0
    @State private var hasAutoFocusedComposer = false
    @State private var selectedProjectID: String?
    @State private var selectedProjectPath: String?
    @State private var projectlessChatRootPaths: [String] = []
    @State private var activeSheet: NewChatDraftSheet?
    @State private var hasInitializedProjectSelection = false
    @State private var showsChanges = false
    @State private var alertApprovalRequest: CodexApprovalRequest?
    @State private var isApprovalAlertPresented = false
    @State private var draftRuntimeMode: NewChatDraftRuntimeMode = .local
    @State private var selectedRuntimeProvider: CodexRuntimeProvider
    @State private var selectedOpenCodeModelID: String?
    @State private var selectedOpenCodeVariantID: String?
    @State private var openCodeModelsError: String?
    @State private var selectedWorktreeBaseBranch: String?
    @State private var isShowingCreateBranchPrompt = false
    @State private var newDraftBranchName = ""
    @State private var isShowingAllBranchesPicker = false
    @StateObject private var voiceInput = VoiceInputCoordinator()

    init(
        route: NewChatDraftRoute,
        leadingControl: NewChatDraftLeadingControl = .back,
        onOpenTerminal: ((String?) -> Void)? = nil,
        onOpenThread: @escaping @MainActor @Sendable (CodexThread) -> Void
    ) {
        self.route = route
        self.leadingControl = leadingControl
        self.onOpenTerminal = onOpenTerminal
        self.onOpenThread = onOpenThread
        _selectedRuntimeProvider = State(initialValue: route.preferredRuntimeProvider ?? .codex)
    }

    // UI-only check for layout experiments: true when opened from the general
    // sidebar Chat affordance, false when opened from a folder section button.
    private var isFromGeneralChat: Bool {
        route.isFromGeneralChat
    }

    var body: some View {
        let terminalKey = codex.terminalWorkspace(.draft(route.id))
        let hidesTitle = usesVerticalToolbar && terminalKey.map {
            codex.pairedTerminals.workspaces[$0].layout.state == .expanded
        } == true
        VStack(spacing: 0) {
            // Let the context rows yield space to the growing draft. A spacer
            // alone cannot shrink below the combined height of the pickers.
            ScrollView(.vertical) {
                if let pendingDraftUserMessage {
                    pendingDraftUserMessageView(pendingDraftUserMessage)
                } else {
                    if !codex.interruptedFirstSends.isEmpty && !viewModel.isSending {
                        recoveryMenu
                    }
                    promptStack
                        .padding(.bottom, 20)
                }
            }
            .defaultScrollAnchor(pendingDraftUserMessage == nil ? .bottom : .top, for: .alignment)
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.never)

            composer
                .layoutPriority(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .modifier(InlineTerminal(context:.draft(route.id), directory:selectedProjectPath,
                                 toggle:terminalToggle, composerFocused:$isInputFocused))
        .ignoresSafeArea(.container, edges: hidesTitle ? .top : [])
        .modifier(NewVoiceChatPrompt(requested: $requestedVoice, confirming: $confirmVoice,
                                      error: $voiceError, worktree: createsWorktree,
                                      start: createVoiceChat))
        .disabled(creatingVoiceChat != nil)
        .overlay {
            if creatingVoiceChat != nil {
                ProgressView("Opening voice chat…").padding().background(.regularMaterial, in: .rect(cornerRadius: 16))
            }
        }
        .navigationTitle(hidesTitle ? "" : "New thread")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if case .hamburger(let action) = leadingControl {
                if #available(iOS 27.1, *), usesVerticalToolbar {
                    VerticalSidebarToggle(action: action)
                } else {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: action) {
                            TwoLineHamburgerIcon()
                        }
                        .accessibilityLabel("Open menu")
                    }
                }
            }
            if !hidesTitle {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .title) { toolbarTitleLabel }
                } else {
                    ToolbarItem(placement: .principal) { toolbarTitleLabel }
                }
            }

            // Match the real thread toolbar so the Git/menu controls stay in one visual group
            // before and after the first message creates the runtime thread.
            if #available(iOS 27.1, *), usesVerticalToolbar {
                if hasSelectedProject {
                    ToolbarItem(placement: .topBarTrailing) { draftGitActionsButton }
                        .axisBehavior(.verticalPreferred)
                }
                if terminalKey == nil, onOpenTerminal != nil {
                    VerticalTerminalItem(
                        isDisabled: areDraftToolbarActionsDisabled,
                        action: openDraftTerminal
                    )
                }
            } else if #available(iOS 27.0, *) {
                if hasSelectedProject {
                    ToolbarItem(placement: .topBarTrailing) { draftGitActionsButton }
                }
                ToolbarOverflowMenu {
                    TurnThreadActionRows(actions: draftThreadActions)
                        .disabled(areDraftToolbarActionsDisabled)
                }
            } else if hasSelectedProject {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarTrailing) {
                        draftGitActionsButton
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        draftThreadActionsMenu
                    }
                } else {
                    ToolbarItem(placement: .topBarTrailing) {
                        draftToolbarActionCluster
                    }
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    draftThreadActionsMenu
                }
            }
        }
        .task {
            initializeProjectSelectionIfNeeded()
            if selectedRuntimeProvider == .opencode {
                if selectedOpenCodeModelID == nil,
                   route.source == .folderChat,
                   let projectPath = CodexThreadStartProjectBinding.normalizedProjectPath(route.preferredProjectPath) {
                    selectedOpenCodeModelID = codex.threads
                        .filter { $0.syncState == .live && $0.runtimeProvider == .opencode && $0.projectGroupPath == projectPath }
                        .max(by: { lhs, rhs in
                            (lhs.updatedAt ?? lhs.createdAt ?? .distantPast)
                                < (rhs.updatedAt ?? rhs.createdAt ?? .distantPast)
                        })?.model
                }
                loadOpenCodeModels()
            }
            refreshDraftGitStateIfNeeded()
            // Opening a fresh chat should land the cursor in the composer so the
            // keyboard is up and the user can type right away.
            autoFocusComposerIfNeeded()
            await refreshProjectlessChatRoots()
            refreshDraftGitStateIfNeeded()
        }
        .onChange(of: projectChoices) { _, _ in
            initializeProjectSelectionIfNeeded()
        }
        .onChange(of: codex.isConnected) { wasConnected, isConnected in
            if !isConnected {
                return
            }

            guard !wasConnected, isConnected else { return }
            refreshDraftGitStateIfNeeded()
            if selectedRuntimeProvider == .opencode { loadOpenCodeModels() }
        }
        .onChange(of: selectedRuntimeProvider) { _, provider in
            if provider == .opencode {
                viewModel.setPlanModeArmed(false)
                loadOpenCodeModels()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            if phase == .background {
                creatingVoiceChat = nil
                codex.voiceSession.cancelNavigation()
            }
            handleVoiceScenePhaseChange(phase)
            viewModel.saveLifecycleLocalDraft(codex: codex, threadID: route.id)
        }
        .onChange(of: selectedProjectPath) { _, _ in
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles when the parent re-renders.
            DispatchQueue.main.async { [viewModel] in
                viewModel.clearComposerAutocomplete()
            }
            // Runtime mode and base branch are per-repo choices; a folder
            // switch resets them so a stale base can't leak across projects.
            draftRuntimeMode = .local
            selectedWorktreeBaseBranch = nil
            refreshDraftGitStateForSelectedProject()
        }
        .sheet(item: $activeSheet) { sheet in
            sheetContent(sheet)
        }
        .sheet(isPresented: $isShowingAllBranchesPicker) {
            allBranchesPickerSheet
        }
        .newGitBranchPrompt(isPresented: $isShowingCreateBranchPrompt, branchName: $newDraftBranchName) { branchName in
            createDraftBranch(branchName)
        }
        .sheet(isPresented: $showsChanges) {
            RepositoryChangesSheet(codex: codex, branch: viewModel.currentGitBranch, workingDirectory: selectedProjectPath, threadID: nil)
        }
        .turnViewAlerts(
            alertApprovalRequest: $alertApprovalRequest,
            isApprovalAlertPresented: $isApprovalAlertPresented,
            isShowingNothingToCommitAlert: isShowingNothingToCommitAlertBinding,
            gitSyncAlert: gitSyncAlertBinding,
            openOnDesktopErrorMessage: .constant(nil),
            onDeclineApproval: { _ in },
            onApproveApproval: { _ in },
            onConfirmGitSyncAction: { action in
                viewModel.confirmGitSyncAlertAction(
                    action,
                    codex: codex,
                    workingDirectory: selectedProjectPath,
                    threadID: route.id,
                    activeTurnID: nil
                )
            },
            onDismissGitSyncAlert: {
                viewModel.dismissGitSyncAlert()
            }
        )
        .fullScreenCover(isPresented: isCameraPresentedBinding) {
            CameraImagePicker { data in
                viewModel.enqueueCapturedImageData(data, codex: codex, threadID: route.id)
            }
            .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: isPhotoPickerPresentedBinding,
            selection: photoPickerItemsBinding,
            maxSelectionCount: max(1, viewModel.remainingAttachmentSlots),
            matching: .images,
            preferredItemEncoding: .automatic
        )
        .onChange(of: viewModel.photoPickerItems) { _, newItems in
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles when the parent re-renders.
            DispatchQueue.main.async { [viewModel] in
                viewModel.enqueuePhotoPickerItems(newItems, codex: codex, threadID: route.id)
                viewModel.photoPickerItems = []
            }
        }
        .onDisappear {
            creatingVoiceChat = nil
            handleVoiceViewDisappear()
        }
        .animation(.easeInOut(duration: 0.18), value: pendingDraftUserMessage?.id)
    }

    private var recoveryMenu: some View {
        Menu("Recover interrupted prompt", systemImage: "arrow.counterclockwise") {
            Section("Check the original chat before resending. Confirm the selected project.") {
                ForEach(codex.interruptedFirstSends, id: \.key) { entry in
                    Menu(entry.value.input.isEmpty ? "Attachment or review" : String(entry.value.input.prefix(80))) {
                        Button("Restore to empty composer") {
                            guard !viewModel.hasComposerDraftContent,
                                  var draft = codex.composerDraft(for: entry.key) else { return }
                            draft.firstSendKey = entry.key
                            draft.firstSendTarget = nil
                            codex.setComposerDraft(draft, for: route.id)
                            viewModel.restoreSavedLocalDraftIfNeeded(codex: codex, threadID: route.id)
                            codex.persistComposerDrafts()
                        }
                        .disabled(viewModel.hasComposerDraftContent)
                        Button("Discard recovery copy", role: .destructive) {
                            codex.discardFirstSend(entry.key)
                        }
                    }
                }
            }
        }
    }

    // Shows the first user bubble while the app is still waiting for thread/start.
    private var pendingDraftUserMessage: CodexMessage? {
        codex.messages(for: route.id).last { message in
            message.role == .user && message.deliveryState == .pending
        }
    }

    private func pendingDraftUserMessageView(_ message: CodexMessage) -> some View {
        UserMessageBubble(
            message: message,
            text: message.text,
            actionText: message.text,
            isRetryAvailable: false,
            onRetryUserMessage: { _ in }
        )
        .padding(.horizontal, draftTimelineHorizontalPadding)
        .padding(.top, 12)
        .frame(maxWidth: .infinity)
        .transition(.opacity)
    }

    private var draftTimelineHorizontalPadding: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 20 : 16
    }

    // Unified draft context for every route (general chat and folder chats):
    // one place to pick the folder, Local vs new worktree, and the branch —
    // all through plain context menus, mirroring Codex Desktop's new-task rows.
    private var promptStack: some View {
        draftContextRows
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
    }

    // Near-label gray: almost white in dark mode, almost black in light —
    // dimmer than `.primary` but clearly brighter than `.secondary`.
    private var draftContextRowForeground: Color {
        Color(.label).opacity(0.88)
    }

    // The Git rows appear only once a folder with an initialized repo is bound;
    // rootless Quick Chat shows just the folder row so it can become project-backed.
    private var showsGitContextRows: Bool {
        hasSelectedProject && viewModel.isGitRepositoryInitialized
    }

    private var draftContextRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            UIKitMenuButton {
                draftContextRowLabel(title: folderPillLabel) {
                    pickerIcon
                }
            } menu: {
                folderPickerMenu()
            }
            .accessibilityLabel("Select folder")
            .accessibilityValue(folderPillLabel)

            UIKitMenuButton {
                draftContextRowLabel(title: selectedRuntimeProvider == .codex ? "Codex" : "OpenCode") {
                    providerIcon
                }
            } menu: {
                providerMenu()
            }
            .accessibilityLabel("Runtime provider")
            .accessibilityValue(selectedRuntimeProvider == .codex ? "Codex" : "OpenCode")

            if selectedRuntimeProvider == .opencode {
                UIKitMenuButton {
                    draftContextRowLabel(title: openCodeModelRowTitle) {
                        OutpostIcon.image(systemName: "cpu", size: 19)
                    }
                } menu: {
                    openCodeModelMenu()
                }
                .accessibilityLabel("OpenCode model")
                .accessibilityValue(selectedOpenCodeModel.map { "\($0.displayName), \($0.tier.title)" } ?? "No model selected")

                if let openCodeModelsError {
                    Text(openCodeModelsError)
                        .font(AppFont.caption())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                    Button("Retry OpenCode models") { loadOpenCodeModels(force: true) }
                        .font(AppFont.caption(weight: .semibold))
                        .padding(.horizontal, 8)
                }
            }

            if showsGitContextRows {
                UIKitMenuButton {
                    draftContextRowLabel(title: draftRuntimeMode == .newWorktree ? "New worktree" : "Work locally") {
                        if draftRuntimeMode == .newWorktree {
                            CodexWorktreeIcon(pointSize: 19)
                        } else {
                            OutpostIcon.image(systemName: "laptopcomputer", size: 19)
                        }
                    }
                } menu: {
                    draftRuntimeModeMenu()
                }
                .accessibilityLabel("Where to work")
                .accessibilityValue(draftRuntimeMode == .newWorktree ? "New worktree" : "Work locally")

                UIKitMenuButton {
                    draftContextRowLabel(title: draftBranchLabel) {
                        OutpostIcon.image(systemName: "outpost.git-branch", size: 19)
                    }
                } menu: {
                    draftBranchMenu()
                }
                .disabled(viewModel.isSwitchingGitBranch || viewModel.isLoadingGitBranchTargets)
                .accessibilityLabel(draftRuntimeMode == .newWorktree ? "Worktree base branch" : "Current branch")
                .accessibilityValue(draftBranchLabel)
            }
        }
    }

    // One reference row: fixed icon column, near-label gray, small selector chevron.
    private func draftContextRowLabel(title: String, @ViewBuilder icon: () -> some View) -> some View {
        HStack(spacing: 10) {
            icon()
                .foregroundStyle(draftContextRowForeground)
                .frame(width: 24, height: 24)
            Text(title)
                .font(AppFont.body(weight: .regular))
                .foregroundStyle(draftContextRowForeground)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.up.chevron.down")
                .font(AppFont.caption(weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
    }

    private var providerIcon: some View {
        RuntimeProviderIcon(
            provider: selectedRuntimeProvider,
            size: 20,
            color: draftContextRowForeground
        )
    }

    private var selectedOpenCodeModel: OpenCodeModelOption? {
        codex.openCodeModel(id: selectedOpenCodeModelID)
    }

    private var openCodeModelRowTitle: String {
        if let selectedOpenCodeModel {
            return selectedOpenCodeModel.displayName
        }
        return codex.isLoadingOpenCodeModels ? "Loading OpenCode models…" : "Select OpenCode model"
    }

    private func providerMenu() -> UIMenu {
        let codexAction = UIAction(title: "Codex", state: selectedRuntimeProvider == .codex ? .on : .off) { _ in
            selectedRuntimeProvider = .codex
        }
        let openCodeAction = UIAction(title: "OpenCode", state: selectedRuntimeProvider == .opencode ? .on : .off) { _ in
            selectedRuntimeProvider = .opencode
        }
        return UIMenu(options: [.displayInline, .singleSelection], children: [codexAction, openCodeAction])
    }

    // One submenu per tier keeps the long Zen catalog from burying Free and Go;
    // the tier holding the current pick shows it as the submenu subtitle.
    private func openCodeModelMenu() -> UIMenu {
        let sections: [UIMenuElement] = OpenCodeModelTier.allCases.compactMap { tier in
            let models = codex.openCodeModels.filter { $0.tier == tier }
            guard !models.isEmpty else { return nil }
            let actions = models.map { model in
                UIAction(
                    title: model.displayName,
                    state: selectedOpenCodeModelID == model.id ? .on : .off
                ) { _ in
                    selectedOpenCodeModelID = model.id
                    selectedOpenCodeVariantID = nil
                }
            }
            let menu = UIMenu(title: tier.title, children: actions)
            menu.subtitle = models.first { $0.id == selectedOpenCodeModelID }?.displayName
                ?? "\(models.count) models"
            return menu
        }
        let retry = UIAction(title: "Refresh models", image: UIImage(systemName: "arrow.clockwise")) { _ in
            loadOpenCodeModels(force: true)
        }
        return UIMenu(children: sections + [retry])
    }

    private func loadOpenCodeModels(force: Bool = false) {
        guard codex.isConnected, !codex.isLoadingOpenCodeModels, force || codex.openCodeModels.isEmpty else { return }
        openCodeModelsError = nil
        Task { @MainActor in
            do {
                let openCodeModels = try await codex.listOpenCodeModels()
                if let selectedOpenCodeModelID,
                   !openCodeModels.contains(where: { $0.id == selectedOpenCodeModelID }) {
                    self.selectedOpenCodeModelID = nil
                    selectedOpenCodeVariantID = nil
                } else if let selectedOpenCodeVariantID,
                          let model = openCodeModels.first(where: { $0.id == selectedOpenCodeModelID }),
                          !model.supportsVariant(selectedOpenCodeVariantID) {
                    self.selectedOpenCodeVariantID = nil
                }
                if openCodeModels.isEmpty {
                    openCodeModelsError = "No OpenCode Zen, Go, or Free models are available. Set up OpenCode on your Mac and retry."
                }
            } catch {
                openCodeModelsError = "\(error.localizedDescription) Install OpenCode on your Mac, sign in to Zen or Go if needed, and retry."
            }
        }
    }

    private var toolbarTitleLabel: some View {
        TurnChatToolbarTitleLabel(
            title: "New thread",
            subtitle: placeholderFolderName ?? trustedHostName,
            // General chat uses the inline context menu; folder-backed drafts can still open the sheet.
            onTap: !isFromGeneralChat && hasSelectedProject ? { activeSheet = .projectPicker } : nil,
            accessibilityHint: !isFromGeneralChat && hasSelectedProject ? "Opens the project picker" : nil
        )
    }

    // Drafts expose Git state/actions whenever a folder is selected (including the
    // general-chat default seeded from the latest used project).
    private var draftGitActionsButton: some View {
        TurnGitActionsToolbarButton(
            isEnabled: isDraftGitActionEnabled,
            disabledActions: areDraftToolbarActionsDisabled ? Set(TurnGitActionKind.allCases) : viewModel.disabledGitActions,
            isRunningAction: viewModel.isRunningGitAction,
            loadingTitle: nil,
            showsDiscardRuntimeChangesAndSync: viewModel.shouldShowDiscardRuntimeChangesAndSync,
            gitSyncState: viewModel.gitSyncState,
            onTapRepoDiff: areDraftToolbarActionsDisabled ? nil : {
                showsChanges = true
            },
            onSelect: handleDraftGitActionSelection,
            usesToolbarChrome: !usesVerticalToolbar
        )
        .opacity(areDraftToolbarActionsDisabled ? 0.45 : 1)
        .disabled(areDraftToolbarActionsDisabled)
    }

    // Mirrors the regular chat ellipsis chrome only when a folder-backed draft can act on a cwd.
    private var draftThreadActionsMenu: some View {
        TurnThreadActionsMenuButton(
            isLoading: false,
            isEnabled: !areDraftToolbarActionsDisabled,
            actions: draftThreadActions
        )
    }

    private var draftToolbarActionCluster: some View {
        TurnToolbarActionCluster(
            isEnabled: isDraftGitActionEnabled,
            disabledActions: areDraftToolbarActionsDisabled ? Set(TurnGitActionKind.allCases) : viewModel.disabledGitActions,
            isRunningAction: viewModel.isRunningGitAction,
            loadingTitle: nil,
            showsDiscardRuntimeChangesAndSync: viewModel.shouldShowDiscardRuntimeChangesAndSync,
            gitSyncState: viewModel.gitSyncState,
            onTapRepoDiff: areDraftToolbarActionsDisabled ? nil : {
                showsChanges = true
            },
            onGitAction: handleDraftGitActionSelection,
            isThreadActionLoading: false,
            threadActions: draftThreadActions
        )
    }

    private func openDraftTerminal() {
        if codex.terminalWorkspace(.draft(route.id)) != nil {
            terminalToggle &+= 1
        } else {
            onOpenTerminal?(selectedProjectPath)
        }
    }

    private var draftThreadActions: [TurnThreadActionMenuItem] {
        [
            TurnThreadActionMenuItem(
                title: "Open Terminal Here",
                icon: .system("terminal"),
                isEnabled: !areDraftToolbarActionsDisabled && onOpenTerminal != nil
            ) {
                openDraftTerminal()
            },
        ]
    }

    private var areDraftToolbarActionsDisabled: Bool {
        !hasSelectedProject
    }

    private var isDraftGitActionEnabled: Bool {
        !areDraftToolbarActionsDisabled
            && viewModel.gitRepoSync != nil
            && viewModel.canRunGitAction(
                isConnected: codex.isConnected,
                isThreadRunning: false,
                hasGitWorkingDirectory: selectedProjectPath != nil
            )
    }

    // Drafts refresh only the selected project's Git state so the secondary
    // composer bar can show Local/branch controls before the first send.
    private func refreshDraftGitStateIfNeeded() {
        guard hasSelectedProject, codex.isConnected else {
            return
        }
        viewModel.refreshGitBranchTargets(
            codex: codex,
            workingDirectory: selectedProjectPath,
            threadID: route.id
        )
    }

    private func refreshDraftGitStateForSelectedProject() {
        resetDraftGitState()
        refreshDraftGitStateIfNeeded()
    }

    private func resetDraftGitState() {
        viewModel.gitRepoSync = nil
        viewModel.currentGitBranch = ""
        viewModel.availableGitBranchTargets = []
        viewModel.gitBranchesCheckedOutElsewhere = []
        viewModel.gitWorktreePathsByBranch = [:]
        viewModel.gitLocalCheckoutPath = nil
        viewModel.gitDefaultBranch = ""
        viewModel.selectedGitBaseBranch = ""
    }

    private var hasSelectedProject: Bool {
        selectedProjectPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func handleDraftGitActionSelection(_ action: TurnGitActionKind) {
        guard isDraftGitActionEnabled else { return }
        viewModel.triggerGitAction(
            action,
            codex: codex,
            workingDirectory: selectedProjectPath,
            threadID: route.id,
            activeTurnID: nil
        )
    }

    private var isShowingNothingToCommitAlertBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isShowingNothingToCommitAlert },
            set: { viewModel.isShowingNothingToCommitAlert = $0 }
        )
    }

    private var gitSyncAlertBinding: Binding<TurnGitSyncAlert?> {
        Binding(
            get: { viewModel.gitSyncAlert },
            set: { newValue in
                if let newValue {
                    viewModel.gitSyncAlert = newValue
                } else {
                    viewModel.dismissGitSyncAlert()
                }
            }
        )
    }

    private var placeholderFolderName: String? {
        guard let selectedProjectPath,
              !selectedProjectPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return codex.projects.first { $0.id == selectedProjectID && $0.roots.contains(selectedProjectPath) }?.name
            ?? selectedProjectPath.pathDisplayName
    }

    // Always reads the same way as the toolbar subtitle so the inline pill and
    // the navigation block never disagree on the currently bound folder.
    private var folderPillLabel: String {
        placeholderFolderName ?? "Quick Chat"
    }

    // Builds the folder-only context menu used by the draft's folder row.
    private func folderPickerMenu() -> UIMenu {
        guard !projectChoices.isEmpty else {
            return UIMenu(children: [
                UIAction(
                    title: "No folders available",
                    image: OutpostIcon.menuUIImage(systemName: "folder"),
                    attributes: [.disabled]
                ) { _ in },
            ])
        }

        let actions = projectChoices.map { choice in
            UIAction(
                title: choice.label,
                image: OutpostIcon.menuUIImage(systemName: choice.iconSystemName),
                state: selectedProjectPath == choice.projectPath && (selectedProjectID == nil || selectedProjectID == choice.projectID) ? .on : .off
            ) { _ in
                HapticFeedback.shared.triggerImpactFeedback(style: .light)
                selectedProjectID = choice.projectID
                selectedProjectPath = choice.projectPath
            }
        }

        return UIMenu(title: "", options: [.displayInline, .singleSelection], children: actions)
    }

    // Uses the custom Outpost folder glyph so the inline picker matches the rest of the sidebar.
    private var pickerIcon: some View {
        Image(systemName: "folder")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 21, height: 21)
    }

    // ─── Runtime + branch rows ───────────────────────────────────

    private func draftRuntimeModeMenu() -> UIMenu {
        let localAction = UIAction(
            title: "Work locally",
            image: OutpostIcon.menuUIImage(systemName: "laptopcomputer"),
            state: draftRuntimeMode == .local ? .on : .off
        ) { _ in
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            draftRuntimeMode = .local
        }
        let worktreeAction = UIAction(
            title: "New worktree",
            image: CodexWorktreeIcon.menuImage(pointSize: 16),
            state: draftRuntimeMode == .newWorktree ? .on : .off
        ) { _ in
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            draftRuntimeMode = .newWorktree
        }
        return UIMenu(options: [.displayInline, .singleSelection], children: [localAction, worktreeAction])
    }

    // Local mode reflects (and switches) the checkout; worktree mode only picks
    // the base branch that the managed worktree will be cut from at first send.
    private var draftBranchLabel: String {
        if draftRuntimeMode == .newWorktree,
           let selectedWorktreeBaseBranch,
           !selectedWorktreeBaseBranch.isEmpty {
            return selectedWorktreeBaseBranch
        }
        return outpostVisibleBranchLabel(
            currentBranch: viewModel.currentGitBranch,
            defaultBranch: viewModel.gitDefaultBranch
        )
    }

    // Keeps the context menu scannable; the full searchable picker stays one tap away.
    private static let maxRecentBranchesInMenu = 7

    private func draftBranchMenu() -> UIMenu {
        // Default branch first, then the rest in bridge order (most recent first).
        var orderedBranches = viewModel.availableGitBranchTargets
        let defaultBranch = viewModel.gitDefaultBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !defaultBranch.isEmpty, let defaultIndex = orderedBranches.firstIndex(of: defaultBranch) {
            orderedBranches.remove(at: defaultIndex)
            orderedBranches.insert(defaultBranch, at: 0)
        }
        let recentBranches = orderedBranches.prefix(Self.maxRecentBranchesInMenu)

        let branchActions = recentBranches.map { branch in
            // Any branch can seed a detached worktree, so "open elsewhere" only
            // blocks selection when it would mean switching the local checkout.
            let isDisabled = draftRuntimeMode == .local && outpostCurrentBranchSelectionIsDisabled(
                branch: branch,
                currentBranch: viewModel.currentGitBranch,
                gitBranchesCheckedOutElsewhere: viewModel.gitBranchesCheckedOutElsewhere,
                gitWorktreePathsByBranch: viewModel.gitWorktreePathsByBranch,
                allowsSelectingCurrentBranch: true
            )
            return UIAction(
                title: branch,
                image: OutpostIcon.menuUIImage(systemName: "outpost.git-branch"),
                attributes: isDisabled ? [.disabled] : [],
                state: branch == draftBranchLabel ? .on : .off
            ) { _ in
                selectDraftBranch(branch)
            }
        }
        let recentSection = UIMenu(
            title: "Recent branches",
            options: [.displayInline, .singleSelection],
            children: branchActions
        )

        var trailingActions: [UIMenuElement] = []
        if draftRuntimeMode == .local {
            // Creating a branch only makes sense when it becomes the checkout;
            // a worktree base must already exist.
            trailingActions.append(UIAction(
                title: "New branch...",
                image: OutpostIcon.menuUIImage(systemName: "plus")
            ) { _ in
                newDraftBranchName = "outpost/"
                isShowingCreateBranchPrompt = true
            })
        }
        if orderedBranches.count > recentBranches.count {
            trailingActions.append(UIAction(
                title: "All branches...",
                image: OutpostIcon.menuUIImage(systemName: "magnifyingglass")
            ) { _ in
                isShowingAllBranchesPicker = true
            })
        }

        guard !trailingActions.isEmpty else {
            return recentSection
        }
        return UIMenu(children: [
            recentSection,
            UIMenu(options: [.displayInline], children: trailingActions),
        ])
    }

    private func selectDraftBranch(_ branch: String) {
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        switch draftRuntimeMode {
        case .newWorktree:
            selectedWorktreeBaseBranch = branch
        case .local:
            guard hasSelectedProject else { return }
            viewModel.requestSwitchGitBranch(
                to: branch,
                codex: codex,
                workingDirectory: selectedProjectPath,
                threadID: route.id,
                activeTurnID: nil
            )
        }
    }

    private func createDraftBranch(_ rawName: String) {
        let branchName = outpostNormalizedCreatedBranchName(rawName)
        guard !branchName.isEmpty, hasSelectedProject else { return }
        viewModel.requestCreateGitBranch(
            named: branchName,
            codex: codex,
            workingDirectory: selectedProjectPath,
            threadID: route.id,
            activeTurnID: nil
        )
    }

    // Full searchable picker for repos with more branches than the menu shows.
    private var allBranchesPickerSheet: some View {
        NavigationStack {
            TurnGitBranchPickerSheet(
                branches: viewModel.availableGitBranchTargets.filter { $0 != viewModel.gitDefaultBranch },
                gitBranchesCheckedOutElsewhere: draftRuntimeMode == .local
                    ? viewModel.gitBranchesCheckedOutElsewhere
                    : [],
                gitWorktreePathsByBranch: viewModel.gitWorktreePathsByBranch,
                selectedBranch: draftBranchLabel,
                defaultBranch: outpostSelectableDefaultBranch(
                    defaultBranch: viewModel.gitDefaultBranch,
                    availableGitBranchTargets: viewModel.availableGitBranchTargets
                ),
                currentBranch: viewModel.currentGitBranch,
                allowsSelectingCurrentBranch: true,
                sectionTitle: "Branches",
                navigationTitle: draftRuntimeMode == .newWorktree ? "Base Branch" : "Current Branch",
                isLoading: viewModel.isLoadingGitBranchTargets,
                isSwitching: viewModel.isSwitchingGitBranch,
                onSelect: { branch in
                    selectDraftBranch(branch)
                    isShowingAllBranchesPicker = false
                },
                onCreateBranch: { branchName in
                    createDraftBranch(branchName)
                    isShowingAllBranchesPicker = false
                },
                onRefresh: { refreshDraftGitStateIfNeeded() }
            )
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }

    private var trustedHostName: String? {
        let trimmed = (codex.trustedPairPresentation?.name ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if let voiceRecoveryPresentation {
                ConnectionRecoveryCard(
                    snapshot: voiceRecoveryPresentation.snapshot,
                    onTap: {
                        handleVoiceRecoveryAction(voiceRecoveryPresentation.action)
                    },
                    onDismiss: {
                        voiceInput.clearRecovery()
                    }
                )
                .padding(.horizontal, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            TurnComposerHostView(
                viewModel: viewModel,
                codex: codex,
                thread: draftThread,
                usesThreadRuntimeSettings: false,
                activeTurnID: nil,
                isThreadRunning: false,
                isEmptyThread: true,
                isWorktreeProject: false,
                canForkLocally: false,
                isInputFocused: $isInputFocused,
                orderedModelOptions: orderedModelOptions,
                selectedModelTitle: selectedModelTitle,
                openCodeVariantID: selectedOpenCodeVariantID,
                onSelectOpenCodeVariant: { selectedOpenCodeVariantID = $0 },
                isSendDisabledOverride: selectedRuntimeProvider == .opencode && selectedOpenCodeModel == nil,
                reasoningDisplayOptions: reasoningDisplayOptions,
                // The draft's folder/runtime/branch rows own Git context now, so
                // the composer's collapsible cluster stays off to avoid two
                // competing branch pickers on one screen.
                showsGitControls: false,
                isGitBranchSelectorEnabled: false,
                onStartCodeReviewThread: { target in
                    viewModel.applyPendingComposerAction(.codeReview(target: target.codexPendingTarget))
                },
                onStartForkThreadLocally: {},
                onOpenForkWorktree: {},
                onOpenFeedbackMail: {},
                onShowStatus: {},
                allowsGoalCommand: false,
                voiceInput: voiceInput,
                onTapVoice: handleVoiceButtonTap,
                onSend: sendDraft,
                showsSecondaryBar: true
            )
            .environment(\.startCodexVoice, canCreateVoiceChat ? $requestedVoice : nil)
        }
        .animation(.easeInOut(duration: 0.18), value: voiceRecoveryPresentation?.snapshot.summary)
        .animation(.easeInOut(duration: 0.18), value: voiceInput.isInputActive)
    }

    private var draftThread: CodexThread {
        CodexThread(
            id: route.id,
            title: "New thread",
            cwd: selectedProjectPath,
            model: selectedRuntimeProvider == .opencode ? selectedOpenCodeModelID : nil,
            runtimeProvider: selectedRuntimeProvider
        )
    }

    private var projectChoices: [SidebarProjectChoice] {
        SidebarThreadGrouping.makeProjectChoices(
            from: codex.threads,
            projectlessRootPaths: projectlessChatRootPaths,
            projects: codex.projects,
            removedProjectRoots: codex.removedProjectRoots
        )
    }

    private var orderedModelOptions: [CodexModelOption] {
        TurnComposerMetaMapper.orderedModels(from: codex.availableModels)
    }

    private var reasoningDisplayOptions: [TurnComposerReasoningDisplayOption] {
        TurnComposerMetaMapper.reasoningDisplayOptions(
            from: codex.supportedReasoningEffortsForSelectedModel().map(\.reasoningEffort)
        )
    }

    private var selectedModelTitle: String {
        if selectedRuntimeProvider == .opencode {
            return selectedOpenCodeModel?.displayName ?? "Select OpenCode model"
        }
        if let selectedModel = codex.selectedModelOption() {
            return TurnComposerMetaMapper.modelTitle(for: selectedModel)
        }

        return TurnComposerMetaMapper.modelTitle(forIdentifier: codex.selectedModelId)
    }

    private var isVoiceInputActive: Bool {
        voiceInput.isInputActive
    }

    private var voiceRecoveryPresentation: VoiceRecoveryPresentation? {
        voiceInput.recovery
    }

    private var isPhotoPickerPresentedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isPhotoPickerPresented },
            set: { viewModel.isPhotoPickerPresented = $0 }
        )
    }

    private var isCameraPresentedBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isCameraPresented },
            set: { viewModel.isCameraPresented = $0 }
        )
    }

    private var photoPickerItemsBinding: Binding<[PhotosPickerItem]> {
        Binding(
            get: { viewModel.photoPickerItems },
            set: { viewModel.photoPickerItems = $0 }
        )
    }

    private func initializeProjectSelectionIfNeeded() {
        guard !hasInitializedProjectSelection else { return }

        // A general-chat route without a preferred path is an explicit rootless Quick Chat.
        // Keep it unbound instead of falling back to the first recent project.
        guard !(isFromGeneralChat && route.preferredProjectPath == nil) else {
            selectedProjectPath = nil
            hasInitializedProjectSelection = true
            return
        }

        selectedProjectPath = CodexThreadStartProjectBinding.normalizedProjectPath(route.preferredProjectPath)
            ?? projectChoices.first?.projectPath
        selectedProjectID = route.projectID ?? projectChoices.first { $0.projectPath == selectedProjectPath }?.projectID
        hasInitializedProjectSelection = selectedProjectPath != nil || !projectChoices.isEmpty
    }

    // Focus the composer once when the draft first opens, unless the user has
    // already started typing (e.g. returning to a draft with restored text).
    private func autoFocusComposerIfNeeded() {
        guard !hasAutoFocusedComposer, viewModel.input.isEmpty else { return }
        hasAutoFocusedComposer = true
        isInputFocused = true
    }

    private func refreshProjectlessChatRoots() async {
        guard codex.isConnected else { return }

        do {
            let roots = try await codex.fetchProjectlessChatRoots().roots
            guard roots != projectlessChatRootPaths else { return }
            projectlessChatRootPaths = roots
            initializeProjectSelectionIfNeeded()
        } catch {
            // Project grouping still has built-in fallbacks for older local bridges.
        }
    }

    private var createsWorktree: Bool {
        draftRuntimeMode == .newWorktree && showsGitContextRows && selectedProjectPath != nil
    }

    private var canCreateVoiceChat: Bool {
        selectedRuntimeProvider == .codex && codex.isInitialized && codex.isConnected
            && !isVoiceInputActive && !codex.voiceSession.blocksPromotion && !viewModel.isSending
            && !viewModel.hasBlockingAttachmentState && creatingVoiceChat == nil
    }

    private func openCreatedThread(_ thread: CodexThread) {
        if let source = codex.terminalWorkspace(.draft(route.id)),
           let destination = codex.terminalWorkspace(.thread(thread.id)) {
            do { try codex.pairedTerminals.workspaces.promote(source, to: destination) }
            catch { codex.lastErrorMessage = "Couldn’t link the draft terminal. Open it from All Terminals." }
        }
        onOpenThread(thread)
    }

    private func createVoiceChat() {
        guard canCreateVoiceChat else { return }
        let token = UUID()
        creatingVoiceChat = token
        isInputFocused = false
        let generation = codex.voiceConnectionGeneration
        let path = selectedProjectPath
        let project = selectedProjectID
        let worktree = createsWorktree
        let branch = selectedWorktreeBaseBranch ?? (viewModel.currentGitBranch.isEmpty ? nil : viewModel.currentGitBranch)
        Task { @MainActor in
            defer { if creatingVoiceChat == token { creatingVoiceChat = nil } }
            do {
                let status = try await codex.sendRequest(method: "outpost/voice/status", params: .object([:]),
                                                         timeoutNanoseconds: 5_000_000_000)
                guard creatingVoiceChat == token, generation == codex.voiceConnectionGeneration else { return }
                guard status.result?.objectValue?["version"]?.intValue == 1 else {
                    voiceError = "Update the Mac companion and Codex to use voice."
                    return
                }
                let allowed = await AVAudioApplication.requestRecordPermission()
                guard creatingVoiceChat == token, generation == codex.voiceConnectionGeneration else { return }
                guard allowed else { voiceError = "Allow microphone access for Outpost in Settings."; return }
                let thread = try await VoiceChatCreation.$valid.withValue({
                    creatingVoiceChat == token && generation == codex.voiceConnectionGeneration
                }) {
                    if worktree, let path {
                        return try await WorktreeFlowCoordinator.startNewWorktreeChat(
                            preferredProjectPath: path, baseBranch: branch, codex: codex)
                    }
                    return try await codex.startThreadIfReady(preferredProjectPath: path, preferredProjectID: project)
                }
                guard creatingVoiceChat == token, generation == codex.voiceConnectionGeneration else { return }
                viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
                codex.setComposerDraft(nil, for: route.id, persistToDisk: true)
                viewModel.clearComposer()
                codex.voiceSession.openAfterNavigation(thread.id, on: codex)
                openCreatedThread(thread)
            } catch {
                if creatingVoiceChat == token { voiceError = "Couldn’t create a voice chat. Check the Mac connection and selected project." }
            }
        }
    }

    private func sendDraft() {
        guard creatingVoiceChat == nil, !isVoiceInputActive else { return }
        guard selectedRuntimeProvider == .codex || selectedOpenCodeModel != nil else { return }
        let frozenProvider = selectedRuntimeProvider
        let frozenOpenCodeModelID = selectedRuntimeProvider == .opencode ? selectedOpenCodeModelID : nil
        let frozenOpenCodeVariantID = selectedRuntimeProvider == .opencode ? selectedOpenCodeVariantID : nil
        isInputFocused = false

        let openThread: @MainActor @Sendable (CodexThread) -> Void = openCreatedThread

        // Worktree mode defers everything to first send: the managed worktree
        // is cut from the chosen base branch only when a message actually goes out.
        var makeWorktreeThread: (@MainActor @Sendable () async throws -> CodexThread)?
        if draftRuntimeMode == .newWorktree,
           showsGitContextRows,
           let projectPath = selectedProjectPath {
            // Match what the branch row shows: explicit pick, else the current
            // checkout branch; only with neither does the repo default apply.
            let currentBranch = viewModel.currentGitBranch.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseBranch = selectedWorktreeBaseBranch ?? (currentBranch.isEmpty ? nil : currentBranch)
            let codex = codex
            makeWorktreeThread = {
                try await WorktreeFlowCoordinator.startNewWorktreeChat(
                    preferredProjectPath: projectPath,
                    baseBranch: baseBranch,
                    codex: codex,
                    runtimeProvider: frozenProvider,
                    openCodeModelID: frozenOpenCodeModelID,
                    openCodeVariantID: frozenOpenCodeVariantID
                )
            }
        }

        viewModel.sendNewThread(
            codex: codex,
            draftThreadID: route.id,
            preferredProjectPath: selectedProjectPath,
            preferredProjectID: selectedProjectID,
            runtimeProvider: frozenProvider,
            openCodeModelID: frozenOpenCodeModelID,
            openCodeVariantID: frozenOpenCodeVariantID,
            makeThread: makeWorktreeThread,
            onThreadCreated: openThread
        )
    }

    // Switches the draft composer between ready, recording, and transcription states.
    private func handleVoiceButtonTap() {
        dismissVoiceInputFocus()
        voiceInput.handleButtonTap(viewModel: viewModel) { final in
            viewModel.saveLocalDraft(codex: codex, threadID: route.id, persistToDisk: final)
        }
    }

    private func handleVoiceScenePhaseChange(_ phase: ScenePhase) {
        if phase == .background { voiceInput.finish() }
    }

    private func handleVoiceViewDisappear() {
        if scenePhase == .active { voiceInput.cancelInputIfNeeded() }
        else { voiceInput.finish() }
    }

    private func handleVoiceRecoveryAction(_ action: VoiceRecoveryAction) {
        switch action {
        case .openSystemSettings:
            guard let settingsURL = URL(string: UIApplication.openSettingsURLString) else {
                return
            }
            openURL(settingsURL)
        case .none:
            break
        }
    }

    private func dismissVoiceInputFocus() {
        isInputFocused = false
    }

    @ViewBuilder
    private func sheetContent(_ sheet: NewChatDraftSheet) -> some View {
        switch sheet {
        case .projectPicker:
            SidebarNewChatProjectPickerSheet(
                choices: projectChoices,
                // Fallback sheet path stays folder-only; Quick Chat is not part of the folder picker.
                showsWithoutProjectOption: false,
                onSelectProject: { choice in
                    selectedProjectID = choice.projectID
                    selectedProjectPath = choice.projectPath
                    activeSheet = nil
                },
                onSelectWithoutProject: {
                    selectedProjectPath = nil
                    activeSheet = nil
                },
                onBrowseLocalFolder: {
                    activeSheet = .localFolderBrowser
                }
            )
        case .localFolderBrowser:
            SidebarLocalFolderBrowserSheet { projectPath in
                selectedProjectID = nil
                selectedProjectPath = projectPath
                activeSheet = nil
            }
        }
    }
}

private enum NewChatDraftSheet: String, Identifiable {
    case projectPicker
    case localFolderBrowser

    var id: String { rawValue }
}

#Preview("New Chat Draft") {
    NavigationStack {
        NewChatDraftView(
            route: NewChatDraftRoute(
                id: "draft_preview",
                preferredProjectPath: "/Users/emanueledipietro/Developer/Outpost",
                source: .generalChat
            ),
            onOpenThread: { _ in }
        )
    }
    .environment(CodexService())
}

#Preview("New Chat Draft – No Folder") {
    NavigationStack {
        NewChatDraftView(
            route: NewChatDraftRoute(
                id: "draft_preview_no_folder",
                preferredProjectPath: nil,
                source: .generalChat
            ),
            onOpenThread: { _ in }
        )
    }
    .environment(CodexService())
}

#Preview("New Chat Draft – Folder Button") {
    NavigationStack {
        NewChatDraftView(
            route: NewChatDraftRoute(
                id: "draft_preview_folder_button",
                preferredProjectPath: "/Users/emanueledipietro/Developer/Outpost",
                source: .folderChat
            ),
            onOpenThread: { _ in }
        )
    }
    .environment(CodexService())
}
