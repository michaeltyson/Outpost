// Modified by Michael Tyson for Outpost.
// FILE: SidebarThreadListView.swift
// Purpose: Renders Activity rows, project/rootless groups, and empty states.
// Layer: View Component
// Exports: SidebarThreadListView

import SwiftUI

struct SidebarThreadListView<SyncStatus: View>: View {
    @ViewBuilder let syncStatus: () -> SyncStatus
    var taskViewMode: SidebarTaskViewMode = .projects
    var remoteSearch: SidebarHistory? = nil
    @State private var foldedSearchGroups: Set<String> = []
    @State private var renameTarget: CodexProject?
    @State private var relocationTarget: SidebarThreadGroup?
    @State private var relocating = false
    @State private var removalTarget: CodexProject?
    @State private var projectName = ""
    @State private var projectError: String?
    @State private var histories: [String: SidebarHistory] = [:]
    var activityThreads: [CodexThread] = []
    var isActivityVisible: Bool = true
    var activityRefreshGeneration: Int = 0
    var isFiltering: Bool = false
    let isConnected: Bool
    let isCreatingThread: Bool
    let threads: [CodexThread]
    let groups: [SidebarThreadGroup]
    var recentThreads: [CodexThread] = []
    var showingProjectOrder = false
    @AppStorage("sidebar.projectOrder") private var orderData = Data()
    @AppStorage("sidebar.recentsExpanded") private var recentsExpanded = true
    let selectedThread: CodexThread?
    let bottomContentInset: CGFloat
    var emptyStateTitle: String = "No conversations"
    var emptyFilterTitle: String = "No matching conversations"
    var projectlessRootPaths: [String] = []
    let runBadgeStateByThreadID: [String: CodexThreadRunBadgeState]
    let onSelectThread: (CodexThread) -> Void
    let onCreateThreadInProjectGroup: (SidebarThreadGroup) -> Void
    var onArchiveProjectGroup: ((SidebarThreadGroup) -> Void)? = nil
    var onDeleteProjectGroup: ((SidebarThreadGroup) -> Void)? = nil
    var onManageProjectWorktrees: ((SidebarThreadGroup) -> Void)? = nil
    var onRenameThread: ((CodexThread, String) -> Void)? = nil
    var onPinToggleThread: ((CodexThread) -> Void)? = nil
    var onArchiveToggleThread: ((CodexThread) -> Void)? = nil
    var onDeleteThread: ((CodexThread) -> Void)? = nil
    @Environment(CodexService.self) private var codex
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar
    @State private var locationThread: CodexThread?
    @AppStorage("sidebar.knownThreadSections") private var knownSectionsStorage = ""
    @AppStorage(SidebarProjectExpansionState.collapsedProjectGroupIDsStorageKey) private var collapsedProjectGroupIDsStorage = ""
    @State private var expandedProjectGroupIDs: Set<String> = []
    @State private var knownProjectGroupIDs: Set<String> = []
    @State private var hasInitializedProjectGroupExpansion = false
    private static var recentsPageSize: Int { 5 }
    @State private var recentsLimit = Self.recentsPageSize
    @AppStorage("sidebar.pinnedExpanded") private var isPinnedExpanded = true
    @State private var expandedSubagentParentIDs: Set<String> = []
    // Tracks project sections whose preview cap was manually lifted with Show more.
    @State private var revealedProjectGroupIDs: Set<String> = []

