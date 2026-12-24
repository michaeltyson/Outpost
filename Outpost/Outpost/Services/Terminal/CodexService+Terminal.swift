// Modified by Michael Tyson for Outpost.
// FILE: CodexService+Terminal.swift
// Purpose: Starts and controls the on-device SSH terminal session.
// Layer: Service Extension
// Exports: CodexService terminal APIs
// Depends on: CodexService, OutpostNativeSSHTerminal, OutpostTerminalModels

import Citadel
import Foundation

extension CodexService {
    static let defaultTerminalId = "term-1"

    func terminalSnapshot(for terminalId: String) -> OutpostTerminalSnapshot {
        if terminalId == Self.defaultTerminalId, terminalSnapshotsById[terminalId] == nil {
            return terminalSnapshot
        }
        return terminalSnapshotsById[terminalId] ?? OutpostTerminalSnapshot.idleSnapshot(terminalId: terminalId)
    }

    func terminalOutput(for terminalId: String) -> OutpostTerminalOutput? {
        terminalId == Self.defaultTerminalId ? nativeSSHTerminal.output : nativeSSHTerminalsById[terminalId]?.output
    }

    func knownTerminalSnapshots() -> [OutpostTerminalSnapshot] {
        var snapshots = terminalSnapshotsById
        snapshots[Self.defaultTerminalId] = snapshots[Self.defaultTerminalId] ?? terminalSnapshot
        return snapshots.values.sorted { lhs, rhs in
            terminalSortIndex(lhs.terminalId) < terminalSortIndex(rhs.terminalId)
        }
    }

    func openTerminal(
        profile: OutpostTerminalProfile,
        cols: Int,
        rows: Int
    ) async throws {
        try await openTerminal(
            terminalId: Self.defaultTerminalId,
            profile: profile,
            cols: cols,
            rows: rows
        )
    }

    func openTerminal(
        terminalId: String,
        profile: OutpostTerminalProfile,
        cols: Int,
        rows: Int,
        credentials: (key: String, passphrase: String, password: String)? = nil,
        onCredentialsReady: () -> Void = {}
    ) async throws {
        let normalizedProfile = profile.normalizedForSave
        let passwordToSave = normalizedProfile.authentication == .password ? credentials?.password : nil
        let authentication: SSHAuthenticationMethod
        switch normalizedProfile.authentication {
        case .key:
            authentication = try OutpostNativeSSHTerminal.authenticationMethod(
                username: normalizedProfile.username,
                privateKey: credentials?.key ?? OutpostTerminalPrivateKeyStore.loadPrivateKey(),
                passphrase: credentials?.passphrase ?? OutpostTerminalPrivateKeyStore.loadPassphrase()
            )
            if let credentials {
                OutpostTerminalPrivateKeyStore.savePrivateKey(credentials.key)
                OutpostTerminalPrivateKeyStore.savePassphrase(credentials.passphrase)
            }
        case .password:
            let password = passwordToSave ?? OutpostTerminalProfileStore.password(for: normalizedProfile)
            guard !password.isEmpty else { throw OutpostNativeSSHTerminalError.missingPassword }
            authentication = .passwordBased(username: normalizedProfile.username, password: password)
        }
        onCredentialsReady()
        var profileForSave = normalizedProfile
        profileForSave.cwd = ""
        let instanceId = UUID().uuidString
        let terminal = nativeTerminal(for: terminalId)
        terminal.output.clear()
        terminalProfile = profileForSave
        OutpostTerminalProfileStore.save(profileForSave)
        setTerminalSnapshot(OutpostTerminalSnapshot(
            terminalId: terminalId,
            instanceId: instanceId,
            status: .starting,
            bufferData: Data(),
            cwd: normalizedProfile.cwd,
            cols: cols,
            rows: rows,
            errorMessage: nil,
            resizeSupported: true
        ), for: terminalId)

        do {
            try await terminal.open(
                profile: normalizedProfile,
                authenticationMethod: authentication,
                cols: cols,
                rows: rows,
                onConnected: { [weak self] _ in
                    guard let self else { return }
                    guard self.isCurrentTerminalInstance(instanceId, terminalId: terminalId) else { return }
                    if let passwordToSave {
                        OutpostTerminalProfileStore.savePassword(passwordToSave, for: normalizedProfile)
                    }
                    self.updateTerminalSnapshot(for: terminalId) { snapshot in
                        snapshot.status = .running
                        snapshot.errorMessage = nil
                        snapshot.resizeSupported = true
                    }
                    self.applyConnectedTerminalSizeAndDirectory(
                        instanceId: instanceId,
                        terminalId: terminalId,
                        cwd: normalizedProfile.cwd
                    )
                },
                onOutput: { [weak self] data in
                    guard let self, self.isCurrentTerminalInstance(instanceId, terminalId: terminalId) else { return }
                    var snapshot = self.terminalSnapshot(for: terminalId)
                    snapshot.appendOutput(data)
                    self.terminalOutput(for: terminalId)?.append(data, history: snapshot.bufferData)
                    self.setTerminalSnapshot(snapshot, for: terminalId)
                },
                onFinished: { [weak self] error in
                    guard let self else { return }
                    guard self.isCurrentTerminalInstance(instanceId, terminalId: terminalId) else { return }
                    if let error {
                        self.updateTerminalSnapshot(for: terminalId) { snapshot in
                            snapshot.status = .error
                            snapshot.errorMessage = self.terminalErrorText(error)
                        }
                    } else {
                        self.updateTerminalSnapshot(for: terminalId) { snapshot in
                            if snapshot.status == .running || snapshot.status == .starting {
                                snapshot.status = .exited
                            }
                        }
                    }
                }
            )
        } catch {
            if isCurrentTerminalInstance(instanceId, terminalId: terminalId) {
                updateTerminalSnapshot(for: terminalId) { snapshot in
                    snapshot.status = .error
                    snapshot.errorMessage = terminalErrorText(error)
                }
            }
            throw error
        }
    }

