// Modified by Michael Tyson for Outpost.
// FILE: SidebarView.swift
// Purpose: Orchestrates the sidebar experience with modular presentation components.
//          Top: native navigation bar in Duo portrait, otherwise `adaptiveTopBar` so the list scrolls
//          beneath it. On iOS 26 this resolves to `safeAreaBar(edge:.top)`,
//          which gives the bar the native Liquid Glass material + scroll-edge
//          handoff used by the chat's system navigation bar. On iOS 18 it
//          falls back to `safeAreaInset(edge:.top)` with an opaque header
//          fill so nothing regresses. Body: native scroll with the
//          project / chat list, swapped for a status chip + a centered
//          connect/reconnect/scan-QR card when the relay is offline and no
//          cached chats exist. Bottom: SidebarBottomActionBar hosting the Search
//          Chats capsule plus icon-only Terminal and Chat circles; focusing
//          search lifts the bar above the keyboard via the safe-area inset.
// Layer: View
// Exports: SidebarView
// Depends on: CodexService, SidebarHeaderView, SidebarThreadListView,
//             SidebarBottomActionBar,
//             SidebarConnectionEmptyStatePanel, SidebarConnectionStatusBadge,
//             SidebarConnectionEmptyStateFooter
//
// Trusted-device switching is now driven entirely from the Connections sheet
// (reached via the sidebar overflow menu), so this view no longer owns any
// switcher-specific state or callbacks.

import SwiftUI

struct SidebarView<ConnectionEmptyStatePanel: View, ConnectionEmptyStateFooter: View>: View {
    @Environment(CodexService.self) private var codex

    @Binding var selectedThread: CodexThread?
    @Binding var isSearchActive: Bool
    var showsInlineCloseButton: Bool = false
    var usesNativeSidebarBar = false
    var isVisible: Bool = true
    let connectionPhase: CodexConnectionPhase

    let onClose: () -> Void
    let onOpenSettings: () -> Void
    let onOpenDevicesSettings: () -> Void
    let onOpenTerminal: () -> Void
    let onOpenNewChatDraft: (NewChatDraftSource, String?, CodexRuntimeProvider?, String?) -> Void
    let onNewChatCreationStateChange: (Bool) -> Void
    let onOpenThread: (CodexThread) -> Void
    // Centered connect/reconnect card shown when the relay is offline and the
    // sidebar has no cached chats. ContentView owns the underlying connection
    // state and actions; the sidebar just slots the panel into the empty area.
    @ViewBuilder let connectionEmptyStatePanel: () -> ConnectionEmptyStatePanel
    // Status message + Forget Pair, pinned just above the bottom action bar
    // during the connect/reconnect empty state. ContentView owns the actions.
    @ViewBuilder let connectionEmptyStateFooter: () -> ConnectionEmptyStateFooter

    @State private var searchText = ""
    @State private var messageMatches = Set<String>()
    @State private var remoteSearch: SidebarHistory?

    private var searchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func includeSearchResult(_ thread: CodexThread) {
        if codex.thread(for: thread.id) == nil {
            codex.upsertThread(thread, treatAsServerState: true)
        }
    }
    @State private var isCreatingThread = false
    @State private var pendingTopAction: SidebarTopAction? = nil
    @State private var showingProjectOrder = false
    @State private var recentThreads: [CodexThread] = []
    @State private var groupedThreads: [SidebarThreadGroup] = []
    @State private var activityRefreshGeneration = 0
    @AppStorage("sidebar.taskViewMode") private var taskViewMode: SidebarTaskViewMode = .projects
    @State private var activeSidebarSheet: SidebarPresentedSheet?
    @State private var managedWorktreeCleanupRequest: ManagedWorktreeCleanupRequest?
    @State private var projectGroupPendingArchive: SidebarThreadGroup? = nil
    @State private var projectGroupPendingDeletion: SidebarThreadGroup? = nil
    @State private var threadPendingDeletion: CodexThread? = nil
    @State private var createThreadErrorMessage: String? = nil
    @State private var cachedRunBadges: [String: CodexThreadRunBadgeState] = [:]
    @State private var lastGroupedThreadsFingerprint: Int = 0
    @State private var lastBadgeFingerprint: Int = 0
    @State private var projectlessChatRootPaths: [String] = []

