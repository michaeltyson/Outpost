// Modified by Michael Tyson for Outpost.
// FILE: OutpostNativeSSHTerminal.swift
// Purpose: Owns the phone-side SSH client and bridges raw TTY bytes to Ghostty.
// Layer: Service
// Exports: OutpostNativeSSHTerminal, OutpostNativeSSHTerminalError
// Depends on: Citadel, Crypto, Darwin, Foundation, NIOCore, NIOPosix

import CCryptoBoringSSL
import Citadel
import Combine
import Crypto
import Darwin
import Foundation
import NIO
import NIOCore
import NIOPosix
import NIOSSH

enum OutpostNativeSSHTerminalError: LocalizedError {
    case incompleteKey
    case needsPassphrase
    case encryptedKeyFailed
    case invalidRSAKey
    case missingPassword
    case passwordRejected
    case missingPrivateKey
    case hostKeyChanged
    case unsupportedPrivateKey(String)
    case sessionNotRunning

    var errorDescription: String? {
        switch self {
        case .incompleteKey:
            return "The private key is incomplete. Paste the entire key, including the matching BEGIN and END lines."
        case .needsPassphrase:
            return "This private key is encrypted. Enter its passphrase."
        case .encryptedKeyFailed:
            return "Couldn’t decrypt the private key. Check the passphrase and make sure the entire key was copied."
        case .invalidRSAKey:
            return "Couldn’t read this PEM key as RSA. Check the copied text and make sure it’s an RSA private key."
        case .missingPassword:
            return "Enter your SSH account password."
        case .passwordRejected:
            return "SSH login failed. Check the username and account password."
        case .missingPrivateKey:
            return "Paste your SSH private key before connecting."
        case .hostKeyChanged:
            return "The SSH host key changed. Check the host before reconnecting."
        case .unsupportedPrivateKey(let keyType):
            return "This SSH key type is not supported yet: \(keyType). Use an Ed25519 or RSA private key."
        case .sessionNotRunning:
            return "The SSH terminal is not running."
        }
    }

    // Converts low-level SSH/NIO failures into copy that tells the user what to check next.
    static func userFacingDescription(for error: Error) -> String {
        if let terminalError = error as? OutpostNativeSSHTerminalError,
           let description = terminalError.errorDescription {
            return description
        }
        if let sshError = error as? SSHClientError {
            return userFacingDescription(for: sshError)
        }
        if let channelError = error as? ChannelError {
            return userFacingDescription(for: channelError)
        }
        if let connectionError = error as? NIOConnectionError {
            return userFacingDescription(for: connectionError)
        }
        if let ioError = error as? IOError {
            return userFacingDescription(for: ioError)
        }
        if let localizedError = error as? LocalizedError,
           let description = localizedError.errorDescription {
            return description
        }

        let fallback = error.localizedDescription
        if fallback.contains("NIOCore.ChannelError") {
            return "SSH connection closed before the terminal was ready. Check that Remote Login is enabled on the Mac, the saved host/IP is still current, and the Mac is reachable from this network."
        }
        if fallback.contains("NIOPosix.NIOConnectionError") {
            return "SSH could not reach the Mac. Check that Remote Login is enabled, the saved host/IP and port are correct, and both devices are on a network that allows local SSH."
        }
        return fallback
    }

    private static func userFacingDescription(for error: SSHClientError) -> String {
        switch error {
        case .allAuthenticationOptionsFailed:
            return "SSH authentication failed. Check the username, private key, passphrase, and that the public key is still in ~/.ssh/authorized_keys on the Mac."
        case .unsupportedPrivateKeyAuthentication:
            return "The server doesn’t accept SSH keys for this user. Try Password instead."
        case .unsupportedPasswordAuthentication:
            return "The server doesn’t accept password login for this user. Try SSH Key instead."
        case .unsupportedHostBasedAuthentication:
            return "This SSH server requires host-based authentication, which Outpost terminal does not support."
        case .channelCreationFailed:
            return "SSH connected, but the terminal channel could not be opened. Check whether the Mac allows interactive login for this user."
        }
    }

    private static func userFacingDescription(for error: ChannelError) -> String {
        switch error {
        case .connectTimeout(_):
            return "SSH connection timed out. Check that the Mac is awake, Remote Login is enabled, and the saved host/IP and port are reachable from this network."
        case .eof, .inputClosed, .outputClosed, .ioOnClosedChannel, .alreadyClosed:
            return "SSH connection closed before the terminal was ready. Check that Remote Login is enabled on the Mac and retry. If this Mac was restored or reinstalled, reset the terminal host key first."
        case .connectPending:
            return "SSH is already connecting. Wait a moment and try again."
        default:
            return "SSH channel failed before the terminal was ready. Check the saved host/IP, port, Remote Login setting, and network reachability."
        }
    }

