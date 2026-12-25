// Modified by Michael Tyson for Outpost.
// FILE: TurnView.swift
// Purpose: Orchestrates turn screen composition, wiring service state to timeline + composer components.
// Layer: View
// Exports: TurnView
// Depends on: CodexService, TurnViewModel, TurnConversationContainerView, TurnComposerHostView, TurnViewAlertModifier, TurnViewLifecycleModifier

import SwiftUI
import PhotosUI
import UIKit

// The handoff and fork dialogs are mutually exclusive overlays that share the
// same worktree creation surface.
private enum TurnWorktreeOverlayRoute: Equatable {
    case handoff
    case fork
}

struct TurnView: View {
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    @Environment(\.showsPersistentSidebar) private var showsPersistentSidebar
    let thread: CodexThread
    let isWakingMacDisplayRecovery: Bool
    private let initiallyAwaitingAssistantResponse: Bool
    private let onInitialAssistantResponseTrackingConsumed: (() -> Void)?
    var onOpenTerminal: ((String?) -> Void)? = nil

    @Environment(CodexService.self) private var codex
    @Environment(\.openURL) private var openURL
    @Environment(\.reconnectAction) private var reconnectAction
    @Environment(\.wakeMacDisplayAction) private var wakeMacDisplayAction
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: TurnViewModel
    @State private var isInputFocused = false
    @State private var terminalToggle = 0
    @State private var isShowingThreadPathSheet = false
    @State private var isShowingStatusSheet = false
    @State private var isShowingGoalSheet = false
    @State private var goalSheetObjectivePrefill: String?
    // Composer text consumed as goal prefill; cleared only after the objective is submitted.
    @State private var goalSheetComposerConsumedInput: String?
    @State private var showsChanges = false
    @State private var assistantRevertSheetState: AssistantRevertSheetState?
    @State private var alertApprovalRequest: CodexApprovalRequest?
    @State private var isApprovalAlertPresented = false
    @State private var worktreeOverlayRoute: TurnWorktreeOverlayRoute?
    @State private var openOnDesktopErrorMessage: String?
    @State private var isOpeningOnDesktop = false
    @State private var retiredWorktreeCleanupPath: String?
    @State private var isRetiredWorktreeCleanupPresented = false
    @State private var isStartingSiblingChat = false
    @State private var isForkingThread = false
    @State private var checkedOutElsewhereAlert: CheckedOutElsewhereAlert?
    @StateObject private var voiceInput = VoiceInputCoordinator()
    @State private var hasConsumedInitialAssistantResponseTracking = false
    @State private var browsingFiles = false
    @State private var workspaceFilePreviewRequest: WorkspaceFilePreviewRequest?

    init(
        thread: CodexThread,
        isWakingMacDisplayRecovery: Bool,
        initiallyAwaitingAssistantResponse: Bool = false,
        onInitialAssistantResponseTrackingConsumed: (() -> Void)? = nil,
        onOpenTerminal: ((String?) -> Void)? = nil
    ) {
        self.thread = thread
        self.isWakingMacDisplayRecovery = isWakingMacDisplayRecovery
        self.initiallyAwaitingAssistantResponse = initiallyAwaitingAssistantResponse
        self.onInitialAssistantResponseTrackingConsumed = onInitialAssistantResponseTrackingConsumed
        self.onOpenTerminal = onOpenTerminal
        _viewModel = State(initialValue: TurnViewModel(
            isAwaitingAssistantResponse: initiallyAwaitingAssistantResponse
        ))
    }

