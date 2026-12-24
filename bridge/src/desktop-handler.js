// Modified by Michael Tyson for Outpost.
// FILE: desktop-handler.js
// Purpose: Handles opening desktop chats, display wake, bridge update, and preference RPCs for Codex.app.
// Layer: Bridge handler
// Exports: handleDesktopRequest
// Depends on: child_process, fs, os, path, ./rollout-watch

const { execFile } = require("child_process");
const fs = require("fs");
const path = require("path");
const { promisify } = require("util");
const { findRolloutFileForThread, resolveSessionsRoot } = require("./rollout-watch");

const { DEFAULT_CODEX_BUNDLE_ID, resolveCodexAppPath } = require("./codex-desktop-app");

const execFileAsync = promisify(execFile);
const DEFAULT_PLATFORM = process.platform;
const DESKTOP_TIMEOUT_MS = 20_000;
const WINDOWS_SETTLE_MS = 300;
const DEFAULT_APP_BOOT_WAIT_MS = 1_200;
const DEFAULT_THREAD_MATERIALIZE_WAIT_MS = 4_000;
const DEFAULT_THREAD_MATERIALIZE_POLL_MS = 250;
const DEFAULT_WAKE_DISPLAY_DURATION_SECONDS = 30;
const WINDOWS_BOUNCE_URL = "codex://settings";
const DESKTOP_THREAD_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$/;

function handleDesktopRequest(rawMessage, sendResponse, options = {}) {
  let parsed;
  try {
    parsed = JSON.parse(rawMessage);
  } catch {
    return false;
  }

  const method = typeof parsed?.method === "string" ? parsed.method.trim() : "";
  if (!method.startsWith("desktop/")) {
    return false;
  }

  const id = parsed.id;
  const params = parsed.params || {};

  handleDesktopMethod(method, params, options)
    .then((result) => {
      sendResponse(JSON.stringify({ id, result }));
    })
    .catch((err) => {
      const errorCode = err.errorCode || "desktop_error";
      const message = err.userMessage || err.message || "Unknown desktop error";
      sendResponse(JSON.stringify({
        id,
        error: {
          code: -32000,
          message,
          data: { errorCode },
        },
      }));
    });

  return true;
}

async function handleDesktopMethod(method, params, options = {}) {
  switch (method) {
    case "desktop/openThread": {
      const platform = options.platform || DEFAULT_PLATFORM;
      if (platform !== "darwin" && platform !== "win32") {
        throw desktopError("unsupported_platform", "Opening this chat is unavailable on this platform.");
      }
      const threadId = typeof params.threadId === "string" ? params.threadId.trim() : "";
      if (!threadId) throw desktopError("missing_thread_id", "A thread id is required to open this chat.");
      if (!DESKTOP_THREAD_ID_PATTERN.test(threadId)) {
        throw desktopError("invalid_thread_id", "The requested desktop thread id is not valid.");
      }
      const open = () => openThreadOnDesktop(threadId, options);
      return platform === "win32" && options.withThreadHandoff
        ? options.withThreadHandoff(threadId, open)
        : open();
    }
    case "desktop/wakeDisplay":
      return wakeDisplay({ executor: options.executor || execFileAsync });
    case "desktop/preferences/read":
      return readBridgePreferences(options);
    case "desktop/preferences/update":
      return updateBridgePreferences(params, options);
    case "desktop/bridge/updateAndRestart":
      return updateBridgePackageAndRestart(options);
    default:
      throw desktopError("unknown_method", `Unknown desktop method: ${method}`);
  }
}

async function openThreadOnDesktop(threadId, {
  platform = DEFAULT_PLATFORM,
  bundleId = DEFAULT_CODEX_BUNDLE_ID,
  appPath: configuredAppPath,
  executor = execFileAsync,
  env = process.env,
  fsModule = fs,
  isAppRunning,
  sleepFn = sleep,
  appBootWaitMs = DEFAULT_APP_BOOT_WAIT_MS,
  sharedDaemon = false,
  threadMaterializeWaitMs = DEFAULT_THREAD_MATERIALIZE_WAIT_MS,
  threadMaterializePollMs = DEFAULT_THREAD_MATERIALIZE_POLL_MS,
}) {
  const targetUrl = `codex://threads/${threadId}`;
  const waitForThread = () => waitForThreadMaterialization(threadId, {
    env, fsModule, sleepFn, timeoutMs: threadMaterializeWaitMs, pollMs: threadMaterializePollMs,
  });

  if (platform === "win32") {
    try {
      const known = hasDesktopRolloutForThread(threadId, { env, fsModule });
      await openWindowsDeepLink(WINDOWS_BOUNCE_URL, { executor, env });
      await sleepFn(known ? WINDOWS_SETTLE_MS : appBootWaitMs);
      if (!known) await waitForThread();
      await openWindowsDeepLink(targetUrl, { executor, env });
    } catch (error) {
      throw desktopError("open_failed", "Could not open Codex on this PC.", error);
    }
    return { success: true };
  }

  const appPath = resolveCodexAppPath({
    appPath: configuredAppPath, bundleId, platform, homeDir: env.HOME, fsImpl: fsModule,
  });
  const infoPath = appPath ? path.join(appPath, "Contents", "Info.plist") : null;
  const installedBundle = Boolean(infoPath && fsModule.existsSync(infoPath));
  const targetArgs = installedBundle ? ["-a", appPath] : ["-b", bundleId];
  // LaunchServices applies --env only to a new process. Never terminate a
  // running app or change the user's environment to switch its runtime.
  if (sharedDaemon) targetArgs.push("--env", "CODEX_APP_SERVER_USE_LOCAL_DAEMON=1");
  const openApp = (url) => executor("open", url ? [...targetArgs, url] : targetArgs, {
    timeout: DESKTOP_TIMEOUT_MS,
  });
  const processArgs = installedBundle ? await codexAppProcessArgs(appPath, infoPath, executor, fsModule) : null;
  const appRunning = processArgs && await (isAppRunning
    ? isAppRunning(appPath) : detectRunningCodexApp(processArgs, executor));
  try {
    // A cold app can miss a deep link before its router is ready.
    if (!appRunning) {
      await openApp();
      await sleepFn(appBootWaitMs);
    }
    await waitForThread();
    await openApp(targetUrl);
  } catch (error) {
    throw desktopError("open_failed", "Could not open this chat on your Mac.", error);
  }

  return { success: true };
}

