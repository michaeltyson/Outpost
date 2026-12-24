// Modified by Michael Tyson for Outpost.
// FILE: CodexComposerDraftPersistence.swift
// Purpose: Persists unsent per-thread composer drafts, including local image payloads.
// Layer: Service Persistence
// Exports: CodexComposerDraftPersistence
// Depends on: Foundation, CryptoKit, SecureStore, TurnComposerLocalDraft

import CryptoKit
import Foundation

nonisolated struct CodexComposerDraftPersistence<Value: Codable & Sendable> {
    let fileName: String
    let isEmpty: @Sendable (Value) -> Bool

    // Loads locally saved composer drafts. Corrupt or undecryptable stores safely fall back to empty.
    func load(macDeviceId: String? = nil, includeLegacyFallback: Bool = false) -> [String: Value] {
        for fileURL in storeURLs(macDeviceId: macDeviceId, includeLegacyFallback: includeLegacyFallback) {
            guard let data = try? Data(contentsOf: fileURL),
                  let decrypted = decryptPersistedPayload(data),
                  let value = try? JSONDecoder().decode([String: Value].self, from: decrypted) else {
                continue
            }

            return value.filter { !isEmpty($0.value) }
        }

        return [:]
    }

    // Saves the current non-empty draft map atomically.
    @discardableResult
    func save(_ value: [String: Value], macDeviceId: String? = nil) -> Bool {
        let sanitized = value.filter { !isEmpty($0.value) }
        let fileURL = storeURL(macDeviceId: macDeviceId)
        guard !sanitized.isEmpty else {
            try? FileManager.default.removeItem(at: fileURL)
            return !FileManager.default.fileExists(atPath: fileURL.path)
        }

        guard let plaintext = try? JSONEncoder().encode(sanitized),
              let data = encryptPersistedPayload(plaintext) else {
            return false
        }

        ensureParentDirectoryExists(for: fileURL)
        do {
            try data.write(to: fileURL, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    // Removes the scoped draft cache after a rotated device id has been merged elsewhere.
    func delete(macDeviceId: String?) {
        for fileURL in storeURLs(macDeviceId: macDeviceId) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func storeURL(macDeviceId: String?) -> URL {
        storeURLs(macDeviceId: macDeviceId)[0]
    }

    private func storeURLs(macDeviceId: String?, includeLegacyFallback: Bool = false) -> [URL] {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let bundleID = Bundle.main.bundleIdentifier ?? "com.codexmobile.app"
        let rootDirectory = base.appendingPathComponent(bundleID, isDirectory: true)
        let scopedDirectory: URL
        if let normalizedMacDeviceId = normalizedMacDeviceId(macDeviceId) {
            scopedDirectory = rootDirectory
                .appendingPathComponent("mac", isDirectory: true)
                .appendingPathComponent(normalizedMacDeviceId, isDirectory: true)
        } else {
            scopedDirectory = rootDirectory
        }

        let scopedURL = scopedDirectory.appendingPathComponent(fileName, isDirectory: false)
        guard normalizedMacDeviceId(macDeviceId) != nil, includeLegacyFallback else {
            return [scopedURL]
        }

        return [scopedURL, rootDirectory.appendingPathComponent(fileName, isDirectory: false)]
    }

    private func ensureParentDirectoryExists(for fileURL: URL) {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func encryptPersistedPayload(_ plaintext: Data) -> Data? {
        let key = CodexLocalPersistenceKeyProvider.historyKey()
        let sealedBox = try? AES.GCM.seal(plaintext, using: key)
        return sealedBox?.combined
    }

    private func decryptPersistedPayload(_ encryptedData: Data) -> Data? {
        let key = CodexLocalPersistenceKeyProvider.historyKey()
        guard let sealedBox = try? AES.GCM.SealedBox(combined: encryptedData) else {
            return nil
        }
        return try? AES.GCM.open(sealedBox, using: key)
    }

    private func normalizedMacDeviceId(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
