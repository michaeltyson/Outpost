// Serializes automatic direct connections with the existing saved-route reconnect loop.
import Foundation
import Network
import OSLog

// Only a failed probe before enrollment can offer the same code again.
struct PairingReachabilityError: LocalizedError {
    let hasVPN: Bool
    var errorDescription: String? {
        hasVPN ? "Check that Outpost is running on your Mac. Join the same network or connect your VPN."
            : "Check that Outpost is running on your Mac. Join the same network and allow Local Network access."
    }
}

// A successful promotion can still drop immediately. Retain the failure history
// until ten minutes after the retry window opens, even across reconnects.
struct DirectRouteBackoff {
    let macID: String
    private let seconds: Int
    private let retryAt: ContinuousClock.Instant

    init(macID: String, previous: Self?, now: ContinuousClock.Instant = .now) {
        self.macID = macID
        if let previous, previous.macID == macID, now < previous.retryAt.advanced(by: .seconds(600)) {
            seconds = min(previous.seconds * 2, 300)
        } else {
            seconds = 30
        }
        retryAt = now.advanced(by: .seconds(seconds))
    }

    func blocksUpgrade(to id: String, now: ContinuousClock.Instant = .now) -> Bool {
        macID == id && now < retryAt
    }
}

@MainActor
final class OutpostRouteCoordinator {
    private let discovery = OutpostRouteDiscovery()
    private var browsing = false
    private var endpoints: [NWEndpoint] = []
    private var upgrade: Task<Void, Never>?
    private var generation = UUID()
    private var nextCandidate = 0
    private var lastFailure: [NWEndpoint: ContinuousClock.Instant] = [:]
    private var prepared: PreparedRoute?

    private var activeEndpoint: NWEndpoint?

    private var backoff: DirectRouteBackoff?

    func allowUpgrade() {
        backoff = nil
        lastFailure.removeAll()
    }

    func connectedDirectly(to endpoint: NWEndpoint) {
        lastFailure[endpoint] = nil
        activeEndpoint = endpoint
    }

    func canRetry(_ endpoint: NWEndpoint, replacing: Bool = false) -> Bool {
        guard let failed = lastFailure[endpoint] else { return true }
        // Back off upgrades longer than recovery when the phone is offline.
        return failed.advanced(by: .seconds(replacing ? 30 : 2)) <= .now
    }

    func lostDirectRoute(macID: String?) {
        backoff = macID.map { DirectRouteBackoff(macID: $0, previous: backoff) }
        if let activeEndpoint { lastFailure[activeEndpoint] = .now }
        activeEndpoint = nil
        stop()
    }

    func stop() {
        generation = UUID()
        upgrade?.cancel()
        upgrade = nil
        prepared?.cancel()
        prepared = nil
        discovery.stop()
        endpoints = []
        browsing = false
    }

    func observe(_ service: CodexService) {
        guard service.routePromotionID == nil, !service.isRequestingWiFi else { return }
        guard service.canDiscoverDirectRoute, !service.isDirectWiFiSession else { stop(); return }
        // A new Wi-Fi network can be tried without waiting for the previous one.
        discovery.onWiFiUnavailable = { [weak self] in self?.allowUpgrade() }
        if !browsing {
            browsing = true
            discovery.start { [weak self, weak service] candidates in
                guard let self, let service else { return }
                if self.endpoints != candidates && !candidates.isEmpty && service.shouldAutoReconnectOnForeground {
                    service.routeWakeGeneration &+= 1
                }
                self.endpoints = candidates
                self.scheduleUpgrade(service)
            }
        }
        scheduleUpgrade(service)
    }

