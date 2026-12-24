// FILE: CodexService+RouteSecureTransport.swift
// Purpose: Trusted direct-route preparation and path-A secure promotion.
// Layer: Service

import CryptoKit
import Foundation
import Network
import Security

final class PreparedRoute: @unchecked Sendable {
    enum Phase { case prepared, promoting, consumed, cancelled }

    let id: UUID
    fileprivate let serviceID: ObjectIdentifier
    fileprivate let trustGeneration: UInt64
    fileprivate let mac: CodexTrustedMacRecord
    fileprivate let alias: String
    fileprivate let registration: String
    fileprivate let verifiedOwner: String
    fileprivate let challenge: String
    fileprivate let socket: OutpostRouteSocket
    fileprivate let serverHello: SecureServerHello
    fileprivate let invitation: HomePairingInvitation?
    fileprivate var awaitingEnrollmentResult = false
    private(set) var enrollmentSubmitted = false
    fileprivate func markSubmitted() { enrollmentSubmitted = true }
    fileprivate var recoveringEnrollment = false
    fileprivate let transcript: Data
    fileprivate let ephemeralKey: Curve25519.KeyAgreement.PrivateKey
    fileprivate let phoneIdentity: CodexPhoneIdentityState
    fileprivate let session: CodexSecureSession
    private let lock = NSLock()
    private var phase: Phase = .prepared

    fileprivate init(
        id: UUID = UUID(), serviceID: ObjectIdentifier, trustGeneration: UInt64,
        mac: CodexTrustedMacRecord, alias: String, registration: String,
        verifiedOwner: String, challenge: String, socket: OutpostRouteSocket,
        serverHello: SecureServerHello, transcript: Data, invitation: HomePairingInvitation?,
        ephemeralKey: Curve25519.KeyAgreement.PrivateKey,
        phoneIdentity: CodexPhoneIdentityState, session: CodexSecureSession
    ) {
        self.id = id; self.serviceID = serviceID; self.trustGeneration = trustGeneration
        self.mac = mac; self.alias = alias; self.registration = registration
        self.verifiedOwner = verifiedOwner; self.challenge = challenge; self.socket = socket
        self.serverHello = serverHello; self.transcript = transcript; self.ephemeralKey = ephemeralKey
        self.phoneIdentity = phoneIdentity; self.session = session
        self.invitation = invitation
    }

    func cancel() {
        let close = lock.withRouteLock { () -> Bool in
            guard phase != .cancelled, phase != .consumed else { return false }
            phase = .cancelled
            return true
        }
        if close { socket.cancel() }
    }

    fileprivate func beginPromotion() throws {
        try lock.withRouteLock {
            guard phase == .prepared else {
                throw CodexSecureTransportError.invalidHandshake("This direct route is no longer available.")
            }
            phase = .promoting
        }
    }

    fileprivate func consume() { lock.withRouteLock { phase = .consumed } }
}

extension CodexService {
    func validateHomeInvitation(_ invitation: HomePairingInvitation) throws {
        try invitation.validate()
        if let known = trustedMacRegistry.records[invitation.macDeviceId],
           known.macIdentityPublicKey != invitation.macIdentityPublicKey {
            throw CodexSecureTransportError.invalidQR("This Mac’s identity has changed. Check the pairing on your Mac.")
        }
    }