    private static func userFacingDescription(for error: NIOConnectionError) -> String {
        if error.dnsAError != nil || error.dnsAAAAError != nil {
            return "SSH could not resolve \(error.host). Check the saved hostname or use the Mac's current local IP address."
        }

        if let failedConnection = error.connectionErrors.first {
            if let ioError = failedConnection.error as? IOError {
                return userFacingDescription(for: ioError)
            }
            if let channelError = failedConnection.error as? ChannelError {
                return userFacingDescription(for: channelError)
            }
        }

        return "SSH could not reach \(error.host):\(error.port). Check that the Mac is awake, Remote Login is enabled, the saved host/IP is current, and the network allows local SSH."
    }

    private static func userFacingDescription(for error: IOError) -> String {
        switch error.errnoCode {
        case ECONNREFUSED:
            return "The Mac refused the SSH connection. Enable Remote Login on the Mac and confirm the terminal port is correct."
        case EHOSTUNREACH, ENETUNREACH:
            return "The Mac is not reachable from this network. Check that the iPhone and Mac are on the same network and that the saved host/IP is still current."
        case ETIMEDOUT:
            return "SSH connection timed out. Check that the Mac is awake, Remote Login is enabled, and the saved host/IP is still current."
        case ECONNRESET, ECONNABORTED, EPIPE:
            return "SSH connection was closed by the Mac or the network. Reopen the terminal after checking Remote Login and network reachability."
        default:
            return "SSH network error: \(error.localizedDescription)"
        }
    }
}

// The live renderer consumes each packet immediately. New or resumed surfaces
// can replay the same bounded Data held by the snapshot without diffing it.
@MainActor
final class OutpostTerminalOutput {
    enum Change {
        case append(Data)
        case clear
    }

    private(set) var history = Data()
    private let changes = PassthroughSubject<Change, Never>()

    func observe(_ receive: @escaping (Change) -> Void) -> AnyCancellable {
        changes.sink(receiveValue: receive)
    }

    func append(_ bytes: Data, history: Data) {
        self.history = history
        changes.send(.append(bytes))
    }

    func clear() {
        history = Data()
        changes.send(.clear)
    }
}

@MainActor
final class OutpostNativeSSHTerminal {
    let output = OutpostTerminalOutput()
    private var client: SSHClient?
    private var writer: TTYStdinWriter?
    private var sessionTask: Task<Void, Never>?
    // Guards shared state so late callbacks from an older SSH task cannot affect a new session.
    private var currentSessionId: UUID?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var isUserClosing = false

    var isRunning: Bool {
        sessionTask != nil
    }

    func open(
        profile: OutpostTerminalProfile,
        authenticationMethod: SSHAuthenticationMethod,
        cols: Int,
        rows: Int,
        onConnected: @escaping @MainActor (TTYStdinWriter) -> Void,
        onOutput: @escaping @MainActor (Data) -> Void,
        onFinished: @escaping @MainActor (Error?) -> Void
    ) async throws {
        let oldClient = client
        closeLocalState(markUserClosing: true)
        try? await oldClient?.close()
        isUserClosing = false
        let sessionId = UUID()
        try await withCheckedThrowingContinuation { continuation in
            currentSessionId = sessionId
            connectContinuation = continuation
            sessionTask = Task { [weak self] in
                var connectedClient: SSHClient?
                var shellFinished = false
                do {
                    let sshClient = try await SSHClient.connect(
                        host: profile.host,
                        port: profile.port,
                        authenticationMethod: authenticationMethod,
                        hostKeyValidator: .custom(OutpostSSHKnownHostValidator(
                            host: profile.host,
                            port: profile.port
                        )),
                        reconnect: .never
                    )
                    connectedClient = sshClient
                    let shouldCloseClient = await MainActor.run { () -> Bool in
                        guard let self, self.isCurrentSession(sessionId) else {
                            return true
                        }
                        self.client = sshClient
                        return false
                    }
                    if shouldCloseClient {
                        try? await sshClient.close()
                        return
                    }

                    try await sshClient.withPTY(
                        .init(
                            wantReply: true,
                            term: "xterm-256color",
                            terminalCharacterWidth: max(cols, 1),
                            terminalRowHeight: max(rows, 1),
                            terminalPixelWidth: 0,
                            terminalPixelHeight: 0,
                            terminalModes: .init([.ECHO: 1])
                        )
                    ) { inbound, outbound in
                        try await outbound.changeSize(
                            cols: cols,
                            rows: rows,
                            pixelWidth: 0,
                            pixelHeight: 0
                        )
                        await MainActor.run {
                            guard let self, self.isCurrentSession(sessionId) else { return }
                            self.writer = outbound
                            onConnected(outbound)
                            self.resumeConnectContinuation(for: sessionId)
                        }

                        for try await output in inbound {
                            switch output {
                            case .stdout(let buffer), .stderr(let buffer):
                                let data = Data(buffer.readableBytesView)
                                await MainActor.run {
                                    guard self?.isCurrentSession(sessionId) == true else { return }
                                    onOutput(data)
                                }
                            }
                        }
                        shellFinished = true
                    }
                    try? await sshClient.close()

                    await MainActor.run {
                        guard let self, self.isCurrentSession(sessionId) else { return }
                        self.clearSessionReferences(for: sessionId)
                        onFinished(nil)
                    }
                } catch {
                    let error: Error = if profile.authentication == .password,
                                          let sshError = error as? SSHClientError,
                                          case .allAuthenticationOptionsFailed = sshError {
                        OutpostNativeSSHTerminalError.passwordRejected
                    } else {
                        error
                    }
                    if let connectedClient {
                        try? await connectedClient.close()
                    }
                    await MainActor.run {
                        guard let self, self.isCurrentSession(sessionId) else { return }
                        // Citadel closes the channel after the PTY stream ends. The Mac
                        // may already have closed it during logout.
                        let cleanExit = shellFinished && Self.isChannelClosure(error)
                        let wasUserClosing = self.isUserClosing || error is CancellationError
                        self.resumeConnectContinuation(for: sessionId, throwing: error)
                        self.clearSessionReferences(for: sessionId)
                        onFinished(wasUserClosing || cleanExit ? nil : error)
                    }
                }
            }
        }
    }

