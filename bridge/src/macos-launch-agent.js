// Modified by Michael Tyson for Outpost.
// FILE: macos-launch-agent.js
// Purpose: Owns macOS-only launchd install/start/stop/uninstall/status helpers for the background Outpost bridge.
// Layer: CLI helper
// Exports: start/stop/uninstall/status helpers plus the launchd service runner used by `outpost up`.
// Depends on: child_process, fs, os, path, ./bridge, ./daemon-state, ./bridge-config, ./qr, ./secure-device-state

const { execFileSync } = require("child_process");
const { createHash, randomUUID } = require("crypto");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { startBridge } = require("./bridge");
const { readBridgeConfig } = require("./bridge-config");
const { printQR } = require("./qr");
const { readBridgeDeviceState, resetBridgeTrustState } = require("./secure-device-state");
const {
  clearBridgeStatus,
  clearPairingSession,
  ensureOutpostLogsDir,
  ensureOutpostStateDir,
  readBridgeStatus,
  readDaemonConfig,
  readPairingSession,
  resolveBridgeStderrLogPath,
  resolveBridgeStdoutLogPath,
  resolveOutpostStateDir,
  writeBridgeStatus,
  writeDaemonConfig,
  writePairingSession,
} = require("./daemon-state");

const SERVICE_LABEL = "org.outpost.local.bridge";
const DEFAULT_PAIRING_WAIT_TIMEOUT_MS = 10_000;
const DEFAULT_PAIRING_WAIT_INTERVAL_MS = 200;

// If the saved Node binary or CLI entrypoint disappears (npm uninstall, deleted
// checkout), exit 0 so launchd's KeepAlive.SuccessfulExit=false stops rescheduling
// the job; `exec` keeps genuine daemon failures non-zero so they still restart.
const LAUNCH_AGENT_GUARD_SCRIPT = 'if [ ! -x "$1" ] || [ ! -f "$2" ]; then exit 0; fi; exec "$1" "$2" run-service';

// Keeps the guard script constant: the installed paths are shell positionals, never interpolated source.
function buildLaunchAgentProgramArguments({ nodePath, cliPath }) {
  return [
    "/bin/sh",
    "-c",
    LAUNCH_AGENT_GUARD_SCRIPT,
    SERVICE_LABEL,
    nodePath,
    cliPath,
  ];
}

// Runs the bridge inside launchd while keeping QR rendering in the foreground CLI command.
function runMacOSBridgeService({
  env = process.env, platform = process.platform, launchBridge = startBridge,
} = {}) {
  assertDarwinPlatform(platform);
  const config = readDaemonConfig({ env });
  if (config?.relayMode === "managed") {
    return runManagedHomeService({ config, env, launchBridge });
  }
  if (!config?.relayUrl) {
    const message = "No relay URL configured for the macOS bridge service.";
    // Clear any stale QR so the CLI does not keep showing a pairing payload for a dead service.
    clearPairingSession({ env });
    writeBridgeStatus({
      state: "error",
      connectionStatus: "error",
      pid: process.pid,
      lastError: message,
    }, { env });
    console.error(`[outpost] ${message}`);
    return;
  }

  launchBridge({
    config,
    printPairingQr: false,
    onPairingSession(pairingSession) {
      writePairingSession(pairingSession, { env });
    },
    onBridgeStatus(status) {
      writeBridgeStatus(
        mergeBridgeStatusForDaemon(status, readBridgeStatus({ env })),
        { env }
      );
    },
  });
}

