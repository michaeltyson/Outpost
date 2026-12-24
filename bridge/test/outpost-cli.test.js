// Modified by Michael Tyson for Outpost.
// FILE: outpost-cli.test.js
// Purpose: Verifies the public CLI exposes version, service control, and machine-readable status output.
// Layer: Integration-lite test
// Exports: node:test suite
// Depends on: node:test, node:assert/strict, child_process, path, ../package.json, ../bin/outpost

const test = require("node:test");
const assert = require("node:assert/strict");
const { execFileSync } = require("child_process");
const path = require("path");
const { version } = require("../package.json");
const { main, runCli } = require("../bin/outpost");

test("outpost --version prints the package version", () => {
  const cliPath = path.join(__dirname, "..", "bin", "outpost.js");
  const output = execFileSync(process.execPath, [cliPath, "--version"], {
    encoding: "utf8",
  }).trim();

  assert.equal(output, version);
});

test("outpost restart kickstarts the installed macOS service without requiring relay config", async () => {
  const calls = [];
  const messages = [];

  await main({
    argv: ["node", "outpost", "restart"],
    platform: "darwin",
    consoleImpl: {
      log(message) {
        messages.push(message);
      },
      error(message) {
        messages.push(message);
      },
    },
    exitImpl(code) {
      throw new Error(`unexpected exit ${code}`);
    },
    deps: {
      async restartMacOSBridgeService() {
        calls.push("restart-service");
        return {
          plistPath: "/tmp/outpost.plist",
          pairingSession: null,
        };
      },
    },
  });

  assert.deepEqual(calls, [
    "restart-service",
  ]);
  assert.deepEqual(messages, [
    "[outpost] macOS bridge service restarted.",
  ]);
});

test("outpost start refreshes macOS service config and plist", async () => {
  const calls = [];
  const messages = [];

  await main({
    argv: ["node", "outpost", "start"],
    platform: "darwin",
    consoleImpl: {
      log(message) {
        messages.push(message);
      },
      error(message) {
        messages.push(message);
      },
    },
    exitImpl(code) {
      throw new Error(`unexpected exit ${code}`);
    },
    deps: {
      async startMacOSBridgeService(options) {
        calls.push(["start-service", options]);
        return {
          plistPath: "/tmp/outpost.plist",
          pairingSession: null,
        };
      },
    },
  });

  assert.deepEqual(calls, [
    ["start-service", undefined],
  ]);
  assert.deepEqual(messages, [
    "[outpost] macOS bridge service is running.",
  ]);
});

test("outpost up shows a startup indicator while waiting for the pairing QR", async () => {
  const calls = [];
  const messages = [];

  await main({
    argv: ["node", "outpost", "up"],
    platform: "darwin",
    consoleImpl: {
      log(message) {
        messages.push(message);
      },
      error(message) {
        messages.push(message);
      },
    },
    exitImpl(code) {
      throw new Error(`unexpected exit ${code}`);
    },
    deps: {
      async startMacOSBridgeService(options) {
        calls.push(["start-service", options]);
        return {
          pairingSession: { pairingPayload: { sessionId: "session-up" } },
        };
      },
      printMacOSBridgePairingQr(options) {
        calls.push(["print-qr", options]);
      },
    },
  });

  assert.deepEqual(messages, [
    "[outpost] Starting bridge and pairing QR...",
  ]);
  assert.deepEqual(calls, [
    ["start-service", { waitForPairing: true }],
    ["print-qr", { pairingSession: { pairingPayload: { sessionId: "session-up" } } }],
  ]);
});

test("outpost qr refreshes service config and prints the pairing QR", async () => {
  const calls = [];
  const messages = [];

  await main({
    argv: ["node", "outpost", "qr"],
    platform: "darwin",
    consoleImpl: {
      log(message) {
        messages.push(message);
      },
      error(message) {
        messages.push(message);
      },
    },
    exitImpl(code) {
      throw new Error(`unexpected exit ${code}`);
    },
    deps: {
      async startMacOSBridgeService(options) {
        calls.push(["start-service", options]);
        return {
          pairingSession: { pairingPayload: { sessionId: "session-qr" } },
        };
      },
      printMacOSBridgePairingQr(options) {
        calls.push(["print-qr", options]);
      },
    },
  });

  assert.deepEqual(messages, [
    "[outpost] Refreshing bridge pairing QR...",
  ]);
  assert.deepEqual(calls, [
    ["start-service", { waitForPairing: true }],
    ["print-qr", { pairingSession: { pairingPayload: { sessionId: "session-qr" } } }],
  ]);
});

