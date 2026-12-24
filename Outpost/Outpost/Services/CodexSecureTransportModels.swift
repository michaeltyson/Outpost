// Modified by Michael Tyson for Outpost.
// FILE: CodexSecureTransportModels.swift
// Purpose: Defines the wire payloads, device trust records, and crypto helpers for Outpost E2EE.
// Layer: Service support
// Exports: Pairing/session models plus transcript, nonce, and key utility helpers
// Depends on: Foundation, CryptoKit

import CryptoKit
import Foundation

let codexSecureProtocolVersion = 2
let codexPairingQRVersion = 2
let codexSecureHandshakeTag = "remodex-e2ee-v1"
let codexSecureHandshakeLabel = "client-auth"
let codexSecureClockSkewToleranceSeconds: TimeInterval = 60
let codexTrustedSessionResolveTag = "remodex-trusted-session-resolve-v1"
let codexTrustedSessionResolveClockSkewToleranceSeconds: TimeInterval = 90

enum CodexSecureHandshakeMode: String, Codable, Sendable {
    case qrBootstrap = "qr_bootstrap"
    case trustedReconnect = "trusted_reconnect"
}

enum CodexSecureConnectionState: Equatable, Sendable {
    case notPaired
    case trustedMac
    case liveSessionUnresolved
    case handshaking
    case encrypted
    case reconnecting
    case rePairRequired
    case updateRequired
}

struct CodexPairingQRPayload: Codable, Sendable {
    let v: Int
    let relay: String
    let sessionId: String
    let macDeviceId: String
    let macIdentityPublicKey: String
    let expiresAt: Int64
    var displayName: String? = nil
}

struct ManagedRemote: Codable, Sendable, Equatable {
    enum Provider: String, Codable, Sendable { case wireguard, vpn, unknown }
    let host: String
    let port: UInt16
    let provider: Provider

    var label: String { provider == .wireguard ? "WireGuard" : provider == .vpn ? "VPN" : "Remote" }

    var valid: Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard port > 0, parts.count == 4, let first = UInt8(parts[0]),
              first > 0, first != 127, first < 224 else { return false }
        return parts.allSatisfy { part in UInt8(part).map { String($0) == part } ?? false }
    }
}

struct ManagedConnectionProfile: Codable, Sendable, Equatable {
    let version: Int
    let revision: Int
    let direct: Bool
    let remote: ManagedRemote?

    var valid: Bool {
        version == 1 && direct && (0...9_007_199_254_740_991).contains(revision)
            && (remote == nil || (revision > 0 && remote?.valid == true))
    }
}

struct HomePairingInvitation: Decodable, Sendable {
    let v: Int
    let macDeviceId: String
    let macIdentityPublicKey: String
    let invitationId: String
    let secret: String
    let expiresAt: Int64
    var remote: ManagedRemote? = nil

    func validate(now: Date = Date()) throws {
        guard v == 3, remote?.valid != false, UUID(uuidString: macDeviceId) != nil, UUID(uuidString: invitationId) != nil,
              [macIdentityPublicKey, secret].allSatisfy({ text in
                  guard let bytes = Data(base64Encoded: text) else { return false }
                  return bytes.count == 32 && bytes.base64EncodedString() == text
              }) else {
            throw CodexSecureTransportError.invalidQR("Scan a new pairing code from Outpost on your Mac.")
        }
        guard Double(expiresAt) / 1000 > now.timeIntervalSince1970 else {
            throw CodexSecureTransportError.invalidQR("This code expired. Choose New Code on your Mac and scan again.")
        }
    }

    func proof(for transcript: Data) throws -> String {
        try validate()
        var data = Data("outpost-home-enrollment-v3\0".utf8)
        data.append(contentsOf: invitationId.utf8)
        data.append(transcript)
        let key = SymmetricKey(data: Data(base64EncodedOrEmpty: secret))
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: key)).base64EncodedString()
    }
}

struct CodexPhoneIdentityState: Codable, Sendable {
    let phoneDeviceId: String
    let phoneIdentityPrivateKey: String
    let phoneIdentityPublicKey: String
}

struct CodexTrustedMacRecord: Codable, Sendable {
    let macDeviceId: String
    let macIdentityPublicKey: String
    let lastPairedAt: Date
    var relayURL: String? = nil
    var displayName: String? = nil
    var savedConnectionName: String? = nil
    // Existing identity-only records use this key. Managed VPNs also use
    // identity-based discovery and never carry a legacy relay session URL.
    var homeOnly: Bool? = nil
    var connectionProfile: ManagedConnectionProfile? = nil
    var managedRemote: ManagedRemote? {
        guard homeOnly == true, connectionProfile?.valid == true else { return nil }
        return connectionProfile?.remote
    }
    var lastResolvedSessionId: String? = nil
    var lastResolvedAt: Date? = nil
    var lastUsedAt: Date? = nil
}

