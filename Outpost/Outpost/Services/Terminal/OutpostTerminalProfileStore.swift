// Modified by Michael Tyson for Outpost.
// FILE: OutpostTerminalProfileStore.swift
// Purpose: Persists the SSH terminal profile in Keychain-backed app storage.
// Layer: Service
// Exports: OutpostTerminalProfileStore
// Depends on: SecureStore, OutpostTerminalProfile

import Foundation
import Security

enum OutpostTerminalProfileStore {
    static func passwordAccount(for profile: OutpostTerminalProfile) -> String {
        let target = profile.normalizedForSave
        let user = Data(target.username.utf8).base64EncodedString()
        return "codex.terminal.sshPassword.\(user).\(target.host.lowercased()):\(target.port)"
    }

    static func password(for profile: OutpostTerminalProfile) -> String {
        SecureStore.readString(for: passwordAccount(for: profile)) ?? ""
    }

    static func savePassword(_ password: String, for profile: OutpostTerminalProfile) {
        SecureStore.writeString(
            password,
            for: passwordAccount(for: profile),
            accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
    }

    // Keeps host/key-path configuration with the same Keychain protection as pairing metadata.
    static func load() -> OutpostTerminalProfile {
        SecureStore.readCodable(OutpostTerminalProfile.self, for: CodexSecureKeys.terminalSSHProfile)
            ?? .empty
    }

    static func save(_ profile: OutpostTerminalProfile) {
        SecureStore.writeCodable(profile.normalizedForSave, for: CodexSecureKeys.terminalSSHProfile)
    }
}