    var body: some View {
        Group {
            if taskViewMode == .activity {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        syncStatus()
                        rows
                    }
                }
            } else {
                List {
                    Group {
                        syncStatus()
                        rows
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .environment(\.defaultMinListRowHeight, 0)
                .environment(\.editMode, .constant(showingProjectOrder ? .active : .inactive))
            }
        }
        .overlay {
            if relocating {
                ProgressView("Relocating folder…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .sheet(item: $relocationTarget) { group in
            if let source = group.projectPath {
                SidebarLocalFolderBrowserSheet(relocatingFrom: source) { destination in
                    relocationTarget = nil
                    relocating = true
                    updateProject {
                        defer { relocating = false }
                        try await codex.relocateFolder(from: source, to: destination, project: group.project)
                        histories.removeAll()
                    }
                }
            }
        }
        .sheet(item: $locationThread) { thread in
            if let context = TurnThreadNavigationContext(thread: thread, projectlessRootPaths: projectlessRootPaths) {
                TurnThreadPathSheet(
                    context: context,
                    threadTitle: thread.displayTitle,
                    onRenameThread: onRenameThread.map { rename in { rename(thread, $0) } }
                )
            }
        }
        .alert("Rename Project", isPresented: .init(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } }),
               presenting: renameTarget) { project in
            TextField("Project name", text: $projectName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let name = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
                updateProject { try await codex.renameProject(project, to: name) }
            }.disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("Remove Project?", isPresented: .init(get: { removalTarget != nil }, set: { if !$0 { removalTarget = nil } }),
               presenting: removalTarget) { project in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) {
                updateProject { try await codex.removeProject(project) }
            }
        } message: { project in
            Text("Remove “\(project.name)” from Codex on this Mac? The folder stays on disk. Existing chats are kept.")
        }
        .alert("Project Update Failed", isPresented: .init(get: { projectError != nil }, set: { if !$0 { projectError = nil } })) {
            Button("OK") {}
        } message: { Text(projectError ?? "") }
        .onChange(of: projectlessRootPaths) { _, _ in
            histories.removeValue(forKey: SidebarThreadGrouping.chatsID)
        }
        .onChange(of: remoteSearch?.query) { _, _ in foldedSearchGroups.removeAll() }
        .onChange(of: codex.currentMacScopedPersistenceDeviceId) { _, _ in
            renameTarget = nil
            removalTarget = nil
            relocationTarget = nil
            histories.removeAll()
            revealedProjectGroupIDs.removeAll()
        }
        // Keeps the last rows reachable above the floating settings control.
        .padding(.bottom, bottomContentInset)
        .task(id: visibleSubagentThreadIDs) {
            await codex.loadSubagentThreadMetadataIfNeeded(threadIds: visibleSubagentThreadIDs)
        }
        .onAppear {
            syncExpandedProjectGroupState()
            revealSelectedThreadProjectGroup()
            revealSelectedSubagentAncestors()
        }
        .onChange(of: groups.map(\.id)) { _, _ in
            syncExpandedProjectGroupState()
            revealSelectedThreadProjectGroup()
            revealSelectedSubagentAncestors()
        }
        .onChange(of: collapsedProjectGroupIDsStorage) { _, _ in
            withAnimation(.snappy(duration: 0.22)) {
                applyPersistedProjectGroupExpansionState()
            }
        }
        .onChange(of: selectedThread?.id) { _, _ in
            revealSelectedThreadProjectGroup()
            revealSelectedSubagentAncestors()
        }
        .onChange(of: selectedSubagentAncestorIDs) { _, _ in
            revealSelectedThreadProjectGroup()
            revealSelectedSubagentAncestors()
        }
    }

    @ViewBuilder
    private var rows: some View {
        if threads.isEmpty && (taskViewMode == .activity || groups.isEmpty) && !isFiltering {
            Text(isConnected ? emptyStateTitle : "Connect to view conversations")
                .foregroundStyle(.secondary)
                .font(AppFont.subheadline())
                .padding(.horizontal, 16)
                .padding(.top, 20)
        } else if (taskViewMode == .activity ? activityThreads.isEmpty : groups.flatMap(\.threads).isEmpty)
                    && isFiltering {
            Text(remoteSearch?.loading == true ? "Searching…" : emptyFilterTitle)
                .foregroundStyle(.secondary)
                .font(AppFont.subheadline())
                .padding(.horizontal, 16)
                .padding(.top, 20)
        } else if taskViewMode == .activity {
            SidebarActivityListView(
                threads: activityThreads,
                isVisible: isActivityVisible,
                refreshGeneration: activityRefreshGeneration
            ) { thread, totals in
                threadRow(thread, showsProjectLabel: true, activityDiffTotals: totals)
            }
            .id("\(codex.currentMacScopedPersistenceDeviceId ?? "local"):\(codex.isConnected)")
        } else {
            if let pinned = groups.first, pinned.kind == .pinned {
                pinnedGroupSection(pinned)
            }
            let projects = orderedProjects
            ForEach(projects) { item in
                VStack(alignment: .leading, spacing: 0) {
                    if let group = item.group {
                        projectGroupSection(group)
                    } else {
                        recentsSection
                    }
                }
                .moveDisabled(isFiltering)
            }
            .onMove { offsets, destination in
                saveMove(projects.map(\.id), from: offsets, to: destination)
            }
        }
        if isFiltering, let remoteSearch, isConnected, !remoteSearch.exhausted,
           remoteSearch.failed || !remoteSearch.matches.isEmpty {
            historyButton(remoteSearch, title: "Load more results")
        }
    }