    func prepareRoute(endpoint: NWEndpoint, mac: CodexTrustedMacRecord,
                      invitation: HomePairingInvitation? = nil,
                      remote: ManagedRemote? = nil, recovering previous: PreparedRoute? = nil) async throws -> PreparedRoute {
        let initialGeneration = routeTrustGeneration
        let known = trustedMacRegistry.records[mac.macDeviceId]
        if let invitation {
            try validateHomeInvitation(invitation)
            guard invitation.macDeviceId == mac.macDeviceId,
                  invitation.macIdentityPublicKey == mac.macIdentityPublicKey else {
                throw CodexSecureTransportError.invalidQR("This Mac’s identity has changed. Check the pairing on your Mac.")
            }
        } else if let previous {
            guard previous.awaitingEnrollmentResult, previous.invitation != nil,
                  previous.serviceID == ObjectIdentifier(self), previous.trustGeneration == initialGeneration,
                  previous.mac.macDeviceId == mac.macDeviceId,
                  previous.mac.macIdentityPublicKey == mac.macIdentityPublicKey else { throw CancellationError() }
            previous.awaitingEnrollmentResult = false
        } else if known?.macIdentityPublicKey != mac.macIdentityPublicKey {
            throw CodexSecureTransportError.invalidHandshake("The direct route is not for the currently trusted device.")
        }

        if let remote {
            guard remote == (invitation?.remote ?? previous?.invitation?.remote ?? known?.managedRemote),
                  remote.endpoint == endpoint else { throw OutpostRouteSocketError.invalidUpgrade }
        }
        let socket = try OutpostRouteSocket(endpoint: endpoint,
            parameters: OutpostRouteDiscovery.parameters(remote: remote != nil), remote: remote)
        let preparationTimeout = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            socket.cancel()
        }
        defer { preparationTimeout.cancel() }
        do {
            try await socket.open()
            let fingerprint = codexFullSecureFingerprint(for: mac.macIdentityPublicKey)
            var verified: CodexRouteProof?
            for index in 0..<(isConnected ? 3 : 1) {
                if index > 0 { try await Task.sleep(nanoseconds: 1_500_000_000) }
                let challengeData = routeRandomBytes(count: 32)
                let challenge = challengeData.base64EncodedString()
                try await routeSend(CodexRouteProbe(fingerprint: fingerprint, challenge: challenge), on: socket)
                let proof = try await routeReceive(CodexRouteProof.self, kinds: ["proof"], on: socket)
                try verifyRouteProof(proof, challenge: challenge, challengeData: challengeData,
                                     fingerprint: fingerprint, macPublicKey: mac.macIdentityPublicKey)
                if let previous = verified, previous.alias != proof.alias || previous.owner != proof.owner
                    || previous.registration != proof.registration { throw OutpostRouteSocketError.invalidFrame }
                verified = proof
            }
            guard let proof = verified else { throw OutpostRouteSocketError.invalidFrame }
            let challenge = proof.challenge
            let phone = try codexPhoneIdentityStateFromSecureStore()
            let ephemeral = Curve25519.KeyAgreement.PrivateKey()
            let clientNonce = routeRandomBytes(count: 32)
            var hello = SecureClientHello(
                protocolVersion: codexSecureProtocolVersion,
                sessionId: proof.alias,
                handshakeMode: invitation == nil ? .trustedReconnect : .qrBootstrap,
                phoneDeviceId: phone.phoneDeviceId,
                phoneIdentityPublicKey: phone.phoneIdentityPublicKey,
                phoneEphemeralPublicKey: ephemeral.publicKey.rawRepresentation.base64EncodedString(),
                clientNonce: clientNonce.base64EncodedString()
            )
            hello.invitationId = invitation?.invitationId
            try await routeSend(hello, on: socket)
            let server: SecureServerHello = try await routeReceive(SecureServerHello.self, kinds: ["serverHello"], on: socket)
            let transcript = try verifyRouteServerHello(
                server, alias: proof.alias, mac: mac, hello: hello, clientNonce: clientNonce, expiry: invitation?.expiresAt ?? 0
            )
            let session = try makeProvisionalRouteSession(
                server: server, alias: proof.alias, mac: mac, phone: phone,
                ephemeral: ephemeral, transcript: transcript
            )
            let route = PreparedRoute(
                serviceID: ObjectIdentifier(self), trustGeneration: initialGeneration,
                mac: mac, alias: proof.alias, registration: proof.registration,
                verifiedOwner: proof.owner, challenge: challenge, socket: socket,
                serverHello: server, transcript: transcript, invitation: invitation, ephemeralKey: ephemeral,
                phoneIdentity: phone, session: session
            )
            route.recoveringEnrollment = previous != nil
            return route
        } catch {
            socket.cancel()
            throw error
        }
    }

    // The Mac may have committed trust just before the final response was lost.
    // Only retry a trusted handshake with the same verified Mac and phone identity.
    func completeHomeEnrollment(_ route: PreparedRoute, path: ManagedPath) async throws -> ManagedPath {
        do {
            try await commitDirectRoute(route, replacing: false)
            return path
        } catch {
            guard route.awaitingEnrollmentResult, route.trustGeneration == routeTrustGeneration,
                  !Task.isCancelled, isAppInForeground, !isConnected else { throw error }
            let recovery = try await verifiedManagedPath(route.mac, local: true, remote: route.invitation?.remote)
            guard isConnecting, !isConnected else { throw CancellationError() }
            let retry = try await prepareRoute(endpoint: recovery.endpoint, mac: route.mac,
                                               remote: recovery.remote, recovering: route)
            guard !Task.isCancelled, isAppInForeground, !isConnected,
                  retry.phoneIdentity.phoneIdentityPublicKey == route.phoneIdentity.phoneIdentityPublicKey else {
                retry.cancel()
                throw CancellationError()
            }
            try await commitDirectRoute(retry, replacing: false)
            return recovery
        }
    }

    func promoteRoute(_ route: PreparedRoute) async throws {
        guard route.serviceID == ObjectIdentifier(self),
              route.trustGeneration == routeTrustGeneration,
              route.invitation != nil || route.recoveringEnrollment || trustedMacRegistry.records[route.mac.macDeviceId]?.macIdentityPublicKey == route.mac.macIdentityPublicKey else {
            route.cancel()
            throw CodexSecureTransportError.invalidHandshake("The trusted device changed while preparing the direct route.")
        }
        try route.beginPromotion()
        // One monotonic budget covers authentication, atomic ownership swap and
        // verified resume. Closing the candidate unblocks whichever receive owns it.
        let promotionTimeout = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            route.cancel()
        }
        defer { promotionTimeout.cancel() }

        do {
            let privateKey = try Curve25519.Signing.PrivateKey(
                rawRepresentation: Data(base64EncodedOrEmpty: route.phoneIdentity.phoneIdentityPrivateKey)
            )
            let signature = try privateKey.signature(for: codexClientAuthTranscript(from: route.transcript))
            var auth = SecureClientAuth(
                sessionId: route.alias, phoneDeviceId: route.phoneIdentity.phoneDeviceId,
                keyEpoch: route.serverHello.keyEpoch, phoneSignature: signature.base64EncodedString()
            )
            auth.invitationProof = try route.invitation?.proof(for: route.transcript)
            try await routeSend(auth, on: route.socket)
            var session = route.session
            if let invitation = route.invitation {
                let request = try await routeReceiveEncryptedControl(on: route.socket, session: &session)
                try Task.checkCancellation()
                try invitation.validate()
                guard request.kind == "enrollmentChallenge", request.v == 1, request.alias == route.alias,
                      let challenge = request.challenge, Data(base64Encoded: challenge)?.count == 32,
                      route.trustGeneration == routeTrustGeneration, routePromotionID == route.id,
                      isAppInForeground else { throw OutpostRouteSocketError.invalidFrame }
                let response = CodexRouteControl(
                    kind: "enrollmentReady", v: 1, alias: route.alias, registration: nil, verifiedOwner: nil,
                    owner: nil, challenge: challenge, keyEpoch: nil, bridgeReplayEpoch: nil,
                    lastAppliedBridgeOutboundSeq: nil, effectiveReplayCursor: nil, replayDisposition: nil
                )
                route.markSubmitted()
                route.awaitingEnrollmentResult = true
                try await routeSendEncryptedControl(response, on: route.socket, session: &session)
                session.lastInboundBridgeOutboundSeq = 0
            }
            let ready = try await routeReceiveEncryptedControl(on: route.socket, session: &session)
            guard let promotedOwner = ready.owner, UUID(uuidString: promotedOwner) != nil,
                  promotedOwner != route.verifiedOwner else { throw OutpostRouteSocketError.invalidFrame }
            try validateRouteControl(
                ready, kind: "routeReady", route: route, promotedOwner: promotedOwner,
                authoritativeEpoch: nil
            )
            flushAppliedRouteEvents()
            let readyEpoch = ready.bridgeReplayEpoch ?? ""
            let resume = CodexRouteControl(
                kind: "routeResume", v: 1, alias: route.alias, registration: route.registration,
                verifiedOwner: route.verifiedOwner, owner: promotedOwner, challenge: route.challenge,
                keyEpoch: route.serverHello.keyEpoch,
                bridgeReplayEpoch: route.invitation == nil && !route.recoveringEnrollment ? lastAppliedBridgeReplayEpoch ?? "" : "",
                lastAppliedBridgeOutboundSeq: route.invitation == nil && !route.recoveringEnrollment ? lastAppliedBridgeOutboundSeq : 0,
                effectiveReplayCursor: nil, replayDisposition: nil, readyEpoch: readyEpoch,
                connectionVersion: route.mac.homeOnly == true ? 1 : nil,
                // Terminal access is negotiated separately from connection profile management.
                terminalVersion: 1
            )
            try await routeSendEncryptedControl(resume, on: route.socket, session: &session)
            let resumed = try await routeReceiveEncryptedControl(on: route.socket, session: &session)
            try validateRouteControl(
                resumed, kind: "routeResumed", route: route, promotedOwner: promotedOwner,
                authoritativeEpoch: readyEpoch
            )

            // The approval gate must be armed before the promoted reader can admit replay.
            try Task.checkCancellation()
            guard route.trustGeneration == routeTrustGeneration,
                  route.invitation != nil || route.recoveringEnrollment || currentTrustedMacRecord?.macDeviceId == route.mac.macDeviceId,
                  routePromotionID == route.id else { throw CancellationError() }
            if route.invitation != nil || route.recoveringEnrollment {
                route.awaitingEnrollmentResult = false
                try saveHomePairing(route.mac, displayName: route.serverHello.displayName, profile: resumed.profile)
            }
            installPromotedRoute(route, session: session, resumed: resumed)
            beginRouteApprovalRecovery()
            route.consume()
            startRouteReceiveLoop(route.socket, ownerID: route.id)
            if route.invitation != nil || route.recoveringEnrollment,
               isDirectWiFiSession, let remote = currentTrustedMacRecord?.managedRemote {
                checkRemote(remote)
            }
        } catch {
            route.cancel()
            throw error
        }
    }
}

