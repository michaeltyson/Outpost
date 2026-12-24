// Modified by Michael Tyson for Outpost.
// FILE: CodexServiceConnectionErrorTests.swift
// Purpose: Verifies background disconnects stay silent while real connection failures still surface.
// Layer: Unit Test
// Exports: CodexServiceConnectionErrorTests
// Depends on: XCTest, Network, UIKit, Outpost

import XCTest
import Network
import UIKit
@testable import Outpost

@MainActor
final class CodexServiceConnectionErrorTests: XCTestCase {
    func testKeepMacAwakePreferenceDefaultsToDisabled() {
        let suiteName = "CodexServiceConnectionErrorTests.keepMacAwake.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)

        let service = CodexService(defaults: defaults)

        XCTAssertFalse(service.keepMacAwakeWhileBridgeRuns)
    }

    func testBenignBackgroundAbortIsSuppressedFromUserFacingErrors() {
        let service = CodexService()
        let error = NWError.posix(.ECONNABORTED)
        service.isAppInForeground = false

        XCTAssertTrue(service.isBenignBackgroundDisconnect(error))
        XCTAssertTrue(service.shouldSuppressUserFacingConnectionError(error))
    }

    func testSendSideNoDataDisconnectIsTreatedAsBenign() {
        let service = CodexService()
        let error = NWError.posix(.ENODATA)
        service.isAppInForeground = false

        XCTAssertTrue(service.isBenignBackgroundDisconnect(error))
        XCTAssertTrue(service.shouldTreatSendFailureAsDisconnect(error))
        XCTAssertTrue(service.shouldSuppressUserFacingConnectionError(error))
    }

    func testConnectionResetIsTreatedAsBenignRelayDisconnect() {
        let service = CodexService()
        let error = NWError.posix(.ECONNRESET)
        service.isAppInForeground = false

        XCTAssertTrue(service.isBenignBackgroundDisconnect(error))
        XCTAssertTrue(service.shouldSuppressUserFacingConnectionError(error))
    }

    func testInactiveAppStateStillSuppressesBenignDisconnectNoise() {
        let service = CodexService()
        let error = NWError.posix(.ECONNRESET)
        service.isAppInForeground = true
        service.applicationStateProvider = { .inactive }

        XCTAssertTrue(service.shouldSuppressUserFacingConnectionError(error))
    }

    func testTransientTimeoutStillSurfacesToUser() {
        let service = CodexService()
        let error = NWError.posix(.ETIMEDOUT)

        XCTAssertTrue(service.isRecoverableTransientConnectionError(error))
        XCTAssertFalse(service.shouldSuppressUserFacingConnectionError(error))
    }

    func testOversizedRelayPayloadGetsFriendlyFailureCopy() {
        let service = CodexService()
        let error = NWError.posix(.EMSGSIZE)

        XCTAssertTrue(service.isOversizedRelayPayloadError(error))
        XCTAssertEqual(
            service.userFacingConnectFailureMessage(error),
            "A thread payload was too large for the relay connection. This can happen while reopening image-heavy chats even if you didn't press Send."
        )
    }

    func testReceiveDispositionUsesFriendlyOversizedPayloadMessage() {
        let service = CodexService()
        let error = NWError.posix(.EMSGSIZE)

        service.handleReceiveError(error)

        XCTAssertEqual(
            service.lastErrorMessage,
            "A thread payload was too large for the relay connection. This can happen while reopening image-heavy chats even if you didn't press Send."
        )
    }

    func testValidateOutgoingWebSocketMessageSizeRejectsOversizedPayload() {
        let service = CodexService()
        let oversizedText = String(repeating: "a", count: codexWebSocketMaximumMessageSizeBytes + 1)

        XCTAssertThrowsError(try service.validateOutgoingWebSocketMessageSize(oversizedText)) { error in
            XCTAssertEqual(
                error.localizedDescription,
                "This payload is too large for the relay connection. Try fewer or smaller images and retry."
            )
        }
    }

