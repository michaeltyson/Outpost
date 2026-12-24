// Modified by Michael Tyson for Outpost.
// FILE: SidebarThreadGroupingTests.swift
// Purpose: Guards sidebar grouping so chats stay partitioned by project path instead of time buckets.
// Layer: Unit Test
// Exports: SidebarThreadGroupingTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

final class SidebarThreadGroupingTests: XCTestCase {
    func testEphemeralThreadsStayHiddenAfterCacheRoundTrip() throws {
        let data = Data(#"[{"id":"probe","ephemeral":true,"cwd":"/shared"},{"id":"saved","ephemeral":false,"cwd":"/tmp/outpost-voice-abc123"}]"#.utf8)
        let decoded = try JSONDecoder().decode([CodexThread].self, from: data)
        let cached = try JSONDecoder().decode([CodexThread].self, from: JSONEncoder().encode(decoded))
        let threads = cached + [
            makeThread(id: "legacy", updatedAt: Date(), cwd: "/private/tmp/outpost-voice-AbC123"),
            makeThread(id: "real", updatedAt: Date(), cwd: "/work/outpost-voice-AbC123"),
            makeThread(id: "other", updatedAt: Date(), cwd: "/tmp/outpost-voice-project")
        ]
        let visible: Set<String> = ["saved", "real", "other"]
        let groups = SidebarThreadGrouping.makeGroups(from: threads, pinnedThreadIDs: ["probe", "legacy"])
        XCTAssertEqual(Set(groups.flatMap(\.threads).map(\.id)), visible)
        XCTAssertEqual(SidebarThreadGrouping.makeProjectChoices(from: threads).count, visible.count)
        let activity = SidebarThreadGrouping.activityThreads(from: threads, runBadgeStateByThreadID: [:])
        XCTAssertEqual(Set(activity.map(\.id)), visible)
    }

    func testOnlyRedundantEmptyProjectsAreHidden() throws {
        func project(_ id: String, name: String = "Shared", recency: JSONValue = .null) throws -> CodexProject {
            try CodexProject(.object([
                "id": .string(id), "name": .string(name), "recencyAt": recency,
                "roots": .array([.object(["path": .string("/shared")])])
            ]))
        }
        let empty = try [project("a"), project("b"), project("c", name: "Other")]
        XCTAssertEqual(CodexProject.visibleProjects(empty).map(\.id), ["a", "c"])
        let active = try [project("d", recency: .integer(1)), project("e", recency: .integer(2))]
        XCTAssertEqual(CodexProject.visibleProjects(empty + active).map(\.id), ["c", "d", "e"])
    }

    func testRegistryPreservesEmptyProjectsAndSeparatesAssignmentsFromLegacyFolders() throws {
        let projects = try ["Zulu", "Alpha", "Empty"].map { name in
            try CodexProject(.object([
                "id": .string(name), "name": .string(name),
                "roots": .array([.object(["path": .string(name == "Empty" ? "/other" : "/shared")])])
            ]))
        }
        let legacy = makeThread(id: "old", updatedAt: Date(), cwd: "/shared")
        var assigned = makeThread(id: "new", updatedAt: Date(), cwd: "/shared")
        assigned.metadata = ["codexProjectId": .string("Alpha")]
        let groups = SidebarThreadGrouping.makeGroups(from: [legacy, assigned], projects: projects)
        XCTAssertEqual(groups.map(\.label), ["Zulu", "Alpha", "Empty"])
        XCTAssertEqual(groups.map { $0.threads.map(\.id) }, [["old"], ["new"], []])
        XCTAssertEqual(groups.first?.historyQuery, .project("Zulu", legacyPaths: ["/shared"]))
        XCTAssertEqual(groups.last?.historyQuery, .project("Empty", legacyPaths: ["/other"]))
        XCTAssertEqual(SidebarThreadGrouping.makeProjectChoices(from: [], projects: projects).count, 3)
    }

    func testRemovedFolderKeepsChatsWithoutRecreatingProject() {
        let old = makeThread(id: "old", updatedAt: Date(), cwd: "/removed")
        var assigned = makeThread(id: "assigned", updatedAt: Date(), cwd: "/removed")
        assigned.metadata = ["codexProjectId": .string("deleted")]
        let other = makeThread(id: "other", updatedAt: Date(), cwd: "/other")
        let threads = [old, assigned, other]
        let groups = SidebarThreadGrouping.makeGroups(from: threads, removedProjectRoots: ["/removed"])
        XCTAssertEqual(groups.map(\.label), ["other", "Chats"])
        XCTAssertEqual(Set(groups.last?.threads.map(\.id) ?? []), ["old", "assigned"])
        let choices = SidebarThreadGrouping.makeProjectChoices(from: threads, removedProjectRoots: ["/removed"])
        XCTAssertEqual(choices.map(\.projectPath), ["/other"])
    }

    func testMakeGroupsPartitionsLiveThreadsByProjectPath() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "thread-a", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(id: "thread-b", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/app///"),
            makeThread(id: "thread-c", updatedAt: now.addingTimeInterval(-120), cwd: "/Users/me/work/site"),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)

        XCTAssertEqual(groups.map(\.id), ["project:/Users/me/work/app", "project:/Users/me/work/site"])
        XCTAssertEqual(groups.first?.label, "app")
        XCTAssertEqual(groups.first?.projectPath, "/Users/me/work/app")
        XCTAssertEqual(groups.first?.threads.map(\.id), ["thread-a", "thread-b"])
        XCTAssertEqual(groups.last?.threads.map(\.id), ["thread-c"])
    }

