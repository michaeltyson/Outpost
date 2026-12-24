// Modified by Michael Tyson for Outpost.
// FILE: SidebarThreadGrouping.swift
// Purpose: Produces a global Activity list or sidebar groups by project path
//          (`cwd`) and rootless chat scope while excluding archived chats.
// Layer: View Helper
// Exports: SidebarTaskViewMode, SidebarThreadGroupKind, SidebarThreadGroup,
//          SidebarThreadGrouping

import Foundation

enum SidebarTaskViewMode: String, CaseIterable, Identifiable {
    case activity
    case projects

    var id: String { rawValue }

    var title: String {
        switch self {
        case .activity: return "Activity"
        case .projects: return "Projects"
        }
    }

    var iconSystemName: String {
        switch self {
        case .activity: return "bell.badge"
        case .projects: return "folder"
        }
    }
}

enum SidebarThreadGroupKind: Equatable {
    case pinned
    case project
    case chat
}

enum SidebarThreadGroupingScope {
    case all
    case projects
    case chats
}

struct SidebarProjectChoice: Identifiable, Equatable {
    let id: String
    let label: String
    let iconSystemName: String
    let projectPath: String
    let sortDate: Date
    var projectID: String? = nil
}

struct SidebarThreadGroup: Identifiable {
    let id: String
    let label: String
    let kind: SidebarThreadGroupKind
    let sortDate: Date
    let projectPath: String?
    let threads: [CodexThread]

    var project: CodexProject? = nil
    var legacyPaths: [String] = []

    var historyQuery: SidebarHistoryQuery? {
        if kind == .chat { return .chats }
        if isThreadSection, let section = threads.first?.threadSection {
            return .section(section.id)
        }
        if let project { return .project(project.id, legacyPaths: legacyPaths) }
        guard let projectPath else { return nil }
        let paths = Set(threads.compactMap(\.normalizedProjectPath)).union([projectPath])
        return .folder(paths.sorted())
    }

    var isThreadSection: Bool { id.hasPrefix("section:") }

    var iconSystemName: String {
        switch kind {
        case .pinned:
            return "pin"
        case .project:
            return isThreadSection ? "square.stack" : CodexThread.projectIconSystemName(for: projectPath)
        case .chat:
            return "bubble.left.and.bubble.right"
        }
    }

    func contains(_ thread: CodexThread) -> Bool {
        threads.contains(where: { $0.id == thread.id })
    }
}

enum SidebarThreadGrouping {
    static let chatsID = "chats:rootless"

    static func activityThreads(
        from threads: [CodexThread],
        runBadgeStateByThreadID: [String: CodexThreadRunBadgeState]
    ) -> [CodexThread] {
        sortThreadsByRecentActivity(
            threads.filter { !$0.isEphemeral && $0.syncState != .archivedLocal },
            runBadgeStateByThreadID: runBadgeStateByThreadID,
            viewMode: .activity
        )
    }

    static func recentThreads(in groups: [SidebarThreadGroup]) -> [CodexThread] {
        let candidates = groups.filter { $0.kind != .pinned }
            .flatMap(\.threads)
            .filter { !$0.isSubagent && $0.syncState != .archivedLocal }
        return sortThreadsByRecentActivity(candidates)
    }