test("outpost pair is an alias for the QR refresh flow", async () => {
  const calls = [];

  await main({
    argv: ["node", "outpost", "pair"],
    platform: "darwin",
    consoleImpl: {
      log() {},
      error(message) {
        throw new Error(`unexpected error: ${message}`);
      },
    },
    exitImpl(code) {
      throw new Error(`unexpected exit ${code}`);
    },
    deps: {
      async startMacOSBridgeService(options) {
        calls.push(["start-service", options]);
        return {
          pairingSession: { pairingPayload: { sessionId: "session-pair" } },
        };
      },
      printMacOSBridgePairingQr(options) {
        calls.push(["print-qr", options]);
      },
    },
  });

  assert.deepEqual(calls, [
    ["start-service", { waitForPairing: true }],
    ["print-qr", { pairingSession: { pairingPayload: { sessionId: "session-pair" } } }],
  ]);
});

test("outpost pair --json exposes the refreshed pairing payload", async () => {
  const writes = [];
  const originalWrite = process.stdout.write;

  process.stdout.write = (chunk, encoding, callback) => {
    writes.push(String(chunk));
    if (typeof callback === "function") {
      callback();
    }
    return true;
  };

  try {
    await main({
      argv: ["node", "outpost", "pair", "--json"],
      platform: "darwin",
      consoleImpl: {
        log(message) {
          throw new Error(`unexpected log: ${message}`);
        },
        error(message) {
          throw new Error(`unexpected error: ${message}`);
        },
      },
      exitImpl(code) {
        throw new Error(`unexpected exit ${code}`);
      },
      deps: {
        async startMacOSBridgeService(options) {
          assert.deepEqual(options, { waitForPairing: true });
          return {
            plistPath: "/tmp/outpost.plist",
            pairingSession: {
              pairingPayload: {
                sessionId: "session-json-pair",
              },
            },
          };
        },
        printMacOSBridgePairingQr() {
          throw new Error("QR printer should not run for --json");
        },
      },
    });
  } finally {
    process.stdout.write = originalWrite;
  }

  const payload = JSON.parse(writes.join("").trim());
  assert.equal(payload.ok, true);
  assert.equal(payload.currentVersion, version);
  assert.equal(payload.plistPath, "/tmp/outpost.plist");
  assert.equal(payload.pairingSession?.pairingPayload?.sessionId, "session-json-pair");
});

test("outpost uninstall-service removes the launchd service definition", async () => {
  const calls = [];
  const messages = [];

  await main({
    argv: ["node", "outpost", "uninstall-service"],
    platform: "darwin",
    consoleImpl: {
      log(message) {
        messages.push(message);
      },
      error(message) {
        messages.push(message);
      },
    },
    exitImpl(code) {
      throw new Error(`unexpected exit ${code}`);
    },
    deps: {
      uninstallMacOSBridgeService() {
        calls.push("uninstall-service");
        return {
          plistPath: "/tmp/outpost.plist",
          removed: true,
        };
      },
    },
  });

  assert.deepEqual(calls, [
    "uninstall-service",
  ]);
  assert.deepEqual(messages, [
    "[outpost] Removed the macOS bridge service. You can now run `npm uninstall -g outpost`.",
  ]);
});

test("outpost uninstall-service --json reports the removed plist path", async () => {
  const writes = [];
  const originalWrite = process.stdout.write;

  process.stdout.write = (chunk, encoding, callback) => {
    writes.push(String(chunk));
    if (typeof callback === "function") {
      callback();
    }
    return true;
  };

  try {
    await main({
      argv: ["node", "outpost", "uninstall-service", "--json"],
      platform: "darwin",
      consoleImpl: {
        log(message) {
          throw new Error(`unexpected log: ${message}`);
        },
        error(message) {
          throw new Error(`unexpected error: ${message}`);
        },
      },
      exitImpl(code) {
        throw new Error(`unexpected exit ${code}`);
      },
      deps: {
        uninstallMacOSBridgeService() {
          return {
            plistPath: "/tmp/outpost.plist",
            removed: false,
          };
        },
      },
    });
  } finally {
    process.stdout.write = originalWrite;
  }

  const payload = JSON.parse(writes.join("").trim());
  assert.equal(payload.ok, true);
  assert.equal(payload.currentVersion, version);
  assert.equal(payload.plistPath, "/tmp/outpost.plist");
  assert.equal(payload.removed, false);
});

test("outpost uninstall-service is rejected on non-macOS platforms", async () => {
  const messages = [];
  let exitCode = null;

  await assert.rejects(
    main({
      argv: ["node", "outpost", "uninstall-service"],
      platform: "linux",
      consoleImpl: {
        log(message) {
          throw new Error(`unexpected log: ${message}`);
        },
        error(message) {
          messages.push(message);
        },
      },
      exitImpl(code) {
        exitCode = code;
        throw new Error("cli-exit");
      },
      deps: {
        uninstallMacOSBridgeService() {
          throw new Error("uninstall must not run on non-macOS platforms");
        },
      },
    }),
    /cli-exit/
  );

  assert.equal(exitCode, 1);
  assert.deepEqual(messages, [
    "[outpost] `uninstall-service` is only available on macOS. Use `outpost up` or `outpost run` for the foreground bridge on this OS.",
  ]);
});