struct CodexTrustedMacRegistry: Codable, Sendable {
    var records: [String: CodexTrustedMacRecord]

    static let empty = CodexTrustedMacRegistry(records: [:])
}

struct SecureClientHello: Codable, Sendable {
    let kind: String
    let protocolVersion: Int
    let sessionId: String
    let handshakeMode: CodexSecureHandshakeMode
    let phoneDeviceId: String
    let phoneIdentityPublicKey: String
    let phoneEphemeralPublicKey: String
    let clientNonce: String
    var invitationId: String? = nil

    init(
        kind: String = "clientHello",
        protocolVersion: Int,
        sessionId: String,
        handshakeMode: CodexSecureHandshakeMode,
        phoneDeviceId: String,
        phoneIdentityPublicKey: String,
        phoneEphemeralPublicKey: String,
        clientNonce: String
    ) {
        self.kind = kind
        self.protocolVersion = protocolVersion
        self.sessionId = sessionId
        self.handshakeMode = handshakeMode
        self.phoneDeviceId = phoneDeviceId
        self.phoneIdentityPublicKey = phoneIdentityPublicKey
        self.phoneEphemeralPublicKey = phoneEphemeralPublicKey
        self.clientNonce = clientNonce
    }
}

struct SecureServerHello: Codable, Sendable {
    let kind: String
    let protocolVersion: Int
    let sessionId: String
    let handshakeMode: CodexSecureHandshakeMode
    let macDeviceId: String
    let macIdentityPublicKey: String
    let macEphemeralPublicKey: String
    let serverNonce: String
    let keyEpoch: Int
    let bridgeReplayEpoch: String?
    let expiresAtForTranscript: Int64
    let macSignature: String
    let clientNonce: String?
    var displayName: String? = nil
}

struct SecureClientAuth: Codable, Sendable {
    let kind: String
    let sessionId: String
    let phoneDeviceId: String
    let keyEpoch: Int
    let phoneSignature: String
    var invitationProof: String? = nil

    init(
        kind: String = "clientAuth",
        sessionId: String,
        phoneDeviceId: String,
        keyEpoch: Int,
        phoneSignature: String
    ) {
        self.kind = kind
        self.sessionId = sessionId
        self.phoneDeviceId = phoneDeviceId
        self.keyEpoch = keyEpoch
        self.phoneSignature = phoneSignature
    }
}

struct SecureReadyMessage: Codable, Sendable {
    let kind: String
    let sessionId: String
    let keyEpoch: Int
    let macDeviceId: String
}

struct SecureResumeState: Codable, Sendable {
    let kind: String
    let sessionId: String
    let keyEpoch: Int
    let lastAppliedBridgeOutboundSeq: Int
    let bridgeReplayEpoch: String?

    init(
        kind: String = "resumeState",
        sessionId: String,
        keyEpoch: Int,
        lastAppliedBridgeOutboundSeq: Int,
        bridgeReplayEpoch: String? = nil
    ) {
        self.kind = kind
        self.sessionId = sessionId
        self.keyEpoch = keyEpoch
        self.lastAppliedBridgeOutboundSeq = lastAppliedBridgeOutboundSeq
        self.bridgeReplayEpoch = bridgeReplayEpoch
    }
}

struct SecureErrorMessage: Codable, Sendable {
    let kind: String
    let code: String
    let message: String
}

struct SecureEnvelope: Codable, Sendable {
    let kind: String
    let v: Int
    let sessionId: String
    let keyEpoch: Int
    let sender: String
    let counter: Int
    let ciphertext: String
    let tag: String
}

struct SecureApplicationPayload: Codable, Sendable {
    let bridgeOutboundSeq: Int?
    let payloadText: String
}

// Route sessions carry authenticated transport controls inside the same encrypted
// envelope as application payloads, but never in the same plaintext object.
struct CodexRouteEncryptedPayload: Codable, Sendable {
    let routeControl: CodexRouteControl
}

struct CodexRouteProbe: Encodable, Sendable {
    let kind = "probe"
    let v = 1
    let fingerprint: String
    let challenge: String
    var changeID: String? = nil
}

struct CodexRouteProof: Codable, Sendable {
    let kind: String
    let v: Int
    let fingerprint: String
    let challenge: String
    let alias: String
    let registration: String
    let owner: String
    let signature: String
}

struct CodexRouteControl: Codable, Sendable {
    let kind: String
    let v: Int
    let alias: String?
    let registration: String?
    let verifiedOwner: String?
    let owner: String?
    let challenge: String?
    let keyEpoch: Int?
    let bridgeReplayEpoch: String?
    let lastAppliedBridgeOutboundSeq: Int?
    let effectiveReplayCursor: Int?
    let replayDisposition: String?
    var readyEpoch: String?
    var connectionVersion: Int?
    var terminalVersion: Int?
    var profile: ManagedConnectionProfile?
    var changeID: String?
}