    static func makeGroups(
        from threads: [CodexThread],
        pinnedThreadIDs: [String] = [],
        scope: SidebarThreadGroupingScope = .all,
        includeEmptyChats: Bool = false,
        projectlessRootPaths: [String] = [],
        runBadgeStateByThreadID: [String: CodexThreadRunBadgeState] = [:],
        projects: [CodexProject] = [],
        removedProjectRoots: Set<String> = [],
        now _: Date = Date(),
        calendar _: Calendar = .current
    ) -> [SidebarThreadGroup] {
        var groups: [SidebarThreadGroup] = []
        let scopedThreads = threadsForScope(scope, from: threads, projectlessRootPaths: projectlessRootPaths,
            removedProjectRoots: removedProjectRoots, projects: projects)
        let nativePins = scopedThreads.filter(\.isDesktopPin).sorted {
            ($0.metadata?["desktopPinOrder"]?.intValue ?? Int.max)
                < ($1.metadata?["desktopPinOrder"]?.intValue ?? Int.max)
        }.map(\.id)
        let pinnedThreads = collectPinnedThreads(from: scopedThreads, pinnedRootThreadIDs: pinnedThreadIDs + nativePins)
        let pinnedThreadIDSet = Set(pinnedThreads.map(\.id))

        if let firstPinned = pinnedThreads.first {
            groups.append(
                SidebarThreadGroup(
                    id: "pinned",
                    label: "Pinned",
                    kind: .pinned,
                    sortDate: firstPinned.updatedAt ?? firstPinned.createdAt ?? .distantPast,
                    projectPath: nil,
                    threads: pinnedThreads
                )
            )
        }

        switch scope {
        case .all:
            let projectThreads = threadsForScope(.projects, from: scopedThreads, projectlessRootPaths: projectlessRootPaths,
                removedProjectRoots: removedProjectRoots, projects: projects)
            let chatThreads = threadsForScope(.chats, from: scopedThreads, projectlessRootPaths: projectlessRootPaths,
                removedProjectRoots: removedProjectRoots, projects: projects)
            groups.append(contentsOf: makeProjectGroups(
                from: projectThreads,
                projects: projects,
                excludingPinnedThreadIDs: pinnedThreadIDSet,
                runBadgeStateByThreadID: runBadgeStateByThreadID
            ))
            if let chatGroup = makeRootlessChatGroup(
                from: chatThreads,
                includeEmpty: includeEmptyChats,
                excludingPinnedThreadIDs: pinnedThreadIDSet,
                runBadgeStateByThreadID: runBadgeStateByThreadID
            ) {
                groups.append(chatGroup)
            }
        case .projects:
            groups.append(contentsOf: makeProjectGroups(
                from: scopedThreads,
                projects: projects,
                excludingPinnedThreadIDs: pinnedThreadIDSet,
                runBadgeStateByThreadID: runBadgeStateByThreadID
            ))
        case .chats:
            if let chatGroup = makeRootlessChatGroup(
                from: scopedThreads,
                includeEmpty: includeEmptyChats,
                excludingPinnedThreadIDs: pinnedThreadIDSet,
                runBadgeStateByThreadID: runBadgeStateByThreadID
            ) {
                groups.append(chatGroup)
            }
        }

        // Keep project ordering within each block, with named sections below all folders.
        return groups.filter { !$0.isThreadSection } + groups.filter(\.isThreadSection)
    }

    static func threadsForScope(
        _ scope: SidebarThreadGroupingScope,
        from threads: [CodexThread],
        projectlessRootPaths: [String] = [],
        removedProjectRoots: Set<String> = [],
        projects: [CodexProject] = []
    ) -> [CodexThread] {
        let activeIDs = Set(projects.map(\.id))
        return threads.filter { thread in
            guard !thread.isEphemeral else { return false }
            if scope == .all { return true }
            let removed = !removedProjectRoots.isEmpty && thread.threadSection == nil
                && (thread.projectGroupPath.map(removedProjectRoots.contains) == true
                    || thread.normalizedProjectPath.map(removedProjectRoots.contains) == true)
                && thread.metadata?["codexProjectId"]?.stringValue.map(activeIDs.contains) != true
            let chat = removed || isRootlessChatThread(thread, projectlessRootPaths: projectlessRootPaths)
            return scope == .chats ? chat : !chat
        }
    }

    // Projectless chats still receive generated host-side working directories,
    // so rootless detection cannot rely on cwd == nil alone.
    static func isRootlessChatThread(
        _ thread: CodexThread,
        projectlessRootPaths: [String] = []
    ) -> Bool {
        if thread.threadSection != nil || thread.metadata?["codexProjectId"]?.stringValue != nil { return false }
        let legacyProjectlessPath = CodexThread.normalizedFilesystemProjectPath(
            thread.metadata?["remodexLegacyProjectlessCwd"]?.stringValue
        )
        return thread.normalizedProjectPath == nil
            || thread.normalizedProjectPath == legacyProjectlessPath
            || isUnderProjectlessRoot(thread.normalizedProjectPath, roots: projectlessRootPaths)
            || isGeneratedCodexProjectlessPath(thread.normalizedProjectPath)
    }

