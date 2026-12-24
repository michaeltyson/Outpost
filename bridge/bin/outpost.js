#!/usr/bin/env node
// Modified by Michael Tyson for Outpost.
// FILE: outpost.js
// Purpose: CLI surface for foreground bridge runs, pairing reset, thread resume, and macOS service control.
// Layer: CLI binary
// Exports: none
// Depends on: ../src

const {
  getMacOSBridgeServiceStatus,
  printMacOSBridgePairingQr,
  printMacOSBridgeServiceStatus,
  readBridgeConfig,
  resetMacOSBridgePairing,
  restartMacOSBridgeService,
  runMacOSBridgeService,
  startBridge,
  startMacOSBridgeService,
  stopMacOSBridgeService,
  uninstallMacOSBridgeService,
  resetBridgePairing,
  openLastActiveThread,
  watchThreadRollout,
} = require("../src");
const { version } = require("../package.json");

const defaultDeps = {
  writePairingSession: require("../src/daemon-state").writePairingSession,
  getMacOSBridgeServiceStatus,
  printMacOSBridgePairingQr,
  printMacOSBridgeServiceStatus,
  readBridgeConfig,
  resetMacOSBridgePairing,
  restartMacOSBridgeService,
  runMacOSBridgeService,
  startBridge,
  startMacOSBridgeService,
  stopMacOSBridgeService,
  uninstallMacOSBridgeService,
  resetBridgePairing,
  openLastActiveThread,
  watchThreadRollout,
};

if (require.main === module) {
  void runCli();
}

// ─── ENTRY POINT ─────────────────────────────────────────────

// Runs the CLI process and turns expected configuration failures into readable terminal output.
async function runCli({
  mainImpl = main,
  consoleImpl = console,
  exitImpl = process.exit,
} = {}) {
  try {
    await mainImpl();
  } catch (error) {
    const rawMessage = error && typeof error.message === "string"
      ? error.message.trim()
      : String(error || "Command failed");
    const message = rawMessage || "Command failed";
    consoleImpl.error(message.startsWith("[outpost]") ? message : `[outpost] ${message}`);
    exitImpl(1);
  }
}

async function main({
  argv = process.argv,
  platform = process.platform,
  env = process.env,
  consoleImpl = console,
  exitImpl = process.exit,
  deps = defaultDeps,
} = {}) {
  const { command, jsonOutput, watchThreadId } = parseCliArgs(argv.slice(2));

  if (isVersionCommand(command)) {
    emitVersion({ jsonOutput, consoleImpl });
    return;
  }

  if (command === "up") {
    if (platform === "darwin") {
      consoleImpl.log("[outpost] Starting bridge and pairing QR...");
      const result = await deps.startMacOSBridgeService({
        waitForPairing: true,
      });
      deps.printMacOSBridgePairingQr({
        pairingSession: result.pairingSession,
      });
      return;
    }

    deps.startBridge();
    return;
  }

  if (command === "run") {
    // A supervised local relay has no terminal. Use the daemon's private QR store.
    if (env.OUTPOST_SAVE_PAIRING_SESSION === "1" && env.OUTPOST_DEVICE_STATE_DIR) {
      deps.startBridge({
        printPairingQr: false,
        onPairingSession: (session) => deps.writePairingSession(session, { env }),
      });
    } else {
      deps.startBridge();
    }
    return;
  }

  if (command === "run-service") {
    // A previous LaunchAgent may still point into this app after an in-place update.
    // Exit successfully so launchd does not restart it against the new pairing.
    if (!env.OUTPOST_DEVICE_STATE_DIR?.trim()) return;
    await deps.runMacOSBridgeService();
    return;
  }

  if (command === "start") {
    assertMacOSCommand(command, {
      platform,
      consoleImpl,
      exitImpl,
    });
    const result = await deps.startMacOSBridgeService();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        pairingSession: sanitizePairingSessionForOutput(result?.pairingSession),
      },
      message: "[outpost] macOS bridge service is running.",
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "restart") {
    assertMacOSCommand(command, {
      platform,
      consoleImpl,
      exitImpl,
    });
    const result = await deps.restartMacOSBridgeService();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        pairingSession: sanitizePairingSessionForOutput(result?.pairingSession),
      },
      message: "[outpost] macOS bridge service restarted.",
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "qr" || command === "pair") {
    assertMacOSCommand(command, {
      platform,
      consoleImpl,
      exitImpl,
    });
    const result = await deps.startMacOSBridgeService({
      waitForPairing: true,
    });
    if (jsonOutput) {
      emitJson({
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        pairingSession: result?.pairingSession,
      });
      return;
    }

    consoleImpl.log("[outpost] Refreshing bridge pairing QR...");
    deps.printMacOSBridgePairingQr({
      pairingSession: result.pairingSession,
    });
    return;
  }

  if (command === "stop") {
    assertMacOSCommand(command, {
      platform,
      consoleImpl,
      exitImpl,
    });
    deps.stopMacOSBridgeService();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
      },
      message: "[outpost] macOS bridge service stopped.",
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "uninstall-service") {
    assertMacOSCommand(command, {
      platform,
      consoleImpl,
      exitImpl,
    });
    const result = deps.uninstallMacOSBridgeService();
    emitResult({
      payload: {
        ok: true,
        currentVersion: version,
        plistPath: result?.plistPath,
        removed: result?.removed,
      },
      message: "[outpost] Removed the macOS bridge service. You can now run `npm uninstall -g outpost`.",
      jsonOutput,
      consoleImpl,
    });
    return;
  }

  if (command === "status") {
    assertMacOSCommand(command, {
      platform,
      consoleImpl,
      exitImpl,
    });
    if (jsonOutput) {
      emitJson({
        ...sanitizeBridgeServiceStatusForOutput(deps.getMacOSBridgeServiceStatus()),
        currentVersion: version,
      });
      return;
    }
    deps.printMacOSBridgeServiceStatus();
    return;
  }

  if (command === "reset-pairing") {
    try {
      if (platform === "darwin") {
        deps.resetMacOSBridgePairing();
        emitResult({
          payload: {
            ok: true,
            currentVersion: version,
            platform: "darwin",
          },
          message: "[outpost] Stopped the macOS bridge service and cleared the saved pairing state. Run `outpost up` to pair again.",
          jsonOutput,
          consoleImpl,
        });
      } else {
        deps.resetBridgePairing();
        emitResult({
          payload: {
            ok: true,
            currentVersion: version,
            platform,
          },
          message: "[outpost] Cleared the saved pairing state. Run `outpost up` to pair again.",
          jsonOutput,
          consoleImpl,
        });
      }
    } catch (error) {
      consoleImpl.error(`[outpost] ${(error && error.message) || "Failed to clear the saved pairing state."}`);
      exitImpl(1);
    }
    return;
  }

  if (command === "resume") {
    try {
      const state = deps.openLastActiveThread();
      emitResult({
        payload: {
          ok: true,
          currentVersion: version,
          threadId: state.threadId,
          source: state.source || "unknown",
        },
        message: `[outpost] Opened last active thread: ${state.threadId} (${state.source || "unknown"})`,
        jsonOutput,
        consoleImpl,
      });
    } catch (error) {
      consoleImpl.error(`[outpost] ${(error && error.message) || "Failed to reopen the last thread."}`);
      exitImpl(1);
    }
    return;
  }

  if (command === "watch") {
    try {
      deps.watchThreadRollout(watchThreadId);
    } catch (error) {
      consoleImpl.error(`[outpost] ${(error && error.message) || "Failed to watch the thread rollout."}`);
      exitImpl(1);
    }
    return;
  }

  consoleImpl.error(`Unknown command: ${command}`);
  consoleImpl.error(
    "Usage: outpost up | outpost run | outpost start | outpost restart | outpost qr | outpost pair | outpost stop | outpost uninstall-service | outpost status | "
    + "outpost reset-pairing | outpost resume | outpost watch [threadId] | outpost --version | "
    + "append --json to start/restart/qr/pair/stop/uninstall-service/status/reset-pairing/resume for machine-readable output"
  );
  exitImpl(1);
}

