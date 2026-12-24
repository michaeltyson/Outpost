// Modified by Michael Tyson for Outpost.
// FILE: BridgeControlService.swift
// Purpose: Wraps the Outpost shell commands so the menu bar app can detect the global CLI and control the bridge.
// Layer: Companion app service
// Exports: BridgeControlService, ShellCommandRunner
// Depends on: Foundation, BridgeControlModels

import CryptoKit
import Foundation

struct BridgeCLIInvocation {
    let nodePath: String
    let outpostPath: String

    // Executes the actual CLI entrypoint via an absolute Node binary so GUI PATH drift does not break nvm installs.
    func command(_ arguments: [String]) -> String {
        ([shellQuoted(nodePath), shellQuoted(outpostPath)] + arguments).joined(separator: " ")
    }
}

struct ShellCommandResult {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

enum BridgeControlError: LocalizedError {
    case commandFailed(command: String, message: String)
    case invalidSnapshot(String)

    var errorDescription: String? {
        switch self {
        case .commandFailed(_, let message):
            return message
        case .invalidSnapshot(let message):
            return message
        }
    }
}

final class ShellCommandRunner {
    // Runs a login shell so Homebrew, nvm, asdf, and other user PATH customizations resolve naturally.
    func run(command: String, environment: [String: String] = [:]) async throws -> ShellCommandResult {
        try await runExecutable("/bin/zsh", arguments: ["-lc", wrappedShellCommand(command)], environment: environment)
    }

    func runExecutable(_ command: String, arguments: [String], environment: [String: String] = [:]) async throws -> ShellCommandResult {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            let stdoutReader = Task.detached(priority: .userInitiated) {
                stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            }
            let stderrReader = Task.detached(priority: .userInitiated) {
                stderrPipe.fileHandleForReading.readDataToEndOfFile()
            }

            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = arguments
            process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, override in
                override
            }
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            try process.run()
            process.waitUntilExit()

            let stdout = String(data: await stdoutReader.value, encoding: .utf8) ?? ""
            let stderr = String(data: await stderrReader.value, encoding: .utf8) ?? ""
            let result = ShellCommandResult(
                stdout: stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                exitCode: process.terminationStatus
            )

            guard result.exitCode == 0 else {
                let message = result.stderr.isEmpty ? result.stdout : result.stderr
                throw BridgeControlError.commandFailed(
                    command: command,
                    message: message.isEmpty ? "Command failed: \(command)" : message
                )
            }

            return result
        }.value
    }

    // Silently loads interactive zsh PATH customizations so GUI-launched commands see the same global CLI install as Terminal.
    private func wrappedShellCommand(_ command: String) -> String {
        [
            "export TERM=dumb",
            "source ~/.zshrc >/dev/null 2>/dev/null || true",
            command,
        ].joined(separator: "; ")
    }
}