    private struct ProjectItem: Identifiable {
        let group: SidebarThreadGroup?
        var id: String { group?.id ?? SidebarProjectOrder.recents }
    }

    private var macID: String { codex.currentMacScopedPersistenceDeviceId ?? "local" }

    private var projectOrder: SidebarProjectOrder {
        (try? JSONDecoder().decode(SidebarProjectOrder.self, from: orderData)) ?? SidebarProjectOrder()
    }

    private var orderedProjects: [ProjectItem] {
        var items = groups.filter { $0.kind != .pinned }.map { ProjectItem(group: $0) }
        if !isFiltering && !recentThreads.isEmpty {
            items.insert(ProjectItem(group: nil), at: 0)
        }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        // Preserve local slots for Recents, sections and folders while respecting server order.
        var registered = items.filter { $0.group?.project != nil }.makeIterator()
        return projectOrder.orderedIDs(items.map(\.id), for: macID).compactMap { id in
            byID[id]?.group?.project == nil ? byID[id] : registered.next()
        }
    }

    private func updateProject(_ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await operation() }
            catch { projectError = error.localizedDescription }
        }
    }

    private func saveMove(_ ids: [String], from offsets: IndexSet, to destination: Int) {
        var moved = ids
        moved.move(fromOffsets: offsets, toOffset: destination)
        let registered = Dictionary(uniqueKeysWithValues: groups.compactMap { group in
            group.project.map { (group.id, $0) }
        })
        let projects = moved.compactMap { registered[$0] }
        if let index = offsets.first, let project = registered[ids[index]],
           projects != ids.compactMap({ registered[$0] }),
           let position = projects.firstIndex(of: project) {
            let next = projects.dropFirst(position + 1).first
            updateProject { try await codex.moveProject(project, before: next) }
        }
        var order = projectOrder
        order.save(moved, for: macID)
        if let data = try? JSONEncoder().encode(order) {
            orderData = data
        }
    }

    private var recentsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SidebarSectionHeader(
                label: "Recents",
                verticalPadding: (top: 10, bottom: 0),
                onToggle: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        guard !showingProjectOrder else { return }
                        recentsExpanded.toggle()
                        if !recentsExpanded { recentsLimit = Self.recentsPageSize }
                    }
                },
                leadingIcon: {
                    Image(systemName: "clock")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                },
                trailing: { SidebarSectionExpansionChevron(isExpanded: recentsExpanded && !showingProjectOrder) }
            )
            .padding(.horizontal, 16)

            if recentsExpanded && !showingProjectOrder {
                SidebarThreadGroupBlock(bottomPadding: 0) {
                    VStack(spacing: 2) {
                        ForEach(recentThreads.prefix(recentsLimit)) { thread in
                            threadRow(thread, showsProjectLabel: true)
                        }
                        if recentThreads.count > recentsLimit {
                            SidebarProjectShowMoreButton(title: "Show more") {
                                recentsLimit += Self.recentsPageSize
                            }
                        }
                    }
                }
            }
        }
    }

    private func pinnedGroupSection(_ group: SidebarThreadGroup) -> some View {
        let hierarchy = SidebarSubagentHierarchy(groupThreads: group.threads)

        return VStack(alignment: .leading, spacing: 0) {
            SidebarPinnedSectionHeader(
                label: group.label,
                isExpanded: isPinnedExpanded,
                onToggle: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isPinnedExpanded.toggle()
                    }
                }
            )

            if isPinnedExpanded {
                SidebarThreadGroupBlock(bottomPadding: 0) {
                    VStack(spacing: 2) {
                        ForEach(hierarchy.rootThreads) { thread in
                            threadRowTree(
                                thread,
                                childrenByParentID: hierarchy.childrenByParentID,
                                pinnedRootThreadIDs: Set(hierarchy.rootThreads.map(\.id))
                            )
                        }
                    }
                }
            }
        }
    }

    private func projectGroupSection(_ group: SidebarThreadGroup) -> some View {
        let isExpanded = !showingProjectOrder && isGroupExpanded(group.id)

        // Skip the hierarchy / preview-cap calculations entirely when the
        // group is collapsed. They were previously recomputed on every body
        // pass (selection changes, badge updates, etc.) for every project in
        // the sidebar, which dominated scroll/expand jank for users with many
        // projects.
        return VStack(alignment: .leading, spacing: 0) {
            projectHeader(group, isExpanded: isExpanded)
                .padding(.horizontal)

            if isExpanded {
                // Insertion transition is owned by `SidebarThreadGroupBlock`;
                // the surrounding `withAnimation` in
                // `toggleProjectGroupExpansion` still drives the height fold.
                expandedProjectContent(group)
                    .task(id: isConnected) {
                        guard isConnected, !isFiltering, group.project != nil,
                              histories[group.id] == nil, let query = group.historyQuery else { return }
                        let page = SidebarHistory(query)
                        histories[group.id] = page
                        await page.load(using: codex)
                        if Task.isCancelled, histories[group.id] === page {
                            histories[group.id] = nil
                        }
                    }
            }
        }
        // `.clipped()` keeps the disappearing rows from briefly painting over
        // the next project header while SwiftUI animates the height delta.
        .clipped()
    }

    @ViewBuilder
    private func expandedProjectContent(_ group: SidebarThreadGroup) -> some View {
        let hierarchy = SidebarSubagentHierarchy(groupThreads: group.threads)
        let visibleRootThreads = SidebarProjectThreadPreviewState.visibleRootThreads(
            for: group,
            selectedThread: selectedThread,
            isFiltering: isFiltering,
            manuallyExpandedGroupIDs: revealedProjectGroupIDs
        )
        let hiddenCount = max(0, hierarchy.rootThreads.count - visibleRootThreads.count)

        // `bottomPadding: 0` keeps the gap between two adjacent project
        // sections constant regardless of whether the upper one is expanded
        // or collapsed — the next project header already provides the
        // spacing via its `.padding(.top, 18)`. Without this, an expanded
        // section added ~14pt of extra margin under its card, making the
        // sidebar visually "jump" each time a folder was toggled.
        SidebarThreadGroupBlock(bottomPadding: 0) {
            VStack(spacing: 2) {
                ForEach(visibleRootThreads) { thread in
                    threadRowTree(
                        thread,
                        childrenByParentID: hierarchy.childrenByParentID
                    )
                }

                if !isFiltering {
                    if isConnected, let query = group.historyQuery {
                        let page = histories[group.id] ?? SidebarHistory(query)
                        if page.exhausted && group.threads.isEmpty {
                            Text("No conversations").font(AppFont.subheadline()).foregroundStyle(.secondary)
                        }
                        if !page.exhausted || hiddenCount > 0 {
                            historyButton(page, title: "Show more") {
                                histories[group.id] = page
                                revealedProjectGroupIDs.insert(group.id)
                            }
                        }
                    } else if group.kind == .chat && group.threads.isEmpty {
                        Text("No conversations").font(AppFont.subheadline()).foregroundStyle(.secondary)
                    } else if hiddenCount > 0 {
                        SidebarProjectShowMoreButton(title: "Show more") {
                            revealedProjectGroupIDs.insert(group.id)
                        }
                    }
                }
            }
        }
    }

    private func historyButton(_ page: SidebarHistory, title: String, prepare: @escaping () -> Void = {}) -> some View {
        SidebarProjectShowMoreButton(title: title, loading: page.loading, failed: page.failed) {
            prepare()
            Task { await page.load(using: codex, projectlessRootPaths: projectlessRootPaths) }
        }
    }

    private func relocationAction(for group: SidebarThreadGroup) -> (() -> Void)? {
        guard isConnected, !isFiltering, !relocating, group.kind == .project,
              !group.isThreadSection, let source = group.projectPath,
              group.iconSystemName != "outpost.worktree",
              group.project == nil || group.project?.roots == [source] else { return nil }
        return { relocationTarget = group }
    }

    private func removalAction(for group: SidebarThreadGroup) -> (() -> Void)? {
        guard isConnected, !isFiltering else { return nil }
        if let project = group.project {
            return { removalTarget = project }
        }
        guard let path = group.projectPath, !group.isThreadSection,
              !codex.projects.contains(where: { $0.roots.contains(path) }) else { return nil }
        return { codex.removedProjectRoots.insert(path) }
    }

    private func projectHeader(_ group: SidebarThreadGroup, isExpanded: Bool) -> some View {
        SidebarProjectSectionHeader(
            group: group,
            isExpanded: isExpanded,
            showRunningIndicator: !isExpanded && group.threads.contains {
                runBadgeStateByThreadID[$0.id] == .running
            },
            isConnected: isConnected,
            isCreatingThread: isCreatingThread,
            onToggle: { if !showingProjectOrder { toggleProjectGroupExpansion(group.id) } },
            onCreate: { onCreateThreadInProjectGroup(group) },
            onRenameProject: isConnected ? group.project.map { project in
                {
                    projectName = project.name
                    renameTarget = project
                }
            } : nil,
            onRelocateFolder: relocationAction(for: group),
            onRemoveProject: removalAction(for: group),
            onArchive: group.kind == .project && group.project == nil ? onArchiveProjectGroup.map { handler in { handler(group) } } : nil,
            onDelete: group.kind == .project && group.project == nil ? onDeleteProjectGroup.map { handler in { handler(group) } } : nil,
            onManageWorktrees: group.kind == .project && group.iconSystemName != "outpost.worktree"
                ? onManageProjectWorktrees.map { handler in { handler(group) } }
                : nil
        )
    }

    private func threadRowTree(
        _ thread: CodexThread,
        childrenByParentID: [String: [CodexThread]],
        ancestorThreadIDs: Set<String> = [],
        pinnedRootThreadIDs: Set<String> = []
    ) -> AnyView {
        let childThreads = childrenByParentID[thread.id] ?? []
        let isExpanded = expandedSubagentParentIDs.contains(thread.id)
        let nextAncestorThreadIDs = ancestorThreadIDs.union([thread.id])

        return AnyView(VStack(alignment: .leading, spacing: thread.isSubagent ? 2 : 4) {
            threadRow(
                thread,
                isPinnedRow: pinnedRootThreadIDs.contains(thread.id),
                childSubagentCount: childThreads.count,
                isSubagentExpanded: isExpanded,
                onToggleSubagents: childThreads.isEmpty ? nil : {
                    toggleSubagentExpansion(parentThreadID: thread.id)
                }
            )

            if isExpanded, !childThreads.isEmpty {
                VStack(spacing: 2) {
                    ForEach(childThreads) { childThread in
                        if nextAncestorThreadIDs.contains(childThread.id) {
                            AnyView(threadRow(childThread))
                        } else {
                            threadRowTree(
                                childThread,
                                childrenByParentID: childrenByParentID,
                                ancestorThreadIDs: nextAncestorThreadIDs,
                                pinnedRootThreadIDs: pinnedRootThreadIDs
                            )
                        }
                    }
                }
                // Match project-group expansion: fade the inserted rows while the
                // outer stack animates height, instead of sliding through siblings.
                .transition(.opacity)
            }
        }
        .clipped())
    }

    private func threadRow(
        _ thread: CodexThread,
        isPinnedRow: Bool = false,
        showsProjectLabel: Bool = false,
        activityDiffTotals: GitDiffTotals? = nil,
        childSubagentCount: Int = 0,
        isSubagentExpanded: Bool = false,
        onToggleSubagents: (() -> Void)? = nil
    ) -> some View {
        let isSelected = selectedThread?.id == thread.id
        let canShowLocation = usesVerticalToolbar && isSelected
            && TurnThreadNavigationContext(thread: thread, projectlessRootPaths: projectlessRootPaths) != nil

        return SidebarThreadRowView(
            taskViewMode: taskViewMode,
            activityDiffTotals: activityDiffTotals,
            thread: thread,
            isSelected: isSelected,
            runBadgeState: runBadgeStateByThreadID[thread.id],
            isPinned: codex.isThreadPinned(thread.id),
            pinnedProjectLabel: (isPinnedRow || showsProjectLabel) && !SidebarThreadGrouping.isRootlessChatThread(
                thread,
                projectlessRootPaths: projectlessRootPaths
            )
                ? (taskViewMode == .activity
                    ? thread.projectGroupPath.map { URL(fileURLWithPath: $0).lastPathComponent }
                    : thread.projectDisplayName)
                : nil,
            childSubagentCount: childSubagentCount,
            isSubagentExpanded: isSubagentExpanded,
            onToggleSubagents: onToggleSubagents,
            onTap: {
                if isSelected, childSubagentCount > 0 {
                    onToggleSubagents?()
                } else {
                    onSelectThread(thread)
                }
            },
            onShowLocation: canShowLocation ? { locationThread = thread } : nil,
            onRename: onRenameThread.map { handler in { newName in handler(thread, newName) } },
            onPinToggle: onPinToggleThread.map { handler in { handler(thread) } },
            onArchiveToggle: onArchiveToggleThread.map { handler in { handler(thread) } },
            onDelete: onDeleteThread.map { handler in { handler(thread) } }
        )
    }

    // Preloads metadata only for subagent rows that are currently reachable in the sidebar tree.
    private var visibleSubagentThreadIDs: [String] {
        if taskViewMode == .activity {
            return activityThreads.filter(\.isSubagent).map(\.id)
        }
        var visibleThreadIDs: [String] = []

        for group in groups {
            switch group.kind {
            case .pinned:
                guard isPinnedExpanded else { continue }
                let hierarchy = SidebarSubagentHierarchy(groupThreads: group.threads)
                for rootThread in hierarchy.rootThreads {
                    collectVisibleSubagentThreadIDs(
                        from: rootThread,
                        childrenByParentID: hierarchy.childrenByParentID,
                        ancestorThreadIDs: [],
                        into: &visibleThreadIDs
                    )
                }
            case .project, .chat:
                guard isGroupExpanded(group.id) else { continue }
                let hierarchy = SidebarSubagentHierarchy(groupThreads: group.threads)
                let visibleRootThreads = SidebarProjectThreadPreviewState.visibleRootThreads(
                    for: group,
                    selectedThread: selectedThread,
                    isFiltering: isFiltering,
                    manuallyExpandedGroupIDs: revealedProjectGroupIDs
                )
                for rootThread in visibleRootThreads {
                    collectVisibleSubagentThreadIDs(
                        from: rootThread,
                        childrenByParentID: hierarchy.childrenByParentID,
                        ancestorThreadIDs: [],
                        into: &visibleThreadIDs
                    )
                }
            }
        }

        return visibleThreadIDs
    }

    private var selectedSubagentAncestorIDs: Set<String> {
        guard let selectedThread else { return [] }
        return subagentAncestorIDs(for: selectedThread)
    }

    private func collectVisibleSubagentThreadIDs(
        from thread: CodexThread,
        childrenByParentID: [String: [CodexThread]],
        ancestorThreadIDs: Set<String>,
        into visibleThreadIDs: inout [String]
    ) {
        if thread.isSubagent {
            visibleThreadIDs.append(thread.id)
        }

        guard expandedSubagentParentIDs.contains(thread.id) else {
            return
        }

        let nextAncestorThreadIDs = ancestorThreadIDs.union([thread.id])
        for childThread in childrenByParentID[thread.id] ?? [] {
            guard !nextAncestorThreadIDs.contains(childThread.id) else { continue }
            collectVisibleSubagentThreadIDs(
                from: childThread,
                childrenByParentID: childrenByParentID,
                ancestorThreadIDs: nextAncestorThreadIDs,
                into: &visibleThreadIDs
            )
        }
    }

    // Search reveals matches without changing the user's normal collapsed folders.
    private func isGroupExpanded(_ id: String) -> Bool {
        isFiltering ? !foldedSearchGroups.contains(id) : expandedProjectGroupIDs.contains(id)
    }

    private func toggleProjectGroupExpansion(_ groupID: String) {
        if isFiltering {
            foldedSearchGroups.formSymmetricDifference([groupID])
            return
        }
        withAnimation(.snappy(duration: 0.22)) {
            var persistedCollapsedGroupIDs = SidebarProjectExpansionState.decodePersistedGroupIDs(
                collapsedProjectGroupIDsStorage
            )
            if expandedProjectGroupIDs.contains(groupID) {
                expandedProjectGroupIDs.remove(groupID)
                persistedCollapsedGroupIDs.insert(groupID)
            } else {
                expandedProjectGroupIDs.insert(groupID)
                persistedCollapsedGroupIDs.remove(groupID)
            }
            collapsedProjectGroupIDsStorage = SidebarProjectExpansionState.encodePersistedGroupIDs(
                persistedCollapsedGroupIDs
            )
        }
    }

    // Keep project sections expanded after regrouping so live updates do not collapse the sidebar.
    private func syncExpandedProjectGroupState() {
        // Seed the existing collapse preferences once, then respect individual and bulk toggles.
        let sections = Set(groups.filter { $0.isThreadSection || ($0.project != nil && $0.threads.isEmpty) }.map(\.id))
        let known = SidebarProjectExpansionState.decodePersistedGroupIDs(knownSectionsStorage)
        let added = sections.subtracting(known)
        if !added.isEmpty {
            let collapsed = SidebarProjectExpansionState.decodePersistedGroupIDs(collapsedProjectGroupIDsStorage)
            collapsedProjectGroupIDsStorage = SidebarProjectExpansionState.encodePersistedGroupIDs(collapsed.union(added))
            knownSectionsStorage = SidebarProjectExpansionState.encodePersistedGroupIDs(known.union(added))
        }
        let nextState = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: expandedProjectGroupIDs,
            knownGroupIDs: knownProjectGroupIDs,
            visibleGroups: groups,
            hasInitialized: hasInitializedProjectGroupExpansion,
            persistedCollapsedGroupIDs: SidebarProjectExpansionState.decodePersistedGroupIDs(
                collapsedProjectGroupIDsStorage
            )
        )
        expandedProjectGroupIDs = nextState.expandedGroupIDs
        knownProjectGroupIDs = nextState.knownGroupIDs
        hasInitializedProjectGroupExpansion = true
    }

    // Applies bulk changes from the chip-row control immediately; regular sync
    // preserves in-memory folds, while this treats AppStorage as the source of truth.
    private func applyPersistedProjectGroupExpansionState() {
        let visibleProjectGroupIDs = SidebarProjectExpansionState.projectGroupIDs(in: groups)
        let persistedCollapsedGroupIDs = SidebarProjectExpansionState.decodePersistedGroupIDs(
            collapsedProjectGroupIDsStorage
        )

        expandedProjectGroupIDs = visibleProjectGroupIDs.subtracting(persistedCollapsedGroupIDs)
        knownProjectGroupIDs = visibleProjectGroupIDs
        hasInitializedProjectGroupExpansion = true
    }

    // Keeps an externally selected thread visible without re-opening unrelated project groups.
    private func revealSelectedThreadProjectGroup() {
        if let selectedGroupID = SidebarProjectExpansionState.groupIDContainingSelectedThread(
            selectedThread,
            in: groups
        ),
           SidebarProjectExpansionState.shouldAutoRevealSelectedGroup(
               selectedGroupID,
               persistedCollapsedGroupIDs: SidebarProjectExpansionState.decodePersistedGroupIDs(
                   collapsedProjectGroupIDsStorage
               )
        ) {
            expandedProjectGroupIDs.insert(selectedGroupID)
        }
    }

    private func toggleSubagentExpansion(parentThreadID: String) {
        withAnimation(.snappy(duration: 0.22)) {
            if expandedSubagentParentIDs.contains(parentThreadID) {
                expandedSubagentParentIDs.remove(parentThreadID)
            } else {
                expandedSubagentParentIDs.insert(parentThreadID)
            }
        }
    }

    // Expands every visible ancestor so a selected child thread is never hidden in the tree.
    private func revealSelectedSubagentAncestors() {
        guard let selectedThread else { return }
        expandedSubagentParentIDs.formUnion(subagentAncestorIDs(for: selectedThread))
    }

    private func subagentAncestorIDs(for thread: CodexThread) -> Set<String> {
        let threadsByID = Dictionary(uniqueKeysWithValues: threads.map { ($0.id, $0) })
        var ancestorIDs: Set<String> = []
        var currentParentID = thread.parentThreadId

        while let parentID = currentParentID, !ancestorIDs.contains(parentID) {
            ancestorIDs.insert(parentID)
            currentParentID = threadsByID[parentID]?.parentThreadId
        }

        return ancestorIDs
    }
}