// Only managed installations ship the sibling relay. Legacy CLI installs must
// still load without it. Never persist or advertise the private loopback URL.
async function runManagedHomeService({ config, env, launchBridge }) {
  clearPairingSession({ env });
  let relay;
  let stopControl;
  let projects;
  let pairing;
  let access;
  let revoke;
  let pairingGeneration;
  let deviceState;
  function shutdown() {
    projects?.stop();
    stopControl?.();
    stopControl = null;
    access?.stop();
    pairing?.invalidate();
    relay?.close();
  }
  try {
    const { readSettings, saveSettings } = require("../../relay/connection-settings");
    const { createPrivateRelay } = require("../../relay/local-listeners");
    const file = path.join(resolveOutpostStateDir({env}), "connection.json");
    let profile = readSettings(file);
    if (!profile || (profile.mode !== "home" && profile.version !== 2) || config.relayUrl || env.OUTPOST_WIFI_ROUTES === "0") {
      throw new Error("Managed setup requires a managed profile and direct Wi-Fi.");
    }
    if (profile.mode === "vpn") {
      const identity = readBridgeDeviceState({canonicalOnly: true});
      if (!identity || identity.revokedVPNRevision >= profile.revision) {
        profile = {version: 2, mode: "home", revision: profile.revision + 1,
          lanInterface: profile.lanInterface, port: profile.port};
        saveSettings(file, profile);
      }
    }
    relay = await createPrivateRelay(profile, {managed: true});
    const {createManagedAccess} = require("./managed-access");
    const { createPairingWindow } = require("./pairing-window");
    const { startPairingControl } = require("./pairing-control");
    pairing = createPairingWindow({remote: () => access.remote()});
    access = createManagedAccess({file, profile, relay, pairing});
    const terminal = require("./terminal-control").terminalControl(resolveOutpostStateDir({env}));
    projects = require("./project-access").projectAccess(resolveOutpostStateDir({env}));
    access.projects = projects;
    access.revokeTerminal = terminal.revoke;
    access.connectTerminal = terminal.connect;
    access.terminalPermission = terminal.permission;
    access.terminalSocket = alias => [...relay.wss.clients].find(client =>
      client._routeAlias === alias && client.readyState === client.OPEN);
    stopControl = await startPairingControl(resolveOutpostStateDir({ env }), command => {
      const status = relay.listenerStatus();
      const paired = Boolean(deviceState && Object.keys(deviceState.trustedPhones).length);
      if (["addProject", "removeProject", "checkProjects", "revoke", "allowTerminal", "disableTerminal", "disableVPN", "configureVPN", "cancelChange"].includes(command?.action)
          || command?.confirmReplacement === true && ["open", "rotate"].includes(command.action)) {
        if (!pairingGeneration || command.generation !== pairingGeneration
            || command.revision !== access.revision()) return {ok: false, error: "stale_access"};
      }
      if (command?.action === "revoke") {
        if (!revoke?.()) return {ok: false, error: "not_ready"};
        for (const socket of relay.wss.clients) if (socket._outpostPath) socket.terminate();
        return {ok: true};
      }
      const projectReply = projects.request(command);
      if (projectReply) return projectReply;
      const local = terminal.request(command?.action, deviceState);
      if (local) return local;
      const response = access.request(command, paired);
      if (response?.access) {
        response.access.projects = projects.local();
        response.access.generation = pairingGeneration;
        response.access.terminal = terminal.status(deviceState);
        if (response.access.terminal) {
          response.access.phoneFingerprint = buildTrustedDeviceSummary(deviceState).trustedPhoneFingerprint;
        }
      }
      if (response) return response;
      const ready = !access.isChanging() && status.registered
        && ((status.lan && status.discovery) || (!paired && status.vpn));
      return pairing.request(command, ready ? deviceState : null);
    });
    launchBridge({
      config: { ...config, relayUrl: `ws://127.0.0.1:${relay.server.address().port}/relay` },
      printPairingQr: false,
      onShutdown: shutdown,
      pairingWindow: pairing,
      managedAccess: access,
      onRevokeReady(handler) { revoke = handler; },
      onPairingIdentity(state) {
        pairing.invalidate();
        pairingGeneration = randomUUID();
        deviceState = state;
      },
      onBridgeStatus(status) {
        writeBridgeStatus(mergeBridgeStatusForDaemon({
          ...status, listeners: relay.listenerStatus(), projectAccess: projects.summary(),
        }, readBridgeStatus({ env })), { env });
      },
    });
    return relay;
  } catch (error) {
    shutdown();
    // Permanent setup failures must not trigger a launchd restart loop.
    const lastError = relay
      ? "Could not initialize home pairing. Check the private control directory and installation."
      : error.code === "EADDRINUSE"
      ? "Outpost’s relay port is in use. Stop the other service or choose another port."
      : "Could not start the managed home service. Check the installation and connection settings.";
    writeBridgeStatus({state: "error", connectionStatus: "error", pid: process.pid, lastError}, {env});
    console.error("[outpost] " + lastError);
  }
}