test("runCli prints expected failures without a Node stack trace", async () => {
  const messages = [];
  let exitCode = null;

  await runCli({
    async mainImpl() {
      throw new Error("No relay URL configured. Run ./run-local-outpost.sh.");
    },
    consoleImpl: {
      error(message) {
        messages.push(message);
      },
    },
    exitImpl(code) {
      exitCode = code;
    },
  });

  assert.equal(exitCode, 1);
  assert.deepEqual(messages, [
    "[outpost] No relay URL configured. Run ./run-local-outpost.sh.",
  ]);
  assert.equal(messages.join("\n").includes("at "), false);
});

test("outpost status --json exposes daemon metadata without relay URLs", async () => {
  const writes = [];
  const originalWrite = process.stdout.write;

  process.stdout.write = (chunk, encoding, callback) => {
    writes.push(String(chunk));
    if (typeof callback === "function") {
      callback();
    }
    return true;
  };

  try {
    await main({
      argv: ["node", "outpost", "status", "--json"],
      platform: "darwin",
      consoleImpl: {
        log() {},
        error(message) {
          throw new Error(`unexpected error: ${message}`);
        },
      },
      exitImpl(code) {
        throw new Error(`unexpected exit ${code}`);
      },
      deps: {
        getMacOSBridgeServiceStatus() {
          return {
            daemonConfig: {
              relayUrl: "ws://127.0.0.1:9000/relay",
              pushServiceUrl: "https://push.example",
              keepMacAwakeEnabled: true,
            },
            bridgeStatus: {
              connectionStatus: "connected",
              pid: 77,
            },
            pairingSession: {
              pairingPayload: {
                relay: "ws://127.0.0.1:9000/relay",
                sessionId: "session-json",
                macIdentityPublicKey: "pub-key-json",
                expiresAt: 1_900_000_000_000,
              },
              pairingCode: "ABCDEFGHJK",
            },
          };
        },
        printMacOSBridgeServiceStatus() {
          throw new Error("status printer should not run for --json");
        },
      },
    });
  } finally {
    process.stdout.write = originalWrite;
  }

  const payload = JSON.parse(writes.join("").trim());
  assert.equal(payload.currentVersion, version);
  assert.equal(payload.daemonConfig?.relayUrl, undefined);
  assert.equal(payload.daemonConfig?.pushServiceUrl, undefined);
  assert.equal(payload.daemonConfig?.relayConfigured, true);
  assert.equal(payload.daemonConfig?.pushServiceConfigured, true);
  assert.equal(payload.daemonConfig?.keepMacAwakeEnabled, true);
  assert.equal(payload.bridgeStatus?.connectionStatus, "connected");
  assert.equal(payload.pairingSession?.pairingPayload?.relay, undefined);
  assert.equal(payload.pairingSession?.pairingPayload?.sessionId, undefined);
  assert.equal(payload.pairingSession?.pairingPayload?.macIdentityPublicKey, undefined);
  assert.equal(payload.pairingSession?.pairingPayload?.hasRelay, true);
  assert.equal(payload.pairingSession?.pairingPayload?.hasSessionId, true);
  assert.equal(payload.pairingSession?.pairingPayload?.hasMacIdentityPublicKey, true);
  assert.equal(payload.pairingSession?.pairingPayload?.expiresAt, 1_900_000_000_000);
  assert.equal(writes.join("").includes("ws://127.0.0.1:9000/relay"), false);
  assert.equal(writes.join("").includes("session-json"), false);
});

test("run only stores pairing sessions for opted-in isolated launchers", async () => {
  const argv = ["node", "outpost", "run"];
  const env = { OUTPOST_SAVE_PAIRING_SESSION: "1", OUTPOST_DEVICE_STATE_DIR: "/tmp/example" };
  const saved = [];
  let options;
  const deps = {
    startBridge(config) { options = config; },
    writePairingSession(session, config) { saved.push([session, config.env]); },
  };
  await main({ argv, env, deps });
  assert.equal(options.printPairingQr, false);
  options.onPairingSession({ pairingPayload: {} });
  assert.deepEqual(saved, [[{ pairingPayload: {} }, env]]);
  for (const partial of [{ OUTPOST_SAVE_PAIRING_SESSION: "1" }, { OUTPOST_DEVICE_STATE_DIR: "/tmp/example" }]) {
    await main({ argv, env: partial, deps });
    assert.equal(options, undefined);
  }
});

test("only the current LaunchAgent starts the bundled service after an upgrade", async () => {
  const argv = ["node", "outpost", "run-service"];
  let starts = 0;
  const deps = { runMacOSBridgeService() { starts++; } };
  await main({ argv, deps, env: { REMODEX_DEVICE_STATE_DIR: "/tmp/previous" } });
  assert.equal(starts, 0);
  await main({ argv, deps, env: { OUTPOST_DEVICE_STATE_DIR: "/tmp/current" } });
  assert.equal(starts, 1);
});