    // Reuses the sidebar project grouping rules for places like the New Chat chooser.
    static func makeProjectChoices(
        from threads: [CodexThread],
        projectlessRootPaths: [String] = [],
        projects: [CodexProject] = [],
        removedProjectRoots: Set<String> = []
    ) -> [SidebarProjectChoice] {
        makeProjectGroups(from: threadsForScope(
            .projects,
            from: threads,
            projectlessRootPaths: projectlessRootPaths,
            removedProjectRoots: removedProjectRoots, projects: projects
        ), projects: projects).sorted { $0.sortDate > $1.sortDate }.compactMap { group in
            guard let projectPath = group.projectPath else {
                return nil
            }

            return SidebarProjectChoice(
                id: group.id,
                label: group.label,
                iconSystemName: group.iconSystemName,
                projectPath: projectPath,
                sortDate: group.sortDate,
                projectID: group.project?.id
            )
        }
    }

    // Resolves all live thread ids that belong to the tapped project, even if the visible group is filtered.
    static func liveThreadIDsForProjectGroup(_ group: SidebarThreadGroup, in threads: [CodexThread]) -> [String] {
        guard group.kind == .project else {
            return []
        }

        return sortThreadsByRecentActivity(
            threads.filter { thread in
                thread.syncState != .archivedLocal && projectGroupID(for: thread) == group.id
            }
        ).map(\.id)
    }

    // Includes archived and pinned chats so local project removal fully hides the project on this device.
    static func allThreadIDsForProjectGroup(_ group: SidebarThreadGroup, in threads: [CodexThread]) -> [String] {
        guard group.kind == .project else {
            return []
        }

        return sortThreadsByRecentActivity(
            threads.filter { thread in
                projectGroupID(for: thread) == group.id
            }
        ).map(\.id)
    }

    // The group speaks for the project, not for whichever chat happens to sort first: a worktree
    // chat at the top must still show the source project's name, icon, and new-chat target.
    private static func makeProjectGroup(
        groupID: String,
        sectionName: String?,
        projectPath: String?,
        threads: [CodexThread],
        runBadgeStateByThreadID: [String: CodexThreadRunBadgeState]
    ) -> SidebarThreadGroup {
        let sortedThreads = sortThreadsByRecentActivity(
            threads,
            runBadgeStateByThreadID: runBadgeStateByThreadID
        )
        // The first thread can be an old chat lifted by its run state, so the group's
        // recency comes from the newest activity anywhere in the group instead.
        let sortDate = threads
            .compactMap { $0.updatedAt ?? $0.createdAt }
            .max() ?? .distantPast
        return SidebarThreadGroup(
            id: groupID,
            label: sectionName ?? CodexThread.projectDisplayLabel(for: projectPath),
            kind: .project,
            sortDate: sortDate,
            projectPath: projectPath,
            threads: sortedThreads
        )
    }

    private static func makeRootlessChatGroup(
        from threads: [CodexThread],
        includeEmpty: Bool,
        excludingPinnedThreadIDs pinnedThreadIDs: Set<String>,
        runBadgeStateByThreadID: [String: CodexThreadRunBadgeState]
    ) -> SidebarThreadGroup? {
        let liveThreads = threads.filter {
            $0.syncState != .archivedLocal && !pinnedThreadIDs.contains($0.id)
        }
        let sortedThreads = sortThreadsByRecentActivity(
            liveThreads,
            runBadgeStateByThreadID: runBadgeStateByThreadID
        )
        guard includeEmpty || !sortedThreads.isEmpty else {
            return nil
        }

        return SidebarThreadGroup(
            id: chatsID,
            label: "Chats",
            kind: .chat,
            sortDate: liveThreads
                .compactMap { $0.updatedAt ?? $0.createdAt }
                .max() ?? .distantPast,
            projectPath: nil,
            threads: sortedThreads
        )
    }

    private static func isUnderProjectlessRoot(_ rawPath: String?, roots: [String]) -> Bool {
        guard let normalizedPath = CodexThread.normalizedFilesystemProjectPath(rawPath) else {
            return false
        }
        let pathComponents = projectPathComponents(normalizedPath)
        guard !pathComponents.isEmpty else {
            return false
        }

        return roots.contains { root in
            guard let normalizedRoot = CodexThread.normalizedFilesystemProjectPath(root) else {
                return false
            }
            let rootComponents = projectPathComponents(normalizedRoot)
            guard !rootComponents.isEmpty, pathComponents.count >= rootComponents.count else {
                return false
            }

            return pathComponents.prefix(rootComponents.count).elementsEqual(rootComponents) {
                $0.localizedCaseInsensitiveCompare($1) == .orderedSame
            }
        }
    }