    private func scheduleUpgrade(_ service: CodexService) {
        guard upgrade == nil, service.isConnected, !service.isDirectWiFiSession, !endpoints.isEmpty else { return }
        let intent = generation
        upgrade = Task { [weak self, weak service] in
            guard let self, let service else { return }
            defer { if generation == intent { upgrade = nil } }
            while generation == intent && service.canDiscoverDirectRoute && service.isConnected && !service.isDirectWiFiSession {
                if !service.isConnecting, service.isInitialized, await connect(service, replacing: true) { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if endpoints.isEmpty { return }
            }
        }
    }

    func connect(_ service: CodexService, replacing: Bool) async -> Bool {
        guard !service.isRequestingWiFi, service.routePromotionID == nil,
              service.canDiscoverDirectRoute, let mac = service.currentTrustedMacRecord,
              !replacing || backoff?.blocksUpgrade(to: mac.macDeviceId) != true,
              service.isConnected == replacing, !service.isConnecting, !service.isDirectWiFiSession,
              !endpoints.isEmpty, prepared == nil else { return false }
        let intent = generation
        let candidates = endpoints.filter { canRetry($0, replacing: replacing) }
        guard !candidates.isEmpty else { return false }
        let endpoint = candidates[nextCandidate % candidates.count]
        nextCandidate &+= 1
        do {
            let candidate = try await service.prepareRoute(endpoint: endpoint, mac: mac)
            guard !Task.isCancelled, generation == intent, service.canDiscoverDirectRoute,
                  service.currentTrustedMacRecord?.macDeviceId == mac.macDeviceId,
                  !service.isConnecting, service.isConnected == replacing,
                  endpoints.contains(endpoint), replacing || service.shouldAutoReconnectOnForeground,
                  service.replayRecovery == nil, service.pendingRequests.isEmpty, service.routeWriteCount == 0 else {
                candidate.cancel()
                return false
            }
            prepared = candidate
            defer { if prepared === candidate { prepared = nil } }
            do {
                try await service.commitDirectRoute(candidate, replacing: replacing)
            } catch {
                // Authentication can retire the incumbent even if resume then fails.
                if replacing, generation == intent {
                    backoff = DirectRouteBackoff(macID: mac.macDeviceId, previous: backoff)
                }
                throw error
            }
            guard generation == intent else { return false }
            connectedDirectly(to: endpoint)
            discovery.stop()
            browsing = false
            endpoints = []
            return true
        } catch {
            guard generation == intent else { return false }
            lastFailure[endpoint] = .now
            if browsing {
                discovery.stop()
                browsing = false
                endpoints = []
                observe(service)
            }
            return false
        }
    }
}

extension CodexService {
    func setRouteAutomationEnabled(_ enabled: Bool) {
        guard routeAutomationEnabled != enabled else { return }
        routeAutomationEnabled = enabled
        if enabled { routeCoordinator.allowUpgrade() }
        defaults.set(enabled, forKey: Self.automaticWiFiDefaultsKey)
        if shouldAutoReconnectOnForeground { routeWakeGeneration &+= 1 }
        // Let an authenticated promotion finish. Cancelling after clientAuth can lose both routes.
        guard routePromotionID == nil else { return }
        if enabled && (isConnected || shouldAutoReconnectOnForeground) {
            routeCoordinator.observe(self)
        } else {
            routeCoordinator.stop()
        }
    }

    var isRouteSession: Bool { activeRouteSocket != nil }
    var isDirectWiFiSession: Bool { isRouteSession && activeRouteSocket?.remote == nil }
    var shouldUseDirectDiscovery: Bool {
        routeAutomationEnabled || currentTrustedMacRecord?.homeOnly == true
    }

    var canDiscoverDirectRoute: Bool {
        (routeAutomationEnabled || currentTrustedMacRecord?.managedRemote == nil) && shouldUseDirectDiscovery && isAppInForeground && !shouldForceQRBootstrapOnNextHandshake
            && (currentTrustedMacRecord?.homeOnly == true || supportsDirectRoute)
    }

    var supportsDirectRoute: Bool {
        guard let mac = currentTrustedMacRecord, mac.homeOnly != true,
              let saved = mac.relayURL ?? normalizedRelayURL else { return false }
        return URL(string: saved)?.scheme?.lowercased() == "ws"
    }