struct CodexWireContext: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case saved
        case route
    }

    let kind: Kind
    let sessionId: String
}

struct CodexSecureSession {
    let sessionId: String
    let keyEpoch: Int
    let macDeviceId: String
    let macIdentityPublicKey: String
    let phoneToMacKey: SymmetricKey
    let macToPhoneKey: SymmetricKey
    var lastInboundBridgeOutboundSeq: Int
    var lastInboundCounter: Int
    var nextOutboundCounter: Int
}

struct CodexTrustedSessionResolveRequest: Codable, Sendable {
    let macDeviceId: String
    let phoneDeviceId: String
    let phoneIdentityPublicKey: String
    let nonce: String
    let timestamp: Int64
    let signature: String
}

struct CodexTrustedSessionResolveResponse: Codable, Sendable {
    let ok: Bool
    let macDeviceId: String
    let macIdentityPublicKey: String
    let displayName: String?
    let sessionId: String
}

struct CodexPairingCodeResolveResponse: Codable, Sendable {
    let ok: Bool
    let v: Int
    let sessionId: String
    let macDeviceId: String
    let macIdentityPublicKey: String
    let expiresAt: Int64
    var displayName: String? = nil
}

struct CodexRelayErrorResponse: Codable, Sendable {
    let ok: Bool?
    let error: String?
    let code: String?
}

struct CodexPendingHandshake {
    let mode: CodexSecureHandshakeMode
    let transcriptBytes: Data
    let phoneEphemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey
    let phoneDeviceId: String
}

enum CodexSecureTransportError: LocalizedError {
    case invalidQR(String)
    case secureError(String)
    case incompatibleVersion(String)
    case invalidHandshake(String)
    case decryptFailed
    case timedOut(String)

    var errorDescription: String? {
        switch self {
        case .invalidQR(let message),
             .secureError(let message),
             .incompatibleVersion(let message),
             .invalidHandshake(let message),
             .timedOut(let message):
            return message
        case .decryptFailed:
            return "Unable to decrypt the secure Outpost payload."
        }
    }
}

func codexRouteProofTranscript(
    challenge: Data,
    alias: String,
    registration: String,
    owner: String
) -> Data {
    var data = Data()
    data.appendLengthPrefixedUTF8("outpost-route-proof-v1")
    data.appendLengthPrefixedUTF8("1")
    data.appendLengthPrefixedData(challenge)
    data.appendLengthPrefixedUTF8(alias)
    data.appendLengthPrefixedUTF8(registration)
    data.appendLengthPrefixedUTF8(owner)
    return data
}

func codexFullSecureFingerprint(for publicKeyBase64: String) -> String {
    SHA256.hash(data: Data(base64EncodedOrEmpty: publicKeyBase64))
        .map { String(format: "%02x", $0) }
        .joined()
}

enum CodexTrustedSessionResolveError: LocalizedError {
    case noTrustedMac
    case unsupportedRelay
    case macOffline(String)
    case rePairRequired(String)
    case invalidResponse(String)
    case network(String)

    var errorDescription: String? {
        switch self {
        case .noTrustedMac:
            return "No trusted device is available to reconnect."
        case .unsupportedRelay:
            return "This relay does not support trusted reconnect yet."
        case .macOffline(let message),
             .rePairRequired(let message),
             .invalidResponse(let message),
             .network(let message):
            return message
        }
    }
}

extension CodexSecureConnectionState {
    var statusLabel: String {
        switch self {
        case .notPaired:
            return "Not paired"
        case .trustedMac:
            return "Trusted Device"
        case .liveSessionUnresolved:
            return "Trusted Device ready"
        case .handshaking:
            return "Secure handshake in progress"
        case .encrypted:
            return "End-to-end encrypted"
        case .reconnecting:
            return "Reconnecting securely"
        case .rePairRequired:
            return "Re-pair required"
        case .updateRequired:
            return "Update required"
        }
    }
}

func codexTrustedSessionResolveTranscriptBytes(
    macDeviceId: String,
    phoneDeviceId: String,
    phoneIdentityPublicKey: String,
    nonce: String,
    timestamp: Int64
) -> Data {
    var data = Data()
    data.appendLengthPrefixedUTF8(codexTrustedSessionResolveTag)
    data.appendLengthPrefixedUTF8(macDeviceId)
    data.appendLengthPrefixedUTF8(phoneDeviceId)
    data.appendLengthPrefixedData(Data(base64EncodedOrEmpty: phoneIdentityPublicKey))
    data.appendLengthPrefixedUTF8(nonce)
    data.appendLengthPrefixedUTF8(String(timestamp))
    return data
}

