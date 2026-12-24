import Foundation

extension CodexService {
    func terminalWorkspace(_ context: TerminalWorkspaceKey.Context) -> TerminalWorkspaceKey? {
        // Keep the workspace stable across disconnects. Only canSendTerminal authorizes traffic.
        guard let mac = currentTrustedMacRecord else { return nil }
        return TerminalWorkspaceKey(macID: mac.macDeviceId, publicKey: mac.macIdentityPublicKey, context: context)
    }

    func terminalSender(for key: TerminalWorkspaceKey, generation: UUID) -> TerminalSessions.Send {
        { [weak self] request in
            let deadline = ContinuousClock.now.advanced(by:.seconds(3))
            while true {
                try Task.checkCancellation()
                guard let self, self.canSendTerminal(key, generation:generation) else {
                    throw ManagedTerminalChannel.Failure.unavailable
                }
                do {
                    let response = try await self.terminalRequest(request, key:key, generation:generation)
                    guard self.canSendTerminal(key, generation:generation) else {
                        throw ManagedTerminalChannel.Failure.unknownDelivery
                    }
                    return response
                } catch ManagedTerminalChannel.Failure.busy {
                    // Only local contention before submission is safe to retry.
                    guard ContinuousClock.now < deadline else { throw ManagedTerminalChannel.Failure.busy }
                    try await Task.sleep(for:.milliseconds(20))
                }
            }
        }
    }

    func canSendTerminal(_ key: TerminalWorkspaceKey, generation: UUID) -> Bool {
        managedTerminal.generation == generation && managedTerminal.allowed == true &&
            terminalWorkspace(key.context) == key && secureSession?.macDeviceId == key.macID &&
            secureSession?.macIdentityPublicKey == key.publicKey
    }
}
