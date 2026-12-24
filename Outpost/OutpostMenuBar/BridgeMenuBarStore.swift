// Modified by Michael Tyson for Outpost.
// FILE: BridgeMenuBarStore.swift
// Purpose: Owns CLI gating, bridge polling, command execution, and local relay override persistence for the menu bar control center.
// Layer: Companion app state
// Exports: BridgeMenuBarStore
// Depends on: AppKit, Combine, Foundation, BridgeControlService, BridgeControlModels

import AppKit
import Combine
import Foundation

enum BridgeMenuBarActionError: LocalizedError {
    case missingCLI
    case brokenCLI(String)
    case pairingTimeout

    var errorDescription: String? {
        switch self {
        case .missingCLI:
            return "Install the global `outpost` CLI before using this companion."
        case .brokenCLI(let message):
            return message
        case .pairingTimeout:
            return "The bridge did not publish a fresh pairing session in time. Check the daemon logs and try again."
        }
    }
}

@MainActor
final class BridgeMenuBarStore: ObservableObject {
    @Published var setup: HomeSetup?
    @Published var snapshot: BridgeSnapshot?
    @Published var cliAvailability: BridgeCLIAvailability = .checking
    @Published var relayOverride: String
    @Published var isRefreshing = false
    @Published var isPerformingAction = false
    @Published var transientMessage = ""
    @Published var errorMessage = ""

    private static let relayOverrideKey = "outpost.menuBar.relayOverride"
    private let service: BridgeControlService
    private var refreshLoopTask: Task<Void, Never>?

    init(service: BridgeControlService? = nil) {
        self.service = service ?? BridgeControlService()
        self.relayOverride = UserDefaults.standard.string(forKey: Self.relayOverrideKey) ?? ""
        startRefreshLoop()

        Task {
            await self.refresh(showSpinner: true)
        }
    }

    deinit {
        refreshLoopTask?.cancel()
    }

    // Refreshes the bridge snapshot plus npm update metadata so the menu bar is the new control surface.
    func refresh(showSpinner: Bool = false) async {
        do {
            _ = try await performRefresh(
                showSpinner: showSpinner,
                clearSnapshotOnFailure: false
            )
        } catch {
            // Passive refreshes keep the last known snapshot so brief shell hiccups do not blank the menu bar.
        }
    }

    func saveRelayOverride(_ value: String) {
        relayOverride = value.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(relayOverride, forKey: Self.relayOverrideKey)
        Task {
            await self.refresh(showSpinner: true)
        }
    }

    func clearRelayOverride() {
        relayOverride = ""
        UserDefaults.standard.removeObject(forKey: Self.relayOverrideKey)
        Task {
            await self.refresh(showSpinner: true)
        }
    }

    func startBridge() {
        let previousPairingDate = snapshot?.pairingSession?.createdDate
        runAction(successMessage: "Bridge avviato.") {
            try await self.requireCLIAvailability()
            try await self.service.startBridge(relayOverride: self.effectiveRelayOverride)
            try await self.waitForFreshPairing(after: previousPairingDate)
        }
    }

    func stopBridge() {
        runAction(successMessage: "Bridge fermato.") {
            try await self.requireCLIAvailability()
            try await self.service.stopBridge(relayOverride: self.effectiveRelayOverride)
            try await self.refreshAfterAction()
        }
    }

    func restartBridge() {
        runAction(successMessage: "Bridge riavviato.") {
            try await self.requireCLIAvailability()
            try await self.service.restartBridge(relayOverride: self.effectiveRelayOverride)
            try await self.refreshAfterAction()
        }
    }

    func refreshPairing() {
        let previousPairingDate = snapshot?.pairingSession?.createdDate
        runAction(successMessage: "QR pairing aggiornato.") {
            try await self.requireCLIAvailability()
            try await self.service.refreshPairing(relayOverride: self.effectiveRelayOverride)
            try await self.waitForFreshPairing(after: previousPairingDate)
        }
    }

    func resumeLastThread() {
        runAction(successMessage: "Ultimo thread riaperto in Codex.") {
            try await self.requireCLIAvailability()
            try await self.service.resumeLastThread(relayOverride: self.effectiveRelayOverride)
            try await self.refreshAfterAction()
        }
    }

    func resetPairing() {
        runAction(successMessage: "Pairing resettato.") {
            try await self.requireCLIAvailability()
            try await self.service.resetPairing(relayOverride: self.effectiveRelayOverride)
            try await self.refreshAfterAction()
        }
    }

    func retryCLISetup() {
        Task {
            await self.refresh(showSpinner: true)
        }
    }

    func openLogsFolder() {
        let path = snapshot?.stateDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetPath = (path?.isEmpty == false) ? path! : "\(NSHomeDirectory())/.outpost"
        NSWorkspace.shared.open(URL(fileURLWithPath: targetPath))
    }