private extension CodexService {
    func routeSend<T: Encodable>(_ value: T, on socket: OutpostRouteSocket) async throws {
        let data = try JSONEncoder().encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw CodexSecureTransportError.invalidHandshake("Unable to encode a direct route control.")
        }
        try await socket.send(text: text)
    }

    func routeReceive<T: Decodable>(_ type: T.Type, kinds: Set<String>, on socket: OutpostRouteSocket) async throws -> T {
        let text = try await socket.receiveText()
        guard text.utf8.count <= 16384 else { throw OutpostRouteSocketError.invalidFrame }
        guard let data = text.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data),
              let object = value.objectValue,
              let kind = object["kind"]?.stringValue,
              kinds.contains(kind),
              object["method"] == nil, object["payloadText"] == nil else {
            throw CodexSecureTransportError.invalidHandshake("The direct route sent an out-of-phase plaintext frame.")
        }
        return try JSONDecoder().decode(type, from: data)
    }

    func verifyRouteProof(
        _ proof: CodexRouteProof, challenge: String, challengeData: Data,
        fingerprint: String, macPublicKey: String
    ) throws {
        let rawMacKey = Data(base64EncodedOrEmpty: macPublicKey)
        guard proof.kind == "proof", proof.v == 1, proof.fingerprint == fingerprint,
              proof.challenge == challenge, UUID(uuidString: proof.alias) != nil,
              UUID(uuidString: proof.registration) != nil, UUID(uuidString: proof.owner) != nil,
              challengeData.count == 32, rawMacKey.count == 32 else {
            throw CodexSecureTransportError.invalidHandshake("The direct route proof did not match its challenge.")
        }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: rawMacKey)
        let signature = Data(base64EncodedOrEmpty: proof.signature)
        guard signature.count == 64, key.isValidSignature(
            signature,
            for: codexRouteProofTranscript(
                challenge: challengeData, alias: proof.alias,
                registration: proof.registration, owner: proof.owner
            )
        ) else {
            throw CodexSecureTransportError.invalidHandshake("The direct route proof signature was invalid.")
        }
    }

    func verifyRouteServerHello(
        _ server: SecureServerHello, alias: String, mac: CodexTrustedMacRecord,
        hello: SecureClientHello, clientNonce: Data, expiry: Int64
    ) throws -> Data {
        guard server.kind == "serverHello", server.protocolVersion == codexSecureProtocolVersion,
              server.sessionId == alias, server.handshakeMode == hello.handshakeMode,
              server.macDeviceId == mac.macDeviceId,
              server.macIdentityPublicKey == mac.macIdentityPublicKey,
              server.clientNonce == hello.clientNonce,
              server.expiresAtForTranscript == expiry else {
            throw CodexSecureTransportError.invalidHandshake("The direct route server hello did not match the trusted candidate.")
        }
        let serverNonce = Data(base64EncodedOrEmpty: server.serverNonce)
        guard serverNonce.count == 32 else {
            throw CodexSecureTransportError.invalidHandshake("The direct route server nonce was invalid.")
        }
        let transcript = codexSecureTranscriptBytes(
            sessionId: alias, protocolVersion: server.protocolVersion,
            handshakeMode: server.handshakeMode, keyEpoch: server.keyEpoch,
            macDeviceId: server.macDeviceId, phoneDeviceId: hello.phoneDeviceId,
            macIdentityPublicKey: server.macIdentityPublicKey,
            phoneIdentityPublicKey: hello.phoneIdentityPublicKey,
            macEphemeralPublicKey: server.macEphemeralPublicKey,
            phoneEphemeralPublicKey: hello.phoneEphemeralPublicKey,
            clientNonce: clientNonce, serverNonce: serverNonce,
            expiresAtForTranscript: server.expiresAtForTranscript
        )
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64EncodedOrEmpty: mac.macIdentityPublicKey))
        guard key.isValidSignature(Data(base64EncodedOrEmpty: server.macSignature), for: transcript) else {
            throw CodexSecureTransportError.invalidHandshake("The direct route server signature was invalid.")
        }
        return transcript
    }

    func makeProvisionalRouteSession(
        server: SecureServerHello, alias: String, mac: CodexTrustedMacRecord,
        phone: CodexPhoneIdentityState, ephemeral: Curve25519.KeyAgreement.PrivateKey,
        transcript: Data
    ) throws -> CodexSecureSession {
        let remote = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Data(base64EncodedOrEmpty: server.macEphemeralPublicKey)
        )
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: remote)
        let salt = Data(SHA256.hash(data: transcript))
        let prefix = "\(codexSecureHandshakeTag)|\(alias)|\(mac.macDeviceId)|\(phone.phoneDeviceId)|\(server.keyEpoch)"
        return CodexSecureSession(
            sessionId: alias, keyEpoch: server.keyEpoch, macDeviceId: mac.macDeviceId,
            macIdentityPublicKey: mac.macIdentityPublicKey,
            phoneToMacKey: secret.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: salt,
                sharedInfo: Data("\(prefix)|phoneToMac".utf8), outputByteCount: 32
            ),
            macToPhoneKey: secret.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: salt,
                sharedInfo: Data("\(prefix)|macToPhone".utf8), outputByteCount: 32
            ),
            lastInboundBridgeOutboundSeq: lastAppliedBridgeOutboundSeq,
            lastInboundCounter: -1, nextOutboundCounter: 0
        )
    }

    func routeReceiveEncryptedControl(
        on socket: OutpostRouteSocket, session: inout CodexSecureSession
    ) async throws -> CodexRouteControl {
        let text = try await socket.receiveText()
        guard text.utf8.count <= 16384 else { throw OutpostRouteSocketError.invalidFrame }
        let envelope = try JSONDecoder().decode(SecureEnvelope.self, from: Data(text.utf8))
        guard envelope.kind == "encryptedEnvelope", envelope.sessionId == session.sessionId,
              envelope.keyEpoch == session.keyEpoch, envelope.sender == "mac",
              envelope.counter == session.lastInboundCounter + 1 else {
            throw CodexSecureTransportError.invalidHandshake("The direct route encrypted control was out of sequence.")
        }
        let nonce = try AES.GCM.Nonce(data: codexSecureNonce(sender: "mac", counter: envelope.counter))
        let plaintext = try AES.GCM.open(
            AES.GCM.SealedBox(
                nonce: nonce, ciphertext: Data(base64EncodedOrEmpty: envelope.ciphertext),
                tag: Data(base64EncodedOrEmpty: envelope.tag)
            ), using: session.macToPhoneKey
        )
        let json = try JSONDecoder().decode(JSONValue.self, from: plaintext)
        guard let object = json.objectValue, object["routeControl"] != nil,
              object["payloadText"] == nil, object["bridgeOutboundSeq"] == nil else {
            throw CodexSecureTransportError.invalidHandshake("The direct route mixed control and application payloads.")
        }
        let payload = try JSONDecoder().decode(CodexRouteEncryptedPayload.self, from: plaintext)
        session.lastInboundCounter = envelope.counter
        return payload.routeControl
    }

    func routeSendEncryptedControl(
        _ control: CodexRouteControl, on socket: OutpostRouteSocket,
        session: inout CodexSecureSession
    ) async throws {
        let plaintext = try JSONEncoder().encode(CodexRouteEncryptedPayload(routeControl: control))
        let counter = session.nextOutboundCounter
        let nonce = try AES.GCM.Nonce(data: codexSecureNonce(sender: "iphone", counter: counter))
        let sealed = try AES.GCM.seal(plaintext, using: session.phoneToMacKey, nonce: nonce)
        try await routeSend(
            SecureEnvelope(
                kind: "encryptedEnvelope", v: codexSecureProtocolVersion,
                sessionId: session.sessionId, keyEpoch: session.keyEpoch,
                sender: "iphone", counter: counter,
                ciphertext: sealed.ciphertext.base64EncodedString(), tag: sealed.tag.base64EncodedString()
            ), on: socket
        )
        session.nextOutboundCounter += 1
    }

    func validateRouteControl(
        _ control: CodexRouteControl, kind: String, route: PreparedRoute,
        promotedOwner: String, authoritativeEpoch: String?
    ) throws {
        guard control.kind == kind, control.v == 1, control.alias == route.alias,
              control.registration == route.registration,
              control.verifiedOwner == route.verifiedOwner,
              control.owner == promotedOwner, control.challenge == route.challenge,
              control.keyEpoch == route.serverHello.keyEpoch,
              control.bridgeReplayEpoch?.isEmpty == false,
              control.bridgeReplayEpoch?.allSatisfy({ $0.isHexDigit }) == true else {
            throw CodexSecureTransportError.invalidHandshake("The direct route \(kind) control did not match its verified promotion.")
        }
        if let authoritativeEpoch, control.bridgeReplayEpoch != authoritativeEpoch {
            throw CodexSecureTransportError.invalidHandshake("The direct route replay epoch changed during promotion.")
        }
        if kind == "routeResumed" {
            guard let cursor = control.effectiveReplayCursor, cursor >= 0,
                  ["continue", "reset", "gap"].contains(control.replayDisposition ?? "") else {
                throw CodexSecureTransportError.invalidHandshake("The direct route resume disposition was invalid.")
            }
        }
    }

    func installPromotedRoute(
        _ route: PreparedRoute, session: CodexSecureSession, resumed: CodexRouteControl
    ) {
        // Detach callbacks before cancelling the incumbent: a delayed 4003/close must
        // not invalidate the authenticated winner.
        finishForegroundProbe()
        let oldConnection = webSocketConnection
        oldConnection?.stateUpdateHandler = nil
        webSocketConnection = nil
        let oldTask = webSocketTask
        webSocketTask = nil
        let oldSession = webSocketSession
        webSocketSession = nil
        webSocketSessionDelegate = nil
        oldConnection?.cancel()
        oldTask?.cancel(with: .goingAway, reason: nil)
        oldSession?.invalidateAndCancel()

        cancelConnectionCheck()
        routeRoundTripMilliseconds = nil
        lastRouteEchoAt = nil
        routeEchoChallenge = nil
        activeRouteSocket?.cancel()
        usesManualWebSocketTransport = false
        activeRouteSocket = route.socket
        activeRouteOwnerID = route.id
        managedTerminal.bind(route.id)
        pairedTerminals.reset()
        activeWireContext = CodexWireContext(kind: .route, sessionId: route.alias)
        secureSession = session
        pendingHandshake = nil
        secureConnectionState = .encrypted
        secureMacFingerprint = codexSecureFingerprint(for: route.mac.macIdentityPublicKey)
        isConnected = true
        lastErrorMessage = nil

        if let epoch = resumed.bridgeReplayEpoch, epoch != lastAppliedBridgeReplayEpoch {
            setBridgeReplayEpoch(to: epoch)
        }
        if resumed.replayDisposition == "reset", let cursor = resumed.effectiveReplayCursor {
            setBridgeOutboundReplayCursor(to: cursor)
            markReplayDiscontinuityForCanonicalRefresh()
        }
    }

    func routeRandomBytes(count: Int) -> Data {
        var data = Data(repeating: 0, count: count)
        _ = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        return data
    }
}