// MARK: - Preview fixtures (UI iteration)
//
// Mirrors the screenshot layout: a Pinned section and two project sections
// (`omnara-voice` and `bridge`) with several chats each. Edit
// `SidebarThreadGroupBlock` to iterate on the block look; this preview will
// reflect changes without needing to launch the simulator.

private enum SidebarThreadListPreviewFixtures {
    static let now = Date()

    static func ago(_ minutes: Int) -> Date {
        now.addingTimeInterval(TimeInterval(-minutes * 60))
    }

    static let pinnedThread = CodexThread(
        id: "pinned-1",
        title: "Investigate flaky tests",
        createdAt: ago(720),
        updatedAt: ago(8),
        cwd: "/Users/dev/bridge"
    )

    static let omnaraThreads: [CodexThread] = [
        CodexThread(id: "om-1", title: "Create Landing Page with AI Stuff", createdAt: ago(180), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-2", title: "Create Landing Page with AI Stuff", createdAt: ago(170), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-3", title: "Landing Page", createdAt: ago(160), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-4", title: "App's UI", createdAt: ago(150), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
        CodexThread(id: "om-5", title: "Backend", createdAt: ago(140), updatedAt: ago(2), cwd: "/Users/dev/omnara-voice"),
    ]

    static let bridgeThreads: [CodexThread] = [
        CodexThread(id: "br-1", title: "Investigate flaky tests", createdAt: ago(800), updatedAt: ago(8), cwd: "/Users/dev/bridge"),
        CodexThread(id: "br-2", title: "Refactor relay session store", createdAt: ago(900), updatedAt: ago(45), cwd: "/Users/dev/bridge"),
        CodexThread(id: "br-3", title: "Wire QR pairing flow", createdAt: ago(1500), updatedAt: ago(220), cwd: "/Users/dev/bridge"),
    ]

    static let allThreads: [CodexThread] =
        [pinnedThread] + omnaraThreads + bridgeThreads

    static let groups: [SidebarThreadGroup] = [
        SidebarThreadGroup(
            id: "pinned",
            label: "Pinned",
            kind: .pinned,
            sortDate: ago(8),
            projectPath: nil,
            threads: [pinnedThread]
        ),
        SidebarThreadGroup(
            id: "/Users/dev/omnara-voice",
            label: "omnara-voice",
            kind: .project,
            sortDate: ago(2),
            projectPath: "/Users/dev/omnara-voice",
            threads: omnaraThreads
        ),
        SidebarThreadGroup(
            id: "/Users/dev/bridge",
            label: "bridge",
            kind: .project,
            sortDate: ago(8),
            projectPath: "/Users/dev/bridge",
            threads: bridgeThreads
        ),
    ]

    static let runBadges: [String: CodexThreadRunBadgeState] = [
        "om-1": .running,
        "om-3": .ready,
        "br-1": .waitingOnUser,
        "br-2": .ready,
    ]

}

@MainActor
@ViewBuilder
private func sidebarThreadBlockPreviewBody(taskViewMode: SidebarTaskViewMode = .projects) -> some View {
    SidebarThreadListView(
        syncStatus: { EmptyView() },
        taskViewMode: taskViewMode,
        activityThreads: SidebarThreadGrouping.activityThreads(
            from: SidebarThreadListPreviewFixtures.allThreads,
            runBadgeStateByThreadID: SidebarThreadListPreviewFixtures.runBadges
        ),
        isConnected: true,
        isCreatingThread: false,
        threads: SidebarThreadListPreviewFixtures.allThreads,
        groups: SidebarThreadListPreviewFixtures.groups,
        selectedThread: SidebarThreadListPreviewFixtures.omnaraThreads[2],
        bottomContentInset: 80,
        runBadgeStateByThreadID: SidebarThreadListPreviewFixtures.runBadges,
        onSelectThread: { _ in },
        onCreateThreadInProjectGroup: { _ in },
        onRenameThread: { _, _ in },
        onPinToggleThread: { _ in },
        onArchiveToggleThread: { _ in },
        onDeleteThread: { _ in }
    )
    .background(Color(.systemBackground))
    .environment(CodexService())
}

#Preview("Sidebar Thread Block — Dark") {
    sidebarThreadBlockPreviewBody()
        .preferredColorScheme(.dark)
}

#Preview("Sidebar Thread Block — Light") {
    sidebarThreadBlockPreviewBody()
        .preferredColorScheme(.light)
}

#Preview("Sidebar Activity") {
    sidebarThreadBlockPreviewBody(taskViewMode: .activity)
}