    func write(_ data: Data) async throws {
        guard let writer else {
            throw OutpostNativeSSHTerminalError.sessionNotRunning
        }
        var buffer = ByteBufferAllocator().buffer(capacity: data.count)
        buffer.writeBytes(data)
        try await writer.write(buffer)
    }

    func resize(cols: Int, rows: Int) async throws {
        guard let writer else { return }
        try await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
    }

    private static func isChannelClosure(_ error: Error) -> Bool {
        guard let error = error as? ChannelError else { return false }
        switch error {
        case .eof, .inputClosed, .outputClosed, .ioOnClosedChannel, .alreadyClosed:
            return true
        default:
            return false
        }
    }

    func close() async {
        let client = client
        closeLocalState(markUserClosing: true)
        try? await client?.close()
    }

    private func closeLocalState(markUserClosing: Bool = false) {
        isUserClosing = markUserClosing
        sessionTask?.cancel()
        sessionTask = nil
        currentSessionId = nil
        writer = nil
        client = nil
        if markUserClosing {
            resumeConnectContinuation()
        } else {
            resumeConnectContinuation(throwing: CancellationError())
        }
    }

    private func clearSessionReferences(for sessionId: UUID) {
        guard isCurrentSession(sessionId) else { return }
        sessionTask = nil
        currentSessionId = nil
        writer = nil
        client = nil
    }

    private func isCurrentSession(_ sessionId: UUID) -> Bool {
        currentSessionId == sessionId
    }

    private func resumeConnectContinuation(for sessionId: UUID) {
        guard isCurrentSession(sessionId) else { return }
        resumeConnectContinuation()
    }

    private func resumeConnectContinuation() {
        connectContinuation?.resume()
        connectContinuation = nil
    }

    private func resumeConnectContinuation(throwing error: Error) {
        connectContinuation?.resume(throwing: error)
        connectContinuation = nil
    }

    private func resumeConnectContinuation(for sessionId: UUID, throwing error: Error) {
        guard isCurrentSession(sessionId) else { return }
        resumeConnectContinuation(throwing: error)
    }

    // Clipboard sources can indent, reflow or escape PEM lines. Preserve legacy encryption headers.
    private static func normalizedPEM(_ key: String, label: String) throws -> String {
        let begin = "-----BEGIN \(label)-----"
        let end = "-----END \(label)-----"
        let text = key
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasSuffix(end) else { throw OutpostNativeSSHTerminalError.incompleteKey }
        let body = text.dropFirst(begin.count).dropLast(end.count)
        var lines = body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var headers = ""
        if lines.first?.hasPrefix("Proc-Type:") == true {
            guard lines.count >= 3, lines[1].hasPrefix("DEK-Info:") else {
                throw OutpostNativeSSHTerminalError.incompleteKey
            }
            headers = lines.prefix(2).joined(separator: "\n") + "\n\n"
            lines.removeFirst(2)
        }
        let payload = lines.joined().filter { !$0.isWhitespace }
        guard !payload.isEmpty, let data = Data(base64Encoded: payload) else {
            throw OutpostNativeSSHTerminalError.incompleteKey
        }
        let encoded = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "\(begin)\n\(headers)\(encoded)\n\(end)\n"
    }