// Prepares config + launchd state and optionally waits for the fresh pairing payload written by the service.
async function startMacOSBridgeService({
  env = process.env,
  platform = process.platform,
  fsImpl = fs,
  execFileSyncImpl = execFileSync,
  osImpl = os,
  nodePath = process.execPath,
  cliPath = path.resolve(__dirname, "..", "bin", "outpost.js"),
  waitForPairing = false,
  pairingTimeoutMs = DEFAULT_PAIRING_WAIT_TIMEOUT_MS,
  pairingPollIntervalMs = DEFAULT_PAIRING_WAIT_INTERVAL_MS,
} = {}) {
  assertDarwinPlatform(platform);
  const config = readBridgeConfig({ env });
  assertRelayConfigured(config);
  const startedAt = Date.now();

  writeDaemonConfig(config, { env, fsImpl });
  clearPairingSession({ env, fsImpl });
  clearBridgeStatus({ env, fsImpl });
  ensureOutpostStateDir({ env, fsImpl, osImpl });
  ensureOutpostLogsDir({ env, fsImpl, osImpl });

  const plistPath = writeLaunchAgentPlist({
    env,
    fsImpl,
    osImpl,
    nodePath,
    cliPath,
  });
  restartLaunchAgent({
    env,
    execFileSyncImpl,
    plistPath,
  });

  if (!waitForPairing) {
    return {
      plistPath,
      pairingSession: null,
    };
  }

  const pairingSession = await waitForFreshPairingSession({
    env,
    fsImpl,
    startedAt,
    timeoutMs: pairingTimeoutMs,
    intervalMs: pairingPollIntervalMs,
  });
  return {
    plistPath,
    pairingSession,
  };
}

// Restarts the installed LaunchAgent without rewriting relay config, regenerating the plist so
// legacy launch definitions pick up the current Node/CLI paths and launch policy.
async function restartMacOSBridgeService({
  env = process.env,
  platform = process.platform,
  fsImpl = fs,
  execFileSyncImpl = execFileSync,
  osImpl = os,
  nodePath = process.execPath,
  cliPath = path.resolve(__dirname, "..", "bin", "outpost.js"),
  waitForPairing = false,
  pairingTimeoutMs = DEFAULT_PAIRING_WAIT_TIMEOUT_MS,
  pairingPollIntervalMs = DEFAULT_PAIRING_WAIT_INTERVAL_MS,
} = {}) {
  assertDarwinPlatform(platform);
  const plistPath = resolveLaunchAgentPlistPath({ env, osImpl });
  if (!fsImpl.existsSync(plistPath)) {
    return startMacOSBridgeService({
      env,
      platform,
      fsImpl,
      execFileSyncImpl,
      osImpl,
      nodePath,
      cliPath,
      waitForPairing,
      pairingTimeoutMs,
      pairingPollIntervalMs,
    });
  }

  const startedAt = Date.now();
  if (waitForPairing) {
    clearPairingSession({ env, fsImpl });
  }

  ensureOutpostStateDir({ env, fsImpl, osImpl });
  ensureOutpostLogsDir({ env, fsImpl, osImpl });
  writeLaunchAgentPlist({
    env,
    fsImpl,
    osImpl,
    nodePath,
    cliPath,
  });
  restartLaunchAgent({
    env,
    execFileSyncImpl,
    plistPath,
  });

  if (waitForPairing) {
    const pairingSession = await waitForFreshPairingSession({
      env,
      fsImpl,
      startedAt,
      timeoutMs: pairingTimeoutMs,
      intervalMs: pairingPollIntervalMs,
    });
    return {
      plistPath,
      pairingSession,
    };
  }

  return {
    plistPath,
    pairingSession: null,
  };
}

