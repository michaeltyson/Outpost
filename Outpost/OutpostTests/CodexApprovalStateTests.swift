// Modified by Michael Tyson for Outpost.
// FILE: CodexApprovalStateTests.swift
// Purpose: Verifies approval requests queue safely, clean up on server resolution, and survive failed replies.
// Layer: Unit Test
// Exports: CodexApprovalStateTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

@MainActor
final class CodexApprovalStateTests: XCTestCase {
    private static var retainedServices: [CodexService] = []

    func testIncomingApprovalRequestsQueueWithoutOverwritingDifferentThreads() {
        let service = makeService()
        let firstRequestID: JSONValue = .string("approval-1")
        let secondRequestID: JSONValue = .string("approval-2")

        service.handleIncomingRPCMessage(
            RPCMessage(
                id: firstRequestID,
                method: "item/commandExecution/requestApproval",
                params: .object([
                    "threadId": .string("thread-a"),
                    "turnId": .string("turn-a"),
                    "command": .string("git commit"),
                ]),
                includeJSONRPC: false
            )
        )
        service.handleIncomingRPCMessage(
            RPCMessage(
                id: secondRequestID,
                method: "item/fileChange/requestApproval",
                params: .object([
                    "threadId": .string("thread-b"),
                    "turnId": .string("turn-b"),
                    "reason": .string("Write file"),
                ]),
                includeJSONRPC: false
            )
        )

        XCTAssertEqual(service.pendingApprovals.count, 2)
        XCTAssertEqual(service.pendingApproval(for: "thread-a")?.id, service.idKey(from: firstRequestID))
        XCTAssertEqual(service.pendingApproval(for: "thread-b")?.id, service.idKey(from: secondRequestID))
    }

    func testServerRequestResolvedRemovesOnlyMatchingApproval() {
        let service = makeService()
        let firstRequestID: JSONValue = .string("approval-1")
        let secondRequestID: JSONValue = .string("approval-2")

        service.handleIncomingRPCMessage(
            RPCMessage(
                id: firstRequestID,
                method: "item/commandExecution/requestApproval",
                params: .object([
                    "threadId": .string("thread-a"),
                    "turnId": .string("turn-a"),
                ]),
                includeJSONRPC: false
            )
        )
        service.handleIncomingRPCMessage(
            RPCMessage(
                id: secondRequestID,
                method: "item/fileChange/requestApproval",
                params: .object([
                    "threadId": .string("thread-b"),
                    "turnId": .string("turn-b"),
                ]),
                includeJSONRPC: false
            )
        )

        service.handleIncomingRPCMessage(
            RPCMessage(
                method: "serverRequest/resolved",
                params: .object([
                    "threadId": .string("thread-a"),
                    "requestId": firstRequestID,
                ]),
                includeJSONRPC: false
            )
        )

        XCTAssertEqual(service.pendingApprovals.count, 1)
        XCTAssertNil(service.pendingApproval(for: "thread-a"))
        XCTAssertEqual(service.pendingApproval(for: "thread-b")?.id, service.idKey(from: secondRequestID))
    }

    func testServerRequestResolvedDoesNotRemoveDifferentApprovalFromSameThread() {
        let service = makeService()
        let approvalRequestID: JSONValue = .string("approval-1")
        let structuredInputRequestID: JSONValue = .string("structured-input-1")

        service.handleIncomingRPCMessage(
            RPCMessage(
                id: approvalRequestID,
                method: "item/commandExecution/requestApproval",
                params: .object([
                    "threadId": .string("thread-a"),
                    "turnId": .string("turn-a"),
                ]),
                includeJSONRPC: false
            )
        )

        service.handleIncomingRPCMessage(
            RPCMessage(
                id: structuredInputRequestID,
                method: "item/tool/requestUserInput",
                params: .object([
                    "threadId": .string("thread-a"),
                    "turnId": .string("turn-a"),
                    "questions": .array([
                        .object([
                            "id": .string("question-1"),
                            "header": .string("Question"),
                            "question": .string("Choose one"),
                            "options": .array([
                                .object([
                                    "label": .string("Yes"),
                                    "description": .string("Confirm"),
                                ])
                            ]),
                        ])
                    ]),
                ]),
                includeJSONRPC: false
            )
        )

        service.handleIncomingRPCMessage(
            RPCMessage(
                method: "serverRequest/resolved",
                params: .object([
                    "threadId": .string("thread-a"),
                    "requestId": structuredInputRequestID,
                ]),
                includeJSONRPC: false
            )
        )

        XCTAssertEqual(service.pendingApprovals.count, 1)
        XCTAssertEqual(service.pendingApproval(for: "thread-a")?.id, service.idKey(from: approvalRequestID))
    }