private extension NSLock {
    func withRouteLock<T>(_ body: () throws -> T) rethrows -> T {
        lock(); defer { unlock() }
        return try body()
    }
}

extension ManagedRemote {
    var endpoint: NWEndpoint? {
        guard valid, let ip = IPv4Address(host), let service = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: .ipv4(ip), port: service)
    }
}

extension CodexService {
    func handleManagedProfile(_ control: CodexRouteControl, session: CodexSecureSession) {
        guard control.v == 1, let profile = control.profile, profile.valid,
              secureSession?.sessionId == session.sessionId,
              var mac = currentTrustedMacRecord, mac.homeOnly == true,
              session.macDeviceId == mac.macDeviceId,
              session.macIdentityPublicKey == mac.macIdentityPublicKey,
              profile.revision > (mac.connectionProfile?.revision ?? -1) else { return }

        if control.kind == "connectionProposal" {
            guard activeRouteSocket?.remote == nil, let remote = profile.remote,
                  let changeID = control.changeID, UUID(uuidString: changeID) != nil else { return }
            cancelConnectionCheck()
            checkRemote(remote, changeID: changeID)
            return
        }
        guard control.kind == "connectionProfile" else { return }
        cancelConnectionCheck()
        let previous = mac.connectionProfile
        mac.connectionProfile = profile
        var registry = trustedMacRegistry
        registry.records[mac.macDeviceId] = mac
        do {
            try SecureStore.savePairingData(JSONEncoder().encode(registry), for: CodexSecureKeys.trustedMacRegistry)
            trustedMacRegistry = registry
            if activeRouteSocket?.remote != nil { routeCoordinator.observe(self) }
            if let remote = profile.remote, isDirectWiFiSession, isAppInForeground {
                checkRemote(remote)
            } else if previous != nil {
                connectionCheckMessage = profile.remote == nil ? "Remote access is off." : "Remote access updated."
            }
        } catch {
            connectionCheckMessage = "Unlock your iPhone and reconnect to save the new settings."
        }
    }