    // Race only signed probes. A single winner may begin the trust-changing exchange.
    func connectHome(_ mac: CodexTrustedMacRecord, invitation: HomePairingInvitation? = nil,
                     directOnly: Bool = false) async throws {
        guard !isConnecting, !isConnected, isAppInForeground else { throw CancellationError() }
        if let invitation { try validateHomeInvitation(invitation) }
        routeCoordinator.stop()
        isConnecting = true
        defer { isConnecting = false }
        let generation = routeTrustGeneration
        var remote = directOnly ? nil : invitation?.remote ?? mac.managedRemote
        var local = directOnly || invitation != nil || remote == nil || routeAutomationEnabled
        while local || remote != nil {
            let path: ManagedPath
            do {
                path = try await verifiedManagedPath(mac, local: local, remote: remote)
            } catch where invitation != nil && !(error is CancellationError) {
                throw PairingReachabilityError(hasVPN: invitation?.remote != nil)
            }
            guard isConnecting, generation == routeTrustGeneration, isAppInForeground,
                  !Task.isCancelled else { throw CancellationError() }
            if path.remote == nil { local = false } else { remote = nil }
            var prepared: PreparedRoute?
            do {
                let candidate = try await prepareRoute(endpoint: path.endpoint, mac: mac,
                    invitation: invitation, remote: path.remote)
                prepared = candidate
                guard isConnecting, generation == routeTrustGeneration, isAppInForeground,
                      !Task.isCancelled else {
                    candidate.cancel()
                    throw CancellationError()
                }
                let connected = try await completeHomeEnrollment(candidate, path: path)
                if connected.remote != nil {
                    routeCoordinator.observe(self)
                } else {
                    routeCoordinator.connectedDirectly(to: connected.endpoint)
                }
                return
            } catch {
                if error is CancellationError || prepared?.enrollmentSubmitted == true
                    || isConnected || (!local && remote == nil) { throw error }
                if let invitation { try validateHomeInvitation(invitation) }
            }
        }
    }

    // This one-time request leaves the preferred route unchanged. Retain the
    // VPN owner through LAN discovery, identity verification and stabilization.
    func connectOverWiFiOnce() async {
        guard !isRequestingWiFi, !isConnecting, !isDirectWiFiSession, routePromotionID == nil,
              let mac = currentTrustedMacRecord, mac.homeOnly == true else { return }
        isRequestingWiFi = true
        defer {
            isRequestingWiFi = false
            if isConnected && !isDirectWiFiSession { routeCoordinator.observe(self) }
        }
        cancelConnectionCheck()
        let owner = activeRouteOwnerID
        let generation = routeTrustGeneration
        routeCoordinator.stop()
        do {
            if !isConnected {
                try await connectHome(mac, directOnly: true)
                return
            }
            let path = try await verifiedManagedPath(mac, local: true, remote: nil)
            let route = try await prepareRoute(endpoint: path.endpoint, mac: mac)
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while !pendingRequests.isEmpty || routeWriteCount > 0 || replayRecovery != nil {
                guard !Task.isCancelled, owner == activeRouteOwnerID, generation == routeTrustGeneration,
                      isAppInForeground else { route.cancel(); return }
                guard ContinuousClock.now < deadline else {
                    route.cancel()
                    connectionCheckMessage = "Outpost is busy. Your current connection is still active. Try again shortly."
                    return
                }
                try? await Task.sleep(for: .milliseconds(75))
            }
            guard !Task.isCancelled, isAppInForeground, owner == activeRouteOwnerID,
                  isConnected, generation == routeTrustGeneration, routePromotionID == nil,
                  pendingRequests.isEmpty, routeWriteCount == 0, replayRecovery == nil else {
                route.cancel()
                throw CancellationError()
            }
            try await commitDirectRoute(route, replacing: true)
            routeCoordinator.connectedDirectly(to: path.endpoint)
        } catch {
            guard generation == routeTrustGeneration, !Task.isCancelled else { return }
            connectionCheckMessage = "Couldn’t switch to Wi-Fi. Check Local Network access and try again."
        }
    }

    func verifyHomeReachability(_ mac: CodexTrustedMacRecord) async throws {
        let path = try await verifiedManagedPath(mac, local: routeAutomationEnabled || mac.managedRemote == nil,
                                             remote: mac.managedRemote)
        // A signed probe identifies the Mac. Only its trusted hello confirms
        // this phone still has access. Never send clientAuth during preflight.
        let candidate = try await prepareRoute(endpoint: path.endpoint, mac: mac, remote: path.remote)
        candidate.cancel()
        try Task.checkCancellation()
    }

    struct ManagedPath: Sendable {
        let endpoint: NWEndpoint
        let remote: ManagedRemote?
    }