    func writeTerminalInput(_ data: Data) async throws {
        try await writeTerminalInput(data, terminalId: Self.defaultTerminalId)
    }

    func writeTerminalInput(_ data: Data, terminalId: String) async throws {
        guard !data.isEmpty else { return }
        try await nativeTerminal(for: terminalId).write(data)
    }

    func writeTerminalInput(_ text: String) async throws {
        try await writeTerminalInput(Data(text.utf8))
    }

    func resizeTerminal(cols: Int, rows: Int) async throws {
        try await resizeTerminal(terminalId: Self.defaultTerminalId, cols: cols, rows: rows)
    }

    func resizeTerminal(terminalId: String, cols: Int, rows: Int) async throws {
        updateTerminalSnapshot(for: terminalId) { snapshot in
            snapshot.cols = cols
            snapshot.rows = rows
        }
        guard terminalSnapshot(for: terminalId).status == .running else { return }
        try await nativeTerminal(for: terminalId).resize(cols: cols, rows: rows)
    }

    func clearTerminalBuffer() async throws {
        try await clearTerminalBuffer(terminalId: Self.defaultTerminalId)
    }

    func clearTerminalBuffer(terminalId: String) async throws {
        terminalOutput(for: terminalId)?.clear()
        updateTerminalSnapshot(for: terminalId) { snapshot in
            snapshot.bufferData = Data()
        }
    }

    func changeTerminalWorkingDirectory(_ cwd: String) async throws {
        try await changeTerminalWorkingDirectory(cwd, terminalId: Self.defaultTerminalId)
    }

    func changeTerminalWorkingDirectory(_ cwd: String, terminalId: String) async throws {
        let trimmedCWD = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCWD.isEmpty else { return }
        updateTerminalSnapshot(for: terminalId) { snapshot in
            snapshot.cwd = trimmedCWD
        }
        guard terminalSnapshot(for: terminalId).status == .running else { return }
        try await writeTerminalInput(
            Data(shellChangeDirectoryCommand(for: trimmedCWD).utf8),
            terminalId: terminalId
        )
    }

    func closeTerminal() async throws {
        try await closeTerminal(terminalId: Self.defaultTerminalId)
    }

    func closeTerminal(terminalId: String) async throws {
        await nativeTerminal(for: terminalId).close()
        updateTerminalSnapshot(for: terminalId) { snapshot in
            snapshot.status = .closed
            snapshot.errorMessage = nil
        }
    }

    func refreshTerminalSnapshot() async throws {
        // The native SSH session is already the source of truth; no bridge RPC is needed.
    }

    func handleTerminalEvent(_ paramsObject: IncomingParamsObject?) {
        // Kept for compatibility with older bridges that might still emit terminal/event.
    }

    private func sendInitialTerminalDirectoryCommandIfNeeded(_ cwd: String, terminalId: String) async {
        let trimmedCWD = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCWD.isEmpty else { return }
        try? await writeTerminalInput(
            Data(shellChangeDirectoryCommand(for: trimmedCWD).utf8),
            terminalId: terminalId
        )
    }

    private func applyConnectedTerminalSizeAndDirectory(instanceId: String, terminalId: String, cwd: String) {
        Task { @MainActor in
            guard isCurrentTerminalInstance(instanceId, terminalId: terminalId) else { return }
            // The surface may have measured its real grid while SSH was still connecting.
            let snapshot = terminalSnapshot(for: terminalId)
            try? await nativeTerminal(for: terminalId).resize(cols: snapshot.cols, rows: snapshot.rows)
            guard isCurrentTerminalInstance(instanceId, terminalId: terminalId) else { return }
            await sendInitialTerminalDirectoryCommandIfNeeded(cwd, terminalId: terminalId)
        }
    }

    private func isCurrentTerminalInstance(_ instanceId: String, terminalId: String) -> Bool {
        terminalSnapshot(for: terminalId).instanceId == instanceId
    }

    private func nativeTerminal(for terminalId: String) -> OutpostNativeSSHTerminal {
        if terminalId == Self.defaultTerminalId {
            return nativeSSHTerminal
        }
        if let terminal = nativeSSHTerminalsById[terminalId] {
            return terminal
        }
        let terminal = OutpostNativeSSHTerminal()
        nativeSSHTerminalsById[terminalId] = terminal
        return terminal
    }

    private func setTerminalSnapshot(_ snapshot: OutpostTerminalSnapshot, for terminalId: String) {
        terminalSnapshotsById[terminalId] = snapshot
        if terminalId == Self.defaultTerminalId {
            terminalSnapshot = snapshot
        }
    }

    private func updateTerminalSnapshot(
        for terminalId: String,
        mutate: (inout OutpostTerminalSnapshot) -> Void
    ) {
        var snapshot = terminalSnapshot(for: terminalId)
        mutate(&snapshot)
        setTerminalSnapshot(snapshot, for: terminalId)
    }

    private func terminalSortIndex(_ terminalId: String) -> Int {
        guard terminalId.hasPrefix("term-"),
              let value = Int(terminalId.dropFirst(5)) else {
            return Int.max
        }
        return value
    }

    private func shellChangeDirectoryCommand(for cwd: String) -> String {
        "cd \(shellSingleQuoted(cwd))\n"
    }

    private func shellSingleQuoted(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private func terminalErrorText(_ error: Error) -> String {
        OutpostNativeSSHTerminalError.userFacingDescription(for: error)
    }
}