function stopMacOSBridgeService({
  env = process.env,
  platform = process.platform,
  execFileSyncImpl = execFileSync,
  fsImpl = fs,
  processImpl = process,
} = {}) {
  assertDarwinPlatform(platform);
  const previousStatus = readBridgeStatus({ env, fsImpl });
  bootoutLaunchAgent({
    env,
    execFileSyncImpl,
    ignoreMissing: true,
  });
  terminateRecordedBridgeProcess(previousStatus, {
    execFileSyncImpl,
    processImpl,
  });
  clearPairingSession({ env, fsImpl });
  clearBridgeStatus({ env, fsImpl });
}

// Removes launchd ownership of the bridge (unload + plist) while preserving daemon config,
// logs, device trust, and pairing identity for a future reinstall.
function uninstallMacOSBridgeService({
  env = process.env,
  platform = process.platform,
  execFileSyncImpl = execFileSync,
  fsImpl = fs,
  osImpl = os,
  processImpl = process,
} = {}) {
  assertDarwinPlatform(platform);
  const plistPath = resolveLaunchAgentPlistPath({ env, osImpl });
  const removed = fsImpl.existsSync(plistPath);
  // Stop first: a real bootout failure throws here and leaves the plist on disk.
  stopMacOSBridgeService({
    env,
    platform,
    execFileSyncImpl,
    fsImpl,
    processImpl,
  });
  fsImpl.rmSync(plistPath, { force: true });
  return { plistPath, removed };
}

// Revokes pairing immediately on macOS by stopping the daemon before rotating identity/trust state.
function resetMacOSBridgePairing({
  env = process.env,
  platform = process.platform,
  execFileSyncImpl = execFileSync,
  fsImpl = fs,
  resetBridgePairingImpl = resetBridgeTrustState,
} = {}) {
  assertDarwinPlatform(platform);
  stopMacOSBridgeService({
    env,
    platform,
    execFileSyncImpl,
    fsImpl,
  });
  return resetBridgePairingImpl();
}

// Stops orphaned run-service processes left behind when launchd reports the job missing.
function terminateRecordedBridgeProcess(status, {
  execFileSyncImpl = execFileSync,
  processImpl = process,
} = {}) {
  const pid = Number(status?.pid);
  if (!Number.isInteger(pid) || pid <= 0 || pid === processImpl.pid) {
    return false;
  }

  if (!isRecordedOutpostBridgeProcess(pid, { execFileSyncImpl })) {
    return false;
  }

  try {
    processImpl.kill(pid, "SIGTERM");
    return true;
  } catch {
    return false;
  }
}

