// Local bridge configuration shared by the CLI and launch agent.
const fs = require("fs");
const path = require("path");
const { readDaemonConfig } = require("./daemon-state");
const { DEFAULT_CODEX_BUNDLE_ID, resolveCodexAppPath } = require("./codex-desktop-app");

function readBridgeConfig({
  env = process.env,
  platform = process.platform,
  runtimeRoot = path.resolve(__dirname, ".."),
  fsImpl = fs,
} = {}) {
  const daemonConfig = readDaemonConfig({ env, fsImpl }) || {};
  const privateDefaults = readPrivatePackageDefaults({ runtimeRoot, fsImpl });
  const sourceCheckout = isSourceCheckout(runtimeRoot, fsImpl);
  const defaultRelayUrl = sourceCheckout
    ? ""
    : privateDefaults.relayUrl;
  const explicitRelayUrl = readFirstDefinedEnv(
    ["OUTPOST_RELAY", "REMODEX_RELAY", "PHODEX_RELAY"],
    "",
    env
  );
  const defaultPushServiceUrl = sourceCheckout || explicitRelayUrl
    ? ""
    : privateDefaults.pushServiceUrl;
  const keepMacAwakeEnabled = readOptionalBooleanEnv(["REMODEX_KEEP_MAC_AWAKE"], env)
    ?? (daemonConfig.keepMacAwakeEnabled === true);
  const codexBundleId = readFirstDefinedEnv(["REMODEX_CODEX_BUNDLE_ID"], DEFAULT_CODEX_BUNDLE_ID, env);
  return {
    relayUrl: explicitRelayUrl || defaultRelayUrl,
    pushServiceUrl: readFirstDefinedEnv(
      ["REMODEX_PUSH_SERVICE_URL"],
      defaultPushServiceUrl,
      env
    ),
    pushPreviewMaxChars: parseIntegerEnv(
      readFirstDefinedEnv(["REMODEX_PUSH_PREVIEW_MAX_CHARS"], "160", env),
      160
    ),
    keepMacAwakeEnabled,
    codexEndpoint: readFirstDefinedEnv(["REMODEX_CODEX_ENDPOINT"], "", env),
    codexEndpointInitialize: readOptionalBooleanEnv(["REMODEX_CODEX_ENDPOINT_INITIALIZE"], env) === true,
    codexEndpointMethods: readFirstDefinedEnv(["REMODEX_CODEX_ENDPOINT_METHODS"], "", env)
      .split(",").map((method) => method.trim()).filter(Boolean),
    desktopIpcSocketPath: readFirstDefinedEnv(["REMODEX_DESKTOP_IPC_SOCKET"], "", env),
    desktopIpcLiveSyncEnabled: readOptionalBooleanEnv(["REMODEX_DESKTOP_IPC_LIVE_SYNC"], env) ?? true,
    desktopIpcSnapshotDebounceMs: parseIntegerEnv(
      readFirstDefinedEnv(["REMODEX_DESKTOP_IPC_SNAPSHOT_DEBOUNCE_MS"], "75", env),
      75
    ),
    codexBundleId,
    codexAppPath: resolveCodexAppPath({
      appPath: readFirstDefinedEnv(["REMODEX_CODEX_APP_PATH"], "", env),
      bundleId: codexBundleId,
      platform,
      homeDir: env.HOME,
      fsImpl,
    }),
  };
}

function readPrivatePackageDefaults({ runtimeRoot, fsImpl }) {
  const defaultsPath = path.join(runtimeRoot, "src", "private-defaults.json");
  if (!fsImpl.existsSync(defaultsPath)) {
    return {
      relayUrl: "",
      pushServiceUrl: "",
    };
  }

  try {
    const parsed = JSON.parse(fsImpl.readFileSync(defaultsPath, "utf8"));
    return {
      relayUrl: readString(parsed?.relayUrl) || "",
      pushServiceUrl: readString(parsed?.pushServiceUrl) || "",
    };
  } catch {
    return {
      relayUrl: "",
      pushServiceUrl: "",
    };
  }
}

// Keeps repo checkouts local-first while published npm installs can stay ready-to-run.
function isSourceCheckout(runtimeRoot, fsImpl) {
  const repoRoot = path.resolve(runtimeRoot, "..");
  return path.basename(runtimeRoot) === "bridge"
    && fsImpl.existsSync(path.join(repoRoot, ".git"));
}

function readString(value) {
  return typeof value === "string" && value.trim() ? value.trim() : "";
}

function readOptionalBooleanEnv(keys, env = process.env) {
  for (const key of keys) {
    const value = env[key];
    if (typeof value === "string" && value.trim() !== "") {
      return parseBooleanEnv(value.trim());
    }
  }
  return null;
}

function readFirstDefinedEnv(keys, fallback, env = process.env) {
  for (const key of keys) {
    const value = env[key];
    if (typeof value === "string" && value.trim() !== "") {
      return value.trim();
    }
  }
  return fallback;
}

function parseBooleanEnv(value) {
  const normalized = String(value).trim().toLowerCase();
  return normalized !== "false" && normalized !== "0" && normalized !== "no";
}

function parseIntegerEnv(value, fallback) {
  const parsed = Number.parseInt(String(value), 10);
  return Number.isFinite(parsed) && parsed >= 0 ? parsed : fallback;
}

module.exports = { readBridgeConfig };