    // ─── ENTRY POINT ─────────────────────────────────────────────
    var body: some View {
        let resolvedThread = currentResolvedThread
        let timelineState = codex.timelineState(for: thread.id)
        let renderSnapshot = timelineState.renderSnapshot
        let activeTurnID = renderSnapshot.activeTurnID
        let planSessionSource = codex.currentPlanSessionSource(for: thread.id)
        // Rootless Quick Chat paths are host-side storage only; the UI should stay branch/git-less.
        let isRootlessChat = SidebarThreadGrouping.isRootlessChatThread(resolvedThread)
        let gitWorkingDirectory = isRootlessChat ? nil : resolvedThread.gitWorkingDirectory
        let isThreadRunning = renderSnapshot.isThreadRunning
        let terminalContext = TerminalWorkspaceKey.Context.thread(thread.id)
        // InlineTerminal already supplies the workspace button. Keep the separate
        // route only as a fallback on vertical bars, or in the horizontal menu.
        let terminalKey = codex.terminalWorkspace(terminalContext)
        let hasInlineButton = usesVerticalToolbar && terminalKey != nil
        let expanded = terminalKey.map { codex.pairedTerminals.workspaces[$0].layout.state == .expanded } ?? false
        let hidesTitle = usesVerticalToolbar && (showsPersistentSidebar || expanded)
        let inlineTerminal = InlineTerminal(context: terminalContext,
            directory:isRootlessChat ? nil : resolvedThread.normalizedProjectPath,
            toggle:terminalToggle, composerFocused:$isInputFocused,
            reviewApproval:approvalForThread != nil ? { syncApprovalAlertPresentation() } : nil)
        let showsGitControls = repoGitControlsVisible(
            for: resolvedThread,
            gitWorkingDirectory: gitWorkingDirectory
        )
        let isEmptyThread = renderSnapshot.messages.isEmpty
        let threadDisplayPhase = codex.threadDisplayPhase(
            threadId: thread.id,
            hasVisibleMessages: !renderSnapshot.messages.isEmpty,
            isThreadRunning: isThreadRunning
        )
        // Keep the service-owned loading vs empty-state decision intact while
        // history hydration catches up for previously active conversations.
        let resolvedEmptyConversationState = resolvedEmptyState(for: threadDisplayPhase)
        let isWorktreeProject = resolvedThread.isManagedWorktreeProject
        let isComposerAutocompletePresented = viewModel.isFileAutocompleteVisible
            || viewModel.isSkillAutocompleteVisible
            || viewModel.isPluginAutocompleteVisible
            || viewModel.slashCommandPanelState != .hidden
        let activeFileChangeStatus = FileChangeStatusSnapshot.activeTurnSnapshot(
            from: renderSnapshot.messages,
            activeTurnID: activeTurnID,
            isThreadRunning: isThreadRunning
        )
        let isWorktreeHandoffAvailable = isWorktreeHandoffAvailable(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        )
        let canHandOffToWorktree = resolvedThread.runtimeProvider != .opencode && canHandOffToWorktree(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        )
        let toolbarNavigationContext = TurnThreadNavigationContext(thread: resolvedThread)
        let toolbarWorktreeHandoffTitle = isWorktreeProject ? "Hand off to Local" : "Hand off to Worktree"
        let isGitActionEnabled = viewModel.gitRepoSync != nil && canRunGitAction(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory,
            requiresIdleThread: false
        )
        let disabledGitActions: Set<TurnGitActionKind> = viewModel.disabledGitActions
        let onOpenOnDesktop: (() -> Void)? = codex.isConnected && codex.supportsOpenOnDesktop
            && resolvedThread.runtimeProvider != .opencode ? {
            openOnDesktop()
        } : nil
        let onTapWorktreeHandoff: (() -> Void)? = showsGitControls && resolvedThread.runtimeProvider != .opencode ? {
            handleWorktreeHandoffTap(currentThread: resolvedThread)
        } : nil
        let onTapNewChat: (() -> Void)? = codex.isConnected && !isWorktreeProject ? {
            startSiblingChat()
        } : nil
        let onTapRepoDiff: (() -> Void)? = showsGitControls ? {
            showsChanges = true
        } : nil

        let browserDirectory = isRootlessChat ? nil : resolvedThread.cwd
        let onBrowseFiles: (() -> Void)? = gitWorkingDirectory != nil && codex.isConnected ? { browsingFiles = true } : nil
        let conversation = TurnConversationContainerView(
                threadID: thread.id,
                messages: renderSnapshot.messages,
                timelineChangeToken: renderSnapshot.timelineChangeToken,
                activeTurnID: activeTurnID,
                isThreadRunning: isThreadRunning,
                runStartGeneration: renderSnapshot.runStartGeneration,
                isSendInFlight: viewModel.isSending,
                latestTurnTerminalState: renderSnapshot.latestTurnTerminalState,
                completedTurnIDs: renderSnapshot.completedTurnIDs,
                stoppedTurnIDs: renderSnapshot.stoppedTurnIDs,
                assistantRevertStatesByMessageID: renderSnapshot.assistantRevertStatesByMessageID,
                planSessionSource: planSessionSource,
                allowsAssistantPlanFallbackRecovery: planSessionSource == .compatibilityFallback,
                threadMessagesForPlanMatching: renderSnapshot.planMatchingMessages,
                currentWorkingDirectory: gitWorkingDirectory,
                errorMessage: timelineFooterErrorMessage,
                composerRecoveryAccessory: composerRecoveryAccessory,
                onReportError: { errorMessage in
                    openURL(AppEnvironment.feedbackMailtoURL(
                        errorMessage: errorMessage,
                        threadId: thread.id,
                        isConnected: codex.isConnected,
                        cliVersion: codex.bridgeInstalledVersion
                    ))
                },
                onDismissError: {
                    codex.dismissVisibleError(threadId: thread.id)
                },
                hasRemoteEarlierMessages: renderSnapshot.hasRemoteOlderHistory,
                hasLocallyProjectedEarlierMessages: renderSnapshot.hasLocallyProjectedOlderHistory,
                usesPaginatedHistory: renderSnapshot.usesPaginatedHistory,
                initialTurnsLoaded: renderSnapshot.initialTurnsLoaded,
                isLoadingRemoteEarlierMessages: renderSnapshot.isLoadingOlderHistory,
                olderHistoryLoadErrorMessage: renderSnapshot.olderHistoryLoadErrorMessage,
                isAwaitingAssistantResponse: isAwaitingAssistantResponseBinding,
                isComposerFocused: isInputFocused,
                isComposerAutocompletePresented: isComposerAutocompletePresented,
                emptyState: resolvedEmptyConversationState,
                composer: AnyView(composerWithSubagentAccessory(
                    currentThread: resolvedThread,
                    activeTurnID: activeTurnID,
                    isThreadRunning: isThreadRunning,
                    isEmptyThread: isEmptyThread,
                    isWorktreeProject: isWorktreeProject,
                    activeFileChangeStatus: activeFileChangeStatus,
                    showsGitControls: showsGitControls,
                    gitWorkingDirectory: gitWorkingDirectory
                )),
                structuredPromptReplacementComposer: { message in
                    AnyView(composerStructuredPromptReplacement(message: message))
                },
                repositoryLoadingToastOverlay: AnyView(EmptyView()),
                usageToastOverlay: AnyView(EmptyView()),
                isRepositoryLoadingToastVisible: false,
                onRetryUserMessage: { messageText in
                    viewModel.input = messageText
                    viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
                    isInputFocused = true
                },
                onTapAssistantRevert: { message in
                    startAssistantRevertPreview(message: message, gitWorkingDirectory: gitWorkingDirectory)
                },
                onTapSubagent: { subagent in
                    openThread(subagent.threadId)
                },
                onRevealEarlierMessages: { pageSize in
                    codex.noteThreadHistoryRevealRequested(threadId: thread.id, pageSize: pageSize)
                },
                onLoadRemoteEarlierMessages: {
                    Task { @MainActor in
                        await codex.loadOlderThreadHistoryPage(threadId: thread.id)
                    }
                },
                onRetryEarlierMessages: { completion in
                    Task { @MainActor in
                        defer { completion() }
                        _ = try? await codex.loadThreadHistoryIfNeeded(threadId: thread.id, forceRefresh: true)
                    }
                },
                onTapOutsideComposer: {
                    guard isInputFocused else { return }
                    isInputFocused = false
                    viewModel.clearComposerAutocomplete()
                }
            )
        .dismissGoalOnOutsideTap()
        .modifier(inlineTerminal)
        // The expanded terminal clips the conversation and its composer.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if expanded, codex.voiceSession.threadID == thread.id {
                voiceBar(activeTurnID: activeTurnID, isThreadRunning: isThreadRunning)
            }
        }
        .modifier(VoiceModeComposer(thread: resolvedThread, dictation: voiceInput,
                                    dismissKeyboard: dismissVoiceInputFocus))
        // Expand the panel before it measures and clips the conversation.
        .ignoresSafeArea(.container, edges: hidesTitle ? .top : [])
        .environment(\.openURL, OpenURLAction { url in
            guard let path = WorkspaceFileLinkResolver.localPath(from: url) else {
                return .systemAction
            }
            workspaceFilePreviewRequest = WorkspaceFilePreviewRequest(
                path: path,
                currentWorkingDirectory: gitWorkingDirectory
            )
            return .handled
        })
        .environment(\.inlineCommitAndPushAction, showsGitControls ? {
            viewModel.inlineCommitAndPush(
                codex: codex,
                workingDirectory: gitWorkingDirectory,
                threadID: thread.id
            )
        } as (() -> Void)? : nil)
        .environment(\.inlineCommitAndPushPhase, viewModel.inlineCommitAndPushPhase)
        .navigationTitle(hidesTitle ? "" : resolvedThread.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            TurnToolbarContent(
                usesVerticalToolbar: usesVerticalToolbar,
                hidesTitle: hidesTitle,
                isWorktreeProject: isWorktreeProject,
                displayTitle: resolvedThread.displayTitle,
                navigationContext: toolbarNavigationContext,
                showsThreadActions: codex.isConnected,
                isOpeningOnDesktop: isOpeningOnDesktop,
                isStartingNewChat: isStartingSiblingChat,
                canHandOffToWorktree: canHandOffToWorktree,
                worktreeHandoffTitle: toolbarWorktreeHandoffTitle,
                isCreatingGitWorktree: viewModel.isCreatingGitWorktree,
                showsGitActions: showsGitControls,
                isGitActionEnabled: isGitActionEnabled,
                disabledGitActions: disabledGitActions,
                isRunningGitAction: viewModel.isRunningGitAction,
                gitActionLoadingTitle: viewModel.gitActionLoadingTitle,
                showsDiscardRuntimeChangesAndSync: viewModel.shouldShowDiscardRuntimeChangesAndSync,
                gitSyncState: viewModel.gitSyncState,
                onOpenOnDesktop: onOpenOnDesktop,
                onTapWorktreeHandoff: onTapWorktreeHandoff,
                onTapNewChat: onTapNewChat,
                onBrowseFiles: onBrowseFiles,
                onTapTerminal: hasInlineButton || onOpenTerminal == nil ? nil : {
                    if codex.terminalWorkspace(terminalContext) != nil { terminalToggle &+= 1 }
                    else { onOpenTerminal?(gitWorkingDirectory) }
                },
                onTapRepoDiff: onTapRepoDiff,
                onGitAction: { action in
                    handleGitActionSelection(
                        action,
                        isThreadRunning: isThreadRunning,
                        gitWorkingDirectory: gitWorkingDirectory
                    )
                },
                isShowingPathSheet: $isShowingThreadPathSheet
            )
        }
        .overlay {
            if isStartingSiblingChat {
                NewChatOpeningOverlay()
                    .transition(.opacity)
            }

            if worktreeOverlayRoute == .handoff {
                TurnWorktreeHandoffOverlay(
                    mode: .handoff,
                    preferredBaseBranch: preferredWorktreeBaseBranch,
                    isHandoffAvailable: isWorktreeHandoffAvailable,
                    isSubmitting: viewModel.isCreatingGitWorktree,
                    onClose: { worktreeOverlayRoute = nil },
                    onSubmit: { branchName, baseBranch in
                        submitWorktreeHandoff(
                            branchName: branchName,
                            baseBranch: baseBranch,
                            gitWorkingDirectory: gitWorkingDirectory,
                            activeTurnID: activeTurnID
                        )
                    }
                )
                .transition(.opacity)
            }

            if worktreeOverlayRoute == .fork {
                TurnWorktreeHandoffOverlay(
                    mode: .fork,
                    preferredBaseBranch: preferredWorktreeBaseBranch,
                    isHandoffAvailable: isWorktreeHandoffAvailable,
                    isSubmitting: viewModel.isCreatingGitWorktree || isForkingThread,
                    onClose: { worktreeOverlayRoute = nil },
                    onSubmit: { branchName, baseBranch in
                        submitForkIntoNewWorktree(
                            branchName: branchName,
                            baseBranch: baseBranch,
                            gitWorkingDirectory: gitWorkingDirectory,
                            activeTurnID: activeTurnID
                        )
                    }
                )
                .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            TurnGitActionToastOverlay(
                success: viewModel.gitActionSuccess,
                progress: viewModel.gitActionProgress,
                onDismissSuccess: {
                    viewModel.dismissGitActionSuccess()
                }
            )
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: viewModel.gitActionLoadingTitle)
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: viewModel.gitActionSuccess?.id)
        .fullScreenCover(isPresented: isCameraPresentedBinding) {
            CameraImagePicker { data in
                viewModel.enqueueCapturedImageData(data, codex: codex, threadID: thread.id)
            }
            .ignoresSafeArea()
        }

        return conversation
        .fullScreenCover(isPresented: $browsingFiles) {
            if let browserDirectory {
                WorkspaceBrowserScreen(cwd: browserDirectory) { path, name in
                    viewModel.appendFileReference(path: path, name: name, codex: codex, threadID: thread.id)
                }
            }
        }
        .onChange(of: thread.id) { browsingFiles = false }
        .onChange(of: browserDirectory) { browsingFiles = false }
        .onChange(of: codex.preferredTrustedMacDeviceId) { browsingFiles = false }
        .fullScreenCover(item: $workspaceFilePreviewRequest) { request in
            WorkspaceLinkedFilePreviewScreen(
                request: request,
                onDismiss: { workspaceFilePreviewRequest = nil }
            )
        }
        .photosPicker(
            isPresented: isPhotoPickerPresentedBinding,
            selection: photoPickerItemsBinding,
            maxSelectionCount: max(1, viewModel.remainingAttachmentSlots),
            matching: .images,
            preferredItemEncoding: .automatic
        )
        .turnViewLifecycle(
            taskID: thread.id,
            activeTurnID: activeTurnID,
            isThreadRunning: isThreadRunning,
            isConnected: codex.isConnected,
            scenePhase: scenePhase,
            approvalRequestChangeToken: approvalRequestChangeToken,
            photoPickerItems: viewModel.photoPickerItems,
            onTask: {
                await prepareThreadIfReady(
                    gitWorkingDirectory: gitWorkingDirectory,
                    showsGitControls: showsGitControls
                )
                await refreshThreadGoalSnapshot()
            },
            onInitialAppear: {
                handleInitialAppear(activeTurnID: activeTurnID)
            },
            onPhotoPickerItemsChanged: { newItems in
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.enqueuePhotoPickerItems(newItems, codex: codex, threadID: thread.id)
                    viewModel.photoPickerItems = []
                }
            },
            onActiveTurnChanged: { newValue in
                if newValue != nil {
                    // Defer the observable-model mutation out of the .onChange action
                    // to avoid AttributeGraph cycles when the parent re-renders.
                    DispatchQueue.main.async { [viewModel] in
                        viewModel.clearComposerAutocomplete()
                    }
                }
            },
            onThreadRunningChanged: { wasRunning, isRunning in
                guard wasRunning, !isRunning else { return }
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.flushQueueIfPossible(codex: codex, threadID: thread.id)
                    guard showsGitControls else { return }
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id
                    )
                }
            },
            onConnectionChanged: { wasConnected, isConnected in
                if !isConnected {
                    return
                }

                guard !wasConnected, isConnected else { return }
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.flushQueueIfPossible(codex: codex, threadID: thread.id)
                    guard showsGitControls else { return }
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: gitWorkingDirectory,
                        threadID: thread.id
                    )
                }
            },
            onScenePhaseChanged: { phase in
                guard phase != .active else { return }
                // Defer the observable-model mutation out of the .onChange action
                // to avoid AttributeGraph cycles when the parent re-renders.
                DispatchQueue.main.async { [viewModel] in
                    viewModel.saveLifecycleLocalDraft(codex: codex, threadID: thread.id)
                }
                handleVoiceScenePhaseChange(phase)
            },
            onApprovalRequestChanged: {
                syncApprovalAlertPresentation()
            }
        )
        .onChange(of: codex.composerDraft(for: thread.id)) { previous, current in
            // The New Chat task may fail after this destination has appeared.
            guard !viewModel.isSending else { return }
            if current?.firstSendKey != nil, !viewModel.hasComposerDraftContent {
                viewModel.restoreSavedLocalDraftIfNeeded(codex: codex, threadID: thread.id)
            } else if current == nil, let previous, let key = previous.firstSendKey,
                      codex.composerDraft(for: key) == nil {
                viewModel.clearConfirmedRecoveryIfUnedited(previous)
            }
        }
        .onDisappear {
            viewModel.saveLifecycleLocalDraft(codex: codex, threadID: thread.id)
            handleVoiceViewDisappear()
            viewModel.cancelTransientTasks()
            viewModel.clearComposerAutocomplete()
        }
        .onChange(of: isInputFocused) { _, isFocused in
            guard !isFocused else { return }
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles during send.
            DispatchQueue.main.async {
                viewModel.clearComposerAutocomplete()
            }
        }
        .onChange(of: showsGitControls) { _, isVisible in
            guard isVisible else { return }
            // A repo-bound thread can become actionable after connection/project metadata settles.
            DispatchQueue.main.async { [viewModel] in
                viewModel.refreshGitBranchTargets(
                    codex: codex,
                    workingDirectory: gitWorkingDirectory,
                    threadID: thread.id
                )
            }
        }
        .onChange(of: renderSnapshot.repoRefreshSignal) { _, newValue in
            guard showsGitControls, newValue != nil else { return }
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles when the parent re-renders.
            DispatchQueue.main.async { [viewModel] in
                viewModel.scheduleGitStatusRefresh(
                    codex: codex,
                    workingDirectory: gitWorkingDirectory,
                    threadID: thread.id
                )
            }
        }
        .onChange(of: renderSnapshot.timelineChangeToken) { _, _ in
            // Defer the observable-model mutation out of the .onChange action
            // to avoid AttributeGraph cycles when the parent re-renders.
            let messages = renderSnapshot.messages
            DispatchQueue.main.async { [viewModel] in
                viewModel.reconcileDismissedStructuredPlanPrompts(messages: messages, codex: codex)
            }
        }
        .sheet(isPresented: $isShowingThreadPathSheet) {
            if let context = toolbarNavigationContext {
                TurnThreadPathSheet(
                    context: context,
                    threadTitle: resolvedThread.displayTitle,
                    onRenameThread: { newName in
                        codex.renameThread(thread.id, name: newName)
                    }
                )
            }
        }
        .sheet(isPresented: $isShowingStatusSheet) {
            TurnStatusSheet(
                contextWindowUsage: codex.contextWindowUsageByThread[thread.id],
                rateLimitBuckets: codex.rateLimitBuckets,
                resetCredits: codex.resetCredits,
                isLoadingRateLimits: codex.isLoadingRateLimits,
                rateLimitsErrorMessage: codex.rateLimitsErrorMessage
            )
        }
        .sheet(isPresented: $isShowingGoalSheet, onDismiss: {
            goalSheetObjectivePrefill = nil
            goalSheetComposerConsumedInput = nil
        }) {
            GoalStatusSheet(
                threadId: thread.id,
                initialObjectiveDraft: goalSheetObjectivePrefill,
                onObjectiveSubmitted: { _ in
                    consumeComposerDraftAfterGoalSubmission()
                }
            )
            .environment(codex)
        }
        .sheet(isPresented: $showsChanges) {
            RepositoryChangesSheet(codex: codex, branch: viewModel.currentGitBranch, workingDirectory: gitWorkingDirectory, threadID: thread.id)
        }
        .sheet(isPresented: assistantRevertSheetPresentedBinding) {
            if let assistantRevertSheetState {
                AssistantRevertSheet(
                    state: assistantRevertSheetState,
                    onClose: { self.assistantRevertSheetState = nil },
                    onConfirm: {
                        confirmAssistantRevert(gitWorkingDirectory: gitWorkingDirectory)
                    }
                )
            }
        }
        .turnViewAlerts(
            alertApprovalRequest: $alertApprovalRequest,
            isApprovalAlertPresented: $isApprovalAlertPresented,
            isShowingNothingToCommitAlert: isShowingNothingToCommitAlertBinding,
            gitSyncAlert: gitSyncAlertBinding,
            openOnDesktopErrorMessage: $openOnDesktopErrorMessage,
            onDeclineApproval: { request in
                viewModel.decline(request, codex: codex) { _ in
                    syncApprovalAlertPresentation()
                }
            },
            onApproveApproval: { request in
                viewModel.approve(request, codex: codex) { _ in
                    syncApprovalAlertPresentation()
                }
            },
            onApproveForSession: thread.runtimeProvider == .opencode ? { request in
                viewModel.approve(request, codex: codex, forSession: true) { _ in
                    syncApprovalAlertPresentation()
                }
            } : nil,
            onConfirmGitSyncAction: { alertAction in
                viewModel.confirmGitSyncAlertAction(
                    alertAction,
                    codex: codex,
                    workingDirectory: gitWorkingDirectory,
                    threadID: thread.id,
                    activeTurnID: codex.activeTurnID(for: thread.id)
                )
            },
            onDismissGitSyncAlert: {
                viewModel.dismissGitSyncAlert()
            }
        )
        .alert(
            checkedOutElsewhereAlert?.title ?? "Branch already open elsewhere",
            isPresented: checkedOutElsewhereAlertIsPresented,
            presenting: checkedOutElsewhereAlert
        ) { alert in
            Button("Close", role: .cancel) {
                checkedOutElsewhereAlert = nil
            }

            if let threadID = alert.threadID {
                Button("Open Chat") {
                    checkedOutElsewhereAlert = nil
                    openThread(threadID)
                }
            }
        } message: { alert in
            Text(alert.message)
        }
        .confirmationDialog(
            "Remove the old worktree?",
            isPresented: $isRetiredWorktreeCleanupPresented,
            titleVisibility: .visible
        ) {
            Button("Remove Worktree", role: .destructive) {
                guard let path = retiredWorktreeCleanupPath else { return }
                retiredWorktreeCleanupPath = nil
                Task { @MainActor in
                    do {
                        try await WorktreeFlowCoordinator.removeManagedWorktree(
                            at: path,
                            codex: codex
                        )
                        codex.rememberAssociatedManagedWorktreePath(nil, for: thread.id)
                    } catch {
                        viewModel.gitSyncAlert = TurnGitSyncAlert(
                            title: "Worktree Cleanup Failed",
                            message: error.localizedDescription,
                            action: .dismissOnly
                        )
                    }
                }
            }
            Button("Keep Worktree", role: .cancel) {
                retiredWorktreeCleanupPath = nil
            }
        } message: {
            Text("The old checkout will be removed only if no chats use it and it contains no local files.")
        }
    }

    // Recovery takes precedence over the generic error footer.
    private var composerRecoveryAccessory: AnyView? {
        if let voiceRecoveryPresentation {
            return AnyView(
                ConnectionRecoveryCard(
                    snapshot: voiceRecoveryPresentation.snapshot,
                    onTap: {
                        handleVoiceRecoveryAction(voiceRecoveryPresentation.action)
                    },
                    onDismiss: {
                        voiceInput.clearRecovery()
                    }
                )
            )
        }

        if let snapshot = connectionRecoverySnapshot {
            return AnyView(
                ConnectionRecoveryCard(snapshot: snapshot) {
                    handleConnectionRecoveryAction()
                }
            )
        }

        guard let failure = codex.recoverableStreamFailure(for: thread.id) else { return nil }
        return AnyView(
            TurnErrorReportCard(
                message: CodexStreamFailure.explanation,
                onReport: {
                    openURL(AppEnvironment.feedbackMailtoURL(
                        errorMessage: failure.message, threadId: thread.id,
                        isConnected: codex.isConnected, cliVersion: codex.bridgeInstalledVersion
                    ))
                },
                onDismiss: { codex.dismissStreamFailure(threadId: thread.id, failureID: failure.id) },
                onContinue: {
                    viewModel.continueAfterStreamFailure(
                        failure, codex: codex, threadID: thread.id
                    )
                },
                isContinuing: viewModel.isSending
            )
        )
    }

    // Keeps reconnect prompts out of the red footer error slot; recovery UI owns that state.
    private var timelineFooterErrorMessage: String? {
        TurnFooterErrorFilter.visibleFooterMessage(from: codex.lastErrorMessage)
    }

    private var voiceRecoveryPresentation: VoiceRecoveryPresentation? {
        voiceInput.recovery
    }

    private var connectionRecoverySnapshot: ConnectionRecoverySnapshot? {
        TurnConnectionRecoverySnapshotBuilder.makeSnapshot(
            hasReconnectCandidate: codex.hasReconnectCandidate,
            isConnected: codex.isConnected,
            secureConnectionState: codex.secureConnectionState,
            showsWakeSavedMacDisplayAction: shouldOfferWakeSavedMacDisplayAction,
            isWakingMacDisplayRecovery: isWakingMacDisplayRecovery,
            isConnecting: codex.isConnecting,
            shouldAutoReconnectOnForeground: codex.shouldAutoReconnectOnForeground,
            isRetryingConnectionRecovery: isRetryingConnectionRecovery,
            lastErrorMessage: codex.lastErrorMessage
        )
    }

    private var canWakeSavedMacDisplay: Bool {
        codex.canWakePreferredMacDisplay
    }

    // Matches the root fallback gate so the turn card only offers wake after the silent attempt already ran.
    private var shouldOfferWakeSavedMacDisplayAction: Bool {
        canWakeSavedMacDisplay && wakeMacDisplayAction != nil
    }

    private var isRetryingConnectionRecovery: Bool {
        if case .retrying = codex.connectionRecoveryState {
            return true
        }
        return false
    }

    // MARK: - Bindings

    private var isAwaitingAssistantResponseBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isAwaitingAssistantResponse },
            set: { viewModel.isAwaitingAssistantResponse = $0 }
        )
    }

    private var isShowingNothingToCommitAlertBinding: Binding<Bool> {
        Binding(
            get: { viewModel.isShowingNothingToCommitAlert },
            set: { viewModel.isShowingNothingToCommitAlert = $0 }
        )
    }

    // Opens the local session summary and refreshes both thread context usage and rate limits.
    private func presentStatusSheet() {
        isShowingStatusSheet = true

        Task {
            await codex.refreshUsageStatus(threadId: thread.id)
        }
    }

    // Opens the thread goal sheet, optionally prefilled with leftover composer draft text.
    private func presentGoalSheet(objectivePrefill: String?) {
        guard thread.runtimeProvider == .codex else { return }
        goalSheetObjectivePrefill = objectivePrefill
        // Remember the composer text backing the prefill so submission can consume it.
        // Cancelling the sheet leaves the draft untouched.
        goalSheetComposerConsumedInput = (objectivePrefill?.isEmpty == false) ? viewModel.input : nil
        isShowingGoalSheet = true
    }

    // Clears the composer draft once its text became the goal objective, so the same
    // text cannot be sent again as a normal chat message.
    private func consumeComposerDraftAfterGoalSubmission() {
        guard let consumedInput = goalSheetComposerConsumedInput,
              !consumedInput.isEmpty,
              viewModel.input == consumedInput else {
            return
        }
        viewModel.input = ""
        viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
        goalSheetComposerConsumedInput = nil
    }

    // Parses `/goal` or `/goal <objective>` typed inline (TUI parity). Returns the
    // objective remainder, or nil when the draft is not a goal command.
    static func inlineGoalCommandObjective(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/goal") else { return nil }
        let remainder = trimmed.dropFirst("/goal".count)
        guard remainder.isEmpty || remainder.first?.isWhitespace == true else { return nil }
        return remainder.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Keeps the goal chip accurate on open/resume even when the live
    // `thread/goal/updated` snapshot was missed (reconnect, mirrored threads).
    private func refreshThreadGoalSnapshot() async {
        guard thread.runtimeProvider == .codex else { return }
        await codex.refreshThreadGoalMirror(threadId: thread.id)
    }

    // One-tap resume back to the active goal state from the chip prompt.
    private func resumeThreadGoal() {
        updateThreadGoal { try await codex.setThreadGoal(threadId: thread.id, status: .active) }
    }

    // "Stop" on the chip pauses the goal: continuation halts but state and accounting survive.
    private func pauseThreadGoal() {
        updateThreadGoal { try await codex.setThreadGoal(threadId: thread.id, status: .paused) }
    }

    // "Remove" on the chip clears the goal after the inline confirmation.
    private func removeThreadGoal() {
        updateThreadGoal { _ = try await codex.clearThreadGoal(threadId: thread.id) }
    }

    private func updateThreadGoal(_ operation: @escaping () async throws -> Void) {
        Task { @MainActor in
            do {
                try await operation()
            } catch {
                codex.lastErrorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    private func openOnDesktop() {
        guard !isOpeningOnDesktop else { return }
        isOpeningOnDesktop = true

        Task { @MainActor in
            defer { isOpeningOnDesktop = false }

            do {
                let handoffService = DesktopHandoffService(codex: codex)
                try await handoffService.openOnDesktop(threadId: thread.id)
            } catch {
                openOnDesktopErrorMessage = error.localizedDescription
            }
        }
    }

    // Starts a sibling chat scoped to the same cwd as the current thread.
    private func startSiblingChat() {
        Task { @MainActor in
            guard !isStartingSiblingChat else { return }
            guard !currentResolvedThread.isManagedWorktreeProject else { return }
            isStartingSiblingChat = true
            defer { isStartingSiblingChat = false }

            do {
                _ = try await codex.startThreadIfReady(preferredProjectPath: resolvedProjectPathForFollowUpThread())
            } catch {
                if let message = codex.userFacingTurnErrorMessageForFooter(from: error),
                   codex.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    codex.lastErrorMessage = message
                }
            }
        }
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

    private var checkedOutElsewhereAlertIsPresented: Binding<Bool> {
        Binding(
            get: { checkedOutElsewhereAlert != nil },
            set: { isPresented in
                if !isPresented {
                    checkedOutElsewhereAlert = nil
                }
            }
        )
    }

    private var assistantRevertSheetPresentedBinding: Binding<Bool> {
        Binding(
            get: { assistantRevertSheetState != nil },
            set: { isPresented in
                if !isPresented {
                    assistantRevertSheetState = nil
                }
            }
        )
    }

    private func handleSend(steer: Bool = false) {
        guard !isVoiceInputActive else { return }
        // `/goal <objective>` typed inline opens the goal sheet with the objective
        // prefilled instead of sending a chat message (Codex TUI parity).
        if let objective = Self.inlineGoalCommandObjective(in: viewModel.input) {
            viewModel.clearComposerAutocomplete()
            if objective.isEmpty {
                // A bare `/goal` carries no draft worth preserving; drop the token now.
                viewModel.input = ""
                viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
            }
            presentGoalSheet(objectivePrefill: objective.isEmpty ? nil : objective)
            isInputFocused = false
            return
        }
        viewModel.clearComposerAutocomplete()
        viewModel.sendTurn(codex: codex, threadID: thread.id, steer: steer)
        isInputFocused = false
    }

    @ViewBuilder
    private func composerStructuredPromptReplacement(message: CodexMessage) -> some View {
        let activeTurnID = codex.activeTurnID(for: thread.id)
        let renderSnapshot = codex.timelineState(for: thread.id).renderSnapshot
        let activeFileChangeStatus = FileChangeStatusSnapshot.activeTurnSnapshot(
            from: renderSnapshot.messages,
            activeTurnID: activeTurnID,
            isThreadRunning: renderSnapshot.isThreadRunning
        )
        let currentThread = currentResolvedThread
        let gitWorkingDirectory = currentThread.gitWorkingDirectory
        let showsGitControls = repoGitControlsVisible(
            for: currentThread,
            gitWorkingDirectory: gitWorkingDirectory
        )

        if let request = message.structuredUserInputRequest {
            let isDismissed = viewModel.isStructuredPlanPromptDismissed(request.requestID, codex: codex)
            let isDismissing = viewModel.isStructuredPlanPromptDismissing(request.requestID, codex: codex)

            if !isDismissed {
                VStack(spacing: 8) {
                    StructuredUserInputCard(
                        request: request,
                        isInteractionLocked: isDismissing,
                        secondaryActionTitle: isDismissing ? "Closing..." : "ESC",
                        onSecondaryAction: isDismissing ? nil : {
                            isInputFocused = true
                            viewModel.dismissStructuredPlanPrompt(message, codex: codex, threadID: thread.id)
                        }
                    )
                    .id(request.requestID)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
                    if codex.voiceSession.threadID == thread.id {
                        voiceBar(activeTurnID: activeTurnID, isThreadRunning: renderSnapshot.isThreadRunning)
                    }
                }
            } else {
                composerWithSubagentAccessory(
                    currentThread: currentThread,
                    activeTurnID: activeTurnID,
                    isThreadRunning: renderSnapshot.isThreadRunning,
                    isEmptyThread: renderSnapshot.messages.isEmpty,
                    isWorktreeProject: currentThread.isManagedWorktreeProject,
                    activeFileChangeStatus: activeFileChangeStatus,
                    showsGitControls: showsGitControls,
                    gitWorkingDirectory: gitWorkingDirectory
                )
            }
        } else {
            composerWithSubagentAccessory(
                currentThread: currentThread,
                activeTurnID: activeTurnID,
                isThreadRunning: renderSnapshot.isThreadRunning,
                isEmptyThread: renderSnapshot.messages.isEmpty,
                isWorktreeProject: currentThread.isManagedWorktreeProject,
                activeFileChangeStatus: activeFileChangeStatus,
                showsGitControls: showsGitControls,
                gitWorkingDirectory: gitWorkingDirectory
            )
        }
    }

    private func handleGitActionSelection(
        _ action: TurnGitActionKind,
        isThreadRunning: Bool,
        gitWorkingDirectory: String?
    ) {
        guard canRunGitAction(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory,
            requiresIdleThread: false
        ) else { return }
        viewModel.triggerGitAction(
            action,
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id,
            activeTurnID: codex.activeTurnID(for: thread.id)
        )
    }

    private func canRunGitAction(
        isThreadRunning: Bool,
        gitWorkingDirectory: String?,
        requiresIdleThread: Bool = true
    ) -> Bool {
        viewModel.canRunGitAction(
            isConnected: codex.isConnected,
            isThreadRunning: isThreadRunning,
            hasGitWorkingDirectory: gitWorkingDirectory != nil,
            requiresIdleThread: requiresIdleThread
        )
    }

    // Re-resolves the active thread so handoff/reconnect UI always uses the freshest cwd + title.
    private var currentResolvedThread: CodexThread {
        codex.thread(for: thread.id) ?? thread
    }

    // Keep top-bar Git visibility tied to the active repo, not to background thread-list refreshes.
    private func repoGitControlsVisible(
        for resolvedThread: CodexThread,
        gitWorkingDirectory: String?
    ) -> Bool {
        CodexThread.gitControlsVisible(
            for: resolvedThread,
            workingDirectory: gitWorkingDirectory,
            isConnected: codex.isConnected
        )
    }

    // Reuses the same running-thread gate as Stop/Git actions so worktree handoff never races a live run.
    private func isWorktreeHandoffAvailable(
        isThreadRunning: Bool,
        gitWorkingDirectory: String?
    ) -> Bool {
        viewModel.isGitRepositoryInitialized && canRunGitAction(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        )
    }

    // Centralizes the toolbar/composer availability rule so both entry points stay aligned.
    private func canHandOffToWorktree(
        isThreadRunning: Bool,
        gitWorkingDirectory: String?
    ) -> Bool {
        isWorktreeHandoffAvailable(
            isThreadRunning: isThreadRunning,
            gitWorkingDirectory: gitWorkingDirectory
        ) && !viewModel.isCreatingGitWorktree
    }

    private func handleWorktreeHandoffTap(currentThread: CodexThread) {
        guard currentThread.runtimeProvider != .opencode else { return }
        if currentThread.isManagedWorktreeProject {
            Task { @MainActor in
                do {
                    let move = try await WorktreeFlowCoordinator.handoffThreadToLocal(
                        thread: currentThread,
                        codex: codex
                    )
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: move.projectPath,
                        threadID: thread.id
                    )
                    retiredWorktreeCleanupPath = move.retiredManagedWorktreePath
                    isRetiredWorktreeCleanupPresented = retiredWorktreeCleanupPath != nil
                } catch {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: "Local Handoff Failed",
                        message: error.localizedDescription.isEmpty
                            ? "Could not hand off the thread back to Local."
                            : error.localizedDescription,
                        action: .dismissOnly
                    )
                }
            }
            return
        }

        guard let associatedWorktreePath = codex.associatedManagedWorktreePath(for: thread.id) else {
            worktreeOverlayRoute = .handoff
            return
        }

        Task { @MainActor in
            viewModel.isCreatingGitWorktree = true
            defer { viewModel.isCreatingGitWorktree = false }

            do {
                let outcome = try await WorktreeFlowCoordinator.handoffThreadToWorktree(
                    threadID: thread.id,
                    sourceProjectPath: currentThread.gitWorkingDirectory,
                    associatedWorktreePath: associatedWorktreePath,
                    codex: codex
                )

                switch outcome {
                case .moved(let move):
                    viewModel.refreshGitBranchTargets(
                        codex: codex,
                        workingDirectory: move.projectPath,
                        threadID: thread.id
                    )
                case .missingAssociatedWorktree:
                    worktreeOverlayRoute = .handoff
                }
            } catch {
                viewModel.gitSyncAlert = TurnGitSyncAlert(
                    title: "Worktree Handoff Failed",
                    message: error.localizedDescription.isEmpty
                        ? "Could not hand off the thread to the new worktree."
                        : error.localizedDescription,
                    action: .dismissOnly
                )
            }
        }
    }

    private func handleInitialAppear(activeTurnID: String?) {
        syncApprovalAlertPresentation()
        if initiallyAwaitingAssistantResponse && !hasConsumedInitialAssistantResponseTracking {
            hasConsumedInitialAssistantResponseTracking = true
            viewModel.isAwaitingAssistantResponse = true
            onInitialAssistantResponseTrackingConsumed?()
        }
        if let pendingComposerAction = codex.consumePendingComposerAction(for: thread.id) {
            viewModel.applyPendingComposerAction(pendingComposerAction)
            viewModel.saveLocalDraft(codex: codex, threadID: thread.id)
            isInputFocused = true
        } else {
            viewModel.restoreSavedLocalDraftIfNeeded(codex: codex, threadID: thread.id)
        }
    }

    private func handlePhotoPickerItemsChanged(_ newItems: [PhotosPickerItem]) {
        viewModel.enqueuePhotoPickerItems(newItems, codex: codex, threadID: thread.id)
        viewModel.photoPickerItems = []
    }

    private func startAssistantRevertPreview(message: CodexMessage, gitWorkingDirectory: String?) {
        guard let gitWorkingDirectory,
              let changeSet = codex.readyChangeSet(forAssistantMessage: message),
              let presentation = codex.assistantRevertPresentation(
                for: message,
                workingDirectory: gitWorkingDirectory
              ),
              presentation.isEnabled else {
            return
        }

        assistantRevertSheetState = AssistantRevertSheetState(
            changeSet: changeSet,
            presentation: presentation,
            preview: nil,
            isLoadingPreview: true,
            isApplying: false,
            errorMessage: nil
        )

        Task { @MainActor in
            do {
                let preview = try await codex.previewRevert(
                    changeSet: changeSet,
                    workingDirectory: gitWorkingDirectory
                )
                guard assistantRevertSheetState?.id == changeSet.id else { return }
                assistantRevertSheetState?.preview = preview
                assistantRevertSheetState?.isLoadingPreview = false
            } catch {
                guard assistantRevertSheetState?.id == changeSet.id else { return }
                assistantRevertSheetState?.isLoadingPreview = false
                assistantRevertSheetState?.errorMessage = error.localizedDescription
            }
        }
    }

    private func confirmAssistantRevert(gitWorkingDirectory: String?) {
        guard let gitWorkingDirectory,
              var assistantRevertSheetState,
              let preview = assistantRevertSheetState.preview,
              preview.canRevert else {
            return
        }

        assistantRevertSheetState.isApplying = true
        assistantRevertSheetState.errorMessage = nil
        self.assistantRevertSheetState = assistantRevertSheetState

        let changeSet = assistantRevertSheetState.changeSet
        Task { @MainActor in
            do {
                let applyResult = try await codex.applyRevert(
                    changeSet: changeSet,
                    workingDirectory: gitWorkingDirectory
                )

                guard self.assistantRevertSheetState?.id == changeSet.id else { return }
                if applyResult.success {
                    if let status = applyResult.status {
                        viewModel.gitRepoSync = status
                    } else {
                        viewModel.scheduleGitStatusRefresh(
                            codex: codex,
                            workingDirectory: gitWorkingDirectory,
                            threadID: thread.id
                        )
                    }
                    self.assistantRevertSheetState = nil
                    return
                }

                self.assistantRevertSheetState?.isApplying = false
                let affectedFiles = self.assistantRevertSheetState?.preview?.affectedFiles
                    ?? changeSet.fileChanges.map(\.path)
                self.assistantRevertSheetState?.preview = RevertPreviewResult(
                    canRevert: false,
                    affectedFiles: affectedFiles,
                    conflicts: applyResult.conflicts,
                    unsupportedReasons: applyResult.unsupportedReasons,
                    stagedFiles: applyResult.stagedFiles
                )
                self.assistantRevertSheetState?.errorMessage = applyResult.conflicts.first?.message
                    ?? applyResult.unsupportedReasons.first
            } catch {
                guard self.assistantRevertSheetState?.id == changeSet.id else { return }
                self.assistantRevertSheetState?.isApplying = false
                self.assistantRevertSheetState?.errorMessage = error.localizedDescription
            }
        }
    }

    private func prepareThreadIfReady(
        gitWorkingDirectory: String?,
        showsGitControls: Bool
    ) async {
        let didPrepare = await codex.prepareThreadForDisplay(threadId: thread.id)
        guard didPrepare, !Task.isCancelled, codex.activeThreadId == thread.id else { return }
        await codex.refreshContextWindowUsage(threadId: thread.id)
        guard !Task.isCancelled, codex.activeThreadId == thread.id else { return }
        viewModel.flushQueueIfPossible(codex: codex, threadID: thread.id)
        guard !Task.isCancelled, codex.activeThreadId == thread.id else { return }
        guard showsGitControls else { return }
        viewModel.refreshGitBranchTargets(
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id
        )
    }

    // Shares the same default base branch between the toolbar overlay and the empty-thread Local menu.
    private var preferredWorktreeBaseBranch: String {
        let currentBranch = viewModel.currentGitBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !currentBranch.isEmpty {
            return currentBranch
        }

        let selectedBaseBranch = viewModel.selectedGitBaseBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selectedBaseBranch.isEmpty {
            return selectedBaseBranch
        }
        return viewModel.gitDefaultBranch
    }

    // Creates a named worktree, then rebinds this same chat to that checkout.
    private func submitWorktreeHandoff(
        branchName: String,
        baseBranch: String,
        gitWorkingDirectory: String?,
        activeTurnID: String?
    ) {
        viewModel.requestCreateGitWorktree(
            named: branchName,
            fromBaseBranch: baseBranch,
            changeTransfer: .none,
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id,
            activeTurnID: activeTurnID,
            onOpenWorktree: { result in
                guard !result.alreadyExisted else {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: "Branch Already Exists",
                        message: "A worktree for '\(result.branch)' already exists. Choose a different name.",
                        action: .dismissOnly
                    )
                    return
                }

                Task { @MainActor in
                    do {
                        let outcome = try await WorktreeFlowCoordinator.handoffThreadToWorktree(
                            threadID: thread.id,
                            sourceProjectPath: gitWorkingDirectory,
                            associatedWorktreePath: result.worktreePath,
                            codex: codex
                        )

                        if case .moved(let move) = outcome {
                            worktreeOverlayRoute = nil
                            viewModel.refreshGitBranchTargets(
                                codex: codex,
                                workingDirectory: move.projectPath,
                                threadID: thread.id
                            )
                        }
                    } catch {
                        viewModel.gitSyncAlert = TurnGitSyncAlert(
                            title: "Worktree Handoff Failed",
                            message: error.localizedDescription.isEmpty
                                ? "Could not hand off the thread to the new worktree."
                                : error.localizedDescription,
                            action: .dismissOnly
                        )
                    }
                }
            }
        )
    }

    private func writerRecoveryNotice(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Text(message).font(.subheadline.weight(.medium))
                Spacer()
                Button { viewModel.dismissWriterConflict() } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .accessibilityLabel("Dismiss")
            }
            Text("Retry to send here, or copy the history and draft to a new chat. Scheduled updates stay here.")
                .font(.footnote).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack { writerRecoveryActions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { writerRecoveryActions }
            }
            .disabled(!codex.isConnected || viewModel.isSending || isVoiceInputActive || viewModel.localDraftSnapshot().isEmpty)
        }
        .padding(12)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var writerRecoveryActions: some View {
        Button("Retry") { handleSend() }.buttonStyle(.borderedProminent)
        Button("Continue in New Chat") {
            guard !isForkingThread else { return }
            isForkingThread = true
            Task { @MainActor in
                defer { isForkingThread = false }
                do {
                    let id = try await viewModel.continueInNewChat(codex: codex, threadID: thread.id)
                    openThread(id)
                } catch is CancellationError {
                    return
                } catch {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: "Couldn’t Continue in a New Chat",
                        message: error.localizedDescription,
                        action: .dismissOnly
                    )
                }
            }
        }.buttonStyle(.bordered)
    }

    // Forks the current conversation into the Local checkout when possible.
    private func startLocalFork() {
        Task { @MainActor in
            guard !isForkingThread else { return }
            let sourceThread = currentResolvedThread
            guard WorktreeFlowCoordinator.localForkProjectPath(
                for: sourceThread,
                localCheckoutPath: viewModel.gitLocalCheckoutPath
            ) != nil else {
                viewModel.gitSyncAlert = TurnGitSyncAlert(
                    title: "Local Fork Unavailable",
                    message: sourceThread.isManagedWorktreeProject
                        ? "Could not resolve the Local checkout for this worktree thread."
                        : "Could not resolve the local project path for this thread.",
                    action: .dismissOnly
                )
                return
            }
            isForkingThread = true
            defer { isForkingThread = false }

            do {
                let forkedThread = try await WorktreeFlowCoordinator.forkThreadToLocal(
                    sourceThread: sourceThread,
                    localCheckoutPath: viewModel.gitLocalCheckoutPath,
                    codex: codex
                )
                openThread(forkedThread.id)
            } catch {
                if let message = codex.userFacingTurnErrorMessageForFooter(from: error),
                   codex.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    codex.lastErrorMessage = message
                }
            }
        }
    }

    // Creates a named worktree, then forks the conversation into that checkout.
    private func submitForkIntoNewWorktree(
        branchName: String,
        baseBranch: String,
        gitWorkingDirectory: String?,
        activeTurnID: String?
    ) {
        viewModel.requestCreateGitWorktree(
            named: branchName,
            fromBaseBranch: baseBranch,
            changeTransfer: .none,
            codex: codex,
            workingDirectory: gitWorkingDirectory,
            threadID: thread.id,
            activeTurnID: activeTurnID,
            onOpenWorktree: { result in
                guard !result.alreadyExisted else {
                    viewModel.gitSyncAlert = TurnGitSyncAlert(
                        title: "Branch Already Exists",
                        message: "A worktree for '\(result.branch)' already exists. Choose a different name.",
                        action: .dismissOnly
                    )
                    return
                }

                isForkingThread = true
                Task { @MainActor in
                    defer { isForkingThread = false }

                    do {
                        let forkedThread = try await codex.forkThreadIfReady(
                            from: thread.id,
                            target: .projectPath(result.worktreePath)
                        )
                        worktreeOverlayRoute = nil
                        openThread(forkedThread.id)
                    } catch {
                        viewModel.gitSyncAlert = TurnGitSyncAlert(
                            title: "Worktree Fork Failed",
                            message: error.localizedDescription.isEmpty
                                ? "Could not fork the thread into the new worktree."
                                : error.localizedDescription,
                            action: .dismissOnly
                        )
                    }
                }
            }
        )
    }

    // Re-resolves the thread at action time so follow-up chats inherit the freshest cwd after sync/reconnect.
    private func resolvedProjectPathForFollowUpThread() -> String? {
        let currentThread = codex.thread(for: thread.id) ?? thread
        guard !SidebarThreadGrouping.isRootlessChatThread(currentThread) else {
            return nil
        }
        return currentThread.normalizedProjectPath
    }

    // Creates a fresh thread in the same project and opens it straight into the review flow.
    private func startCodeReviewThread(target: TurnComposerReviewTarget) {
        Task { @MainActor in
            do {
                _ = try await codex.startThreadIfReady(
                    preferredProjectPath: resolvedProjectPathForFollowUpThread(),
                    pendingComposerAction: .codeReview(target: target.codexPendingTarget)
                )
                viewModel.clearComposerReviewSelection()
                viewModel.saveLocalDraft(codex: codex, threadID: thread.id, persistToDisk: true)
            } catch {
                if let message = codex.userFacingTurnErrorMessageForFooter(from: error),
                   codex.lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                    codex.lastErrorMessage = message
                }
            }
        }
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

    // MARK: - Derived UI state

    private var orderedModelOptions: [CodexModelOption] {
        TurnComposerMetaMapper.orderedModels(from: codex.availableModels)
    }

    private var reasoningDisplayOptions: [TurnComposerReasoningDisplayOption] {
        TurnComposerMetaMapper.reasoningDisplayOptions(
            from: codex.supportedReasoningEffortsForSelectedModel(threadId: thread.id).map(\.reasoningEffort)
        )
    }

    private var selectedModelTitle: String {
        if currentResolvedThread.runtimeProvider == .opencode {
            let modelID = currentResolvedThread.model
            return TurnComposerMetaMapper.openCodeRuntimeLabelParts(
                modelID: modelID,
                option: codex.openCodeModel(id: modelID)
            ).modelPart
        }
        if let selectedModel = codex.selectedModelOption(threadId: thread.id) {
            return TurnComposerMetaMapper.modelTitle(for: selectedModel)
        }

        return TurnComposerMetaMapper.modelTitle(
            forIdentifier: codex.visibleSelectedModelIDForComposer(threadId: thread.id)
        )
    }

    private var approvalForThread: CodexApprovalRequest? {
        codex.pendingApproval(for: thread.id)
    }

    private var approvalRequestChangeToken: String? {
        guard let request = approvalForThread else {
            return nil
        }

        let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let command = request.command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return [request.id, String(request.retryRevision ?? 0), reason, command].joined(separator: "|")
    }

    private func syncApprovalAlertPresentation() {
        alertApprovalRequest = approvalForThread
        isApprovalAlertPresented = alertApprovalRequest != nil
    }

    private var parentThread: CodexThread? {
        guard let parentThreadId = thread.parentThreadId else {
            return nil
        }

        return codex.thread(for: parentThreadId)
    }

    private func voiceBar(activeTurnID: String?, isThreadRunning: Bool) -> some View {
        VoiceCallBar(call: codex.voiceSession, activeTurnID: activeTurnID,
                     isThreadRunning: isThreadRunning, isSending: viewModel.isSending) { turnID in
            viewModel.interruptTurn(turnID, codex: codex, threadID: thread.id)
        }
    }

    @ViewBuilder
    private func composerWithSubagentAccessory(
        currentThread: CodexThread,
        activeTurnID: String?,
        isThreadRunning: Bool,
        isEmptyThread: Bool,
        isWorktreeProject: Bool,
        activeFileChangeStatus: FileChangeStatusSnapshot?,
        showsGitControls: Bool,
        gitWorkingDirectory: String?
    ) -> some View {
        if codex.voiceSession.threadID == thread.id {
            voiceBar(activeTurnID: activeTurnID, isThreadRunning: isThreadRunning)
        } else {
            textComposer(currentThread: currentThread, activeTurnID: activeTurnID,
                         isThreadRunning: isThreadRunning, isEmptyThread: isEmptyThread,
                         isWorktreeProject: isWorktreeProject, activeFileChangeStatus: activeFileChangeStatus,
                         showsGitControls: showsGitControls, gitWorkingDirectory: gitWorkingDirectory)
        }
    }

    private func textComposer(
        currentThread: CodexThread,
        activeTurnID: String?,
        isThreadRunning: Bool,
        isEmptyThread: Bool,
        isWorktreeProject: Bool,
        activeFileChangeStatus: FileChangeStatusSnapshot?,
        showsGitControls: Bool,
        gitWorkingDirectory: String?
    ) -> some View {
        VStack(spacing: 8) {
            if let parentThread = parentThread {
                SubagentParentAccessoryCard(
                    parentTitle: parentThread.displayTitle,
                    agentLabel: codex.resolvedSubagentDisplayLabel(threadId: thread.id, agentId: thread.agentId)
                        ?? "Subagent",
                    onTap: { openThread(parentThread.id) }
                )
                .padding(.horizontal, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if let message = viewModel.writerConflictMessage(codex: codex, threadID: thread.id), !isForkingThread {
                writerRecoveryNotice(message)
                    .padding(.horizontal, 12)
            }

            if isForkingThread {
                forkLoadingNotice
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            TurnComposerHostView(
                viewModel: viewModel,
                codex: codex,
                thread: currentThread,
                usesThreadRuntimeSettings: true,
                activeTurnID: activeTurnID,
                isThreadRunning: isThreadRunning,
                isEmptyThread: isEmptyThread,
                isWorktreeProject: isWorktreeProject,
                activeFileChangeStatus: activeFileChangeStatus,
                threadGoal: currentThread.runtimeProvider == .codex ? codex.goalByThreadID[thread.id] : nil,
                canForkLocally: currentThread.runtimeProvider == .codex && showsGitControls && gitWorkingDirectory != nil && WorktreeFlowCoordinator.localForkProjectPath(
                    for: currentThread,
                    localCheckoutPath: viewModel.gitLocalCheckoutPath
                ) != nil,
                isInputFocused: $isInputFocused,
                orderedModelOptions: orderedModelOptions,
                selectedModelTitle: selectedModelTitle,
                reasoningDisplayOptions: reasoningDisplayOptions,
                showsGitControls: showsGitControls && viewModel.isGitRepositoryInitialized,
                isGitBranchSelectorEnabled: viewModel.isGitRepositoryInitialized && canRunGitAction(
                    isThreadRunning: isThreadRunning,
                    gitWorkingDirectory: gitWorkingDirectory
                ),
                onStartCodeReviewThread: startCodeReviewThread,
                onStartForkThreadLocally: startLocalFork,
                onOpenForkWorktree: {
                    guard currentThread.runtimeProvider == .codex else { return }
                    worktreeOverlayRoute = .fork
                },
                onOpenFeedbackMail: {
                    openURL(AppEnvironment.feedbackMailtoURL(
                        errorMessage: codex.lastErrorMessage,
                        threadId: thread.id,
                        isConnected: codex.isConnected,
                        cliVersion: codex.bridgeInstalledVersion
                    ))
                },
                onShowStatus: presentStatusSheet,
                onShowGoal: { objectivePrefill in
                    presentGoalSheet(objectivePrefill: objectivePrefill)
                },
                onRemoveGoal: { removeThreadGoal() },
                onResumeGoal: { resumeThreadGoal() },
                onPauseGoal: { pauseThreadGoal() },
                voiceInput: voiceInput,
                onTapVoice: handleVoiceButtonTap,
                onSend: { handleSend() },
                onSteer: viewModel.composerReviewSelection == nil && Self.inlineGoalCommandObjective(in: viewModel.input) == nil
                    ? { handleSend(steer: true) } : nil
            )
        }
    }

    private var isVoiceInputActive: Bool {
        voiceInput.isInputActive
    }

    // Switches the mic button between preparation, recording, and finalization states.
    private func handleVoiceButtonTap() {
        guard !codex.voiceSession.active else { return }
        dismissVoiceInputFocus()
        voiceInput.handleButtonTap(viewModel: viewModel) { final in
            viewModel.saveLocalDraft(codex: codex, threadID: thread.id, persistToDisk: final)
        }
    }

    private func handleVoiceScenePhaseChange(_ phase: ScenePhase) {
        if phase == .background {
            voiceInput.finish()
            if codex.voiceSession.threadID == thread.id { codex.voiceSession.end() }
        }
    }

    private func handleVoiceViewDisappear() {
        if codex.voiceSession.threadID == thread.id { codex.voiceSession.end() }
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

    private func handleConnectionRecoveryAction() {
        if shouldOfferWakeSavedMacDisplayAction {
            wakeMacDisplayAction?()
            return
        }

        reconnectAction?()
    }

    private func dismissVoiceInputFocus() {
        // Keep voice flows keyboard-free; users can tap into the draft afterward if they want to edit.
        isInputFocused = false
    }

    private var forkLoadingNotice: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                Text("Creating fork...")
                    .font(AppFont.subheadline(weight: .semibold))
                Text("Opening the new chat")
                    .font(AppFont.caption())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .adaptiveGlass(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func openThread(_ threadId: String) {
        codex.externalThreadOpenRequest = CodexExternalThreadOpenRequest(threadId: threadId, sourceThreadId: thread.id)
    }

    // MARK: - Empty State

    private var loadingState: some View {
        ChatEmptyStatePlaceholder(
            title: Text("Loading chat..."),
            subtitle: "Fetching the latest messages for this conversation."
        )
    }

    private func resolvedEmptyState(for phase: CodexService.ThreadDisplayPhase) -> AnyView {
        switch phase {
        case .loading:
            return AnyView(loadingState)
        case .empty, .ready:
            return AnyView(emptyState)
        }
    }

    private var emptyState: some View {
        ChatEmptyStatePlaceholder(
            title: ChatEmptyStateTitleBuilder.makeTitle(for: emptyStateFolderName),
            subtitle: "Chats are End-to-end encrypted"
        )
    }

    private var emptyStateFolderName: String? {
        let resolvedThread = currentResolvedThread
        guard !SidebarThreadGrouping.isRootlessChatThread(resolvedThread),
              let cwd = resolvedThread.gitWorkingDirectory else { return nil }
        let display = cwd.pathDisplayName
        // Defensive: pathDisplayName falls back to the input, so only nil out
        // when there's no usable folder portion at all (empty cwd after split).
        return display.isEmpty ? nil : display
    }
}


#Preview {
    NavigationStack {
        TurnView(
            thread: CodexThread(id: "thread_preview", title: "Preview"),
            isWakingMacDisplayRecovery: false
        )
            .environment(CodexService())
    }
}