    // Citadel only decodes OpenSSH containers. Use its BoringSSL dependency for PKCS#1 and PKCS#8.
    private static func rsaPrivateKey(pem: String, passphrase: String) throws -> Insecure.RSA.PrivateKey {
        let invalid = OutpostNativeSSHTerminalError.invalidRSAKey
        return try pem.withCString { bytes in
            guard let bio = CCryptoBoringSSL_BIO_new_mem_buf(bytes, pem.utf8.count) else { throw invalid }
            defer { CCryptoBoringSSL_BIO_free(bio) }

            // Always supply a callback so encrypted keys never prompt on stdin.
            let password = Array(passphrase.utf8)
            let rsa = password.withUnsafeBytes { buffer in
                var input = buffer
                return CCryptoBoringSSL_PEM_read_bio_RSAPrivateKey(bio, nil, { output, capacity, _, context in
                    guard let output, let context else { return -1 }
                    let input = context.load(as: UnsafeRawBufferPointer.self)
                    guard input.count <= capacity else { return -1 }
                    UnsafeMutableRawBufferPointer(start: output, count: Int(capacity)).copyMemory(from: input)
                    return Int32(input.count)
                }, &input)
            }
            guard let rsa else { throw invalid }
            defer { CCryptoBoringSSL_RSA_free(rsa) }
            guard CCryptoBoringSSL_RSA_check_key(rsa) == 1,
                  let n = CCryptoBoringSSL_BN_dup(CCryptoBoringSSL_RSA_get0_n(rsa)) else { throw invalid }
            // Citadel takes ownership of all three copies.
            guard let e = CCryptoBoringSSL_BN_dup(CCryptoBoringSSL_RSA_get0_e(rsa)) else {
                CCryptoBoringSSL_BN_free(n)
                throw invalid
            }
            guard let d = CCryptoBoringSSL_BN_dup(CCryptoBoringSSL_RSA_get0_d(rsa)) else {
                CCryptoBoringSSL_BN_free(n)
                CCryptoBoringSSL_BN_free(e)
                throw invalid
            }
            return Insecure.RSA.PrivateKey(privateExponent: d, publicExponent: e, modulus: n)
        }
    }

    static func authenticationMethod(
        username: String,
        privateKey: String,
        passphrase: String
    ) throws -> SSHAuthenticationMethod {
        let normalizedKey = privateKey
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedKey.isEmpty else {
            throw OutpostNativeSSHTerminalError.missingPrivateKey
        }

        if let label = ["RSA PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY"].first(where: {
            normalizedKey.hasPrefix("-----BEGIN \($0)-----")
        }) {
            let pem = try normalizedPEM(normalizedKey, label: label)
            let encrypted = label == "ENCRYPTED PRIVATE KEY" || pem.contains("Proc-Type:")
            if encrypted && passphrase.isEmpty {
                throw OutpostNativeSSHTerminalError.needsPassphrase
            }
            do {
                let key = try rsaPrivateKey(pem: pem, passphrase: passphrase)
                return .rsaSHA2(username: username, privateKey: key, includeSHA1Fallback: false)
            } catch where encrypted {
                throw OutpostNativeSSHTerminalError.encryptedKeyFailed
            }
        }

        let decryptionKey = passphrase.isEmpty ? nil : Data(passphrase.utf8)
        let keyType = try SSHKeyDetection.detectPrivateKeyType(from: normalizedKey)
        switch keyType {
        case .ed25519:
            let key = try Curve25519.Signing.PrivateKey(
                sshEd25519: normalizedKey,
                decryptionKey: decryptionKey
            )
            return .ed25519(username: username, privateKey: key)
        case .rsa:
            let key = try Insecure.RSA.PrivateKey(
                sshRsa: normalizedKey,
                decryptionKey: decryptionKey
            )
            return .rsaSHA2(username: username, privateKey: key, includeSHA1Fallback: false)
        default:
            throw OutpostNativeSSHTerminalError.unsupportedPrivateKey(keyType.description)
        }
    }
}

private struct OutpostSSHKnownHostValidator: NIOSSHClientServerAuthenticationDelegate, Sendable {
    let host: String
    let port: Int

    nonisolated init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    nonisolated func validateHostKey(
        hostKey: NIOSSHPublicKey,
        validationCompletePromise: EventLoopPromise<Void>
    ) {
        let currentHostKey = String(openSSHPublicKey: hostKey)
        if let storedHostKey = OutpostSSHKnownHostStore.load(host: host, port: port) {
            if storedHostKey == currentHostKey {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(OutpostNativeSSHTerminalError.hostKeyChanged)
            }
            return
        }

        OutpostSSHKnownHostStore.save(currentHostKey, host: host, port: port)
        validationCompletePromise.succeed(())
    }
}