final class BridgeControlService {
    private let runner: ShellCommandRunner
    private let decoder = JSONDecoder()
    private let fileManager = FileManager.default
    private let defaultStateDirectory = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".outpost", isDirectory: true)
    private let launchAgentPlistURL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library", isDirectory: true)
        .appendingPathComponent("LaunchAgents", isDirectory: true)
        .appendingPathComponent("org.outpost.local.bridge.plist")

    init(runner: ShellCommandRunner = ShellCommandRunner()) {
        self.runner = runner
    }

    // Confirms the product contract for this companion: a global `outpost` CLI must be runnable first.
    func detectCLIAvailability() async -> BridgeCLIAvailability {
        do {
            let invocation = try await resolveCLIInvocation()
            let result = try await runner.run(command: invocation.command(["--version"]))
            guard let version = parseLatestVersion(result.stdout) else {
                return .broken(message: "The installed CLI returned an unreadable version.")
            }

            return .available(version: version)
        } catch {
            return classifyCLIAvailability(from: error)
        }
    }

    private var bundledNode: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/node")
    }

    private var setupHelper: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/runtime/bridge/bin/setup-home.js")
    }

    var shouldOfferHomeSetup: Bool {
        let directory = resolveStateDirectory(statusLines: [:])
        return (fileManager.fileExists(atPath: bundledNode.path) || fileManager.fileExists(atPath: setupHelper.path))
            && !fileManager.fileExists(atPath: launchAgentPlistURL.path)
            && !fileManager.fileExists(atPath: directory.appendingPathComponent("daemon-config.json").path)
    }

    func homeSetup(network: String? = nil, port: Int = 9000) async throws -> HomeSetup {
        guard fileManager.isExecutableFile(atPath: bundledNode.path),
              fileManager.isReadableFile(atPath: setupHelper.path) else {
            throw BridgeControlError.invalidSnapshot("Outpost is missing service files. Reinstall the Mac app.")
        }
        var arguments = [setupHelper.path, "inspect"]
        if let network {
            let applications = fileManager.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
            guard applications.contains(where: { Bundle.main.bundleURL.path.hasPrefix($0.path + "/") }) else {
                throw BridgeControlError.invalidSnapshot("Move Outpost to Applications and reopen it before starting the background service.")
            }
            arguments = [setupHelper.path, "install", network, String(port)]
        }
        let result = try await runner.runExecutable(bundledNode.path, arguments: arguments)
        return try decoder.decode(HomeSetup.self, from: Data(result.stdout.utf8))
    }

    private var launchDomain: String { "gui/\(getuid())" }
    private var serviceTarget: String { "\(launchDomain)/org.outpost.local.bridge" }

    func managedSnapshot() async -> BridgeSnapshot? {
        let directory = resolveStateDirectory(statusLines: [:])
        guard let config: BridgeDaemonConfig = readStateFile(named: "daemon-config.json", in: directory),
              config.relayMode == "managed" else { return nil }
        let job = try? await runner.runExecutable("/bin/launchctl", arguments: ["print", serviceTarget])
        let pidLine = job?.stdout.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("pid = ") }
        let pid = pidLine.flatMap { Int($0.dropFirst(6)) }
        let status: BridgeRuntimeStatus? = readStateFile(named: "bridge-status.json", in: directory)
        return BridgeSnapshot(
            currentVersion: config.runtimeVersion ?? "—",
            label: "org.outpost.local.bridge", platform: "darwin",
            installed: fileManager.fileExists(atPath: launchAgentPlistURL.path),
            launchdLoaded: job != nil, launchdPid: pid, daemonConfig: config,
            bridgeStatus: status?.state == "error" || (pid != nil && status?.pid == pid) ? status : nil,
            pairingSession: nil, trustedDevice: readDeviceTrustSummary(in: directory),
            stdoutLogPath: directory.appendingPathComponent("logs/bridge.stdout.log").path,
            stderrLogPath: directory.appendingPathComponent("logs/bridge.stderr.log").path
        )
    }

    func startManagedService() async throws {
        guard let snapshot = await managedSnapshot(), snapshot.installed else {
            throw BridgeControlError.invalidSnapshot("The Outpost service needs to be installed on this Mac.")
        }
        if !snapshot.launchdLoaded {
            _ = try await runner.runExecutable("/bin/launchctl", arguments: ["bootstrap", launchDomain, launchAgentPlistURL.path])
        }
        _ = try await runner.runExecutable("/bin/launchctl", arguments: ["kickstart", serviceTarget])
    }

    // Loads the daemon snapshot from the CLI so the menu bar stays aligned with the package's real control plane.
    func loadSnapshot(relayOverride: String?) async throws -> BridgeSnapshot {
        let invocation = try await resolveCLIInvocation()
        let result = try await runner.run(
            command: invocation.command(["status", "--json"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
        guard let data = result.stdout.data(using: .utf8) else {
            throw BridgeControlError.invalidSnapshot("Bridge status returned invalid UTF-8.")
        }

        do {
            let snapshot = try decoder.decode(BridgeSnapshot.self, from: data)
            return snapshotWithLocalTrustFallback(snapshot)
        } catch {
            return try await loadFallbackSnapshot(from: result.stdout, invocation: invocation)
        }
    }

    func startBridge(relayOverride: String?) async throws {
        let invocation = try await resolveCLIInvocation()
        _ = try await runner.run(
            command: invocation.command(["start"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
    }

    func restartBridge(relayOverride: String?) async throws {
        let invocation = try await resolveCLIInvocation()
        _ = try await runner.run(
            command: invocation.command(["restart"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
    }

    func stopBridge(relayOverride: String?) async throws {
        let invocation = try await resolveCLIInvocation()
        _ = try await runner.run(
            command: invocation.command(["stop"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
    }

    func refreshPairing(relayOverride: String?) async throws {
        let invocation = try await resolveCLIInvocation()
        _ = try await runner.run(
            command: invocation.command(["pair", "--json"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
    }

    func resumeLastThread(relayOverride: String?) async throws {
        let invocation = try await resolveCLIInvocation()
        _ = try await runner.run(
            command: invocation.command(["resume"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
    }

    func resetPairing(relayOverride: String?) async throws {
        let invocation = try await resolveCLIInvocation()
        _ = try await runner.run(
            command: invocation.command(["reset-pairing"]),
            environment: commandEnvironment(relayOverride: relayOverride)
        )
    }

    private func parseLatestVersion(_ output: String) -> String? {
        guard !output.isEmpty else {
            return nil
        }

        if let data = output.data(using: .utf8),
           let stringValue = try? decoder.decode(String.self, from: data),
           !stringValue.isEmpty {
            return stringValue
        }

        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // Falls back to the daemon-state files when the global CLI still prints human-readable status output.
    private func loadFallbackSnapshot(
        from statusOutput: String,
        invocation: BridgeCLIInvocation
    ) async throws -> BridgeSnapshot {
        let statusLines = parseStatusLines(statusOutput)
        guard !statusLines.isEmpty else {
            throw BridgeControlError.invalidSnapshot("Bridge status returned malformed JSON.")
        }

        let versionResult = try await runner.run(command: invocation.command(["--version"]))
        guard let currentVersion = parseLatestVersion(versionResult.stdout) else {
            throw BridgeControlError.invalidSnapshot("Bridge status returned an unreadable CLI version.")
        }

        let stateDirectory = resolveStateDirectory(statusLines: statusLines)
        let daemonConfig: BridgeDaemonConfig? = readStateFile(named: "daemon-config.json", in: stateDirectory)
        let bridgeStatus: BridgeRuntimeStatus? = readStateFile(named: "bridge-status.json", in: stateDirectory)
        let pairingSession: BridgePairingSession? = readStateFile(named: "pairing-session.json", in: stateDirectory)
        let trustedDevice: BridgeTrustedDeviceSummary? = readDeviceTrustSummary(in: stateDirectory)
        let stdoutLogPath = statusLines["stdout log"] ?? stateDirectory.appendingPathComponent("logs/bridge.stdout.log").path
        let stderrLogPath = statusLines["stderr log"] ?? stateDirectory.appendingPathComponent("logs/bridge.stderr.log").path
        let launchdPid = parsePid(statusLines["pid"])
        let launchdLoaded = parseYesNo(statusLines["launchd loaded"]) ?? false
        let installed = parseYesNo(statusLines["installed"]) ?? fileManager.fileExists(atPath: launchAgentPlistURL.path)

        return BridgeSnapshot(
            currentVersion: currentVersion,
            label: statusLines["service label"] ?? "org.outpost.local.bridge",
            platform: "darwin",
            installed: installed,
            launchdLoaded: launchdLoaded,
            launchdPid: launchdPid,
            daemonConfig: daemonConfig,
            bridgeStatus: bridgeStatus,
            pairingSession: pairingSession,
            trustedDevice: trustedDevice,
            stdoutLogPath: stdoutLogPath,
            stderrLogPath: stderrLogPath
        )
    }

    private func snapshotWithLocalTrustFallback(_ snapshot: BridgeSnapshot) -> BridgeSnapshot {
        guard snapshot.trustedDevice == nil else {
            return snapshot
        }

        let stateDirectory = URL(fileURLWithPath: snapshot.stateDirectoryPath)
        guard let trustedDevice = readDeviceTrustSummary(in: stateDirectory) else {
            return snapshot
        }

        return BridgeSnapshot(
            currentVersion: snapshot.currentVersion,
            label: snapshot.label,
            platform: snapshot.platform,
            installed: snapshot.installed,
            launchdLoaded: snapshot.launchdLoaded,
            launchdPid: snapshot.launchdPid,
            daemonConfig: snapshot.daemonConfig,
            bridgeStatus: snapshot.bridgeStatus,
            pairingSession: snapshot.pairingSession,
            trustedDevice: trustedDevice,
            stdoutLogPath: snapshot.stdoutLogPath,
            stderrLogPath: snapshot.stderrLogPath
        )
    }

    // Resolves both the CLI script and the Node runtime from stable absolute paths before the menu bar invokes them.
    private func resolveCLIInvocation() async throws -> BridgeCLIInvocation {
        let outpostPath = try await resolveExecutable(named: "outpost")
        let nodePath = try await resolveNodePath(for: outpostPath)
        return BridgeCLIInvocation(nodePath: nodePath, outpostPath: outpostPath)
    }

    private func parseStatusLines(_ output: String) -> [String: String] {
        output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .reduce(into: [String: String]()) { partialResult, line in
                let cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = "[outpost] "
                guard cleaned.hasPrefix(prefix) else {
                    return
                }

                let payload = cleaned.dropFirst(prefix.count)
                guard let separatorIndex = payload.firstIndex(of: ":") else {
                    return
                }

                let key = payload[..<separatorIndex]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let value = payload[payload.index(after: separatorIndex)...]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                partialResult[key] = value
            }
    }

    private func parseYesNo(_ value: String?) -> Bool? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes":
            return true
        case "no":
            return false
        default:
            return nil
        }
    }

    private func parsePid(_ value: String?) -> Int? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              let pid = Int(value) else {
            return nil
        }

        return pid
    }

    // Reads daemon-state files from the same state root used by the bridge service.
    private func readStateFile<T: Decodable>(named filename: String, in stateDirectory: URL) -> T? {
        let targetURL = stateDirectory.appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: targetURL) else {
            return nil
        }

        return try? decoder.decode(T.self, from: data)
    }

    private func readDeviceTrustSummary(in stateDirectory: URL) -> BridgeTrustedDeviceSummary? {
        guard let state: LegacyBridgeDeviceState = readStateFile(named: "device-state.json", in: stateDirectory) else {
            return nil
        }

        let trustedPhones = state.trustedPhones.filter { key, value in
            !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let firstTrustedPhoneId = trustedPhones.keys.sorted().first
        let lastSeenPhoneAppVersion = normalizeNonEmptyString(state.lastSeenPhoneAppVersion)
        return BridgeTrustedDeviceSummary(
            macDeviceFingerprint: shortFingerprint(state.macDeviceId),
            trustedPhoneCount: trustedPhones.count,
            trustedPhoneFingerprint: shortFingerprint(firstTrustedPhoneId),
            lastSeenDeviceKind: normalizeDeviceKind(state.lastSeenDeviceKind) ?? (lastSeenPhoneAppVersion == nil ? nil : "iphone"),
            lastSeenPhoneAppVersion: lastSeenPhoneAppVersion
        )
    }

    // Prefers the Node runtime sitting next to the resolved CLI binary so mixed installs stay compatible.
    private func resolveNodePath(for outpostPath: String) async throws -> String {
        if let colocatedNodePath = resolveColocatedNodePath(for: outpostPath) {
            return colocatedNodePath
        }

        return try await resolveExecutable(named: "node")
    }

    private func resolveColocatedNodePath(for outpostPath: String) -> String? {
        let outpostURL = URL(fileURLWithPath: outpostPath)
        let candidateDirectories = [
            outpostURL.deletingLastPathComponent().path,
            outpostURL.resolvingSymlinksInPath().deletingLastPathComponent().path,
        ]

        var seenDirectories = Set<String>()
        for directory in candidateDirectories where seenDirectories.insert(directory).inserted {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent("node")
                .path
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        return nil
    }

    private func resolveExecutable(named name: String) async throws -> String {
        if let discovered = try? await runner.run(command: "command -v \(name)"),
           let path = parseExecutablePath(discovered.stdout),
           fileManager.isExecutableFile(atPath: path) {
            return path
        }

        if let fallback = fallbackExecutableCandidates(named: name).first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return fallback
        }

        throw BridgeControlError.commandFailed(
            command: name,
            message: "\(name) was not found in the app shell environment."
        )
    }

    private func parseExecutablePath(_ output: String) -> String? {
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    private func fallbackExecutableCandidates(named name: String) -> [String] {
        let homeDirectory = NSHomeDirectory()
        let stableCandidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "\(homeDirectory)/.local/bin/\(name)",
            "\(homeDirectory)/.volta/bin/\(name)",
        ]

        return stableCandidates + nvmExecutableCandidates(named: name, homeDirectory: homeDirectory)
    }

    private func nvmExecutableCandidates(named name: String, homeDirectory: String) -> [String] {
        let versionsDirectory = URL(fileURLWithPath: homeDirectory)
            .appendingPathComponent(".nvm", isDirectory: true)
            .appendingPathComponent("versions", isDirectory: true)
            .appendingPathComponent("node", isDirectory: true)

        guard let contents = try? fileManager.contentsOfDirectory(
            at: versionsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return contents
            .sorted { compareVersionDirectoryNames($0.lastPathComponent, $1.lastPathComponent) == .orderedDescending }
            .map { $0.appendingPathComponent("bin", isDirectory: true).appendingPathComponent(name).path }
    }

    // Mirrors the bridge daemon-state lookup order so old CLI output still hydrates the companion correctly.
    private func resolveStateDirectory(statusLines: [String: String]) -> URL {
        if let explicitStateDirectory = normalizeNonEmptyString(ProcessInfo.processInfo.environment["OUTPOST_DEVICE_STATE_DIR"]) {
            return URL(fileURLWithPath: explicitStateDirectory, isDirectory: true)
        }

        if let installedStateDirectory = readLaunchAgentStateDirectory() {
            return installedStateDirectory
        }

        if let derivedStateDirectory = deriveStateDirectory(fromLogPath: statusLines["stdout log"] ?? statusLines["stderr log"]) {
            return derivedStateDirectory
        }

        return defaultStateDirectory
    }

    private func readLaunchAgentStateDirectory() -> URL? {
        guard let data = try? Data(contentsOf: launchAgentPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let environment = plist["EnvironmentVariables"] as? [String: Any],
              let stateDirectory = normalizeNonEmptyString(environment["OUTPOST_DEVICE_STATE_DIR"] as? String) else {
            return nil
        }

        return URL(fileURLWithPath: stateDirectory, isDirectory: true)
    }

    private func deriveStateDirectory(fromLogPath logPath: String?) -> URL? {
        guard let logPath = normalizeNonEmptyString(logPath) else {
            return nil
        }

        return URL(fileURLWithPath: logPath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func compareVersionDirectoryNames(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsVersion = parseVersionDirectoryName(lhs)
        let rhsVersion = parseVersionDirectoryName(rhs)

        switch (lhsVersion, rhsVersion) {
        case let (.some(lhsVersion), .some(rhsVersion)):
            return compareVersionComponents(lhsVersion, rhsVersion)
        case (.some, .none):
            return .orderedDescending
        case (.none, .some):
            return .orderedAscending
        case (.none, .none):
            return lhs.localizedStandardCompare(rhs)
        }
    }

    private func parseVersionDirectoryName(_ value: String) -> [Int]? {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "v", with: "", options: [.anchored])
        let coreVersion = normalized.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first
        guard let coreVersion else {
            return nil
        }

        let parts = coreVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else {
            return nil
        }

        let numericParts = parts.compactMap { Int($0) }
        guard numericParts.count == parts.count else {
            return nil
        }

        return numericParts
    }

    private func compareVersionComponents(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        for index in 0..<max(lhs.count, rhs.count) {
            let lhsValue = index < lhs.count ? lhs[index] : 0
            let rhsValue = index < rhs.count ? rhs[index] : 0

            if lhsValue == rhsValue {
                continue
            }

            return lhsValue < rhsValue ? .orderedAscending : .orderedDescending
        }

        return .orderedSame
    }

    private func normalizeNonEmptyString(_ value: String?) -> String? {
        guard let value else {
            return nil
        }

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // Maps shell failures into the explicit "missing global CLI" state shown by the menu bar.
    private func classifyCLIAvailability(from error: Error) -> BridgeCLIAvailability {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = message.lowercased()

        if normalized.contains("command not found: outpost")
            || normalized.contains("outpost: command not found")
            || normalized.contains("outpost: not found")
            || normalized.contains("no such file or directory") {
            return .missing
        }

        return .broken(message: message.isEmpty ? "The CLI returned an unknown error." : message)
    }

    private func commandEnvironment(relayOverride: String?) -> [String: String] {
        guard let relayOverride,
              !relayOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return [:]
        }

        // The outpost executable on PATH may predate OUTPOST_RELAY.
        let relay = relayOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["OUTPOST_RELAY": relay, "REMODEX_RELAY": relay]
    }
}

private func shellQuoted(_ value: String) -> String {
    "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
}

private struct LegacyBridgeDeviceState: Decodable {
    let macDeviceId: String?
    let trustedPhones: [String: String]
    let lastSeenDeviceKind: String?
    let lastSeenPhoneAppVersion: String?

    private enum CodingKeys: String, CodingKey {
        case macDeviceId
        case trustedPhones
        case lastSeenDeviceKind
        case lastSeenPhoneAppVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        macDeviceId = try container.decodeIfPresent(String.self, forKey: .macDeviceId)
        trustedPhones = try container.decodeIfPresent([String: String].self, forKey: .trustedPhones) ?? [:]
        lastSeenDeviceKind = try container.decodeIfPresent(String.self, forKey: .lastSeenDeviceKind)
        lastSeenPhoneAppVersion = try container.decodeIfPresent(String.self, forKey: .lastSeenPhoneAppVersion)
    }
}

private func normalizeDeviceKind(_ value: String?) -> String? {
    guard let normalized = normalizeNonEmptyFingerprintInput(value)?.lowercased() else {
        return nil
    }

    switch normalized {
    case "ios", "iphone":
        return "iphone"
    case "android":
        return "android"
    case "mac", "macos", "darwin":
        return "mac"
    default:
        return normalized
    }
}

private func shortFingerprint(_ value: String?) -> String? {
    guard let normalized = normalizeNonEmptyFingerprintInput(value) else {
        return nil
    }

    let digest = SHA256.hash(data: Data(normalized.utf8))
    return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
}

private func normalizeNonEmptyFingerprintInput(_ value: String?) -> String? {
    guard let value else {
        return nil
    }

    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

// The invitation never goes through the shell, status files or command logs.
nonisolated struct HomePairingControl: Sendable {
    struct Remote: Codable, Sendable {
        let host: String
        let port: UInt16
        let provider: String
        var label: String { provider == "wireguard" ? "WireGuard" : provider == "vpn" ? "VPN" : "Remote" }
    }

    struct Projects: Decodable, Sendable {
        struct Folder: Decodable, Sendable, Identifiable {
            let id: String
            let folder: String
            let status: String
        }
        let folders: [Folder]
        let status: String
    }

    struct Access: Decodable, Sendable {
        let projects: Projects?
        let terminal: String?
        let phoneFingerprint: String?
        struct Profile: Decodable, Sendable {
            let revision: Int
            let remote: Remote?
        }
        let generation: String
        let profile: Profile
        let tunnels: [String]
        let paired: Bool
        let activePath: String?
        let changing: Bool
        let failure: String?
        let listening: Bool
    }

    struct Draft: Sendable {
        let host: String
        let peer: String
        let provider: String
    }

    struct Invitation: Codable, Sendable {
        let remote: Remote?
        let v: Int
        let invitationId: String
        let secret: String
        let macDeviceId: String
        let macIdentityPublicKey: String
        let expiresAt: Int64
    }

    struct Reply: Decodable, Sendable {
        let access: Access?
        let ok: Bool
        let payload: Invitation?
        let active: Bool?
        let paired: Bool?
        let error: String?
    }

    let path: String

    @MainActor init?(_ snapshot: BridgeSnapshot) {
        guard snapshot.daemonConfig?.relayMode == "managed", let pid = snapshot.bridgeStatus?.pid,
              pid > 0, snapshot.launchdPid == pid else { return nil }
        path = URL(fileURLWithPath: snapshot.stateDirectoryPath)
            .appendingPathComponent("control/\(pid).sock").path
    }

    func request(_ action: String, id: String? = nil, replacing: Bool = false, draft: Draft? = nil, expected: Access? = nil, folder: String? = nil, folderID: String? = nil) async throws -> Reply {
        try await Task.detached(priority: .userInitiated) {
            var command: [String: Any] = ["action": action, "confirmReplacement": replacing]
            command["invitationId"] = id
            command["folder"] = folder
            command["folderId"] = folderID
            if let expected {
                command["generation"] = expected.generation
                command["revision"] = expected.profile.revision
            }
            if let draft {
                command["host"] = draft.host
                command["peer"] = draft.peer
                command["provider"] = draft.provider
            }
            var input = try JSONSerialization.data(withJSONObject: command, options: .withoutEscapingSlashes)
            input.append(10)
            guard input.count <= 1024 else { throw CocoaError(.fileReadTooLarge) }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { Darwin.close(fd) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            var enabled: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
            else { throw CocoaError(.fileReadUnknown) }

            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            let bytes = path.utf8CString
            guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw CocoaError(.fileReadInvalidFileName) }
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                bytes.withUnsafeBytes { buffer.copyBytes(from: $0) }
            }
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard result == 0 else { throw CocoaError(.fileReadUnknown) }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { throw CocoaError(.fileReadNoPermission) }
            let sent = input.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            guard sent == input.count else { throw CocoaError(.fileWriteUnknown) }
            var response = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while response.count < 65536 {
                let count = Darwin.read(fd, &buffer, 1024)
                guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
                response.append(contentsOf: buffer.prefix(count))
                if response.last == 10 { return try JSONDecoder().decode(Reply.self, from: response) }
            }
            throw CocoaError(.fileReadTooLarge)
        }.value
    }
}

// The host watches this file independently of the bridge. Pin both directories
// and the displayed file so a stale confirmation cannot revoke a new grant.
struct OfflineTerminalGrant: Identifiable {
    let root: String
    let id: String

    private static func withDirectory<T>(_ path: String, _ body: (Int32) -> T?) -> T? {
        let root = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { return nil }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return nil }
        let dir = openat(root, "terminal", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { return nil }
        return body(dir)
    }

    private static func identity(_ dir: Int32) -> String? {
        var info = stat()
        guard fstatat(dir, "grant.json", &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        return "\(info.st_dev)-\(info.st_ino)-\(info.st_birthtimespec.tv_sec)-\(info.st_birthtimespec.tv_nsec)"
    }

    init?(root: String) {
        guard let id = Self.withDirectory(root, Self.identity) else { return nil }
        self.root = root
        self.id = id
    }

    func revoke() -> Bool {
        Self.withDirectory(root) { dir in
            let lock = openat(dir, "grant.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
            guard lock >= 0 else { return false }
            defer { close(lock) }
            return Self.identity(dir) == id && unlinkat(dir, "grant.json", 0) == 0
        } ?? false
    }
}