    func testMakeGroupsCreatesChatBucketForThreadsWithoutCwd() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "thread-a", updatedAt: now, cwd: nil),
            makeThread(id: "thread-b", updatedAt: now.addingTimeInterval(-30), cwd: "   "),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].id, "chats:rootless")
        XCTAssertEqual(groups[0].kind, .chat)
        XCTAssertEqual(groups[0].label, "Chats")
        XCTAssertNil(groups[0].projectPath)
        XCTAssertEqual(groups[0].threads.map(\.id), ["thread-a", "thread-b"])
    }

    func testMakeGroupsTreatsPseudoProjectBucketsAsChats() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "thread-a", updatedAt: now, cwd: "server"),
            makeThread(id: "thread-b", updatedAt: now.addingTimeInterval(-30), cwd: "_default"),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].id, "chats:rootless")
        XCTAssertEqual(groups[0].kind, .chat)
        XCTAssertEqual(groups[0].label, "Chats")
        XCTAssertNil(groups[0].projectPath)
        XCTAssertEqual(groups[0].threads.map(\.id), ["thread-a", "thread-b"])
    }

    func testMakeGroupsWithProjectScopeSkipsRootlessChats() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "project-thread", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(id: "rootless-thread", updatedAt: now.addingTimeInterval(60), cwd: nil),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, scope: .projects, now: now)

        XCTAssertEqual(groups.map(\.id), ["project:/Users/me/work/app"])
        XCTAssertEqual(groups.first?.threads.map(\.id), ["project-thread"])
    }

    func testMakeGroupsWithChatScopeCreatesRootlessChatSection() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "project-thread", updatedAt: now.addingTimeInterval(60), cwd: "/Users/me/work/app"),
            makeThread(id: "rootless-new", updatedAt: now, cwd: nil),
            makeThread(id: "rootless-old", updatedAt: now.addingTimeInterval(-60), cwd: " "),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, scope: .chats, now: now)

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups[0].id, "chats:rootless")
        XCTAssertEqual(groups[0].kind, .chat)
        XCTAssertEqual(groups[0].label, "Chats")
        XCTAssertNil(groups[0].projectPath)
        XCTAssertEqual(groups[0].historyQuery, .chats)
        XCTAssertEqual(groups[0].threads.map(\.id), ["rootless-new", "rootless-old"])
    }

    func testMakeGroupsWithChatScopeIncludesGeneratedCodexProjectlessWorkspaces() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let generatedRootlessPath = macGeneratedCodexProjectlessPath(slug: "allora-nella-schermata")
        let threads = [
            makeThread(id: "project-thread", updatedAt: now.addingTimeInterval(60), cwd: "/Users/me/work/app"),
            makeThread(id: "generated-rootless", updatedAt: now, cwd: generatedRootlessPath),
        ]

        let chatGroups = SidebarThreadGrouping.makeGroups(from: threads, scope: .chats, now: now)
        let projectGroups = SidebarThreadGrouping.makeGroups(from: threads, scope: .projects, now: now)

        XCTAssertEqual(chatGroups.map(\.id), ["chats:rootless"])
        XCTAssertEqual(chatGroups[0].threads.map(\.id), ["generated-rootless"])
        XCTAssertEqual(projectGroups.map(\.id), ["project:/Users/me/work/app"])
    }

    func testMakeGroupsWithChatScopeIncludesWindowsGeneratedCodexProjectlessWorkspaces() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "project-thread", updatedAt: now.addingTimeInterval(60), cwd: "C:\\Users\\me\\work\\app"),
            makeThread(
                id: "generated-rootless",
                updatedAt: now,
                cwd: "C:\\Users\\me\\Documents\\Codex\\2026-05-17\\rootless-chat"
            ),
        ]

        let chatGroups = SidebarThreadGrouping.makeGroups(from: threads, scope: .chats, now: now)
        let projectGroups = SidebarThreadGrouping.makeGroups(from: threads, scope: .projects, now: now)

        XCTAssertEqual(chatGroups.map(\.id), ["chats:rootless"])
        XCTAssertEqual(chatGroups[0].threads.map(\.id), ["generated-rootless"])
        XCTAssertEqual(projectGroups.map(\.id), ["project:C:\\Users\\me\\work\\app"])
    }

    func testMakeGroupsWithChatScopeIncludesDocumentedCodexHomeThreadsWorkspaces() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "project-thread", updatedAt: now.addingTimeInterval(60), cwd: "/Users/me/work/app"),
            makeThread(id: "codex-home-thread", updatedAt: now, cwd: "/Users/me/.codex/threads/rootless-chat"),
        ]

        let chatGroups = SidebarThreadGrouping.makeGroups(from: threads, scope: .chats, now: now)
        let projectGroups = SidebarThreadGrouping.makeGroups(from: threads, scope: .projects, now: now)

        XCTAssertEqual(chatGroups.map(\.id), ["chats:rootless"])
        XCTAssertEqual(chatGroups[0].threads.map(\.id), ["codex-home-thread"])
        XCTAssertEqual(projectGroups.map(\.id), ["project:/Users/me/work/app"])
    }

    func testMakeGroupsWithChatScopeUsesDynamicProjectlessRoots() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let customRoot = "/Volumes/Fast/CodexChats"
        let threads = [
            makeThread(id: "project-thread", updatedAt: now.addingTimeInterval(60), cwd: "/Users/me/work/app"),
            makeThread(id: "custom-rootless", updatedAt: now, cwd: "\(customRoot)/2026-05-17/rootless-chat"),
        ]

        let chatGroups = SidebarThreadGrouping.makeGroups(
            from: threads,
            scope: .chats,
            projectlessRootPaths: [customRoot],
            now: now
        )
        let projectGroups = SidebarThreadGrouping.makeGroups(
            from: threads,
            scope: .projects,
            projectlessRootPaths: [customRoot],
            now: now
        )

        XCTAssertEqual(chatGroups.map(\.id), ["chats:rootless"])
        XCTAssertEqual(chatGroups[0].threads.map(\.id), ["custom-rootless"])
        XCTAssertEqual(projectGroups.map(\.id), ["project:/Users/me/work/app"])
    }

    func testMakeGroupsWithChatScopeKeepsPinnedRootlessThreadsLeading() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "pinned-rootless", updatedAt: now, cwd: nil),
            makeThread(id: "regular-rootless", updatedAt: now.addingTimeInterval(-60), cwd: nil),
            makeThread(id: "pinned-project", updatedAt: now.addingTimeInterval(60), cwd: "/Users/me/work/app"),
        ]

        let groups = SidebarThreadGrouping.makeGroups(
            from: threads,
            pinnedThreadIDs: ["pinned-project", "pinned-rootless"],
            scope: .chats,
            now: now
        )

        XCTAssertEqual(groups.map(\.id), ["pinned", "chats:rootless"])
        XCTAssertEqual(groups[0].threads.map(\.id), ["pinned-rootless"])
        XCTAssertEqual(groups[1].threads.map(\.id), ["regular-rootless"])
    }

    func testMakeGroupsExcludesArchivedThreadsFromSidebarSections() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "live-thread", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(
                id: "archived-thread",
                updatedAt: now.addingTimeInterval(600),
                cwd: "/Users/me/work/archived",
                syncState: .archivedLocal
            ),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)

        XCTAssertEqual(groups.map(\.id), ["project:/Users/me/work/app"])
        XCTAssertEqual(groups.first?.threads.map(\.id), ["live-thread"])
    }

    func testMakeGroupsLiftsPinnedThreadsIntoDedicatedLeadingSection() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "thread-a", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(id: "thread-b", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/site"),
            makeThread(id: "thread-c", updatedAt: now.addingTimeInterval(-120), cwd: "/Users/me/work/app"),
        ]

        let groups = SidebarThreadGrouping.makeGroups(
            from: threads,
            pinnedThreadIDs: ["thread-b", "thread-a"]
        )

        XCTAssertEqual(groups.map(\.id), ["pinned", "project:/Users/me/work/app"])
        XCTAssertEqual(groups.first?.kind, .pinned)
        XCTAssertEqual(groups.first?.threads.map(\.id), ["thread-b", "thread-a"])
        XCTAssertEqual(groups.last?.threads.map(\.id), ["thread-c"])
    }

    func testMakeGroupsIgnoresArchivedPinnedThreads() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "live-thread", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(
                id: "archived-thread",
                updatedAt: now.addingTimeInterval(-60),
                cwd: "/Users/me/work/site",
                syncState: .archivedLocal
            ),
        ]

        let groups = SidebarThreadGrouping.makeGroups(
            from: threads,
            pinnedThreadIDs: ["archived-thread", "live-thread"]
        )

        XCTAssertEqual(groups.map(\.id), ["pinned", "project:/Users/me/work/app"])
        XCTAssertEqual(groups.first?.threads.map(\.id), ["live-thread"])
    }

    func testMakeGroupsKeepsPinnedRootSubtreeTogetherAndOutOfProjectSection() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let rootThread = makeThread(id: "root-thread", updatedAt: now, cwd: "/Users/me/work/app")
        let childThread = makeThread(
            id: "child-thread",
            updatedAt: now.addingTimeInterval(-30),
            cwd: "/Users/me/work/app",
            parentThreadId: "root-thread"
        )
        let siblingThread = makeThread(
            id: "sibling-thread",
            updatedAt: now.addingTimeInterval(-60),
            cwd: "/Users/me/work/app"
        )

        let groups = SidebarThreadGrouping.makeGroups(
            from: [rootThread, childThread, siblingThread],
            pinnedThreadIDs: ["root-thread"]
        )

        XCTAssertEqual(groups.map(\.id), ["pinned", "project:/Users/me/work/app"])
        XCTAssertEqual(groups.first?.threads.map(\.id), ["root-thread", "child-thread"])
        XCTAssertEqual(groups.last?.threads.map(\.id), ["sibling-thread"])
    }

    // Without a resolved origin (older bridge, or a worktree gone from disk) the chat still needs a
    // home, so it keeps a standalone group that names the worktree instead of hiding under the repo.
    func testMakeGroupsMarksCodexManagedWorktreesInLabelAndIconWhenOriginIsUnknown() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "main-thread", updatedAt: now, cwd: "/Users/me/work/Outpost"),
            makeThread(
                id: "worktree-thread",
                updatedAt: now.addingTimeInterval(-60),
                cwd: "/Users/me/.codex/worktrees/ce15/Outpost"
            ),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)
        let mainGroup = try XCTUnwrap(groups.first(where: { $0.projectPath == "/Users/me/work/Outpost" }))
        let worktreeGroup = try XCTUnwrap(
            groups.first(where: { $0.projectPath == "/Users/me/.codex/worktrees/ce15/Outpost" })
        )

        XCTAssertEqual(mainGroup.label, "Outpost")
        XCTAssertEqual(mainGroup.iconSystemName, "folder")
        XCTAssertEqual(worktreeGroup.label, "Outpost 15")
        XCTAssertEqual(worktreeGroup.iconSystemName, "outpost.worktree")
    }

    func testMakeGroupsKeepsWorktreeChatsInsideTheProjectTheyWereCutFrom() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "main-thread", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/Outpost"),
            makeThread(
                id: "worktree-thread",
                updatedAt: now,
                cwd: "/Users/me/.codex/worktrees/ce15/Outpost",
                worktreeOriginPath: "/Users/me/work/Outpost"
            ),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)
        let projectGroup = try XCTUnwrap(groups.first(where: { $0.kind == .project }))

        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(projectGroup.id, "project:/Users/me/work/Outpost")
        // The worktree chat sorts first, but the group still speaks for the source project.
        XCTAssertEqual(projectGroup.threads.map(\.id), ["worktree-thread", "main-thread"])
        XCTAssertEqual(projectGroup.label, "Outpost")
        XCTAssertEqual(projectGroup.iconSystemName, "folder")
        XCTAssertEqual(projectGroup.projectPath, "/Users/me/work/Outpost")
        XCTAssertEqual(
            SidebarThreadGrouping.liveThreadIDsForProjectGroup(projectGroup, in: threads),
            ["worktree-thread", "main-thread"]
        )
    }

    func testMakeGroupsKeepsPackageScopedWorktreeChatsWithTheirPackageGroup() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "package-thread", updatedAt: now, cwd: "/Users/me/work/Outpost/packages/app"),
            makeThread(
                id: "package-worktree-thread",
                updatedAt: now.addingTimeInterval(-60),
                cwd: "/Users/me/.codex/worktrees/ce15/Outpost/packages/app",
                worktreeOriginPath: "/Users/me/work/Outpost/packages/app"
            ),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, now: now)

        XCTAssertEqual(groups.map(\.id), ["project:/Users/me/work/Outpost/packages/app"])
        XCTAssertEqual(groups[0].threads.map(\.id), ["package-thread", "package-worktree-thread"])
    }

    func testMakeProjectChoicesReusesLiveProjectBucketsAndSkipsNoProject() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "app-thread", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(id: "site-thread", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/site"),
            makeThread(id: "no-project-thread", updatedAt: now.addingTimeInterval(-120), cwd: nil),
            makeThread(
                id: "archived-thread",
                updatedAt: now.addingTimeInterval(60),
                cwd: "/Users/me/work/archived",
                syncState: .archivedLocal
            ),
        ]

        let choices = SidebarThreadGrouping.makeProjectChoices(from: threads)

        XCTAssertEqual(choices.map(\.label), ["app", "site"])
        XCTAssertEqual(choices.map(\.iconSystemName), ["folder", "folder"])
        XCTAssertEqual(choices.map(\.projectPath), ["/Users/me/work/app", "/Users/me/work/site"])
    }

    func testMakeProjectChoicesSkipsGeneratedCodexProjectlessWorkspaces() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "app-thread", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(
                id: "generated-rootless-thread",
                updatedAt: now.addingTimeInterval(60),
                cwd: macGeneratedCodexProjectlessPath(slug: "rootless-chat")
            ),
        ]

        let choices = SidebarThreadGrouping.makeProjectChoices(from: threads)

        XCTAssertEqual(choices.map(\.projectPath), ["/Users/me/work/app"])
    }

    func testMakeProjectChoicesKeepUnresolvedWorktreeSelectionCompactWithoutShowingPathInLabel() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "main-thread", updatedAt: now, cwd: "/Users/me/work/Outpost"),
            makeThread(
                id: "worktree-thread",
                updatedAt: now.addingTimeInterval(-60),
                cwd: "/Users/me/.codex/worktrees/ce15/Outpost"
            ),
        ]

        let choices = SidebarThreadGrouping.makeProjectChoices(from: threads)
        let labelsByPath = Dictionary(uniqueKeysWithValues: choices.map { ($0.projectPath, $0) })

        XCTAssertEqual(labelsByPath["/Users/me/work/Outpost"]?.label, "Outpost")
        XCTAssertEqual(labelsByPath["/Users/me/work/Outpost"]?.iconSystemName, "folder")
        XCTAssertEqual(labelsByPath["/Users/me/.codex/worktrees/ce15/Outpost"]?.label, "Outpost 15")
        XCTAssertEqual(labelsByPath["/Users/me/.codex/worktrees/ce15/Outpost"]?.iconSystemName, "outpost.worktree")
    }

    func testLiveThreadIDsForProjectGroupUsesAllThreadsNotJustFilteredMatches() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let allThreads = [
            makeThread(id: "app-thread-1", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(id: "app-thread-2", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/app"),
            makeThread(id: "site-thread", updatedAt: now.addingTimeInterval(-120), cwd: "/Users/me/work/site"),
        ]
        let filteredGroup = SidebarThreadGroup(
            id: "project:/Users/me/work/app",
            label: "app",
            kind: .project,
            sortDate: now,
            projectPath: "/Users/me/work/app",
            threads: [allThreads[0]]
        )

        let threadIDs = SidebarThreadGrouping.liveThreadIDsForProjectGroup(filteredGroup, in: allThreads)

        XCTAssertEqual(threadIDs, ["app-thread-1", "app-thread-2"])
    }

    func testMakeGroupsWithAllScopeKeepsRootlessThreadsInChats() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "project-thread", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/app"),
            makeThread(id: "rootless-1", updatedAt: now, cwd: nil),
            makeThread(id: "rootless-2", updatedAt: now.addingTimeInterval(-30), cwd: " "),
        ]

        let groups = SidebarThreadGrouping.makeGroups(from: threads, scope: .all, now: now)

        XCTAssertEqual(groups.map(\.id), ["project:/Users/me/work/app", "chats:rootless"])
        XCTAssertEqual(groups[0].threads.map(\.id), ["project-thread"])
        XCTAssertEqual(groups[1].kind, .chat)
        XCTAssertEqual(groups[1].threads.map(\.id), ["rootless-1", "rootless-2"])
    }

    func testProjectExpansionStateInitiallyExpandsAllVisibleGroups() {
        let groups = [
            makeProjectGroup(id: "project:/Users/me/work/app"),
            makeProjectGroup(id: "project:/Users/me/work/site"),
        ]

        let snapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: [],
            knownGroupIDs: [],
            visibleGroups: groups,
            hasInitialized: false
        )

        XCTAssertEqual(snapshot.expandedGroupIDs, Set(groups.map(\.id)))
        XCTAssertEqual(snapshot.knownGroupIDs, Set(groups.map(\.id)))
    }

    func testProjectExpansionStateInitiallyKeepsPersistedCollapsedGroupsClosed() {
        let groups = [
            makeProjectGroup(id: "project:/Users/me/work/app"),
            makeProjectGroup(id: "project:/Users/me/work/site"),
        ]

        let snapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: [],
            knownGroupIDs: [],
            visibleGroups: groups,
            hasInitialized: false,
            persistedCollapsedGroupIDs: Set(["project:/Users/me/work/site"])
        )

        XCTAssertEqual(snapshot.expandedGroupIDs, Set(["project:/Users/me/work/app"]))
        XCTAssertEqual(snapshot.knownGroupIDs, Set(groups.map(\.id)))
    }

    func testProjectExpansionStatePreservesCollapsedGroupsAcrossRefreshes() {
        let groups = [
            makeProjectGroup(id: "project:/Users/me/work/app"),
            makeProjectGroup(id: "project:/Users/me/work/site"),
        ]

        let snapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: ["project:/Users/me/work/app"],
            knownGroupIDs: Set(groups.map(\.id)),
            visibleGroups: groups,
            hasInitialized: true
        )

        XCTAssertEqual(snapshot.expandedGroupIDs, ["project:/Users/me/work/app"])
    }

    func testProjectExpansionStateAutoExpandsNewProjectGroupsOnly() {
        let existingGroups = [
            makeProjectGroup(id: "project:/Users/me/work/app"),
            makeProjectGroup(id: "project:/Users/me/work/site"),
        ]
        let updatedGroups = existingGroups + [makeProjectGroup(id: "project:/Users/me/work/docs")]

        let snapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: ["project:/Users/me/work/app"],
            knownGroupIDs: Set(existingGroups.map(\.id)),
            visibleGroups: updatedGroups,
            hasInitialized: true
        )

        XCTAssertEqual(
            snapshot.expandedGroupIDs,
            ["project:/Users/me/work/app", "project:/Users/me/work/docs"]
        )
    }

    func testProjectExpansionStateKeepsPersistedCollapsedGroupsClosedWhenThreadsLoadLater() {
        let groups = [
            makeProjectGroup(id: "project:/Users/me/work/app"),
            makeProjectGroup(id: "project:/Users/me/work/site"),
        ]

        let initialSnapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: [],
            knownGroupIDs: [],
            visibleGroups: [],
            hasInitialized: false,
            persistedCollapsedGroupIDs: Set(["project:/Users/me/work/site"])
        )
        let loadedSnapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: initialSnapshot.expandedGroupIDs,
            knownGroupIDs: initialSnapshot.knownGroupIDs,
            visibleGroups: groups,
            hasInitialized: true,
            persistedCollapsedGroupIDs: Set(["project:/Users/me/work/site"])
        )

        XCTAssertEqual(loadedSnapshot.expandedGroupIDs, Set(["project:/Users/me/work/app"]))
    }

    func testProjectExpansionStateKeepsPersistedCollapsedGroupsClosedWhenTheyReappear() {
        let appGroup = makeProjectGroup(id: "project:/Users/me/work/app")
        let siteGroup = makeProjectGroup(id: "project:/Users/me/work/site")

        let hiddenSnapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: ["project:/Users/me/work/app"],
            knownGroupIDs: Set([appGroup.id, siteGroup.id]),
            visibleGroups: [appGroup],
            hasInitialized: true,
            persistedCollapsedGroupIDs: Set([siteGroup.id])
        )
        let restoredSnapshot = SidebarProjectExpansionState.synchronizedState(
            currentExpandedGroupIDs: hiddenSnapshot.expandedGroupIDs,
            knownGroupIDs: hiddenSnapshot.knownGroupIDs,
            visibleGroups: [appGroup, siteGroup],
            hasInitialized: true,
            persistedCollapsedGroupIDs: Set([siteGroup.id])
        )

        XCTAssertEqual(restoredSnapshot.expandedGroupIDs, Set([appGroup.id]))
    }

    func testGroupIDContainingSelectedThreadReturnsOwningProjectGroup() {
        let selectedThread = makeThread(
            id: "thread-a",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            cwd: "/Users/me/work/app"
        )
        let groups = [
            SidebarThreadGroup(
                id: "project:/Users/me/work/app",
                label: "app",
                kind: .project,
                sortDate: selectedThread.updatedAt ?? .distantPast,
                projectPath: "/Users/me/work/app",
                threads: [selectedThread]
            ),
            makeProjectGroup(id: "project:/Users/me/work/site"),
        ]

        let groupID = SidebarProjectExpansionState.groupIDContainingSelectedThread(selectedThread, in: groups)

        XCTAssertEqual(groupID, "project:/Users/me/work/app")
    }

    func testPersistedGroupIDsRoundTrip() {
        let encoded = SidebarProjectExpansionState.encodePersistedGroupIDs([
            "project:/Users/me/work/site",
            "project:/Users/me/work/app",
        ])

        let decoded = SidebarProjectExpansionState.decodePersistedGroupIDs(encoded)

        XCTAssertEqual(decoded, Set([
            "project:/Users/me/work/app",
            "project:/Users/me/work/site",
        ]))
    }

    func testShouldAutoRevealSelectedGroupSkipsPersistedCollapsedGroup() {
        let shouldReveal = SidebarProjectExpansionState.shouldAutoRevealSelectedGroup(
            "project:/Users/me/work/app",
            persistedCollapsedGroupIDs: Set(["project:/Users/me/work/app"])
        )

        XCTAssertFalse(shouldReveal)
    }

    func testProjectThreadPreviewStateShowsOnlyLatestSixRootThreadsByDefault() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = (0..<12).map { index in
            makeThread(
                id: "thread-\(index)",
                updatedAt: now.addingTimeInterval(TimeInterval(index * -60)),
                cwd: "/Users/me/work/app"
            )
        }
        let group = SidebarThreadGrouping.makeGroups(from: threads).first { $0.id == "project:/Users/me/work/app" }
        let projectGroup = try XCTUnwrap(group)

        let visibleRootThreads = SidebarProjectThreadPreviewState.visibleRootThreads(
            for: projectGroup,
            selectedThread: nil,
            isFiltering: false,
            manuallyExpandedGroupIDs: []
        )

        XCTAssertEqual(visibleRootThreads.count, 6)
        XCTAssertEqual(visibleRootThreads.map(\.id), (0..<6).map { "thread-\($0)" })
        XCTAssertTrue(
            SidebarProjectThreadPreviewState.shouldShowMoreButton(
                for: projectGroup,
                selectedThread: nil,
                isFiltering: false,
                manuallyExpandedGroupIDs: []
            )
        )
    }

    func testProjectThreadPreviewStateAutoRevealsSelectedOlderRootThread() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = (0..<12).map { index in
            makeThread(
                id: "thread-\(index)",
                updatedAt: now.addingTimeInterval(TimeInterval(index * -60)),
                cwd: "/Users/me/work/app"
            )
        }
        let group = try XCTUnwrap(
            SidebarThreadGrouping.makeGroups(from: threads).first { $0.id == "project:/Users/me/work/app" }
        )

        let visibleRootThreads = SidebarProjectThreadPreviewState.visibleRootThreads(
            for: group,
            selectedThread: threads[11],
            isFiltering: false,
            manuallyExpandedGroupIDs: []
        )

        XCTAssertEqual(visibleRootThreads.map(\.id), threads.map(\.id))
        XCTAssertFalse(
            SidebarProjectThreadPreviewState.shouldShowMoreButton(
                for: group,
                selectedThread: threads[11],
                isFiltering: false,
                manuallyExpandedGroupIDs: []
            )
        )
    }

    func testProjectThreadPreviewStateAutoRevealsSelectedSubagentWhenParentFallsPastCutoff() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var threads = (0..<11).map { index in
            makeThread(
                id: "thread-\(index)",
                updatedAt: now.addingTimeInterval(TimeInterval(index * -60)),
                cwd: "/Users/me/work/app"
            )
        }
        let selectedSubagent = makeThread(
            id: "thread-10-subagent",
            updatedAt: now.addingTimeInterval(-30),
            cwd: "/Users/me/work/app",
            parentThreadId: "thread-10"
        )
        threads.append(selectedSubagent)
        let group = try XCTUnwrap(
            SidebarThreadGrouping.makeGroups(from: threads).first { $0.id == "project:/Users/me/work/app" }
        )

        let visibleRootThreads = SidebarProjectThreadPreviewState.visibleRootThreads(
            for: group,
            selectedThread: selectedSubagent,
            isFiltering: false,
            manuallyExpandedGroupIDs: []
        )

        XCTAssertEqual(visibleRootThreads.map(\.id), (0..<11).map { "thread-\($0)" })
        XCTAssertFalse(
            SidebarProjectThreadPreviewState.shouldShowMoreButton(
                for: group,
                selectedThread: selectedSubagent,
                isFiltering: false,
                manuallyExpandedGroupIDs: []
            )
        )
    }

    func testRunningThreadOutranksNewerIdleThreadsWithinItsGroup() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            // The orchestrating chat: oldest activity in its group, but still running.
            makeThread(id: "thread-running", updatedAt: now.addingTimeInterval(-3_600), cwd: "/Users/me/work/app"),
            makeThread(id: "thread-worktree-a", updatedAt: now, cwd: "/Users/me/work/app"),
            makeThread(id: "thread-worktree-b", updatedAt: now.addingTimeInterval(-60), cwd: "/Users/me/work/app"),
            makeThread(id: "thread-done", updatedAt: now.addingTimeInterval(-1_800), cwd: "/Users/me/work/app"),
            // A different project with strictly newer activity than the running chat.
            makeThread(id: "thread-other", updatedAt: now.addingTimeInterval(-30), cwd: "/Users/me/work/site"),
        ]

        let groups = SidebarThreadGrouping.makeGroups(
            from: threads,
            runBadgeStateByThreadID: [
                "thread-running": .running,
                "thread-done": .ready,
            ],
            now: now
        )

        XCTAssertEqual(groups.map(\.id), ["project:/Users/me/work/app", "project:/Users/me/work/site"])
        XCTAssertEqual(
            groups.first?.threads.map(\.id),
            ["thread-running", "thread-done", "thread-worktree-a", "thread-worktree-b"]
        )
    }

    func testProjectOrderIgnoresRecencyAndRunStatus() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let threads = [
            makeThread(id: "thread-a", updatedAt: now.addingTimeInterval(-3_600), cwd: "/Users/me/work/app"),
            makeThread(id: "thread-b", updatedAt: now, cwd: "/Users/me/work/site"),
        ]

        let expected = ["project:/Users/me/work/app", "project:/Users/me/work/site"]
        XCTAssertEqual(SidebarThreadGrouping.makeGroups(from: threads, now: now).map(\.id), expected)

        let running = SidebarThreadGrouping.makeGroups(
            from: threads,
            runBadgeStateByThreadID: ["thread-b": .running],
            now: now
        )
        XCTAssertEqual(running.map(\.id), expected)
    }

    func testChatsRemainsAvailableWhenAllConversationsArePinned() {
        let threads = [makeThread(id: "pinned-chat", updatedAt: Date(), cwd: nil)]
        let groups = SidebarThreadGrouping.makeGroups(
            from: threads, pinnedThreadIDs: ["pinned-chat"], includeEmptyChats: true
        )
        XCTAssertEqual(groups.map(\.id), ["pinned", "chats:rootless"])
        XCTAssertEqual(groups.last?.threads.count, 0)
        XCTAssertEqual(SidebarProjectExpansionState.projectGroupIDs(in: groups), ["chats:rootless"])
        let chatsOnly = SidebarThreadGrouping.makeGroups(from: [], scope: .chats, includeEmptyChats: true)
        XCTAssertEqual(chatsOnly.map(\.id), ["chats:rootless"])
        XCTAssertTrue(SidebarThreadGrouping.makeGroups(from: [], includeEmptyChats: false).isEmpty)
    }

    func testChatsCanMoveFromAboveExistingOrderToBottom() throws {
        var order = SidebarProjectOrder()
        let chats = SidebarThreadGrouping.chatsID
        let defaults = [SidebarProjectOrder.recents, "app", chats]
        order.save(["app", SidebarProjectOrder.recents], for: "mac")
        XCTAssertEqual(order.orderedIDs(defaults, for: "mac"), [chats, "app", SidebarProjectOrder.recents])
        order.save(defaults, for: "mac")
        let restored = try JSONDecoder().decode(SidebarProjectOrder.self, from: JSONEncoder().encode(order))
        XCTAssertEqual(restored.orderedIDs(defaults, for: "mac"), defaults)
        XCTAssertEqual(restored.orderedIDs(defaults, for: "other").first, chats)
    }

    func testCustomProjectOrderPreservesHiddenSlotsAndScopesRecentsToMac() throws {
        var order = SidebarProjectOrder()
        let recents = SidebarProjectOrder.recents
        let defaults = [recents, "app", "site"]
        order.save(["site", recents, "app"], for: "mac")
        XCTAssertEqual(order.orderedIDs(defaults, for: "mac"), ["site", recents, "app"])

        order.save(["app", "site"], for: "mac")
        let data = try JSONEncoder().encode(order)
        let restored = try JSONDecoder().decode(SidebarProjectOrder.self, from: data)
        XCTAssertEqual(restored.orderedIDs(defaults + ["new"], for: "mac"), ["app", recents, "site", "new"])
        XCTAssertEqual(restored.orderedIDs(defaults, for: "other"), defaults)
    }

    private func makeThread(
        id: String,
        updatedAt: Date,
        cwd: String?,
        worktreeOriginPath: String? = nil,
        syncState: CodexThreadSyncState = .live,
        parentThreadId: String? = nil,
        forkedFromThreadId: String? = nil
    ) -> CodexThread {
        CodexThread(
            id: id,
            title: id,
            updatedAt: updatedAt,
            cwd: cwd,
            worktreeOriginPath: worktreeOriginPath,
            forkedFromThreadId: forkedFromThreadId,
            parentThreadId: parentThreadId,
            syncState: syncState
        )
    }

    private func makeProjectGroup(id: String) -> SidebarThreadGroup {
        SidebarThreadGroup(
            id: id,
            label: id,
            kind: .project,
            sortDate: .distantPast,
            projectPath: id.replacingOccurrences(of: "project:", with: ""),
            threads: []
        )
    }

    private func macGeneratedCodexProjectlessPath(slug: String) -> String {
        "/Users/me/Documents/Codex/2026-05-17/\(slug)"
    }
}