    private var sidebarHeader: SidebarHeaderView {
        SidebarHeaderView(
            taskViewMode: $taskViewMode,
            showsCloseButton: showsInlineCloseButton,
            onClose: onClose,
            overflowActions: overflowMenuActions,
            onFinishReordering: showingProjectOrder ? { withAnimation(.snappy) { showingProjectOrder = false } } : nil,
            onReorder: taskViewMode == .projects && searchQuery.isEmpty
                && (groupedThreads.contains(where: { $0.kind == .project }) || !recentThreads.isEmpty)
                ? { withAnimation(.snappy) { showingProjectOrder = true } } : nil,
            connectedComputerName: codex.trustedPairPresentation?.name,
            isConnected: codex.isConnected
        )
    }

    @ViewBuilder
    private var sidebarWithHeader: some View {
        let list = threadListWithBottomBar
            .frame(maxHeight: .infinity)
            .background(Color(.systemBackground))

        if #available(iOS 27.1, *), usesNativeSidebarBar {
            NavigationStack {
                list
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { sidebarHeader.navigationItems }
            }
        } else {
            list.adaptiveTopBar {
                sidebarHeader.modifier(SidebarHeaderBackdropModifier())
            }
        }
    }

    var body: some View {
        sidebarWithHeader
            .task {
                debugSidebarLog("task start visible=\(isVisible) threadCount=\(codex.threads.count)")
                rebuildGroupedThreads()
                rebuildCachedSidebarState()
                await refreshProjectlessChatRoots()
                if codex.isConnected, codex.threads.isEmpty {
                    await refreshThreads()
                }
            }
            .task(id: [codex.currentMacScopedPersistenceDeviceId ?? "", String(codex.isConnected)]) {
                await codex.refreshProjects()
            }
            .onChange(of: codex.removedProjectRoots) { _, _ in rebuildGroupedThreads() }
            .onChange(of: codex.projects) { _, _ in rebuildGroupedThreads() }
            .onChange(of: codex.threads) { _, _ in
                debugSidebarLog(
                    "threads changed while \(isVisible ? "visible" : "hidden-prewarmed") "
                        + "threadCount=\(codex.threads.count)"
                )
                rebuildGroupedThreads()
                rebuildCachedSidebarState()
            }
            .task(id: [searchQuery, codex.currentMacScopedPersistenceDeviceId ?? ""]) {
                messageMatches = []
                rebuildGroupedThreads()
                let query = searchQuery
                guard !query.isEmpty else { return }
                do {
                    let matches = try await sidebarMessageMatches(query, in: codex.messagesByThread)
                    try Task.checkCancellation()
                    messageMatches = matches
                    rebuildGroupedThreads()
                } catch is CancellationError {
                    return
                } catch {
                    debugSidebarLog("message search failed")
                }
            }
            .task(id: [searchQuery, codex.currentMacScopedPersistenceDeviceId ?? "", String(codex.isConnected)]) {
                remoteSearch = nil
                rebuildGroupedThreads()
                guard !searchQuery.isEmpty, codex.isConnected else { return }
                let page = SidebarHistory(.search(searchQuery))
                remoteSearch = page
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                await page.load(using: codex)
            }
            .onChange(of: remoteSearch?.matches) { _, _ in rebuildGroupedThreads() }
            .onChange(of: searchText) { _, _ in
                showingProjectOrder = false
                debugSidebarLog("search changed queryLength=\(searchText.count)")
                rebuildGroupedThreads()
            }
            .onChange(of: codex.pinnedThreadIDs) { _, _ in
                debugSidebarLog("pinned threads changed count=\(codex.pinnedThreadIDs.count)")
                rebuildGroupedThreads()
            }
            .onChange(of: codex.isConnected) { _, isConnected in
                guard isConnected else { return }
                Task { @MainActor in await refreshProjectlessChatRoots() }
            }
            // Deferred to the next runloop tick so rebuilding the cache `@State`
            // does not trigger another body re-evaluation inside the same frame
            // (which previously cascaded with iOS 26 `safeAreaBar`'s internal
            // OnScrollGeometryChange and logged "tried to update multiple times
            // per frame" warnings).
            .onChange(of: badgeFingerprint) { _, _ in
                debugSidebarLog("badge fingerprint changed visible=\(isVisible)")
                Task { @MainActor in
                    rebuildCachedRunBadges()
                    // A run starting or ending re-sorts rows, not just their badges.
                    rebuildGroupedThreads()
                }
            }
            .onChange(of: isVisible) { _, visible in
                if !visible { showingProjectOrder = false }
                debugSidebarLog("visibility changed visible=\(visible)")
            }
            .overlay {
                if SidebarThreadsLoadingPresentation.shouldShowOverlay(
                    isLoadingThreads: codex.isLoadingThreads,
                    threadCount: codex.threads.count
                ) {
                    ProgressView()
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .sheet(item: $activeSidebarSheet) { sheet in
                sidebarSheetContent(sheet)
            }
            .sheet(item: $managedWorktreeCleanupRequest) { request in
                ManagedWorktreeCleanupSheet(localCheckoutPath: request.path)
            }
            .modifier(sidebarPromptsModifier)
    }

    // Bundles the four destructive/confirmation dialogs into a single modifier so
    // the body's modifier chain stays short enough for the Swift type-checker.
    private var sidebarPromptsModifier: SidebarPromptsModifier {
        SidebarPromptsModifier(
            projectArchiveTitle: projectGroupPendingArchive?.label ?? "project",
            projectArchivePresented: archivePromptPresented,
            confirmArchiveProjectGroup: archivePendingProjectGroup,
            cancelArchiveProjectGroup: { projectGroupPendingArchive = nil },
            projectDeleteTitle: projectGroupPendingDeletion?.label ?? "project",
            projectDeletePresented: deleteProjectPromptPresented,
            confirmDeleteProjectGroup: deletePendingProjectGroupLocally,
            cancelDeleteProjectGroup: { projectGroupPendingDeletion = nil },
            threadDeleteTitle: threadPendingDeletion?.displayTitle ?? "conversation",
            threadDeletePresented: deleteThreadPromptPresented,
            confirmDeleteThread: confirmDeletePendingThread,
            cancelDeleteThread: { threadPendingDeletion = nil },
            errorMessage: createThreadErrorMessage ?? "Please try again.",
            errorPresented: errorAlertPresented,
            dismissError: { createThreadErrorMessage = nil }
        )
    }

    private var archivePromptPresented: Binding<Bool> {
        Binding(
            get: { projectGroupPendingArchive != nil },
            set: { if !$0 { projectGroupPendingArchive = nil } }
        )
    }

    private var deleteProjectPromptPresented: Binding<Bool> {
        Binding(
            get: { projectGroupPendingDeletion != nil },
            set: { if !$0 { projectGroupPendingDeletion = nil } }
        )
    }

    private var deleteThreadPromptPresented: Binding<Bool> {
        Binding(
            get: { threadPendingDeletion != nil },
            set: { if !$0 { threadPendingDeletion = nil } }
        )
    }

    private var errorAlertPresented: Binding<Bool> {
        Binding(
            get: { createThreadErrorMessage != nil },
            set: { if !$0 { createThreadErrorMessage = nil } }
        )
    }

    private func confirmDeletePendingThread() {
        guard let thread = threadPendingDeletion else { return }
        if selectedThread?.id == thread.id {
            selectedThread = nil
        }
        codex.deleteThreadLocally(thread.id)
        threadPendingDeletion = nil
    }

    // MARK: - Actions

    private func refreshThreads() async {
        guard codex.isConnected else { return }
        defer {
            rebuildGroupedThreads()
            rebuildCachedRunBadges()
            activityRefreshGeneration += 1
        }
        let startedAt = Date()
        debugSidebarLog("refreshThreads start threadCount=\(codex.threads.count)")
        do {
            await codex.refreshProjects()
            try await codex.listThreads(checkForDeletedThreads: true)
            debugSidebarLog(
                "refreshThreads success durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)) "
                    + "threadCount=\(codex.threads.count)"
            )
        } catch {
            debugSidebarLog(
                "refreshThreads failed durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)) "
                    + "error=\(error.localizedDescription)"
            )
            // Error stored in CodexService.
        }
    }

    private func refreshProjectlessChatRoots() async {
        guard codex.isConnected else { return }

        do {
            let roots = try await codex.fetchProjectlessChatRoots().roots
            guard roots != projectlessChatRootPaths else { return }
            projectlessChatRootPaths = roots
            rebuildGroupedThreads()
        } catch {
            // Path-pattern fallbacks still classify current Desktop defaults if the bridge is older.
            debugSidebarLog("projectless roots unavailable error=\(error.localizedDescription)")
        }
    }

    private func handleNewChatButtonTap() {
        activeSidebarSheet = .newChatProjectPicker
    }

    private func openChatDraft(path: String? = nil, projectID: String? = nil) {
        activeSidebarSheet = nil
        prepareSidebarForChatNavigation()
        onOpenNewChatDraft(.generalChat, path, nil, projectID)
    }

    // Starts a chat without a working directory (cwd == nil) directly from the sidebar row.
    private func handleQuickChatTap() {
        pendingTopAction = .quickChat
        handleNewChatTap(preferredProjectPath: nil)
    }

    // Opens the local folder browser so the user can register a new project root.
    private func handleNewProjectTap() {
        presentLocalFolderBrowser()
    }

    private func presentLocalFolderBrowser() {
        activeSidebarSheet = .localFolderBrowser
    }

    private func handleNewChatTap(preferredProjectPath: String?, projectID: String? = nil) {
        createThreadErrorMessage = nil
        isCreatingThread = true
        prepareSidebarForChatNavigation()
        onNewChatCreationStateChange(true)
        Task { @MainActor in
            defer {
                isCreatingThread = false
                pendingTopAction = nil
                onNewChatCreationStateChange(false)
            }

            do {
                let thread = try await WorktreeFlowCoordinator.startNewLocalChat(
                    preferredProjectPath: preferredProjectPath,
                    preferredProjectID: projectID,
                    codex: codex
                )
                guard selectedThread == nil else { return }
                onOpenThread(thread)
            } catch {
                guard let message = codex.userFacingTurnErrorMessageForFooter(from: error) else { return }
                codex.lastErrorMessage = message
                createThreadErrorMessage = message.isEmpty ? "Unable to create a chat right now." : message
            }
        }
    }

    private func selectThread(_ thread: CodexThread) {
        debugSidebarLog("selectThread id=\(thread.id) title=\(thread.displayTitle)")
        includeSearchResult(thread)
        prepareSidebarForChatNavigation()
        onOpenThread(thread)
    }

    private func openSettings() {
        searchText = ""
        isSearchActive = false
        onOpenSettings()
    }

    private func openTerminal() {
        searchText = ""
        isSearchActive = false
        onOpenTerminal()
    }

    // Clears sidebar-only input state before navigation so full-width search mode cannot hold the drawer open.
    private func prepareSidebarForChatNavigation() {
        searchText = ""
        isSearchActive = false
        onClose()
    }

    // Archives every live chat in the selected project group and clears the current selection if needed.
    private func archivePendingProjectGroup() {
        guard let group = projectGroupPendingArchive else { return }

        let threadIDs = SidebarThreadGrouping.liveThreadIDsForProjectGroup(group, in: codex.threads)
        let selectedThreadWasArchived = selectedThread.map { selected in
            threadIDs.contains(selected.id)
        } ?? false

        _ = codex.archiveThreadGroup(threadIDs: threadIDs)

        if selectedThreadWasArchived {
            selectedThread = nil
        }

        projectGroupPendingArchive = nil
    }

    // Removes every local chat for the selected project while leaving the desktop runtime untouched.
    private func deletePendingProjectGroupLocally() {
        guard let group = projectGroupPendingDeletion else { return }

        let threadIDs = SidebarThreadGrouping.allThreadIDsForProjectGroup(group, in: codex.threads)
        let selectedThreadWasDeleted = selectedThread.map { selected in
            threadIDs.contains(selected.id)
        } ?? false

        _ = codex.deleteLocalThreadGroup(threadIDs: threadIDs)

        if selectedThreadWasDeleted {
            selectedThread = nil
        }

        projectGroupPendingDeletion = nil
    }

    private var searchMatchingThreads: [CodexThread] {
        let liveThreads = codex.threads.filter { $0.syncState != .archivedLocal }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            return liveThreads
        } else {
            let matches = remoteSearch?.query == .search(query) ? remoteSearch?.matches ?? [] : []
            let ids = messageMatches.union(matches.map(\.id))
            let local = liveThreads.filter {
                ids.contains($0.id) || $0.displayTitle.localizedCaseInsensitiveContains(query)
                || ($0.preview?.localizedCaseInsensitiveContains(query) ?? false)
                || ($0.threadSection?.name.localizedCaseInsensitiveContains(query) ?? false)
                || $0.projectDisplayName.localizedCaseInsensitiveContains(query)
                || ($0.normalizedProjectPath?.localizedCaseInsensitiveContains(query) ?? false)
            }
            let hidden = codex.locallyArchivedThreadIDs.union(codex.locallyDeletedThreadIDs)
            return local + matches.filter { codex.thread(for: $0.id) == nil && !hidden.contains($0.id) }
        }
    }

    // Rebuilds the more expensive Projects hierarchy when its inputs change.
    private func rebuildGroupedThreads() {
        let startedAt = Date()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = searchMatchingThreads
        // Run badges participate in ordering, so grouping reads the same state the
        // badge column shows; the shared fingerprint keeps the two from diverging.
        var runBadges: [String: CodexThreadRunBadgeState] = [:]
        for thread in source {
            if let badgeState = codex.threadRunBadgeState(for: thread.id) {
                runBadges[thread.id] = badgeState
            }
        }
        let fingerprint = groupingFingerprint(query: query, source: source, runBadges: runBadges)
        guard fingerprint != lastGroupedThreadsFingerprint else { return }
        lastGroupedThreadsFingerprint = fingerprint
        groupedThreads = SidebarThreadGrouping.makeGroups(
            from: source,
            pinnedThreadIDs: codex.pinnedThreadIDs,
            includeEmptyChats: query.isEmpty,
            projectlessRootPaths: projectlessChatRootPaths,
            runBadgeStateByThreadID: runBadges,
            projects: query.isEmpty ? codex.projects : [],
            removedProjectRoots: codex.removedProjectRoots
        )
        recentThreads = query.isEmpty ? SidebarThreadGrouping.recentThreads(in: groupedThreads) : []
        debugSidebarLog(
            "rebuildGroupedThreads durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)) "
                + "queryLength=\(query.count) "
                + "sourceCount=\(source.count) groupCount=\(groupedThreads.count)"
        )
    }

    private func groupingFingerprint(
        query: String,
        source: [CodexThread],
        runBadges: [String: CodexThreadRunBadgeState]
    ) -> Int {
        var hasher = Hasher()
        hasher.combine(query)
        hasher.combine(codex.projects)
        hasher.combine(codex.removedProjectRoots)
        hasher.combine(projectlessChatRootPaths)
        hasher.combine(codex.pinnedThreadIDs)
        for thread in source {
            hasher.combine(thread)
            hasher.combine(runBadges[thread.id])
        }
        return hasher.finalize()
    }

    // Cheap fingerprint for run badge state — changes when running/ready/failed sets change.
    private var badgeFingerprint: Int {
        var hasher = Hasher()
        for thread in codex.threads {
            hasher.combine(thread.id)
            if let badge = codex.threadRunBadgeState(for: thread.id) {
                hasher.combine(badge)
            }
        }
        return hasher.finalize()
    }

    private func rebuildCachedSidebarState() {
        let startedAt = Date()
        rebuildCachedRunBadges()
        debugSidebarLog(
            "rebuildCachedSidebarState durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)) "
                + "runBadges=\(cachedRunBadges.count)"
        )
    }

    private func rebuildCachedRunBadges() {
        let fp = badgeFingerprint
        guard fp != lastBadgeFingerprint else { return }
        let startedAt = Date()
        lastBadgeFingerprint = fp

        var byThreadID: [String: CodexThreadRunBadgeState] = [:]
        for thread in codex.threads {
            if let state = codex.threadRunBadgeState(for: thread.id) {
                byThreadID[thread.id] = state
            }
        }
        cachedRunBadges = byThreadID
        debugSidebarLog(
            "rebuildCachedRunBadges durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)) "
                + "threadCount=\(codex.threads.count) cached=\(cachedRunBadges.count) "
                + "running=\(cachedRunBadges.values.filter { $0 == .running }.count)"
        )
    }

    // Keeps the chooser in sync with the same project buckets shown in the sidebar.
    private var newChatProjectChoices: [SidebarProjectChoice] {
        SidebarThreadGrouping.makeProjectChoices(
            from: codex.threads,
            projectlessRootPaths: projectlessChatRootPaths,
            projects: codex.projects,
            removedProjectRoots: codex.removedProjectRoots
        )
    }

    private var canCreateThread: Bool {
        codex.isConnected && codex.isInitialized
    }

    // Wraps the thread list with the bottom action bar. `safeAreaInset` keeps
    // the glass controls in the hit-test tree; `safeAreaBar` could render the
    // iOS 26 bar while dropping taps from the Terminal pill inside the drawer.
    @ViewBuilder
    private var threadListWithBottomBar: some View {
        if shouldShowConnectionEmptyState {
            // Stacked safe-area insets: the inner inset hosts the footer (status
            // message + Forget Pair) and ends up directly above the bottom
            // action bar, which is added by the outer inset. SwiftUI lays insets
            // bottom-up in the order they're declared.
            connectionEmptyStateLayout
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    connectionEmptyStateFooter()
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    bottomActionBar
                }
        } else {
            threadList
            .safeAreaInset(edge: .top, spacing: 0) {
                if codex.isConnected, let warning = codex.projectAccess?.warning {
                    Button(action: openSettings) {
                        Label(warning, systemImage: "folder.badge.questionmark")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal).padding(.vertical, 8)
                            .background(Color.orange.opacity(0.12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollBounceBehavior(.always, axes: .vertical)
            .refreshable {
                await refreshThreads()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomActionBar
            }
            .adaptiveSoftScrollEdge(for: .top)
        }
    }

    // Keeps the connection status chip in the same top rhythm as the normal
    // Projects/Chats chips, while centering the connect panel between the
    // header and the safe-area footer.
    private var connectionEmptyStateLayout: some View {
        VStack(spacing: 0) {
            SidebarConnectionStatusBadge(connectionPhase: connectionPhase)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 8)

            Spacer(minLength: 0)

            connectionEmptyStatePanel()
                .frame(maxWidth: .infinity)

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // Only swap to the centered connect card on a true cold start: no cached
    // chats, no live search, and no relay session. Users with cached chats
    // keep the regular list so they can still tap through to a thread.
    private var shouldShowConnectionEmptyState: Bool {
        guard !codex.isConnected else { return false }
        guard codex.threads.isEmpty else { return false }
        guard !isSearchActive else { return false }
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedQuery.isEmpty
    }

    private var threadList: some View {
        SidebarThreadListView(
            syncStatus: {
                if SidebarThreadsLoadingPresentation.shouldShowInlineStatus(
                    isLoadingThreads: codex.isLoadingThreads,
                    threadCount: codex.threads.count
                ) {
                    SidebarThreadsInlineLoadingView()
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                }
            },
            taskViewMode: taskViewMode,
            remoteSearch: remoteSearch,
            activityThreads: taskViewMode == .activity ? searchMatchingThreads : [],
            isActivityVisible: isVisible,
            activityRefreshGeneration: activityRefreshGeneration,
            isFiltering: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            isConnected: codex.isConnected,
            isCreatingThread: isCreatingThread,
            threads: codex.threads.filter { $0.syncState != .archivedLocal },
            groups: groupedThreads,
            recentThreads: recentThreads,
            showingProjectOrder: showingProjectOrder,
            selectedThread: selectedThread,
            bottomContentInset: 0,
            emptyStateTitle: taskViewMode == .activity ? "No tasks" : "No chats",
            emptyFilterTitle: taskViewMode == .activity ? "No matching tasks" : "No matching chats",
            projectlessRootPaths: projectlessChatRootPaths,
            runBadgeStateByThreadID: cachedRunBadges,
            onSelectThread: selectThread,
            onCreateThreadInProjectGroup: { group in
                prepareSidebarForChatNavigation()
                let source: NewChatDraftSource = group.kind == .chat ? .generalChat : .folderChat
                let preferredProvider = group.kind == .project
                    ? group.threads.max(by: { lhs, rhs in
                        (lhs.updatedAt ?? lhs.createdAt ?? .distantPast)
                            < (rhs.updatedAt ?? rhs.createdAt ?? .distantPast)
                    })?.runtimeProvider
                    : nil
                onOpenNewChatDraft(source, group.projectPath, preferredProvider, group.project?.id)
            },
            onArchiveProjectGroup: { group in
                projectGroupPendingArchive = group
            },
            onDeleteProjectGroup: { group in
                projectGroupPendingDeletion = group
            },
            onManageProjectWorktrees: { group in
                guard let path = group.projectPath else { return }
                managedWorktreeCleanupRequest = ManagedWorktreeCleanupRequest(path: path)
            },
            onRenameThread: { thread, newName in
                includeSearchResult(thread)
                codex.renameThread(thread.id, name: newName)
            },
            onPinToggleThread: { thread in
                includeSearchResult(thread)
                if codex.isThreadPinned(thread.id) {
                    codex.unpinThread(thread.id)
                } else {
                    codex.pinThread(thread.id)
                }
                rebuildGroupedThreads()
            },
            onArchiveToggleThread: { thread in
                includeSearchResult(thread)
                if thread.syncState == .archivedLocal {
                    codex.unarchiveThread(thread.id)
                } else {
                    codex.archiveThread(thread.id)
                    if selectedThread?.id == thread.id {
                        selectedThread = nil
                    }
                }
            },
            onDeleteThread: { thread in
                includeSearchResult(thread)
                threadPendingDeletion = thread
            }
        )
    }

    private var bottomActionBar: some View {
        SidebarBottomActionBar(
            searchText: $searchText,
            isSearchActive: $isSearchActive,
            isChatEnabled: canCreateThread,
            isCreatingThread: isCreatingThread,
            onTapChat: handleNewChatButtonTap,
            onTapTerminal: openTerminal
        )
    }

    private var overflowMenuActions: SidebarOverflowMenuActions {
        SidebarOverflowMenuActions(
            isEnabled: canCreateThread,
            pendingAction: pendingTopAction,
            onNewChat: handleNewChatButtonTap,
            onQuickChat: handleQuickChatTap,
            onNewProject: handleNewProjectTap,
            onOpenTerminal: openTerminal,
            onOpenConnections: onOpenDevicesSettings,
            onOpenSettings: openSettings
        )
    }

    // Sidebar refresh and search events can fire during gestures; logs must not mutate view state.
    private func debugSidebarLog(_ message: @autoclosure () -> String) {
        #if DEBUG
        guard Self.isSidebarDebugLoggingEnabled else { return }
        print("[SidebarData] \(message())")
        #endif
    }
}

private extension SidebarView {
    static var isSidebarDebugLoggingEnabled: Bool { AppEnvironment.verboseDiagnosticsEnabled }
}

private enum SidebarPresentedSheet: String, Identifiable {
    case newChatProjectPicker
    case localFolderBrowser

    var id: String { rawValue }
}

private struct ManagedWorktreeCleanupRequest: Identifiable {
    let path: String
    var id: String { path }
}

private extension SidebarView {
    @ViewBuilder
    func sidebarSheetContent(_ sheet: SidebarPresentedSheet) -> some View {
        switch sheet {
        case .newChatProjectPicker:
            SidebarNewChatProjectPickerSheet(
                choices: newChatProjectChoices,
                onSelectProject: { openChatDraft(path: $0.projectPath, projectID: $0.projectID) },
                onSelectWithoutProject: { openChatDraft() },
                onBrowseLocalFolder: {
                    presentLocalFolderBrowser()
                }
            )
        case .localFolderBrowser:
            SidebarLocalFolderBrowserSheet { projectPath in
                activeSidebarSheet = nil
                Task {
                    do {
                        try await codex.registerProject(at: projectPath)
                        let project = codex.projects.first { $0.roots.contains(projectPath) }
                        openChatDraft(path: projectPath, projectID: project?.id)
                    } catch {
                        createThreadErrorMessage = error.localizedDescription
                    }
                }
            }
        }
    }
}

enum SidebarThreadsLoadingPresentation {
    // Keeps pull-to-refresh from stacking a second spinner over an already populated sidebar.
    static func shouldShowOverlay(isLoadingThreads: Bool, threadCount: Int) -> Bool {
        isLoadingThreads && threadCount == 0
    }

    // Populated sidebars still need feedback while the complete metadata pass is running.
    static func shouldShowInlineStatus(isLoadingThreads: Bool, threadCount: Int) -> Bool {
        isLoadingThreads && threadCount > 0
    }
}

// Paints the iOS 18 fallback fill for the sidebar header. On iOS 26 the
// outer `adaptiveTopBar` uses `safeAreaBar(edge:.top)`, which renders the
// proper Liquid Glass material itself — adding another `glassEffect` here
// would stack two layers of glass and paint a visible card-like surface.
// On iOS 18 (no `safeAreaBar`, no Liquid Glass) we paint an opaque
// `systemBackground` fill so scrolled rows don't bleed under the header.
private struct SidebarHeaderBackdropModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
        } else {
            content.background(Color(.systemBackground))
        }
    }
}

private struct SidebarThreadsInlineLoadingView: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.76)
                .frame(width: 12, height: 12)
            Text("Syncing chats")
                .font(AppFont.callout(weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .adaptiveGlass(
            .regular,
            isInteractive: false,
            fallbackMaterial: .ultraThinMaterial,
            in: Capsule(style: .continuous)
        )
        .accessibilityLabel("Syncing chats")
    }
}

