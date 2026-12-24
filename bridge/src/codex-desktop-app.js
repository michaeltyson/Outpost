// Modified by Michael Tyson for Outpost.
const fs = require("fs");
const os = require("os");
const path = require("path");

const DEFAULT_CODEX_BUNDLE_ID = "com.openai.codex";
const LEGACY_CODEX_APP_PATH = "/Applications/Codex.app";

function resolveCodexAppPath({
  appPath,
  bundleId = DEFAULT_CODEX_BUNDLE_ID,
  platform = process.platform,
  homeDir = os.homedir(),
  fsImpl = fs,
} = {}) {
  if (typeof appPath === "string" && appPath.trim()) return appPath.trim();
  if (bundleId !== DEFAULT_CODEX_BUNDLE_ID) return "";
  if (platform !== "darwin") return LEGACY_CODEX_APP_PATH;

  const folders = ["/Applications", path.join(homeDir, "Applications")];
  for (const appName of ["ChatGPT.app", "Codex.app"]) {
    for (const folder of folders) {
      const candidate = path.join(folder, appName);
      if (resolveBundledCodexCommand(candidate, { fsImpl })) return candidate;
    }
  }
  return LEGACY_CODEX_APP_PATH;
}

function resolveBundledCodexCommand(appPath, { fsImpl = fs, pathImpl = path } = {}) {
  if (typeof appPath !== "string" || !appPath.trim()) return "";

  const resources = pathImpl.join(appPath.trim(), "Contents", "Resources");
  const candidates = [
    pathImpl.join(resources, "codex-cli", "bin", "codex"),
    pathImpl.join(resources, "codex"),
  ];
  for (const candidate of candidates) {
    try {
      if (fsImpl.statSync(candidate).isFile()) return candidate;
    } catch {
      // The desktop app may use the other bundle layout.
    }
  }
  return "";
}

// Setup and the launch agent must agree on which CLI controls the daemon.
// Only search absolute directories so a project cannot supply the executable.
function resolveMacCodexCommand(env, appPath) {
  function executable(file) {
    try {
      fs.accessSync(file, fs.constants.X_OK);
      return fs.statSync(file).isFile();
    } catch {
      return false;
    }
  }

  for (const directory of (env.PATH || "").split(":")) {
    if (!path.isAbsolute(directory)) continue;
    const command = path.join(directory, "codex");
    if (executable(command)) return command;
  }
  const bundled = resolveBundledCodexCommand(resolveCodexAppPath({
    appPath, homeDir: env.HOME, platform: "darwin",
  }));
  return bundled && executable(bundled) ? bundled : null;
}

module.exports = {
  resolveMacCodexCommand,
  DEFAULT_CODEX_BUNDLE_ID,
  resolveCodexAppPath,
  resolveBundledCodexCommand,
};