    private static func isGeneratedCodexProjectlessPath(_ rawPath: String?) -> Bool {
        guard let normalizedPath = CodexThread.normalizedFilesystemProjectPath(rawPath) else {
            return false
        }

        let pathComponents = projectPathComponents(normalizedPath)
        return isGeneratedDocumentsCodexPath(pathComponents)
            || isCodexHomeThreadsPath(pathComponents)
    }

    private static func isGeneratedDocumentsCodexPath(_ components: [String]) -> Bool {
        for index in components.indices {
            let dateIndex = index + 2
            let slugIndex = index + 3
            guard components[index] == "Documents",
                  components.indices.contains(dateIndex),
                  components.indices.contains(slugIndex),
                  components[index + 1] == "Codex",
                  isISODateFolderName(components[dateIndex]),
                  !components[slugIndex].isEmpty else {
                continue
            }
            return true
        }

        return false
    }

    private static func isCodexHomeThreadsPath(_ components: [String]) -> Bool {
        for index in components.indices {
            let childIndex = index + 2
            guard components[index] == ".codex",
                  components.indices.contains(childIndex),
                  components[index + 1] == "threads",
                  !components[childIndex].isEmpty else {
                continue
            }
            return true
        }

        return false
    }

    private static func projectPathComponents(_ path: String) -> [String] {
        path
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
    }

    private static func isISODateFolderName(_ value: String) -> Bool {
        let scalars = Array(value.unicodeScalars)
        guard scalars.count == 10,
              scalars[4].value == 45,
              scalars[7].value == 45 else {
            return false
        }

        return scalars.enumerated().allSatisfy { index, scalar in
            if index == 4 || index == 7 {
                return true
            }
            return CharacterSet.decimalDigits.contains(scalar)
        }
    }