    func testWebSocketKeepAlivePingsWhileForegrounded() async {
        let service = CodexService()
        var pingCount = 0
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketKeepAliveIntervalOverrideNanoseconds = 1
        service.webSocketKeepAlivePingOverride = {
            pingCount += 1
            service.stopWebSocketKeepAliveLoop()
        }

        service.startWebSocketKeepAliveLoop()

        for _ in 0..<1_000 {
            if pingCount > 0 { break }
            await Task.yield()
        }

        XCTAssertEqual(pingCount, 1)
        XCTAssertNil(service.webSocketKeepAliveTask)
    }

    func testWebSocketKeepAliveDoesNotStartWhileBackgrounded() async {
        let service = CodexService()
        var pingCount = 0
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = false
        service.webSocketKeepAliveIntervalOverrideNanoseconds = 1
        service.webSocketKeepAlivePingOverride = {
            pingCount += 1
        }

        service.startWebSocketKeepAliveLoop()
        await Task.yield()

        XCTAssertEqual(pingCount, 0)
        XCTAssertNil(service.webSocketKeepAliveTask)
    }

    func testForegroundStateStopsAndRestartsWebSocketKeepAlive() {
        let service = CodexService()
        service.syncRealtimeEnabled = false
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketKeepAlivePingOverride = {}

        service.startWebSocketKeepAliveLoop()
        XCTAssertNotNil(service.webSocketKeepAliveTask)

        service.setForegroundState(false)
        XCTAssertNil(service.webSocketKeepAliveTask)

        service.setForegroundState(true)
        XCTAssertNotNil(service.webSocketKeepAliveTask)
        service.stopWebSocketKeepAliveLoop()
    }

    func testDisconnectStopsWebSocketKeepAlive() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketKeepAlivePingOverride = {}

        service.startWebSocketKeepAliveLoop()
        XCTAssertNotNil(service.webSocketKeepAliveTask)

        await service.disconnect()