    func testComputerUseConsentRequiresExplicitApprovalEvenWithFullAccess() throws {
        let service = makeService()
        service.setSelectedAccessMode(.fullAccess)
        let params: JSONValue = .object([
            "threadId": .string("thread-a"),
            "serverName": .string("cua_repl"),
            "mode": .string("form"),
            "message": .string("Allow Safari?"),
            "_meta": .object([
                "codex_approval_kind": .string("mcp_tool_call"), "connector_id": .string("computer-use"),
                "persist": .array([.string("session"), .string("always")]), "riskLevel": .string("high"),
                "subtitle": .string("Can read private tabs."), "tool_name": .string("getApp"),
                "tool_params": .object(["app": .string("com.apple.Safari")]),
                "tool_params_display": .array([.object(["name": .string("app"), "value": .string("Safari")])]),
            ]),
            "requestedSchema": .object(["type": .string("object"), "properties": .object([:])]),
        ])
        service.handleServerRequest(method: "mcpServer/elicitation/request", requestID: .integer(42), params: params)
        let request = try XCTUnwrap(service.pendingApproval(for: "thread-a"))
        XCTAssertEqual(request.reason, "Allow Safari?\n\nSafari (com.apple.Safari)\n\nRisk level: high\n\nCan read private tabs.\n\nApproval lasts for this session.")
        var unrelated = try XCTUnwrap(params.objectValue)
        unrelated["serverName"] = .string("another_server")
        XCTAssertNil(CodexApprovalRequest.computerUseConsent(.object(unrelated)))
        XCTAssertNil(service.pendingApproval(for: "thread-b"))
        XCTAssertEqual(service.approvalResponseResult(for: request, decision: "accept"), .object([
            "action": .string("accept"), "content": .object([:]), "_meta": .object(["persist": .string("session")]),
        ]))
        XCTAssertEqual(service.approvalResponseResult(for: request, decision: "decline"), .object([
            "action": .string("decline"), "content": .null, "_meta": .null,
        ]))
    }

    func testConsentDoesNotApproveFormsRequiringText() {
        let params: JSONValue = .object([
            "mode": .string("form"),
            "message": .string("Enter a name"),
            "requestedSchema": .object([
                "type": .string("object"),
                "properties": .object(["name": .object(["type": .string("string")])]),
                "required": .array([.string("name")]),
            ]),
        ])
        XCTAssertNil(CodexApprovalRequest.computerUseConsent(params))
    }

    func testSharedDaemonApprovalRequiresConfirmationInFullAccess() {
        let service = makeService()
        service.setSelectedAccessMode(.fullAccess)
        service.handleServerRequest(
            method: "item/commandExecution/requestApproval", requestID: .integer(22),
            params: .object(["threadId": .string("test"), "outpostManualConfirmation": .string("current")])
        )
        XCTAssertEqual(service.pendingApproval(for: "test")?.requestID, .integer(22))
    }