// Builds the exact transcript bytes used by both signatures and HKDF salt.
func codexSecureTranscriptBytes(
    sessionId: String,
    protocolVersion: Int,
    handshakeMode: CodexSecureHandshakeMode,
    keyEpoch: Int,
    macDeviceId: String,
    phoneDeviceId: String,
    macIdentityPublicKey: String,
    phoneIdentityPublicKey: String,
    macEphemeralPublicKey: String,
    phoneEphemeralPublicKey: String,
    clientNonce: Data,
    serverNonce: Data,
    expiresAtForTranscript: Int64
) -> Data {
    var data = Data()
    data.appendLengthPrefixedUTF8(codexSecureHandshakeTag)
    data.appendLengthPrefixedUTF8(sessionId)
    data.appendLengthPrefixedUTF8(String(protocolVersion))
    data.appendLengthPrefixedUTF8(handshakeMode.rawValue)
    data.appendLengthPrefixedUTF8(String(keyEpoch))
    data.appendLengthPrefixedUTF8(macDeviceId)
    data.appendLengthPrefixedUTF8(phoneDeviceId)
    data.appendLengthPrefixedData(Data(base64EncodedOrEmpty: macIdentityPublicKey))
    data.appendLengthPrefixedData(Data(base64EncodedOrEmpty: phoneIdentityPublicKey))
    data.appendLengthPrefixedData(Data(base64EncodedOrEmpty: macEphemeralPublicKey))
    data.appendLengthPrefixedData(Data(base64EncodedOrEmpty: phoneEphemeralPublicKey))
    data.appendLengthPrefixedData(clientNonce)
    data.appendLengthPrefixedData(serverNonce)
    data.appendLengthPrefixedUTF8(String(expiresAtForTranscript))
    return data
}

// Keeps the client-auth signature domain-separated from the shared transcript signature.
func codexClientAuthTranscript(from transcriptBytes: Data) -> Data {
    var data = transcriptBytes
    data.appendLengthPrefixedUTF8(codexSecureHandshakeLabel)
    return data
}

// Derives the deterministic AES-GCM nonce from direction + counter.
func codexSecureNonce(sender: String, counter: Int) -> Data {
    var nonce = Data(repeating: 0, count: 12)
    nonce[0] = (sender == "mac") ? 1 : 2
    var remaining = UInt64(counter)
    for index in stride(from: 11, through: 1, by: -1) {
        nonce[index] = UInt8(remaining & 0xff)
        remaining >>= 8
    }
    return nonce
}

func codexSecureFingerprint(for publicKeyBase64: String) -> String {
    let digest = SHA256.hash(data: Data(base64EncodedOrEmpty: publicKeyBase64))
    return digest.compactMap { String(format: "%02x", $0) }.joined().prefix(12).uppercased()
}

func codexPhoneIdentityStateFromSecureStore() throws -> CodexPhoneIdentityState {
    let key = CodexSecureKeys.phoneIdentityState
    do {
        if let data = try SecureStore.readDataIfPresent(for: key) {
            return try JSONDecoder().decode(CodexPhoneIdentityState.self, from: data)
        }

        let privateKey = Curve25519.Signing.PrivateKey()
        let next = CodexPhoneIdentityState(
            phoneDeviceId: UUID().uuidString,
            phoneIdentityPrivateKey: privateKey.rawRepresentation.base64EncodedString(),
            phoneIdentityPublicKey: privateKey.publicKey.rawRepresentation.base64EncodedString()
        )
        // Another connection may win the race. Use only the identity saved in Keychain.
        SecureStore.addDataIfAbsent(try JSONEncoder().encode(next), for: key)
        if let saved: CodexPhoneIdentityState = SecureStore.readCodable(CodexPhoneIdentityState.self, for: key) {
            return saved
        }
    } catch {
        throw CodexSecureTransportError.secureError("Couldn’t read your pairing identity. Unlock your iPhone and try again.")
    }
    throw CodexSecureTransportError.secureError("Couldn’t save your pairing identity. Unlock your iPhone and try again.")
}

func codexTrustedMacRegistryFromSecureStore() -> CodexTrustedMacRegistry {
    SecureStore.readCodable(CodexTrustedMacRegistry.self, for: CodexSecureKeys.trustedMacRegistry)
    ?? .empty
}

extension Data {
    init(base64EncodedOrEmpty value: String) {
        self = Data(base64Encoded: value) ?? Data()
    }

    mutating func appendLengthPrefixedUTF8(_ value: String) {
        appendLengthPrefixedData(Data(value.utf8))
    }

    mutating func appendLengthPrefixedData(_ value: Data) {
        var length = UInt32(value.count).bigEndian
        append(Data(bytes: &length, count: MemoryLayout<UInt32>.size))
        append(value)
    }
}