    func cancelConnectionCheck() {
        connectionCheckTask?.cancel()
        connectionCheckTask = nil
        checkingConnection = false
        connectionCheckMessage = nil
        remoteAvailable = nil
        connectionCheckedAt = nil
    }

    func checkRemote(_ remote: ManagedRemote, changeID: String? = nil) {
        guard !checkingConnection, let endpoint = remote.endpoint,
              let mac = currentTrustedMacRecord, isAppInForeground,
              changeID != nil || mac.managedRemote == remote else { return }
        let owner = activeRouteOwnerID
        let active = activeRouteSocket?.remote == remote
        checkingConnection = true
        connectionCheckMessage = nil
        let generation = routeTrustGeneration
        connectionCheckTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    checkingConnection = false
                    connectionCheckTask = nil
                }
            }
            do {
                if active {
                    // The heartbeat owns echo challenges. Wait for its next verified reply.
                    let started = Date()
                    for _ in 0..<70 {
                        try await Task.sleep(for: .milliseconds(100))
                        if (lastRouteEchoAt ?? .distantPast) >= started { break }
                    }
                    guard (lastRouteEchoAt ?? .distantPast) >= started, owner == activeRouteOwnerID else {
                        throw OutpostRouteSocketError.timedOut
                    }
                    connectionCheckedAt = Date()
                    remoteAvailable = true
                    connectionCheckMessage = "Your Mac replied over \(remote.label)."
                    return
                }
                let challenge = try await checkRouteProof(endpoint: endpoint, mac: mac, remote: remote, changeID: changeID)
                try Task.checkCancellation()
                guard owner == activeRouteOwnerID, generation == routeTrustGeneration,
                      isAppInForeground, currentTrustedMacRecord?.macDeviceId == mac.macDeviceId else { return }
                if let changeID {
                    guard let session = secureSession, session.macDeviceId == mac.macDeviceId,
                          let socket = activeRouteSocket, socket.remote == nil else { return }
                    let ack = CodexRouteControl(kind: "connectionCheck", v: 1, alias: nil, registration: nil,
                        verifiedOwner: nil, owner: nil, challenge: challenge, keyEpoch: nil, bridgeReplayEpoch: nil,
                        lastAppliedBridgeOutboundSeq: nil, effectiveReplayCursor: nil, replayDisposition: nil,
                        changeID: changeID)
                    let payload = try JSONEncoder().encode(CodexRouteEncryptedPayload(routeControl: ack))
                    socket.enqueueEcho(try encodeSecurePayload(payload, session: session))
                }
                if changeID == nil {
                    remoteAvailable = true
                    connectionCheckedAt = Date()
                    connectionCheckMessage = "Your Mac is reachable over \(remote.label)."
                }
            } catch {
                if !Task.isCancelled {
                    if changeID == nil {
                        remoteAvailable = false
                        connectionCheckedAt = Date()
                    }
                    connectionCheckMessage = "Couldn’t reach your Mac through \(remote.label)."
                }
            }
        }
    }

    // End the candidate after the signed challenge. No hello, promotion or replay traffic.
    func checkRouteProof(endpoint: NWEndpoint, mac: CodexTrustedMacRecord, remote: ManagedRemote?,
                         changeID: String? = nil) async throws -> String {
        let socket = try OutpostRouteSocket(endpoint: endpoint,
            parameters: OutpostRouteDiscovery.parameters(remote: remote != nil), remote: remote)
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            socket.cancel()
        }
        defer { timeout.cancel(); socket.cancel() }
        return try await withTaskCancellationHandler {
            try await socket.open()
            let fingerprint = codexFullSecureFingerprint(for: mac.macIdentityPublicKey)
            let bytes = routeRandomBytes(count: 32)
            let challenge = bytes.base64EncodedString()
            try await routeSend(CodexRouteProbe(fingerprint: fingerprint, challenge: challenge, changeID: changeID), on: socket)
            let proof = try await routeReceive(CodexRouteProof.self, kinds: ["proof"], on: socket)
            try verifyRouteProof(proof, challenge: challenge, challengeData: bytes,
                                 fingerprint: fingerprint, macPublicKey: mac.macIdentityPublicKey)
            return challenge
        } onCancel: { socket.cancel() }
    }
}