// Checks the command line before killing so stale status files cannot target unrelated processes.
function isRecordedOutpostBridgeProcess(pid, { execFileSyncImpl = execFileSync } = {}) {
  try {
    const command = execFileSyncImpl("ps", [
      "-p",
      String(pid),
      "-o",
      "command=",
    ], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
    return command.includes("outpost")
      && command.includes("run-service");
  } catch {
    return false;
  }
}

function getMacOSBridgeServiceStatus({
  env = process.env,
  platform = process.platform,
  execFileSyncImpl = execFileSync,
  fsImpl = fs,
} = {}) {
  assertDarwinPlatform(platform);
  const launchd = readLaunchAgentState({ env, execFileSyncImpl });
  return {
    label: SERVICE_LABEL,
    platform: "darwin",
    installed: fsImpl.existsSync(resolveLaunchAgentPlistPath({ env })),
    launchdLoaded: launchd.loaded,
    launchdPid: launchd.pid,
    daemonConfig: readDaemonConfig({ env, fsImpl }),
    bridgeStatus: readBridgeStatus({ env, fsImpl }),
    pairingSession: readPairingSession({ env, fsImpl }),
    trustedDevice: buildTrustedDeviceSummary(readBridgeDeviceState()),
    stdoutLogPath: resolveBridgeStdoutLogPath({ env }),
    stderrLogPath: resolveBridgeStderrLogPath({ env }),
  };
}

function printMacOSBridgeServiceStatus(options = {}) {
  const status = getMacOSBridgeServiceStatus(options);
  const bridgeState = status.bridgeStatus?.state || "unknown";
  const connectionStatus = status.bridgeStatus?.connectionStatus || "unknown";
  const pairingCreatedAt = status.pairingSession?.createdAt || "none";
  const activeDevice = status.bridgeStatus?.activeDevice || status.bridgeStatus?.activePhone;
  const trustedPhoneCount = status.trustedDevice?.trustedPhoneCount || 0;
  const activeDeviceName = formatDeviceKind(activeDevice?.deviceKind) || "device";
  const trustedDeviceName = formatDeviceKind(status.trustedDevice?.lastSeenDeviceKind) || "device";
  console.log(`[outpost] Service label: ${status.label}`);
  console.log(`[outpost] Installed: ${status.installed ? "yes" : "no"}`);
  console.log(`[outpost] Launchd loaded: ${status.launchdLoaded ? "yes" : "no"}`);
  console.log(`[outpost] PID: ${status.launchdPid || status.bridgeStatus?.pid || "unknown"}`);
  console.log(`[outpost] Bridge state: ${bridgeState}`);
  console.log(`[outpost] Connection: ${connectionStatus}`);
  console.log(`[outpost] Active ${activeDeviceName}: ${activeDevice?.connected ? activeDevice.phoneFingerprint || "yes" : "no"}`);
  console.log(`[outpost] Trusted ${trustedDeviceName}: ${trustedPhoneCount > 0 ? "yes" : "no"}`);
  console.log(`[outpost] Pairing payload: ${pairingCreatedAt}`);
  console.log(`[outpost] Stdout log: ${status.stdoutLogPath}`);
  console.log(`[outpost] Stderr log: ${status.stderrLogPath}`);
}

function printMacOSBridgePairingQr({ pairingSession = null, env = process.env, fsImpl = fs } = {}) {
  const nextPairingSession = pairingSession || readPairingSession({ env, fsImpl });
  if (!nextPairingSession?.pairingPayload) {
    throw new Error("The macOS bridge service did not publish a pairing payload yet.");
  }

  printQR(nextPairingSession);
}

// Persists a launch agent that always runs the Node CLI entrypoint in service mode.
function writeLaunchAgentPlist({
  exclusive = false,
  env = process.env,
  fsImpl = fs,
  osImpl = os,
  nodePath = process.execPath,
  cliPath = path.resolve(__dirname, "..", "bin", "outpost.js"),
} = {}) {
  const plistPath = resolveLaunchAgentPlistPath({ env, osImpl });
  const stateDir = resolveOutpostStateDir({ env, osImpl });
  const stdoutLogPath = resolveBridgeStdoutLogPath({ env, osImpl });
  const stderrLogPath = resolveBridgeStderrLogPath({ env, osImpl });
  const homeDir = env.HOME || osImpl.homedir();
  const serialized = buildLaunchAgentPlist({
    homeDir,
    pathEnv: env.PATH || "",
    stateDir,
    stdoutLogPath,
    stderrLogPath,
    nodePath,
    cliPath,
  });

  fsImpl.mkdirSync(path.dirname(plistPath), { recursive: true });
  fsImpl.writeFileSync(plistPath, serialized, exclusive ? {flag: "wx", mode: 0o600} : "utf8");
  return plistPath;
}

function buildLaunchAgentPlist({
  homeDir,
  pathEnv,
  stateDir,
  stdoutLogPath,
  stderrLogPath,
  nodePath,
  cliPath,
}) {
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${escapeXml(SERVICE_LABEL)}</string>
  <key>ProgramArguments</key>
  <array>
${buildLaunchAgentProgramArguments({ nodePath, cliPath })
    .map((argument) => `    <string>${escapeXml(argument)}</string>`)
    .join("\n")}
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
  <key>WorkingDirectory</key>
  <string>${escapeXml(homeDir)}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>HOME</key>
    <string>${escapeXml(homeDir)}</string>
    <key>PATH</key>
    <string>${escapeXml(pathEnv)}</string>
    <key>OUTPOST_DEVICE_STATE_DIR</key>
    <string>${escapeXml(stateDir)}</string>
  </dict>
  <key>StandardOutPath</key>
  <string>${escapeXml(stdoutLogPath)}</string>
  <key>StandardErrorPath</key>
  <string>${escapeXml(stderrLogPath)}</string>
</dict>
</plist>
`;
}

async function waitForFreshPairingSession({
  env = process.env,
  fsImpl = fs,
  startedAt = Date.now(),
  timeoutMs = DEFAULT_PAIRING_WAIT_TIMEOUT_MS,
  intervalMs = DEFAULT_PAIRING_WAIT_INTERVAL_MS,
} = {}) {
  const deadline = Date.now() + timeoutMs;

  while (Date.now() <= deadline) {
    const pairingSession = readPairingSession({ env, fsImpl });
    const createdAt = Date.parse(pairingSession?.createdAt || "");
    if (
      pairingSession?.pairingPayload
      && Number.isFinite(createdAt)
      && createdAt >= startedAt
    ) {
      return pairingSession;
    }
    await sleep(intervalMs);
  }

  throw new Error(
    `Timed out waiting for the macOS bridge service to publish a pairing QR. `
    + `Check ${resolveBridgeStderrLogPath({ env })}.`
  );
}

function restartLaunchAgent({
  env = process.env,
  execFileSyncImpl = execFileSync,
  plistPath,
} = {}) {
  bootoutLaunchAgent({
    env,
    execFileSyncImpl,
    ignoreMissing: true,
  });
  execFileSyncImpl("launchctl", [
    "bootstrap",
    launchAgentDomain(env),
    plistPath,
  ], { stdio: ["ignore", "ignore", "pipe"] });
  execFileSyncImpl("launchctl", [
    "kickstart",
    "-k",
    launchAgentLabelDomain(env),
  ], { stdio: ["ignore", "ignore", "pipe"] });
}

function bootoutLaunchAgent({
  env = process.env,
  execFileSyncImpl = execFileSync,
  ignoreMissing = false,
} = {}) {
  const bootoutTargets = [
    // Some macOS setups only fully unload the agent when bootout targets the plist path.
    [launchAgentDomain(env), resolveLaunchAgentPlistPath({ env })],
    [launchAgentLabelDomain(env)],
  ];
  let lastError = null;

  for (const targetArgs of bootoutTargets) {
    try {
      execFileSyncImpl("launchctl", [
        "bootout",
        ...targetArgs,
      ], { stdio: ["ignore", "ignore", "pipe"] });
      return;
    } catch (error) {
      lastError = error;
    }
  }

  if (ignoreMissing && isMissingLaunchAgentError(lastError)) {
    return;
  }
  throw lastError;
}

function readLaunchAgentState({
  env = process.env,
  execFileSyncImpl = execFileSync,
} = {}) {
  try {
    const output = execFileSyncImpl("launchctl", [
      "print",
      launchAgentLabelDomain(env),
    ], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    return {
      loaded: true,
      pid: parseLaunchdPid(output),
      raw: output,
    };
  } catch (error) {
    if (isMissingLaunchAgentError(error)) {
      return {
        loaded: false,
        pid: null,
        raw: "",
      };
    }
    throw error;
  }
}

function resolveLaunchAgentPlistPath({ env = process.env, osImpl = os } = {}) {
  const homeDir = env.HOME || osImpl.homedir();
  return path.join(homeDir, "Library", "LaunchAgents", `${SERVICE_LABEL}.plist`);
}

function assertDarwinPlatform(platform = process.platform) {
  if (platform !== "darwin") {
    throw new Error("macOS bridge service management is only available on macOS.");
  }
}

function assertRelayConfigured(config) {
  if (typeof config?.relayUrl === "string" && config.relayUrl.trim()) {
    return;
  }
  throw new Error("No relay URL configured. Run ./run-local-outpost.sh or set OUTPOST_RELAY before enabling the macOS bridge service.");
}

function launchAgentDomain(env) {
  return `gui/${resolveUid(env)}`;
}

function launchAgentLabelDomain(env) {
  return `${launchAgentDomain(env)}/${SERVICE_LABEL}`;
}

function resolveUid(env) {
  if (typeof process.getuid === "function") {
    return process.getuid();
  }

  const uid = Number.parseInt(env.UID || "", 10);
  if (Number.isFinite(uid)) {
    return uid;
  }

  throw new Error("Could not determine the current macOS user id for launchctl.");
}

function parseLaunchdPid(output) {
  const match = typeof output === "string" ? output.match(/\bpid = (\d+)/) : null;
  return match ? Number.parseInt(match[1], 10) : null;
}

function isMissingLaunchAgentError(error) {
  const combined = [
    error?.message,
    error?.stderr?.toString?.("utf8"),
    error?.stdout?.toString?.("utf8"),
  ].filter(Boolean).join("\n").toLowerCase();
  return combined.includes("could not find service")
    || combined.includes("service could not be found")
    || combined.includes("no such process");
}

function escapeXml(value) {
  return String(value)
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&apos;");
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function mergeBridgeStatusForDaemon(nextStatus, persistedStatus) {
  if (!nextStatus || typeof nextStatus !== "object") {
    return nextStatus;
  }

  const lastError = normalizeNonEmptyString(nextStatus.lastError);
  if (lastError || nextStatus.connectionStatus === "connected") {
    return nextStatus;
  }

  if (
    nextStatus.codexLaunchState !== "starting"
    || (nextStatus.connectionStatus !== "starting" && nextStatus.connectionStatus !== "connecting")
  ) {
    return nextStatus;
  }

  const persistedError = normalizeNonEmptyString(persistedStatus?.lastError);
  if (!persistedError) {
    return nextStatus;
  }

  return {
    ...nextStatus,
    lastError: persistedError,
  };
}

function normalizeNonEmptyString(value) {
  return typeof value === "string" && value.trim() ? value.trim() : "";
}

function buildTrustedDeviceSummary(deviceState) {
  const trustedPhoneEntries = Object.entries(deviceState?.trustedPhones || {})
    .filter(([phoneDeviceId, publicKey]) => normalizeNonEmptyString(phoneDeviceId) && normalizeNonEmptyString(publicKey));
  const firstTrustedPhoneId = trustedPhoneEntries[0]?.[0] || "";
  const lastSeenPhoneAppVersion = normalizeNonEmptyString(deviceState?.lastSeenPhoneAppVersion) || null;
  return {
    macDeviceFingerprint: shortFingerprint(deviceState?.macDeviceId),
    trustedPhoneCount: trustedPhoneEntries.length,
    trustedPhoneFingerprint: shortFingerprint(firstTrustedPhoneId),
    lastSeenDeviceKind: normalizeNonEmptyString(deviceState?.lastSeenDeviceKind) || (lastSeenPhoneAppVersion ? "iphone" : null),
    lastSeenPhoneAppVersion,
  };
}

function formatDeviceKind(deviceKind) {
  const normalized = normalizeNonEmptyString(deviceKind).toLowerCase();
  if (normalized === "iphone") {
    return "iPhone";
  }
  if (normalized === "android") {
    return "Android";
  }
  if (normalized === "mac") {
    return "Mac";
  }
  return "";
}

function shortFingerprint(value) {
  const normalized = normalizeNonEmptyString(value);
  if (!normalized) {
    return null;
  }
  return createHash("sha256").update(normalized).digest("hex").slice(0, 8);
}

module.exports = {
  readLaunchAgentState,
  writeLaunchAgentPlist,
  buildTrustedDeviceSummary,
  buildLaunchAgentPlist,
  buildLaunchAgentProgramArguments,
  getMacOSBridgeServiceStatus,
  mergeBridgeStatusForDaemon,
  printMacOSBridgePairingQr,
  printMacOSBridgeServiceStatus,
  resetMacOSBridgePairing,
  resolveLaunchAgentPlistPath,
  restartMacOSBridgeService,
  runMacOSBridgeService,
  startMacOSBridgeService,
  stopMacOSBridgeService,
  uninstallMacOSBridgeService,
};