    func verifiedManagedPath(_ mac: CodexTrustedMacRecord, local: Bool,
                                     remote: ManagedRemote?) async throws -> ManagedPath {
        let generation = routeTrustGeneration
        let winner = await withTaskGroup(of: ManagedPath?.self, returning: ManagedPath?.self) { group in
            if local {
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    return try? await self.findVerifiedWiFi(mac, generation: generation, honorCooldown: remote != nil)
                }
            }
            if let remote, let endpoint = remote.endpoint {
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    do {
                        if local { try await Task.sleep(for: .milliseconds(450)) }
                        _ = try await self.checkRouteProof(endpoint: endpoint, mac: mac, remote: remote)
                        return ManagedPath(endpoint: endpoint, remote: remote)
                    } catch { return nil }
                }
            }
            for await candidate in group {
                if let candidate {
                    group.cancelAll()
                    return candidate
                }
            }
            return nil as ManagedPath?
        }
        try Task.checkCancellation()
        guard generation == routeTrustGeneration, isAppInForeground else { throw CancellationError() }
        guard let winner else {
            throw CodexSecureTransportError.secureError(remote == nil
                ? "Can’t reach your Mac. Check Wi-Fi and Local Network access, then try again."
                : "Can’t reach your Mac. Check that Outpost is running and your VPN is connected.")
        }
        return winner
    }

    private func findVerifiedWiFi(_ mac: CodexTrustedMacRecord, generation: UInt64, honorCooldown: Bool) async throws -> ManagedPath {
        let discovery = OutpostRouteDiscovery()
        var endpoints: [NWEndpoint] = []
        var tried = Set<NWEndpoint>()
        discovery.start { endpoints = $0 }
        defer { discovery.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard generation == routeTrustGeneration, isAppInForeground else { throw CancellationError() }
            guard let endpoint = endpoints.first(where: { !tried.contains($0) && (!honorCooldown || routeCoordinator.canRetry($0)) }) else {
                try await Task.sleep(for: .milliseconds(100))
                continue
            }
            tried.insert(endpoint)
            if (try? await checkRouteProof(endpoint: endpoint, mac: mac, remote: nil)) != nil {
                return ManagedPath(endpoint: endpoint, remote: nil)
            }
        }
        throw OutpostRouteSocketError.timedOut
    }

    func tryDirectRouteBeforeSavedReconnect() async -> Bool {
        if let mac = currentTrustedMacRecord, mac.managedRemote != nil, shouldAutoReconnectOnForeground {
            do {
                try await connectHome(mac)
                return true
            } catch { return false }
        }
        guard canDiscoverDirectRoute, shouldAutoReconnectOnForeground else { return false }
        routeCoordinator.observe(self)
        return await routeCoordinator.connect(self, replacing: false)
    }

    func commitDirectRoute(_ candidate: PreparedRoute, replacing: Bool) async throws {
        guard routePromotionID == nil, (!replacing || !voiceSession.blocksPromotion), !Task.isCancelled,
              isAppInForeground, isConnected == replacing else {
            candidate.cancel()
            throw CancellationError()
        }
        routePromotionID = candidate.id
        stopWebSocketKeepAliveLoop()
        do {
            try await promoteRoute(candidate)
            finishRoutePause(success: true)
            if !replacing {
                try await initializeSession()
                flushPendingReplayDiscontinuityHistoryRefresh()
            }
            guard activeRouteOwnerID == candidate.id else { throw CancellationError() }
            connectionRecoveryState = .idle
            shouldAutoReconnectOnForeground = false
            trustedReconnectFailureCount = 0
            resumedThreadIDs.removeAll()
            startWebSocketKeepAliveLoop()
            startSyncLoop()
            schedulePostConnectSyncPass()
            Task { [weak self] in await self?.recoverRouteApprovals() }
        } catch {
            guard routePromotionID == candidate.id || activeRouteOwnerID == candidate.id else { throw error }
            finishRoutePause(success: false)
            // Once clientAuth was sent the old owner cannot safely be assumed to exist.
            if isConnected {
                handleReceiveError(URLError(.networkConnectionLost))
            }
            throw error
        }
    }

    func finishRoutePause(success: Bool) {
        routePromotionID = nil
        let waiters = routeWaiters
        routeWaiters.removeAll()
        routePausedBytes = 0
        for waiter in waiters {
            if success { waiter.resume() } else { waiter.resume(throwing: CancellationError()) }
        }
    }
}

