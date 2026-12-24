const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const { readBridgeConfig } = require("../src/bridge-config");

test("readBridgeConfig keeps safe defaults and explicit overrides", () => {
  const macConfig = readBridgeConfig({
    env: {},
    platform: "darwin",
    runtimeRoot: "/tmp/remodex-package",
    fsImpl: {
      existsSync: () => false,
      readFileSync: () => {
        throw new Error("unexpected read");
      },
    },
  });
  const persistedKeepAwakeConfig = readBridgeConfig({
    env: {
      OUTPOST_DEVICE_STATE_DIR: "/tmp/outpost-state",
    },
    platform: "darwin",
    runtimeRoot: "/tmp/remodex-package",
    fsImpl: {
      existsSync(targetPath) {
        return targetPath === "/tmp/outpost-state/daemon-config.json";
      },
      readFileSync(targetPath) {
        if (targetPath === "/tmp/outpost-state/daemon-config.json") {
          return JSON.stringify({ keepMacAwakeEnabled: false });
        }
        throw new Error("unexpected read");
      },
    },
  });
  const macEndpointConfig = readBridgeConfig({
    env: { REMODEX_CODEX_ENDPOINT: "ws://localhost:8080" },
    platform: "darwin",
    runtimeRoot: "/tmp/remodex-package",
    fsImpl: {
      existsSync: () => false,
      readFileSync: () => {
        throw new Error("unexpected read");
      },
    },
  });
  const linuxConfig = readBridgeConfig({
    env: {},
    platform: "linux",
    runtimeRoot: "/tmp/remodex-package",
    fsImpl: {
      existsSync: () => false,
      readFileSync: () => {
        throw new Error("unexpected read");
      },
    },
  });
  const explicitOnConfig = readBridgeConfig({
    env: {
      REMODEX_CODEX_ENDPOINT: "ws://localhost:8080",
      REMODEX_DESKTOP_IPC_SOCKET: "/tmp/remodex-ipc.sock",
    },
    platform: "darwin",
    runtimeRoot: "/tmp/remodex-package",
    fsImpl: {
      existsSync: () => false,
      readFileSync: () => {
        throw new Error("unexpected read");
      },
    },
  });
  const explicitOffConfig = readBridgeConfig({
    env: {
      REMODEX_DESKTOP_IPC_LIVE_SYNC: "false",
      REMODEX_DESKTOP_IPC_SNAPSHOT_DEBOUNCE_MS: "25",
      REMODEX_KEEP_MAC_AWAKE: "false",
    },
    platform: "darwin",
    runtimeRoot: "/tmp/remodex-package",
    fsImpl: {
      existsSync: () => false,
      readFileSync: () => {
        throw new Error("unexpected read");
      },
    },
  });
  assert.equal(macConfig.keepMacAwakeEnabled, false);
  assert.equal(macEndpointConfig.codexEndpoint, "ws://localhost:8080");
  assert.equal(linuxConfig.codexEndpoint, "");
  assert.equal(macConfig.relayUrl, "");
  assert.equal(macConfig.pushServiceUrl, "");
  assert.equal(macConfig.desktopIpcLiveSyncEnabled, true);
  assert.equal(macConfig.desktopIpcSnapshotDebounceMs, 75);
  assert.equal(persistedKeepAwakeConfig.keepMacAwakeEnabled, false);
  assert.equal(explicitOnConfig.desktopIpcSocketPath, "/tmp/remodex-ipc.sock");
  assert.equal(explicitOffConfig.desktopIpcLiveSyncEnabled, false);
  assert.equal(explicitOffConfig.desktopIpcSnapshotDebounceMs, 25);
  assert.equal(explicitOffConfig.keepMacAwakeEnabled, false);
});

test("readBridgeConfig discovers the current Desktop bundle and honors an explicit path", () => {
  const modernBundle = "/Applications/ChatGPT.app";
  const modernBinary = path.join(modernBundle, "Contents", "Resources", "codex-cli", "bin", "codex");
  const options = {
    platform: "darwin",
    fsImpl: {
      existsSync: () => false,
      statSync(targetPath) {
        if (targetPath === modernBinary) return { isFile: () => true };
        throw new Error("file not found");
      },
    },
  };
  assert.equal(readBridgeConfig({ ...options, env: {} }).codexAppPath, modernBundle);
  assert.equal(readBridgeConfig({
    ...options,
    env: { REMODEX_CODEX_APP_PATH: "/custom/Codex.app" },
  }).codexAppPath, "/custom/Codex.app");
});

test("readBridgeConfig uses only the packaged relay default outside a source checkout", () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-package-"));
  const srcDir = path.join(tempRoot, "src");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.writeFileSync(
    path.join(srcDir, "private-defaults.json"),
    JSON.stringify({ relayUrl: "wss://relay.example/relay" }),
    "utf8"
  );

  const config = readBridgeConfig({
    env: {},
    runtimeRoot: tempRoot,
    fsImpl: fs,
  });

  assert.equal(config.relayUrl, "wss://relay.example/relay");
  assert.equal(config.pushServiceUrl, "");
});

test("readBridgeConfig uses a packaged push default only when it is explicitly provided", () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-package-"));
  const srcDir = path.join(tempRoot, "src");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.writeFileSync(
    path.join(srcDir, "private-defaults.json"),
    JSON.stringify({
      relayUrl: "wss://relay.example/relay",
      pushServiceUrl: "https://relay.example",
    }),
    "utf8"
  );

  const config = readBridgeConfig({
    env: {},
    runtimeRoot: tempRoot,
    fsImpl: fs,
  });

  assert.equal(config.relayUrl, "wss://relay.example/relay");
  assert.equal(config.pushServiceUrl, "https://relay.example");
});

test("readBridgeConfig does not use the hosted fallback inside a source checkout", () => {
  const config = readBridgeConfig({
    env: {},
    runtimeRoot: "/workspace/bridge",
    fsImpl: {
      existsSync(targetPath) {
        return targetPath === "/workspace/.git";
      },
    },
  });

  assert.equal(config.relayUrl, "");
  assert.equal(config.pushServiceUrl, "");
});

test("readBridgeConfig preserves reverse-proxy subpaths when deriving push URLs", () => {
  const config = readBridgeConfig({
    env: {
      REMODEX_PUSH_SERVICE_URL: "https://relay.example/remodex",
    },
    runtimeRoot: "/workspace/bridge",
    fsImpl: {
      existsSync() {
        return false;
      },
    },
  });

  assert.equal(config.pushServiceUrl, "https://relay.example/remodex");
});

test("readBridgeConfig disables managed push defaults when a self-hosted relay override is set", () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-package-"));
  const srcDir = path.join(tempRoot, "src");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.writeFileSync(
    path.join(srcDir, "private-defaults.json"),
    JSON.stringify({ relayUrl: "wss://relay.example/remodex/relay" }),
    "utf8"
  );

  const config = readBridgeConfig({
    env: {
      REMODEX_RELAY: "wss://self-host.example/relay",
    },
    runtimeRoot: tempRoot,
    fsImpl: fs,
  });

  assert.equal(config.relayUrl, "wss://self-host.example/relay");
  assert.equal(config.pushServiceUrl, "");
});

test("OUTPOST_RELAY takes precedence over legacy relay settings", () => {
  const env = {
    OUTPOST_RELAY: "ws://localhost:9000/relay",
    REMODEX_RELAY: "ws://localhost:9001/relay",
    PHODEX_RELAY: "ws://localhost:9002/relay",
  };
  assert.equal(readBridgeConfig({ env }).relayUrl, env.OUTPOST_RELAY);
});