// Sends a stronger display wake pulse: mark user activity and hold the display awake briefly
// so a sleeping panel has time to relight before the Mac drifts back into idle display sleep.
async function wakeDisplay({ executor }) {
  try {
    await executor("/usr/bin/caffeinate", ["-d", "-u", "-t", String(DEFAULT_WAKE_DISPLAY_DURATION_SECONDS)], {
      timeout: DESKTOP_TIMEOUT_MS,
    });
  } catch (error) {
    throw desktopError(
      "wake_display_failed",
      "Could not wake your Mac display right now.",
      error
    );
  }

  return {
    success: true,
    durationSeconds: DEFAULT_WAKE_DISPLAY_DURATION_SECONDS,
  };
}

function readBridgePreferences(options = {}) {
  if (typeof options.readBridgePreferences !== "function") {
    throw desktopError(
      "unsupported_bridge_preferences",
      "This bridge does not support preference sync yet."
    );
  }

  return options.readBridgePreferences();
}

async function updateBridgePreferences(params, options = {}) {
  if (typeof options.updateBridgePreferences !== "function") {
    throw desktopError(
      "unsupported_bridge_preferences",
      "This bridge does not support preference sync yet."
    );
  }

  if (!params || typeof params !== "object" || typeof params.keepMacAwake !== "boolean") {
    throw desktopError(
      "invalid_bridge_preferences",
      "The bridge preference payload is invalid."
    );
  }

  return options.updateBridgePreferences({
    keepMacAwake: params.keepMacAwake,
  });
}

async function updateBridgePackageAndRestart(options = {}) {
  if (typeof options.updateBridgePackageAndRestart !== "function") {
    throw desktopError(
      "unsupported_bridge_update",
      "This bridge does not support iPhone-triggered bridge updates yet."
    );
  }

  return options.updateBridgePackageAndRestart();
}

function desktopError(errorCode, userMessage, cause = null) {
  const error = new Error(userMessage);
  error.errorCode = errorCode;
  error.userMessage = userMessage;
  if (cause) {
    error.cause = cause;
  }
  return error;
}

function resolveSessionsRootForEnv(env) {
  if (env?.CODEX_HOME) {
    return path.join(env.CODEX_HOME, "sessions");
  }

  return resolveSessionsRoot();
}

async function codexAppProcessArgs(appPath, infoPath, executor, fsModule) {
  const { stdout } = await executor("/usr/bin/plutil", [
    "-extract", "CFBundleExecutable", "raw", "-o", "-", infoPath,
  ], { timeout: DESKTOP_TIMEOUT_MS }).catch(() => ({}));
  const executable = stdout?.trim();
  if (!executable || executable === "." || executable === ".." || path.basename(executable) !== executable) {
    return null;
  }
  const executablePath = path.join(appPath, "Contents", "MacOS", executable);
  if (!fsModule.existsSync(executablePath)) return null;
  // Match the bundle's executable, not every process with the same name.
  const escaped = executablePath.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return ["-f", "-x", `${escaped}([[:space:]].*)?`];
}

async function detectRunningCodexApp(processArgs, executor) {
  try {
    await executor("pgrep", processArgs, {
      timeout: DESKTOP_TIMEOUT_MS,
    });
    return true;
  } catch {
    return false;
  }
}

async function openWindowsDeepLink(targetUrl, { executor, env }) {
  await executor(env?.SystemRoot ? path.join(env.SystemRoot, "System32", "rundll32.exe") : "rundll32.exe", [
    "url.dll,FileProtocolHandler",
    targetUrl,
  ], {
    timeout: DESKTOP_TIMEOUT_MS,
    windowsHide: true,
  });
}

function hasDesktopRolloutForThread(threadId, { env, fsModule }) {
  const sessionsRoot = resolveSessionsRootForEnv(env);
  return findRolloutFileForThread(sessionsRoot, threadId, { fsModule }) != null;
}

async function waitForThreadMaterialization(
  threadId,
  { env, fsModule, sleepFn, timeoutMs, pollMs }
) {
  if (hasDesktopRolloutForThread(threadId, { env, fsModule })) {
    return true;
  }

  const deadline = Date.now() + Math.max(0, timeoutMs);
  while (Date.now() < deadline) {
    await sleepFn(pollMs);
    if (hasDesktopRolloutForThread(threadId, { env, fsModule })) {
      return true;
    }
  }

  return false;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

module.exports = {
  handleDesktopRequest,
};