// Keep the usual two probes. A silent but viable path gets a bounded
// grace period for the same challenge, with no additional network traffic.
nonisolated enum RouteEchoPolicy {
    enum Path: String { case unavailable, changing, stable }

    // A path notification alone doesn't imply loss. Keep wake checks fast and
    // bound every extension to the original challenge, even across path changes.
    static func graceSleep(elapsed: Duration, path: Path, waking: Bool) -> Duration? {
        guard !waking, path != .unavailable else { return nil }
        let remaining = Duration.seconds(path == .stable ? 6 : 3) - elapsed
        guard remaining > .zero else { return nil }
        return min(remaining, .milliseconds(200))
    }
}

extension CodexService {
    // A matching encrypted echo proves the bridge received a fresh phone frame,
    // even if an active turn keeps producing output on a broken return path.
    func monitorDirectRoute(owner: UUID) async {
        while !Task.isCancelled, isAppInForeground, activeRouteOwnerID == owner {
            guard let session = secureSession, let socket = activeRouteSocket else { return }
            let busy = !pendingRequests.isEmpty || !runningThreadIDs.isEmpty
            let deadline = Duration.seconds(1)
            var maxTimerLag = Duration.zero
            let start = ContinuousClock.now
            let challenge = Data((0..<32).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
            routeEchoProbeID = foregroundProbeID ?? foregroundWakeID
            routeEchoChallenge = challenge
            let echo = CodexRouteControl(kind: "echo", v: 1, alias: nil, registration: nil,
                verifiedOwner: nil, owner: nil, challenge: challenge, keyEpoch: nil,
                bridgeReplayEpoch: nil, lastAppliedBridgeOutboundSeq: nil,
                effectiveReplayCursor: nil, replayDisposition: nil)
            do {
                let payload = try JSONEncoder().encode(CodexRouteEncryptedPayload(routeControl: echo))
                // A retry belongs to the same liveness check. Either reply
                // proves reachability until the second deadline. Re-encode
                // each write with the current session's next outbound counter.
                routeEchoStart = start
                for _ in 0..<2 {
                    guard let current = secureSession, current.keyEpoch == session.keyEpoch,
                          activeRouteSocket === socket else { return }
                    socket.enqueueEcho(try encodeSecurePayload(payload, session: current))
                    let due = ContinuousClock.now.advanced(by: deadline)
                    try await Task.sleep(for: deadline)
                    maxTimerLag = max(maxTimerLag, due.duration(to: .now))
                    guard activeRouteOwnerID == owner, !Task.isCancelled, isAppInForeground else { return }
                    if routeEchoChallenge != challenge { break }
                }
                if routeEchoChallenge == challenge {
                    let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Outpost", category: "Connection")
                    let route = isDirectWiFiSession ? "wifi" : "vpn"
                    let waking = routeEchoProbeID != nil
                    while routeEchoChallenge == challenge,
                          let delay = RouteEchoPolicy.graceSleep(elapsed: start.duration(to: .now),
                              path: socket.echoPath, waking: waking) {
                        let due = ContinuousClock.now.advanced(by: delay)
                        try await Task.sleep(for: delay)
                        maxTimerLag = max(maxTimerLag, due.duration(to: .now))
                        guard !Task.isCancelled, isAppInForeground, activeRouteOwnerID == owner,
                              activeRouteSocket === socket else { return }
                    }
                    let elapsed = String(describing: start.duration(to: .now))
                    let recovered = routeEchoChallenge != challenge
                    log.notice("Late echo route=\(route, privacy: .public) busy=\(busy) waking=\(waking) path=\(socket.echoPath.rawValue, privacy: .public) maxTimerLag=\(String(describing: maxTimerLag), privacy: .public) recovered=\(recovered) elapsed=\(elapsed, privacy: .public)")
                    guard recovered else {
                        handleReceiveError(URLError(.timedOut), routeReason: "Heartbeat timed out")
                        return
                    }
                }
                if busy { try await Task.sleep(for: .milliseconds(250)); continue }
                // Re-evaluate the shorter busy interval when a request starts during idle.
                for _ in 0..<4 {
                    try await Task.sleep(for: .seconds(1))
                    if checkingConnection || !pendingRequests.isEmpty || !runningThreadIDs.isEmpty { break }
                }
            } catch {
                if !Task.isCancelled, activeRouteOwnerID == owner {
                    handleReceiveError(error, routeReason: "Heartbeat interrupted")
                }
                return
            }
        }
    }
}