        XCTAssertNil(service.webSocketKeepAliveTask)
        XCTAssertFalse(service.isConnected)
    }

    func testWebSocketKeepAliveFailureArmsReconnect() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketKeepAliveIntervalOverrideNanoseconds = 1
        service.webSocketKeepAlivePingOverride = {
            throw NWError.posix(.ECONNRESET)
        }

        service.startWebSocketKeepAliveLoop()

        for _ in 0..<1_000 {
            if service.webSocketKeepAliveTask == nil { break }
            await Task.yield()
        }

        XCTAssertNil(service.webSocketKeepAliveTask)
        XCTAssertFalse(service.isConnected)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(service.connectionRecoveryState, .retrying(attempt: 0, message: "Reconnecting..."))
        XCTAssertNil(service.lastErrorMessage)
    }

    func testSlowCatalogChecksOneRowBeforeDisconnecting() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketKeepAlivePingOverride = {}
        var limits: [Int] = []
        service.requestTransportOverride = { method, params in
            XCTAssertEqual(method, "thread/list")
            limits.append(params?.objectValue?["limit"]?.intValue ?? 0)
            if limits.count == 1 { throw NWError.posix(.ETIMEDOUT) }
            return RPCMessage(id: .string("probe"), result: .object(["threads": .array([])]), includeJSONRPC: false)
        }

        await service.syncThreadsList()

        XCTAssertEqual(limits, [service.recentActiveThreadListLimit, 1])
        XCTAssertTrue(service.isConnected)
        XCTAssertFalse(service.shouldAutoReconnectOnForeground)
        XCTAssertNil(service.lastErrorMessage)
    }

    func testWakeRepliesOnlyReleaseTheMatchingForegroundCheck() async throws {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.foregroundWakeID = UUID()
        service.recordForegroundRoundTrip(UUID())
        XCTAssertNil(service.foregroundWakeReplyAt)

        service.requestTransportOverride = { _, _ in
            RPCMessage(id: .string("read"), result: .object([:]), includeJSONRPC: false)
        }
        _ = try await service.sendRequest(method: "thread/read", params: nil)
        service.webSocketKeepAlivePingOverride = { XCTFail("Already received a fresh reply") }
        await service.probeForegroundConnectionIfNeeded()
        XCTAssertNil(service.foregroundWakeID)
        XCTAssertNil(service.foregroundWakeReplyAt)
        XCTAssertNil(service.foregroundProbeID)
    }

    func testFreshThreadReadReleasesForegroundProbeWhilePingIsPending() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.requestTransportOverride = { _, _ in
            RPCMessage(id: .string("read"), result: .object([:]), includeJSONRPC: false)
        }
        service.webSocketKeepAlivePingOverride = { [weak service] in
            _ = try await service?.sendRequest(method: "thread/read", params: nil)
            throw NWError.posix(.ETIMEDOUT)
        }

        await service.probeForegroundConnectionIfNeeded()

        XCTAssertTrue(service.isConnected)
        XCTAssertNil(service.foregroundProbeID)
        XCTAssertFalse(service.shouldAutoReconnectOnForeground)
    }

    func testForegroundProbeImmediatelyArmsReconnectForZombieSocket() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketKeepAlivePingOverride = {
            throw NWError.posix(.ECONNRESET)
        }

        await service.probeForegroundConnectionIfNeeded()

        XCTAssertFalse(service.isConnected)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(service.connectionRecoveryState, .retrying(attempt: 0, message: "Reconnecting..."))
        XCTAssertNil(service.lastErrorMessage)
    }

    func testSocketLossReleasesForegroundProbeWithoutWaitingForPingTimeout() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketForegroundProbeTimeoutOverrideNanoseconds = 5_000_000_000
        service.webSocketKeepAlivePingOverride = { [weak service] in
            service?.handleReceiveError(NWError.posix(.ENOTCONN))
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }

        let start = ContinuousClock.now
        await service.probeForegroundConnectionIfNeeded()

        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertNil(service.foregroundProbeID)
        XCTAssertNil(service.foregroundProbeWaiter)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertFalse(service.isConnected)
    }

    func testForegroundProbeTimeoutArmsReconnectWhenPingHangs() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketForegroundProbeTimeoutOverrideNanoseconds = 1
        service.webSocketKeepAlivePingOverride = {
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }

        await service.probeForegroundConnectionIfNeeded()

        XCTAssertFalse(service.isConnected)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(service.connectionRecoveryState, .retrying(attempt: 0, message: "Reconnecting..."))
        XCTAssertNil(service.lastErrorMessage)
    }

    // The zombie that actually reaches users: writes still succeed, so the ping passes and
    // only the missing response gives the dead peer away.
    func testForegroundProbeArmsReconnectWhenOnlyTheResponseIsMissing() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.isAppInForeground = true
        service.webSocketForegroundProbeTimeoutOverrideNanoseconds = 50_000_000
        service.webSocketKeepAlivePingOverride = {}
        service.requestTransportOverride = { _, _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw NWError.posix(.ETIMEDOUT)
        }

        await service.probeForegroundConnectionIfNeeded()

        XCTAssertFalse(service.isConnected)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(service.connectionRecoveryState, .retrying(attempt: 0, message: "Reconnecting..."))
        XCTAssertNil(service.lastErrorMessage)
    }

    func testBenignDisconnectStaysSilentWhileAutoReconnectIsRunning() {
        let service = CodexService()
        let error = CodexServiceError.disconnected
        service.isAppInForeground = true
        service.shouldAutoReconnectOnForeground = true
        service.connectionRecoveryState = .retrying(attempt: 1, message: "Reconnecting...")

        XCTAssertTrue(service.shouldSuppressRecoverableConnectionError(error))
        XCTAssertTrue(service.shouldSuppressUserFacingConnectionError(error))
    }

    func testConnectionRefusedStillSurfacesToUser() {
        let service = CodexService()
        let error = NWError.posix(.ECONNREFUSED)

        XCTAssertFalse(service.shouldSuppressUserFacingConnectionError(error))
        XCTAssertEqual(
            service.userFacingConnectError(
                error: error,
                attemptedURL: "wss://relay.example/relay/session",
                host: "relay.example"
            ),
            "Connection refused by relay server at wss://relay.example/relay/session."
        )
    }

    func testBenignBackgroundAbortGetsFriendlyFailureCopy() {
        let service = CodexService()

        XCTAssertEqual(
            service.userFacingConnectFailureMessage(NWError.posix(.ECONNABORTED)),
            "Connection interrupted. Try again once connected."
        )
    }

    func testBrokenPipeGetsFriendlyFailureCopy() {
        let service = CodexService()

        XCTAssertEqual(
            service.userFacingConnectFailureMessage(NWError.posix(.EPIPE)),
            "Connection interrupted. Try again once connected."
        )
    }

    func testTransportLossArmsAutomaticRecoveryAcrossSocketImplementations() {
        let errors: [Error] = [NWError.posix(.EPIPE), POSIXError(.ECONNRESET), URLError(.networkConnectionLost)]
        for error in errors {
            let service = CodexService()
            service.isConnected = true
            service.isInitialized = true
            service.handleReceiveError(error)
            XCTAssertFalse(service.isConnected)
            XCTAssertTrue(service.shouldAutoReconnectOnForeground)
            XCTAssertNil(service.lastErrorMessage)
        }
    }

    func testTurnWaitsForSameMacBeforeFirstWrite() async throws {
        let service = CodexService()
        service.relayMacDeviceId = "original"
        service.shouldAutoReconnectOnForeground = true
        var starts = 0
        service.requestTransportOverride = { method, _ in
            XCTAssertFalse(service.shouldAutoReconnectOnForeground)
            if method == "turn/start" { starts += 1 }
            return RPCMessage(id: .string("1"), result: .object(["turnId": .string("turn")]), includeJSONRPC: false)
        }
        let recovery = Task { @MainActor in
            service.isConnected = true
            service.isInitialized = true
            service.shouldAutoReconnectOnForeground = false
        }
        try await service.sendTurnStart("hello", to: "thread", originalMac: "original")
        await recovery.value
        XCTAssertEqual(starts, 1)
    }

    func testRecoveryRefusesChangedMacAndExpiredWait() async {
        let service = CodexService()
        service.relayMacDeviceId = "other"
        do {
            try await service.waitForTurnConnection(originalMac: "original", deadline: .now.advanced(by: .seconds(1)))
            XCTFail("The pending turn must stay on its original Mac")
        } catch { XCTAssertTrue(service.shouldTreatSendFailureAsDisconnect(error)) }
        service.shouldAutoReconnectOnForeground = true
        do {
            try await service.waitForTurnConnection(originalMac: "other", deadline: .now)
            XCTFail("An expired wait must restore the draft")
        } catch { XCTAssertTrue(service.shouldTreatSendFailureAsDisconnect(error)) }
    }

    func testInterruptedCheckpointIsRecapturedBeforeFirstTurnWrite() async throws {
        let service = CodexService()
        service.relayMacDeviceId = "original"
        service.isConnected = true
        service.isInitialized = true
        var events: [String] = []
        service.requestTransportOverride = { [weak service] method, _ in
            if method == "workspace/checkpointCapture" {
                events.append("capture")
                if events.count == 1 {
                    service?.handleReceiveError(NWError.posix(.EPIPE))
                    service?.isConnected = true
                    service?.isInitialized = true
                    service?.shouldAutoReconnectOnForeground = false
                    throw NWError.posix(.EPIPE)
                }
            } else if method == "turn/start" {
                events.append("start")
            }
            return RPCMessage(id: .string("1"), result: .object(["turnId": .string("turn")]), includeJSONRPC: false)
        }
        try await service.sendTurnStart("hello", to: "thread", originalMac: "original")
        XCTAssertEqual(events, ["capture", "capture", "start"])
    }

    func testLostTurnReplyReleasesWaiterAndProbesWithoutReplaying() async {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        service.webSocketKeepAlivePingOverride = { throw NWError.posix(.EPIPE) }
        var starts = 0
        service.requestTransportOverride = { [weak service] method, _ in
            guard let service else { throw CancellationError() }
            if method == "turn/start" {
                starts += 1
                return try await withCheckedThrowingContinuation { continuation in
                    service.pendingRequests["lost"] = continuation
                    service.scheduleRequestTimeoutIfNeeded(
                        requestKey: "lost", method: method, timeoutNanoseconds: 1, timeoutMessage: nil
                    )
                }
            }
            return RPCMessage(id: .string("1"), result: .object([:]), includeJSONRPC: false)
        }
        do {
            try await service.sendTurnStart("hello", to: "lost-reply")
            XCTFail("An unconfirmed send must report its timeout")
        } catch {
            XCTAssertTrue(service.isRecoverableTransientConnectionError(error))
        }
        for _ in 0..<100 where service.isConnected { await Task.yield() }
        XCTAssertNil(service.pendingRequests["lost"])
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(starts, 1)
        XCTAssertTrue(service.messages(for: "lost-reply").contains { $0.text.contains("Delivery wasn’t confirmed") })
    }

    func testConfirmedTurnSurvivesLostReplyWithoutRevivingCompletedRun() async throws {
        let service = CodexService()
        service.isConnected = true
        service.isInitialized = true
        let thread = "confirmed-reply"
        var starts = 0
        service.requestTransportOverride = { [weak service] method, _ in
            if method == "turn/start" {
                starts += 1
                service?.confirmLatestPendingUserMessage(threadId: thread, turnId: "finished")
                service?.clearRunningState(for: thread)
                throw NWError.posix(.ETIMEDOUT)
            }
            return RPCMessage(id: .string("1"), result: .object([:]), includeJSONRPC: false)
        }
        try await service.sendTurnStart("hello", to: thread)
        XCTAssertEqual(starts, 1)
        XCTAssertFalse(service.threadHasActiveOrRunningTurn(thread))
        let row = try XCTUnwrap(service.messages(for: thread).last { $0.role == .user })
        XCTAssertEqual(row.deliveryState, .confirmed)
        XCTAssertEqual(row.turnId, "finished")
        XCTAssertFalse(service.messages(for: thread).contains { $0.text.contains("Delivery wasn’t confirmed") })
    }

    func testTurnNeverReplaysAfterUnconfirmedWrite() async {
        let service = CodexService()
        service.relayMacDeviceId = "original"
        service.isConnected = true
        service.isInitialized = true
        var starts = 0
        service.requestTransportOverride = { [weak service] method, _ in
            if method == "workspace/checkpointCapture" {
                return RPCMessage(id: .string("1"), result: .object([:]), includeJSONRPC: false)
            }
            if method == "turn/start" {
                starts += 1
                service?.shouldAutoReconnectOnForeground = true
            }
            throw NWError.posix(.EPIPE)
        }
        do {
            try await service.sendTurnStart("hello", to: "thread", originalMac: "original")
            XCTFail("The write was never acknowledged")
        } catch {
            XCTAssertEqual(starts, 1)
            XCTAssertTrue(service.messages(for: "thread").contains { $0.text.contains("Delivery wasn’t confirmed") })
        }
    }

    func testTurnErrorSuppressesBrokenPipeWhileAutoReconnectIsRunning() {
        let service = CodexService()
        let error = NWError.posix(.EPIPE)
        service.isAppInForeground = true
        service.shouldAutoReconnectOnForeground = true
        service.connectionRecoveryState = .retrying(attempt: 1, message: "Reconnecting...")

        XCTAssertTrue(service.shouldSuppressRecoverableConnectionError(error))
        XCTAssertEqual(service.userFacingTurnErrorMessage(from: error), "")
    }

    func testCancellationErrorIsHiddenFromTurnFooter() {
        let service = CodexService()

        XCTAssertEqual(service.userFacingTurnErrorMessage(from: CancellationError()), "")
        XCTAssertNil(service.userFacingTurnErrorMessageForFooter(from: CancellationError()))
        XCTAssertTrue(service.shouldSuppressRuntimeErrorInChat(CancellationError()))
    }

    func testTurnStartCancellationDoesNotAppendEmptySendError() {
        let service = CodexService()
        let threadID = "thread-\(UUID().uuidString)"
        let pendingMessageID = "message-\(UUID().uuidString)"
        service.messagesByThread[threadID] = [
            CodexMessage(
                id: pendingMessageID,
                threadId: threadID,
                role: .user,
                text: "hello",
                deliveryState: .pending
            )
        ]

        XCTAssertThrowsError(
            try service.handleTurnStartFailure(
                CancellationError(),
                pendingMessageId: pendingMessageID,
                threadId: threadID
            )
        )

        XCTAssertNil(service.lastErrorMessage)
        XCTAssertFalse(service.messages(for: threadID).contains { $0.text == "Send error: " })
    }

    func testConnectTimeSessionUnavailableCloseIsRetryable() {
        let service = CodexService()
        let error = CodexServiceError.invalidInput("WebSocket closed during connect (4002)")

        XCTAssertTrue(service.isRetryableSavedSessionConnectError(error))
        XCTAssertEqual(
            service.userFacingConnectFailureMessage(error),
            "The saved device is unavailable. Check that its bridge is running and try again."
        )
    }

    func testConnectTimeMobileReplacementCloseIsRetryable() {
        let service = CodexService()
        let error = CodexServiceError.invalidInput("WebSocket closed during connect (4003)")

        XCTAssertTrue(service.isRetryableSavedSessionConnectError(error))
        XCTAssertEqual(
            service.userFacingConnectFailureMessage(error),
            "Another Outpost connection took over."
        )
    }

    func testMobileReplacementCloseKeepsSavedPairingAndRetriesReconnect() {
        let service = CodexService()
        let sessionID = "session-\(UUID().uuidString)"
        let relayURL = "wss://relay.test/relay"
        service.relaySessionId = sessionID
        service.relayUrl = relayURL
        service.isConnected = true
        service.isInitialized = true
        service.setForegroundState(true)

        service.handleReceiveError(
            CodexServiceError.disconnected,
            relayCloseCode: .privateCode(4003)
        )

        XCTAssertFalse(service.isConnected)
        XCTAssertFalse(service.isInitialized)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(
            service.connectionRecoveryState,
            .retrying(attempt: 0, message: "Reconnecting...")
        )
        XCTAssertEqual(service.relaySessionId, sessionID)
        XCTAssertEqual(service.relayUrl, relayURL)
        XCTAssertNil(service.lastErrorMessage)
    }

    func testManualWebSocketClosePayloadPreservesRetryableRelayCode() {
        let service = CodexService()
        let closeCode = service.relayCloseCode(
            fromManualWebSocketClosePayload: Data([0x0F, 0xA2])
        )

        XCTAssertEqual(service.relayCloseCodeRawValue(closeCode), 4002)
    }

    func testManualWebSocketCloseFrameUsesRetryableRelayRecovery() async throws {
        let service = CodexService()
        let connection = NWConnection(
            host: NWEndpoint.Host("localhost"),
            port: NWEndpoint.Port(rawValue: 80)!,
            using: NWParameters(tls: nil, tcp: NWProtocolTCP.Options())
        )
        service.relaySessionId = "session-\(UUID().uuidString)"
        service.relayUrl = "ws://mac.local/relay"
        service.isConnected = true
        service.isInitialized = true
        service.setForegroundState(true)
        service.manualWebSocketReadBuffer = Data([0x88, 0x02, 0x0F, 0xA2])

        let didHandleClose = try await service.drainManualWebSocketFrames(on: connection)

        XCTAssertTrue(didHandleClose)
        XCTAssertFalse(service.isConnected)
        XCTAssertFalse(service.isInitialized)
        XCTAssertTrue(service.shouldAutoReconnectOnForeground)
        XCTAssertEqual(service.connectionRecoveryState, .retrying(attempt: 0, message: "Reconnecting..."))
        XCTAssertNil(service.lastErrorMessage)
    }

    func testLanAddressStillRequiresLocalNetworkAuthorization() {
        let service = CodexService()
        let url = URL(string: "ws://192.168.1.31:9000/relay/session")!

        XCTAssertTrue(service.requiresLocalNetworkAuthorization(for: url))
        XCTAssertTrue(service.prefersDirectRelayTransport(for: url))
    }

    func testTailscaleAddressPrefersDirectRelayTransportWithoutLocalNetworkPrompt() {
        let service = CodexService()
        let url = URL(string: "ws://100.122.27.82:9000/relay/session")!

        XCTAssertTrue(service.prefersDirectRelayTransport(for: url))
        XCTAssertFalse(service.requiresLocalNetworkAuthorization(for: url))
    }

    func testTailscaleMagicDNSHostPrefersDirectRelayTransportWithoutLocalNetworkPrompt() {
        let service = CodexService()
        let url = URL(string: "ws://my-mac.tail-scale.ts.net:9000/relay/session")!

        XCTAssertTrue(service.prefersDirectRelayTransport(for: url))
        XCTAssertFalse(service.requiresLocalNetworkAuthorization(for: url))
    }

    func testDirectRelaySocketTimeoutRemainsRetryable() {
        let service = CodexService()
        let error = CodexServiceError.invalidInput(
            "Connection timed out after 12s while opening the direct relay socket."
        )

        XCTAssertTrue(service.isRecoverableTransientConnectionError(error))
        XCTAssertEqual(
            service.userFacingConnectFailureMessage(error),
            "Connection timed out. Check server/network."
        )
    }

    func testPrepareForConnectionAttemptPreservesFreshQRHandshakeState() async {
        let service = CodexService()
        let payload = CodexPairingQRPayload(
            v: codexPairingQRVersion,
            relay: "ws://100.122.27.82:9000/relay",
            sessionId: "session-123",
            macDeviceId: "mac-123",
            macIdentityPublicKey: Data(repeating: 1, count: 32).base64EncodedString(),
            expiresAt: 1_800_000_000_000
        )

        service.rememberRelayPairing(payload)
        XCTAssertEqual(service.secureConnectionState, .handshaking)

        await service.prepareForConnectionAttempt(preserveReconnectIntent: true)

        XCTAssertEqual(service.secureConnectionState, .handshaking)
    }

    func testPrepareForConnectionAttemptKeepsThreadStateWhenSocketAlreadyDropped() async {
        let service = CodexService()
        let threadID = "thread-\(UUID().uuidString)"
        let turnID = "turn-\(UUID().uuidString)"

        service.activeTurnIdByThread[threadID] = turnID
        service.runningThreadIDs.insert(threadID)
        service.bufferedSecureControlMessages["secureError"] = ["{\"kind\":\"secureError\",\"message\":\"stale\"}"]

        await service.prepareForConnectionAttempt(preserveReconnectIntent: true)

        XCTAssertEqual(service.activeTurnID(for: threadID), turnID)
        XCTAssertEqual(service.threadRunBadgeState(for: threadID), .running)
        XCTAssertTrue(service.bufferedSecureControlMessages.isEmpty)
    }
}