    // Keeps project-derived UI consistent by centralizing the live-thread → project bucket mapping.
    private static func makeProjectGroups(
        from threads: [CodexThread],
        projects: [CodexProject] = [],
        excludingPinnedThreadIDs pinnedThreadIDs: Set<String> = [],
        runBadgeStateByThreadID: [String: CodexThreadRunBadgeState] = [:]
    ) -> [SidebarThreadGroup] {
        var liveThreadsByProject: [String: [CodexThread]] = [:]
        var projectPathByGroupKey: [String: String] = [:]

        // Older desktop threads have only cwd. An explicit assignment wins over folder matching.
        var byPath: [String: CodexProject] = [:]
        var byID: [String: CodexProject] = [:]
        for project in projects {
            byID[project.id] = project
            for root in project.roots where byPath[root] == nil { byPath[root] = project }
        }
        var registered: [String: [CodexThread]] = [:]
        for thread in threads where thread.syncState != .archivedLocal {
            guard !pinnedThreadIDs.contains(thread.id) else {
                continue
            }
            if thread.threadSection == nil,
               let project = thread.metadata?["codexProjectId"]?.stringValue.flatMap({ byID[$0] })
                    ?? thread.normalizedProjectPath.flatMap({ byPath[$0] })
                    ?? thread.projectGroupPath.flatMap({ byPath[$0] }) {
                registered[project.id, default: []].append(thread)
                continue
            }
            let key = projectGroupID(for: thread)
            liveThreadsByProject[key, default: []].append(thread)
            if thread.threadSection == nil, let projectGroupPath = thread.projectGroupPath {
                projectPathByGroupKey[key] = projectGroupPath
            }
        }

        let catalog = projects.map { project in
            var group = makeProjectGroup(
                groupID: "registry:" + project.id,
                sectionName: project.name,
                projectPath: project.roots.first,
                threads: registered[project.id] ?? [],
                runBadgeStateByThreadID: runBadgeStateByThreadID
            )
            group.project = project
            group.legacyPaths = project.roots.filter { byPath[$0]?.id == project.id }
            return group
        }
        return catalog + liveThreadsByProject.map { projectKey, projectThreads in
            makeProjectGroup(
                groupID: projectKey,
                sectionName: projectThreads.first?.threadSection?.name,
                projectPath: projectPathByGroupKey[projectKey],
                threads: projectThreads,
                runBadgeStateByThreadID: runBadgeStateByThreadID
            )
        }
        .sorted { lhs, rhs in
            // Keep projects stationary when a thread starts, finishes or receives a message.
            let order = lhs.label.localizedStandardCompare(rhs.label)
            if order != .orderedSame {
                return order == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    // Keeps pinned roots and their descendants together so sidebar trees do not split across sections.
    private static func collectPinnedThreads(
        from threads: [CodexThread],
        pinnedRootThreadIDs: [String]
    ) -> [CodexThread] {
        let liveThreads = threads.filter { $0.syncState != .archivedLocal }
        let threadsByID = Dictionary(uniqueKeysWithValues: liveThreads.map { ($0.id, $0) })
        let childrenByParentID = liveThreads.reduce(into: [String: [CodexThread]]()) { partialResult, thread in
            guard let parentThreadID = thread.parentThreadId else {
                return
            }
            partialResult[parentThreadID, default: []].append(thread)
        }
        var pinnedThreads: [CodexThread] = []
        var visitedThreadIDs: Set<String> = []

        for rootThreadID in pinnedRootThreadIDs {
            guard let rootThread = threadsByID[rootThreadID] else {
                continue
            }

            appendPinnedSubtree(
                rootThread,
                childrenByParentID: childrenByParentID,
                into: &pinnedThreads,
                visitedThreadIDs: &visitedThreadIDs
            )
        }

        return pinnedThreads
    }

    private static func appendPinnedSubtree(
        _ thread: CodexThread,
        childrenByParentID: [String: [CodexThread]],
        into pinnedThreads: inout [CodexThread],
        visitedThreadIDs: inout Set<String>
    ) {
        guard visitedThreadIDs.insert(thread.id).inserted else {
            return
        }

        pinnedThreads.append(thread)

        for childThread in childrenByParentID[thread.id] ?? [] {
            appendPinnedSubtree(
                childThread,
                childrenByParentID: childrenByParentID,
                into: &pinnedThreads,
                visitedThreadIDs: &visitedThreadIDs
            )
        }
    }

    private static func sortThreadsByRecentActivity(
        _ threads: [CodexThread],
        runBadgeStateByThreadID: [String: CodexThreadRunBadgeState] = [:],
        viewMode: SidebarTaskViewMode = .projects
    ) -> [CodexThread] {
        threads.sorted { lhs, rhs in
            // Recency alone buries the chats the user cares about most: an orchestrating
            // run can sit idle for an hour while the worktree runs it spawned keep
            // writing, so the still-running chat would sink below its own children.
            let lhsTier = sidebarActivityTier(of: lhs, in: runBadgeStateByThreadID, viewMode: viewMode)
            let rhsTier = sidebarActivityTier(of: rhs, in: runBadgeStateByThreadID, viewMode: viewMode)
            if lhsTier != rhsTier {
                return lhsTier < rhsTier
            }
            let lhsDate = lhs.updatedAt ?? lhs.createdAt ?? .distantPast
            let rhsDate = rhs.updatedAt ?? rhs.createdAt ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.id < rhs.id
        }
    }

    // Activity puts waiting and unread work first; Projects keeps its existing
    // active-first ordering. Recency breaks ties within each tier.
    private static func sidebarActivityTier(
        of thread: CodexThread?,
        in runBadgeStateByThreadID: [String: CodexThreadRunBadgeState],
        viewMode: SidebarTaskViewMode = .projects
    ) -> Int {
        if viewMode == .activity {
            switch thread.flatMap({ runBadgeStateByThreadID[$0.id] }) {
            case .waitingOnUser: return 0
            case .ready, .failed: return 1
            case .running: return 2
            default: return 3
            }
        }
        guard let thread, let badgeState = runBadgeStateByThreadID[thread.id] else {
            return 2
        }

        switch badgeState {
        case .running, .waitingOnUser:
            return 0
        case .ready, .failed:
            return 1
        case .goalActive, .goalAttention:
            return 2
        }
    }

    private static func projectGroupID(for thread: CodexThread) -> String {
        if let section = thread.threadSection { return "section:\(section.id)" }
        return "project:\(thread.projectGroupKey)"
    }
}