// SidebarNewChatProjectPickerSheet has moved to
// Views/Sidebar/SidebarNewChatProjectPickerSheet.swift so it can carry its own
// SwiftUI #Preview without dragging in the rest of the sidebar.

// Hosts the four sidebar destructive/error prompts as a single ViewModifier so
// SidebarView's body keeps a short modifier chain the Swift type-checker can
// resolve quickly. Pass plain values + Binding<Bool>; keep no @State here.
private struct SidebarPromptsModifier: ViewModifier {
    let projectArchiveTitle: String
    let projectArchivePresented: Binding<Bool>
    let confirmArchiveProjectGroup: () -> Void
    let cancelArchiveProjectGroup: () -> Void

    let projectDeleteTitle: String
    let projectDeletePresented: Binding<Bool>
    let confirmDeleteProjectGroup: () -> Void
    let cancelDeleteProjectGroup: () -> Void

    let threadDeleteTitle: String
    let threadDeletePresented: Binding<Bool>
    let confirmDeleteThread: () -> Void
    let cancelDeleteThread: () -> Void

    let errorMessage: String
    let errorPresented: Binding<Bool>
    let dismissError: () -> Void

    func body(content: Content) -> some View {
        content
            .confirmationDialog(
                "Archive \"\(projectArchiveTitle)\"?",
                isPresented: projectArchivePresented,
                titleVisibility: .visible
            ) {
                Button("Archive Project", action: confirmArchiveProjectGroup)
                Button("Cancel", role: .cancel, action: cancelArchiveProjectGroup)
            } message: {
                Text("All active chats in this project will be archived.")
            }
            .alert(
                "Remove \"\(projectDeleteTitle)\" from this phone?",
                isPresented: projectDeletePresented
            ) {
                Button("Remove from Phone", role: .destructive, action: confirmDeleteProjectGroup)
                Button("Cancel", role: .cancel, action: cancelDeleteProjectGroup)
            } message: {
                Text("Chats for this project will be deleted only from Outpost on this phone. Nothing is removed from your device or Codex observer.")
            }
            .alert(
                "Remove \"\(threadDeleteTitle)\" from this phone?",
                isPresented: threadDeletePresented
            ) {
                Button("Remove from Phone", role: .destructive, action: confirmDeleteThread)
                Button("Cancel", role: .cancel, action: cancelDeleteThread)
            } message: {
                Text("This only removes the chat from Outpost on this phone. Nothing is removed from your device or Codex observer.")
            }
            .alert("Action failed", isPresented: errorPresented) {
                Button("OK", role: .cancel, action: dismissError)
            } message: {
                Text(errorMessage)
            }
    }
}
