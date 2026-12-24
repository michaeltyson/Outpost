// Modified by Michael Tyson for Outpost.
// FILE: CodexThreadProjectRoutingTests.swift
// Purpose: Verifies same-thread project rebind behavior for managed worktree handoff flows.
// Layer: Unit Test
// Exports: CodexThreadProjectRoutingTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

@MainActor
final class CodexThreadProjectRoutingTests: XCTestCase {
    private static var retainedServices: [CodexService] = []

    func testStartThreadIfReadyWaitsForRuntimeInitializationDuringReconnect() async throws {
        let service = makeService()
        service.isConnected = true
        service.isInitialized = false

        var didStartThread = false
        service.requestTransportOverride = { method, _ in
            XCTAssertEqual(method, "thread/start")
            XCTAssertTrue(service.isInitialized)
            didStartThread = true
            return RPCMessage(
                id: .string(UUID().uuidString),
                result: .object([
                    "thread": .object([
                        "id": .string("thread-new"),
                        "cwd": .string("/tmp/remodex-local"),
                    ]),
                ]),
                includeJSONRPC: false
            )
        }

        let readinessTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 50_000_000)
            service.isInitialized = true
        }
        defer { readinessTask.cancel() }

        let thread = try await service.startThreadIfReady(preferredProjectPath: "/tmp/remodex-local")

        XCTAssertTrue(didStartThread)
        XCTAssertEqual(thread.id, "thread-new")
        XCTAssertEqual(service.activeThreadId, "thread-new")
    }

    func testRootlessStartUsesDocumentsCodexPathWhenRuntimeReturnsHomeCwd() async throws {
        let service = makeService()
        service.isConnected = true
        service.isInitialized = true
        let rootlessPath = "/Users/me/Documents/Codex/2026-05-25/i-just-created-this"
        var requestedMethods: [String] = []

        service.requestTransportOverride = { method, params in
            requestedMethods.append(method)
            switch method {
            case "project/createRootlessChatRoot":
                XCTAssertEqual(params?.objectValue?["promptHint"]?.stringValue, "i just created this")
                return RPCMessage(
                    id: .string(UUID().uuidString),
                    result: .object(["path": .string(rootlessPath)]),
                    includeJSONRPC: false
                )
            case "thread/start":
                XCTAssertEqual(params?.objectValue?["cwd"]?.stringValue, rootlessPath)
                return RPCMessage(
                    id: .string(UUID().uuidString),
                    result: .object([
                        "thread": .object([
                            "id": .string("thread-rootless"),
                            "cwd": .string("/Users/me"),
                        ]),
                    ]),
                    includeJSONRPC: false
                )
            default:
                XCTFail("Unexpected method \(method)")
                throw CodexServiceError.invalidResponse("Unexpected method \(method)")
            }
        }

        let thread = try await service.startThreadIfReady(rootlessChatPromptHint: "i just created this")

        XCTAssertEqual(requestedMethods, ["project/createRootlessChatRoot", "thread/start"])
        XCTAssertEqual(thread.cwd, rootlessPath)
        XCTAssertEqual(service.thread(for: "thread-rootless")?.cwd, rootlessPath)
        XCTAssertEqual(service.currentAuthoritativeProjectPath(for: "thread-rootless"), rootlessPath)
    }

    func testMoveThreadToProjectPathKeepsRebindWhenResumeFailsOnlyBecauseRolloutIsMissing() async throws {
        let service = makeService()
        let originalThread = CodexThread(
            id: "thread-1",
            title: "Source",
            cwd: "/tmp/remodex-local"
        )
        service.upsertThread(originalThread)
        service.activeThreadId = "thread-1"
        service.resumedThreadIDs = ["thread-1"]

        var resumeRequests: [[String: JSONValue]] = []
        service.requestTransportOverride = { method, params in
            XCTAssertEqual(method, "thread/resume")
            resumeRequests.append(params?.objectValue ?? [:])
            throw CodexServiceError.rpcError(
                RPCError(code: -32600, message: "no rollout found for thread id thread-1")
            )
        }

        let movedThread = try await service.moveThreadToProjectPath(
            threadId: "thread-1",
            projectPath: "/tmp/remodex-worktree"
        )

        XCTAssertEqual(resumeRequests.count, 1)
        XCTAssertEqual(resumeRequests.first?["threadId"]?.stringValue, "thread-1")
        XCTAssertEqual(resumeRequests.first?["cwd"]?.stringValue, "/tmp/remodex-worktree")
        XCTAssertEqual(movedThread.gitWorkingDirectory, "/tmp/remodex-worktree")
        XCTAssertEqual(service.thread(for: "thread-1")?.gitWorkingDirectory, "/tmp/remodex-worktree")
        XCTAssertEqual(service.currentAuthoritativeProjectPath(for: "thread-1"), "/tmp/remodex-worktree")
        XCTAssertEqual(service.activeThreadId, "thread-1")
        XCTAssertFalse(service.resumedThreadIDs.contains("thread-1"))
    }

    func testRolloutMissingFallbackStillRejectsImmediateStaleServerProjectPath() async throws {
        let service = makeService()
        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-local"
            )
        )
        service.activeThreadId = "thread-1"

        service.requestTransportOverride = { method, _ in
            XCTAssertEqual(method, "thread/resume")
            throw CodexServiceError.rpcError(
                RPCError(code: -32600, message: "no rollout found for thread id thread-1")
            )
        }

        _ = try await service.moveThreadToProjectPath(
            threadId: "thread-1",
            projectPath: "/tmp/remodex-worktree"
        )

        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-local"
            ),
            treatAsServerState: true
        )

        XCTAssertEqual(service.thread(for: "thread-1")?.gitWorkingDirectory, "/tmp/remodex-worktree")
        XCTAssertEqual(service.currentAuthoritativeProjectPath(for: "thread-1"), "/tmp/remodex-worktree")

        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-worktree"
            ),
            treatAsServerState: true
        )

        XCTAssertEqual(service.thread(for: "thread-1")?.gitWorkingDirectory, "/tmp/remodex-worktree")
        XCTAssertNil(service.currentAuthoritativeProjectPath(for: "thread-1"))
    }

    func testServerStateCannotOverwriteAuthoritativeRebindUntilMatchingPathArrives() {
        let service = makeService()
        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-local"
            )
        )

        service.beginAuthoritativeProjectPathTransition(
            threadId: "thread-1",
            projectPath: "/tmp/remodex-worktree"
        )

        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-local"
            ),
            treatAsServerState: true
        )

        XCTAssertEqual(service.thread(for: "thread-1")?.gitWorkingDirectory, "/tmp/remodex-worktree")
        XCTAssertEqual(service.currentAuthoritativeProjectPath(for: "thread-1"), "/tmp/remodex-worktree")

        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-worktree"
            ),
            treatAsServerState: true
        )

        XCTAssertEqual(service.thread(for: "thread-1")?.gitWorkingDirectory, "/tmp/remodex-worktree")
        XCTAssertNil(service.currentAuthoritativeProjectPath(for: "thread-1"))
    }

    func testManagedWorktreeAssociationPersistsAcrossLocalHandoffs() async throws {
        let service = makeService()
        service.upsertThread(
            CodexThread(
                id: "thread-1",
                title: "Source",
                cwd: "/tmp/remodex-local"
            )
        )

        var resumeResponses: [String] = []
        service.requestTransportOverride = { method, params in
            XCTAssertEqual(method, "thread/resume")
            let cwd = params?.objectValue?["cwd"]?.stringValue ?? ""
            resumeResponses.append(cwd)
            return RPCMessage(
                id: .string(UUID().uuidString),
                result: .object([
                    "thread": .object([
                        "id": .string("thread-1"),
                        "cwd": .string(cwd),
                        "title": .string("Source"),
                    ]),
                ]),
                includeJSONRPC: false
            )
        }

        let worktreePath = "/Users/me/.codex/worktrees/a1b2/remodex"
        _ = try await service.moveThreadToProjectPath(threadId: "thread-1", projectPath: worktreePath)
        _ = try await service.moveThreadToProjectPath(threadId: "thread-1", projectPath: "/tmp/remodex-local")

        XCTAssertEqual(resumeResponses, [worktreePath, "/tmp/remodex-local"])
        XCTAssertEqual(service.associatedManagedWorktreePath(for: "thread-1"), worktreePath)
    }

    func testManagedWorktreeAssociationIsScopedPerMac() {
        let suiteName = "CodexThreadProjectRoutingTests.macScope.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let service = makeService(defaults: defaults)
        let macA = "mac-a-\(UUID().uuidString)"
        let macB = "mac-b-\(UUID().uuidString)"

        service.setCurrentTrustedMacDeviceId(macA)
        service.rememberAssociatedManagedWorktreePath("/tmp/worktree-a", for: "thread-a")
        service.planSessionSourceByThread["thread-a"] = .requested

        service.setCurrentTrustedMacDeviceId(macB)
        service.loadMacScopedDefaultsState(for: macB)
        service.rememberAssociatedManagedWorktreePath("/tmp/worktree-b", for: "thread-b")
        service.planSessionSourceByThread["thread-b"] = .compatibilityFallback

        service.setCurrentTrustedMacDeviceId(macA)
        service.loadMacScopedDefaultsState(for: macA)
        XCTAssertEqual(service.associatedManagedWorktreePath(for: "thread-a"), "/tmp/worktree-a")
        XCTAssertNil(service.associatedManagedWorktreePath(for: "thread-b"))
        XCTAssertEqual(service.planSessionSourceByThread["thread-a"], .requested)
        XCTAssertNil(service.planSessionSourceByThread["thread-b"])

        service.setCurrentTrustedMacDeviceId(macB)
        service.loadMacScopedDefaultsState(for: macB)
        XCTAssertEqual(service.associatedManagedWorktreePath(for: "thread-b"), "/tmp/worktree-b")
        XCTAssertNil(service.associatedManagedWorktreePath(for: "thread-a"))
        XCTAssertEqual(service.planSessionSourceByThread["thread-b"], .compatibilityFallback)
        XCTAssertNil(service.planSessionSourceByThread["thread-a"])
    }

    func testClearInMemoryMacScopedStateClearsAuthoritativeProjectPathTransitions() {
        let service = makeService()

        service.beginAuthoritativeProjectPathTransition(
            threadId: "thread-1",
            projectPath: "/tmp/remodex-worktree"
        )

        service.clearInMemoryMacScopedState()

        XCTAssertNil(service.currentAuthoritativeProjectPath(for: "thread-1"))
    }

    func testProjectlessThreadResumeDoesNotInjectCwd() async throws {
        let service = makeService()
        service.upsertThread(CodexThread(id: "quick-chat", title: "Quick Chat", cwd: nil))

        var resumeParams: RPCObject?
        service.requestTransportOverride = { method, params in
            XCTAssertEqual(method, "thread/resume")
            resumeParams = params?.objectValue
            return RPCMessage(
                id: .string(UUID().uuidString),
                result: .object([
                    "thread": .object([
                        "id": .string("quick-chat"),
                        "title": .string("Quick Chat"),
                    ]),
                ]),
                includeJSONRPC: false
            )
        }

        let resumedThread = try await service.ensureThreadResumed(
            threadId: "quick-chat",
            force: true
        )

        XCTAssertNil(resumeParams?["cwd"])
        XCTAssertNil(resumedThread?.gitWorkingDirectory)
        XCTAssertNil(service.thread(for: "quick-chat")?.gitWorkingDirectory)
    }

    func testProjectlessThreadTurnStartDoesNotInjectCwd() async throws {
        let service = makeService()
        service.upsertThread(CodexThread(id: "quick-chat", title: "Quick Chat", cwd: nil))

        var recordedMethods: [String] = []
        var resumeParams: RPCObject?
        var turnStartParams: RPCObject?
        service.requestTransportOverride = { method, params in
            recordedMethods.append(method)
            switch method {
            case "thread/resume":
                resumeParams = params?.objectValue
                return RPCMessage(
                    id: .string(UUID().uuidString),
                    result: .object([
                        "thread": .object([
                            "id": .string("quick-chat"),
                            "title": .string("Quick Chat"),
                        ]),
                    ]),
                    includeJSONRPC: false
                )
            case "turn/start":
                turnStartParams = params?.objectValue
                return RPCMessage(
                    id: .string(UUID().uuidString),
                    result: .object(["turnId": .string("turn-quick-chat")]),
                    includeJSONRPC: false
                )
            default:
                XCTFail("Unexpected method \(method)")
                return RPCMessage(id: .string(UUID().uuidString), result: .object([:]), includeJSONRPC: false)
            }
        }

        try await service.startTurn(
            userInput: "follow up",
            threadId: "quick-chat",
            shouldAppendUserMessage: false
        )

        XCTAssertEqual(recordedMethods, ["thread/resume", "turn/start"])
        XCTAssertNil(resumeParams?["cwd"])
        XCTAssertNil(turnStartParams?["cwd"])
        XCTAssertEqual(turnStartParams?["threadId"]?.stringValue, "quick-chat")
        XCTAssertNil(service.thread(for: "quick-chat")?.gitWorkingDirectory)
    }

    func testFolderLinksHaveSeparateIdentitiesFromResolvedTarget() {
        let target = CodexProjectDirectoryEntry(name: "Project", path: "/Project", isSymlink: false)
        let link = CodexProjectDirectoryEntry(name: "Alias", path: target.path, isSymlink: true)
        let other = CodexProjectDirectoryEntry(name: "Project", path: target.path, isSymlink: true)
        XCTAssertEqual(Set([target.id, link.id, other.id]).count, 3)
    }

    func testRelocationKeepsIdentityAndRoutesOlderPagesAndTurnsOnOneMac() async throws {
        let suite = "Relocation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = makeService(defaults: defaults)
        service.macScopedContextOverrideDeviceId = "mac-a"
        service.isConnected = true
        let old = CodexThread(id: "one", title: "Keep me", cwd: "/old")
        service.threads = [old, CodexThread(id: "child", cwd: "/old/sub")]
        service.activeThreadId = "child"
        service.requestTransportOverride = { method, _ in
            let result: RPCObject
            switch method {
            case "project/listDirectory":
                result = ["path": .string("/new"), "entries": .array([])]
            case "thread/list":
                result = ["data": .array([.object(["id": .string("older"), "cwd": .string("/old")])])]
            case "outpost/relocateFolder":
                result = ["verified": .bool(true), "destination": .string("/new"),
                          "threadIds": .array([.string("one"), .string("older")])]
            case "project/list": result = ["data": .array([])]
            default: throw CodexServiceError.invalidInput("Unexpected request: \(method)")
            }
            return RPCMessage(id: .string("test"), result: .object(result), includeJSONRPC: false)
        }
        try await service.relocateFolder(from: "/old", to: "/new", project: nil)
        XCTAssertEqual(service.activeThreadId, "child")
        XCTAssertEqual(service.thread(for: "child")?.cwd, "/old/sub")
        let restarted = makeService(defaults: defaults)
        restarted.macScopedContextOverrideDeviceId = "mac-a"
        XCTAssertEqual(restarted.relocatedDirectory("older"), "/new")
        restarted.threads = [old]
        XCTAssertEqual(restarted.relocatedDirectory("one"), "/new")
        restarted.threads = [CodexThread(id: "one", cwd: "/elsewhere")]
        XCTAssertNil(restarted.relocatedDirectory("one"))

        service.folderRouteCache.removeAll()
        service.upsertThread(old, treatAsServerState: true)
        XCTAssertEqual(service.thread(for: "one")?.cwd, "/new")
        XCTAssertEqual(service.relocatedThread(CodexThread(id: "older", cwd: "/old")).cwd, "/new")
        XCTAssertEqual(service.relocatedThread(CodexThread(id: "fresh", cwd: "/old")).cwd, "/old")
        let params = try service.buildTurnStartRequestParams(
            threadId: "one", userInput: "Hello", attachments: [], skillMentions: [], mentionMentions: [],
            imageURLKey: "url", includeStructuredSkillItems: false, includeStructuredMentionItems: false,
            collaborationMode: nil, includeServiceTier: false
        )
        XCTAssertEqual(params["cwd"]?.stringValue, "/new")
        XCTAssertEqual(params["runtimeWorkspaceRoots"]?.arrayValue?.first?.stringValue, "/new")
        var policy: RPCObject?
        service.requestTransportOverride = { _, request in
            policy = request?.objectValue?["sandboxPolicy"]?.objectValue
            return RPCMessage(id: .string("turn"), result: .object([:]), includeJSONRPC: false)
        }
        _ = try await service.sendRequestWithSandboxFallback(
            method: "turn/start", baseParams: params,
            accessConfiguration: RuntimeAccessConfiguration(mode: .autoReview)
        )
        XCTAssertEqual(policy?["writableRoots"], .array([.string("/new")]))
        _ = try await service.sendRequestWithSandboxFallback(
            method: "turn/start", baseParams: params,
            accessConfiguration: RuntimeAccessConfiguration(mode: .fullAccess)
        )
        XCTAssertNil(policy?["writableRoots"])
        service.macScopedContextOverrideDeviceId = "mac-b"
        XCTAssertEqual(service.relocatedThread(old).cwd, "/old")
    }

    func testRelocationRejectsPartialMacConfirmation() async {
        let service = makeService()
        service.macScopedContextOverrideDeviceId = "mac-a"
        service.isConnected = true
        service.threads = [CodexThread(id: "one", cwd: "/old")]
        service.requestTransportOverride = { method, params in
            let result: RPCObject
            switch method {
            case "project/listDirectory": result = ["path": .string("/new"), "entries": .array([])]
            case "thread/list": result = ["data": .array([])]
            case "outpost/relocateFolder":
                XCTAssertEqual(params?.objectValue?["threadIds"], .array([.string("one")]))
                result = ["destination": .string("/new"), "verified": .bool(true), "threadIds": .array([])]
            default:
                XCTFail("Unexpected request: \(method)")
                result = [:]
            }
            return RPCMessage(id: .string("test"), result: .object(result), includeJSONRPC: false)
        }
        do {
            try await service.relocateFolder(from: "/old", to: "/new", project: nil)
            XCTFail("Expected incomplete verification to fail")
        } catch {
            XCTAssertTrue(service.folderRoutes.isEmpty)
            XCTAssertEqual(service.thread(for: "one")?.cwd, "/old")
        }
    }

    func testRelocationRejectsBusyChatBeforeChangingProject() async {
        let service = makeService()
        service.macScopedContextOverrideDeviceId = "mac-a"
        service.isConnected = true
        service.requestTransportOverride = { method, _ in
            let result: RPCObject
            switch method {
            case "project/listDirectory": result = ["path": .string("/new"), "entries": .array([])]
            case "thread/list":
                result = ["data": .array([.object(["id": .string("busy"), "cwd": .string("/old"),
                                                   "status": .object(["type": .string("active")])])])]
            default:
                XCTFail("Unexpected mutation: \(method)")
                result = [:]
            }
            return RPCMessage(id: .string("test"), result: .object(result), includeJSONRPC: false)
        }
        do {
            try await service.relocateFolder(from: "/old", to: "/new", project: nil)
            XCTFail("Expected a busy folder error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("running"))
        }
        XCTAssertTrue(service.folderRoutes.isEmpty)
    }

    private func makeService(defaults: UserDefaults? = nil) -> CodexService {
        let resolvedDefaults: UserDefaults
        if let defaults {
            resolvedDefaults = defaults
        } else {
            let suiteName = "CodexThreadProjectRoutingTests.\(UUID().uuidString)"
            let isolatedDefaults = UserDefaults(suiteName: suiteName) ?? .standard
            isolatedDefaults.removePersistentDomain(forName: suiteName)
            resolvedDefaults = isolatedDefaults
        }

        let service = CodexService(defaults: resolvedDefaults)
        Self.retainedServices.append(service)
        return service
    }
}