    func openStdoutLog() {
        guard let snapshot else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: snapshot.stdoutLogPath))
    }

    func openStderrLog() {
        guard let snapshot else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: snapshot.stderrLogPath))
    }

    private var effectiveRelayOverride: String? {
        relayOverride.isEmpty ? nil : relayOverride
    }

    @Published private(set) var offersSetup = false

    var isCLIAvailable: Bool {
        cliAvailability.isAvailable
    }

    private func startRefreshLoop() {
        refreshLoopTask = Task { [weak self] in
            guard let self else { return }

            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(480))
                guard !Task.isCancelled else { return }
                await self.refresh(showSpinner: false)
            }
        }
    }

    func startManagedService(network: String? = nil, port: Int = 9000) {
        runAction(successMessage: "Outpost started.") {
            if let network {
                let result = try await self.service.homeSetup(network: network, port: port)
                guard result.installed == true else {
                    throw BridgeControlError.invalidSnapshot(result.message ?? "Refresh and check your network.")
                }
                try await self.refreshAfterAction()
            }
            try await self.service.startManagedService()
            for _ in 0..<20 {
                try await Task.sleep(for: .milliseconds(500))
                try await self.refreshAfterAction()
                if let snapshot = self.snapshot, let control = HomePairingControl(snapshot),
                   let reply = try? await control.request("status"), reply.ok { return }
            }
            throw BridgeControlError.invalidSnapshot(
                self.snapshot?.serviceFailure ?? "Outpost hasn’t started yet. Refresh to check again."
            )
        }
    }

    @discardableResult
    private func refreshCLIAvailability() async -> BridgeCLIAvailability {
        let availability = await service.detectCLIAvailability()
        cliAvailability = availability
        return availability
    }

    private func requireCLIAvailability() async throws {
        switch await refreshCLIAvailability() {
        case .available:
            return
        case .missing:
            throw BridgeMenuBarActionError.missingCLI
        case .broken(let message):
            throw BridgeMenuBarActionError.brokenCLI(message)
        case .checking:
            throw BridgeMenuBarActionError.missingCLI
        }
    }

    // Lets command handlers fail loudly when the follow-up snapshot cannot be trusted.
    private func refreshAfterAction() async throws {
        _ = try await performRefresh(
            showSpinner: false,
            clearSnapshotOnFailure: true
        )
    }

    @discardableResult
    private func performRefresh(
        showSpinner: Bool,
        clearSnapshotOnFailure: Bool
    ) async throws -> BridgeSnapshot? {
        if showSpinner {
            isRefreshing = true
        }

        defer {
            isRefreshing = false
        }

        if let managed = await service.managedSnapshot() {
            offersSetup = false
            setup = nil
            snapshot = managed
            errorMessage = ""
            return managed
        }
        offersSetup = service.shouldOfferHomeSetup
        if offersSetup {
            snapshot = nil
            do {
                setup = try await service.homeSetup()
                errorMessage = ""
            } catch {
                setup = nil
                errorMessage = error.localizedDescription
            }
            return nil
        }
        setup = nil
        let cliAvailability = await refreshCLIAvailability()
        guard cliAvailability.isAvailable else {
            snapshot = nil
            transientMessage = ""
            errorMessage = ""
            return nil
        }

        do {
            let snapshot = try await service.loadSnapshot(relayOverride: effectiveRelayOverride)
            self.snapshot = snapshot
            self.errorMessage = ""
            return snapshot
        } catch {
            if clearSnapshotOnFailure {
                snapshot = nil
            }
            errorMessage = error.localizedDescription
            throw error
        }
    }

    // Treats a missing fresh QR as a real start failure so the menu bar never reports a false success.
    private func waitForFreshPairing(after previousPairingDate: Date?) async throws {
        for _ in 0..<20 {
            do {
                let nextSnapshot = try await service.loadSnapshot(relayOverride: effectiveRelayOverride)
                let nextPairingDate = nextSnapshot.pairingSession?.createdDate
                self.snapshot = nextSnapshot
                if previousPairingDate == nil {
                    if nextSnapshot.pairingSession?.pairingPayload != nil {
                        return
                    }
                } else if let nextPairingDate,
                          let previousPairingDate,
                          nextPairingDate > previousPairingDate {
                    return
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }

            try? await Task.sleep(for: .milliseconds(500))
        }

        throw BridgeMenuBarActionError.pairingTimeout
    }

    private func runAction(
        successMessage: String,
        operation: @escaping @MainActor () async throws -> Void
    ) {
        guard !isPerformingAction else {
            return
        }

        isPerformingAction = true
        transientMessage = ""
        errorMessage = ""

        Task {
            defer {
                self.isPerformingAction = false
            }

            do {
                try await operation()
                self.transientMessage = successMessage
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }
}