function parseCliArgs(rawArgs) {
  const positionals = [];
  let jsonOutput = false;

  for (const arg of rawArgs) {
    if (arg === "--json") {
      jsonOutput = true;
      continue;
    }

    positionals.push(arg);
  }

  return {
    command: positionals[0] || "up",
    jsonOutput,
    watchThreadId: positionals[1] || "",
  };
}

function emitVersion({
  jsonOutput = false,
  consoleImpl = console,
} = {}) {
  if (jsonOutput) {
    emitJson({
      currentVersion: version,
    });
    return;
  }

  consoleImpl.log(version);
}

function emitResult({
  payload,
  message,
  jsonOutput = false,
  consoleImpl = console,
} = {}) {
  if (jsonOutput) {
    emitJson(payload);
    return;
  }

  consoleImpl.log(message);
}

function emitJson(payload) {
  process.stdout.write(`${JSON.stringify(payload, null, 2)}\n`);
}

// Keeps machine-readable CLI output useful without exposing relay endpoints or live pairing payloads.
function sanitizeBridgeServiceStatusForOutput(status = {}) {
  const sanitized = {
    ...status,
    daemonConfig: sanitizeDaemonConfigForOutput(status.daemonConfig),
    pairingSession: sanitizePairingSessionForOutput(status.pairingSession),
  };
  return sanitized;
}

function sanitizeDaemonConfigForOutput(config) {
  if (!config || typeof config !== "object") {
    return config || null;
  }
  const { relayUrl, pushServiceUrl, ...rest } = config;
  return {
    ...rest,
    relayConfigured: Boolean(relayUrl),
    pushServiceConfigured: Boolean(pushServiceUrl),
  };
}

function sanitizePairingSessionForOutput(pairingSession) {
  if (!pairingSession || typeof pairingSession !== "object") {
    return pairingSession || null;
  }
  const payload = pairingSession.pairingPayload || {};
  return {
    createdAt: pairingSession.createdAt,
    pairingCode: pairingSession.pairingCode,
    pairingPayload: {
      v: payload.v,
      expiresAt: payload.expiresAt,
      hasRelay: Boolean(payload.relay),
      hasSessionId: Boolean(payload.sessionId),
      hasMacIdentityPublicKey: Boolean(payload.macIdentityPublicKey),
      displayName: payload.displayName,
    },
  };
}

function assertMacOSCommand(name, {
  platform = process.platform,
  consoleImpl = console,
  exitImpl = process.exit,
} = {}) {
  if (platform === "darwin") {
    return;
  }

  consoleImpl.error(`[outpost] \`${name}\` is only available on macOS. Use \`outpost up\` or \`outpost run\` for the foreground bridge on this OS.`);
  exitImpl(1);
}

function isVersionCommand(value) {
  return value === "-v" || value === "--v" || value === "-V" || value === "--version" || value === "version";
}

module.exports = {
  isVersionCommand,
  main,
  runCli,
};
