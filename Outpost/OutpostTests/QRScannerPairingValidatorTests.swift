// Modified by Michael Tyson for Outpost.
// FILE: QRScannerPairingValidatorTests.swift
// Purpose: Verifies scanned and pasted pairing payloads validate before the user retries pairing.
// Layer: Unit Test
// Exports: QRScannerPairingValidatorTests
// Depends on: XCTest, Outpost

import XCTest
@testable import Outpost

final class QRScannerPairingValidatorTests: XCTestCase {
    func testVersionMismatchRequiresBridgeUpdateBeforeScanning() {
        let result = validatePairingQRCode(
            pairingQRCode(
                v: codexPairingQRVersion + 1,
                expiresAt: 1_900_000_000_000
            )
        )

        guard case .bridgeUpdateRequired(let prompt) = result else {
            return XCTFail("Expected a bridge update prompt for mismatched QR versions.")
        }

        XCTAssertEqual(prompt.title, "Update Outpost on your Mac before scanning")
        XCTAssertEqual(prompt.command, "npm install -g ./bridge")
        XCTAssertTrue(prompt.message.contains("different Outpost bridge version"))
    }

    func testLegacyBridgePayloadRequiresBridgeUpdateBeforeScanning() {
        let result = validatePairingQRCode("""
        {"relay":"wss://relay.example","sessionId":"session-123"}
        """)

        guard case .bridgeUpdateRequired(let prompt) = result else {
            return XCTFail("Expected a bridge update prompt for legacy pairing payloads.")
        }

        XCTAssertEqual(prompt.command, "npm install -g ./bridge")
        XCTAssertTrue(prompt.message.contains("older Outpost bridge"))
    }

    func testValidPayloadReturnsSuccess() {
        let result = validatePairingQRCode(
            pairingQRCode(
                v: codexPairingQRVersion,
                expiresAt: 1_900_000_000_000
            ),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )

        guard case .success(let payload) = result else {
            return XCTFail("Expected a valid payload.")
        }

        XCTAssertEqual(payload.sessionId, "session-123")
        XCTAssertEqual(payload.relay, "wss://relay.example")
    }

    func testPasteablePairingCodeReturnsSuccess() {
        let json = pairingQRCode(
            v: codexPairingQRVersion,
            expiresAt: 1_900_000_000_000
        )
        let encoded = Data(json.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let result = validatePairingQRCode(
            "RMX1:\(encoded)",
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )

        guard case .success(let payload) = result else {
            return XCTFail("Expected a valid pasted pairing code.")
        }

        XCTAssertEqual(payload.macDeviceId, "mac-123")
        XCTAssertEqual(payload.macIdentityPublicKey, "pub-key")
    }

    func testShortPairingCodeReturnsLookupRequest() {
        let result = validatePairingQRCode("ab23-cd34ef")

        guard case .shortCode(let code) = result else {
            return XCTFail("Expected a short pairing code lookup.")
        }

        XCTAssertEqual(code, "AB23CD34EF")
    }

    func testExpiredPayloadReturnsScanError() {
        let result = validatePairingQRCode(
            pairingQRCode(
                v: codexPairingQRVersion,
                expiresAt: 1_700_000_000_000
            ),
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )

        guard case .scanError(let message) = result else {
            return XCTFail("Expected an expiry error.")
        }

        XCTAssertEqual(message, "This pairing code has expired. Generate a new one from the Mac bridge.")
    }

    private func pairingQRCode(
        v: Int,
        expiresAt: Int64
    ) -> String {
        """
        {"v":\(v),"relay":"wss://relay.example","sessionId":"session-123","macDeviceId":"mac-123","macIdentityPublicKey":"pub-key","expiresAt":\(expiresAt)}
        """
    }
}

extension QRScannerPairingValidatorTests {
    @MainActor
    func testHomeInvitationNeedsNoRelayAndRejectsMixedOrExpiredCodes() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID().uuidString
        let payload: [String: Any] = [
            "v": 3, "macDeviceId": UUID().uuidString, "invitationId": id,
            "secret": Data(repeating: 1, count: 32).base64EncodedString(),
            "macIdentityPublicKey": Data(repeating: 2, count: 32).base64EncodedString(),
            "expiresAt": 1_800_000_001_000
        ]
        func code(_ changes: [String: Any] = [:]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: payload.merging(changes) { _, new in new })
            return String(decoding: data, as: UTF8.self)
        }
        guard case .home(let invitation) = validatePairingQRCode(try code(), now: now) else {
            return XCTFail("Expected a discovery-only invitation.")
        }
        XCTAssertEqual(invitation.invitationId, id)
        let remote: [String: Any] = ["host": "192.0.2.5", "port": 9000, "provider": "wireguard"]
        guard case .home(let dual) = validatePairingQRCode(try code(["remote": remote]), now: now) else {
            return XCTFail("Expected one invitation usable over either route.")
        }
        XCTAssertEqual(dual.remote?.label, "WireGuard")
        for host in ["127.0.0.1", "192.0.2.5/path", "user@192.0.2.5", "192.0.2.5?secret", "0.0.0.0"] {
            var malformed = remote
            malformed["host"] = host
            guard case .scanError = validatePairingQRCode(try code(["remote": malformed]), now: now) else {
                return XCTFail("Accepted an invalid remote endpoint.")
            }
        }
        let invalid: [[String: Any]] = [
            ["relay": "ws://localhost"], ["sessionId": "unexpected"], ["secret": "bad"],
            ["invitationId": "bad"], ["expiresAt": 1_800_000_000_000]
        ]
        for changes in invalid {
            guard case .scanError = validatePairingQRCode(try code(changes), now: now) else {
                return XCTFail("Accepted an invalid home code.")
            }
        }
    }
}