    func testDesktopMirroredApprovalQueuesEvenWhenFullAccessIsSelected() {
        let service = makeService()
        service.setSelectedAccessMode(.fullAccess)
        let requestID: JSONValue = .string("approval-1")

        service.handleIncomingRPCMessage(
            RPCMessage(
                id: requestID,
                method: "item/commandExecution/requestApproval",
                params: .object([
                    "threadId": .string("thread-a"),
                    "turnId": .string("turn-a"),
                    "command": .string("git status"),
                    "remodexActionSource": .string("desktop-ipc-action-follower"),
                ]),
                includeJSONRPC: false
            )
        )

        XCTAssertEqual(service.pendingApprovals.count, 1)
        XCTAssertEqual(service.pendingApproval(for: "thread-a")?.id, service.idKey(from: requestID))
    }

    func testDesktopRetryReplacesForwardedApprovalAndUnknownDeliveryRemovesIt() throws {
        let service = makeService()
        let id = JSONValue.integer(42)
        let key = service.idKey(from: id)
        func receive(_ revision: Int) {
            service.handleServerRequest(method: "item/commandExecution/requestApproval", requestID: id, params: .object([
                "threadId": .string("thread-a"),
                "command": .string("git status"),
                "remodexActionSource": .string("desktop-ipc-action-follower"),
                "remodexRetryRevision": .integer(revision),
                "_outpostApproval": .object(["generation": .string("g"), "requestRevision": .integer(revision)]),
            ]))
        }
        receive(2)
        service.forwardedRouteApprovalRequestIDs.insert(key)
        receive(3)
        XCTAssertFalse(service.forwardedRouteApprovalRequestIDs.contains(key))
        XCTAssertEqual(service.pendingApprovals.count, 1)
        let request = try XCTUnwrap(service.pendingApproval(for: "thread-a"))
        XCTAssertEqual(request.retryRevision, 3)
        XCTAssertTrue(request.reason?.contains("wasn’t sent") == true)
        service.handleNotification(method: "remodex/approvalDeliveryUnknown", params: .object([
            "threadId": .string("thread-a"), "requestId": id,
            "generation": .string("g"), "requestRevision": .integer(3),
        ]))
        XCTAssertNil(service.pendingApproval(for: "thread-a"))
        XCTAssertTrue(service.lastErrorMessage?.contains("Check the request on your Mac") == true)
    }

    func testFailedApproveKeepsApprovalQueued() async throws {
        let service = makeService()
        let requestID: JSONValue = .string("approval-1")

        service.handleIncomingRPCMessage(
            RPCMessage(
                id: requestID,
                method: "item/commandExecution/requestApproval",
                params: .object([
                    "threadId": .string("thread-a"),
                    "turnId": .string("turn-a"),
                    "command": .string("git commit"),
                ]),
                includeJSONRPC: false
            )
        )

        let request = try XCTUnwrap(service.pendingApproval(for: "thread-a"))

        await XCTAssertThrowsErrorAsync(
            try await service.approvePendingRequest(request)
        )
        XCTAssertEqual(service.pendingApprovals.count, 1)
        XCTAssertEqual(service.pendingApproval(for: "thread-a")?.id, request.id)
    }

    func testApproveTreatsAlreadyResolvedRequestAsCompleted() async {
        let service = makeService()
        let viewModel = TurnViewModel()
        let request = CodexApprovalRequest(
            id: "approval-1",
            requestID: .string("approval-1"),
            method: "item/commandExecution/requestApproval",
            command: "git status",
            reason: nil,
            threadId: "thread-a",
            turnId: "turn-a",
            params: nil
        )

        let didSucceed = await withCheckedContinuation { continuation in
            viewModel.approve(request, codex: service) { didSucceed in
                continuation.resume(returning: didSucceed)
            }
        }

        XCTAssertTrue(didSucceed)
    }

    private func makeService() -> CodexService {
        let suiteName = "CodexApprovalStateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        defaults.removePersistentDomain(forName: suiteName)
        let service = CodexService(defaults: defaults)

        Self.retainedServices.append(service)
        return service
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: @autoclosure () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected error to be thrown", file: file, line: line)
    } catch {
    }
}
