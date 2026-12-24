import Foundation

// Standalone macOS tests can run while the login session is locked. Verify
// the requested iOS protection class separately from the atomic disk write.
@MainActor func fixtureWorkspaces(_ file: URL) -> TerminalWorkspaces {
    TerminalWorkspaces(file:file) { bytes, target, options in
        let protection: Data.WritingOptions = target == file ? .completeFileProtection :
            .completeFileProtectionUntilFirstUserAuthentication
        precondition(options == [.atomic, protection])
        try bytes.write(to:target, options:.atomic)
    }
}
