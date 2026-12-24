// Modified by Michael Tyson for Outpost.
// FILE: codex-cli-bootstrap.test.js
// Purpose: Verifies Codex CLI bootstrap decisions for install, update, opt-out, and npm-missing flows.
// Layer: Unit test
// Exports: node:test suite
// Depends on: node:test, node:assert/strict, ../src/codex-cli-bootstrap

const test = require("node:test");
const assert = require("node:assert/strict");

const {
  ensureCodexCLI,
  shouldSkipCodexBootstrap,
} = require("../src/codex-cli-bootstrap");

test("ensureCodexCLI installs Codex when it is missing", () => {
  const commands = [];
  const messages = [];
  let codexVersion = null;

  const result = ensureCodexCLI({
    platform: "darwin",
    execFileSyncImpl(command, args, options) {
      commands.push([command, args, options?.stdio || null]);
      if (command === "codex" && args[0] === "--version") {
        if (!codexVersion) {
          throw new Error("missing codex");
        }
        return `codex-cli ${codexVersion}`;
      }
      if (command === "npm" && args[0] === "--version") {
        return "11.6.2";
      }
      if (command === "npm" && args[0] === "install") {
        codexVersion = "0.120.0";
        return "";
      }
      throw new Error(`unexpected command: ${command} ${args.join(" ")}`);
    },
    logger: {
      log(message) {
        messages.push(message);
      },
    },
  });

  assert.deepEqual(result, {
    status: "installed",
    versionBefore: null,
    versionAfter: "0.120.0",
  });
  assert.equal(
    commands.some(([command, args]) => command === "npm" && args.join(" ") === "install -g @openai/codex@latest"),
    true
  );
  assert.deepEqual(messages, [
    "[outpost] Checking Codex CLI...",
    "[outpost] Codex CLI not found.",
    "[outpost] Installing Codex CLI via npm (@openai/codex@latest)...",
    "[outpost] Codex CLI installed (0.120.0).",
  ]);
});

test("ensureCodexCLI updates Codex when it is already installed", () => {
  const messages = [];
  let codexVersion = "0.118.0";

  const result = ensureCodexCLI({
    platform: "darwin",
    execFileSyncImpl(command, args) {
      if (command === "codex" && args[0] === "--version") {
        return `codex-cli ${codexVersion}`;
      }
      if (command === "npm" && args[0] === "--version") {
        return "11.6.2";
      }
      if (command === "npm" && args[0] === "install") {
        codexVersion = "0.120.0";
        return "";
      }
      throw new Error(`unexpected command: ${command} ${args.join(" ")}`);
    },
    logger: {
      log(message) {
        messages.push(message);
      },
    },
  });

  assert.deepEqual(result, {
    status: "updated",
    versionBefore: "0.118.0",
    versionAfter: "0.120.0",
  });
  assert.deepEqual(messages, [
    "[outpost] Checking Codex CLI...",
    "[outpost] Codex CLI found (0.118.0).",
    "[outpost] Updating Codex CLI via npm (@openai/codex@latest)...",
    "[outpost] Codex CLI updated (0.120.0).",
  ]);
});

test("ensureCodexCLI stops gracefully when npm is unavailable", () => {
  const warnings = [];

  const result = ensureCodexCLI({
    platform: "darwin",
    execFileSyncImpl(command, args) {
      if (command === "codex" && args[0] === "--version") {
        throw new Error("missing codex");
      }
      if (command === "npm" && args[0] === "--version") {
        throw new Error("missing npm");
      }
      throw new Error(`unexpected command: ${command} ${args.join(" ")}`);
    },
    logger: {
      log() {},
      warn(message) {
        warnings.push(message);
      },
    },
  });

  assert.deepEqual(result, {
    status: "failed",
    versionBefore: null,
    versionAfter: null,
  });
  assert.deepEqual(warnings, [
    "[outpost] npm is unavailable, so Outpost could not install or update the Codex CLI automatically.",
  ]);
});

test("shouldSkipCodexBootstrap respects the opt-out env flag", () => {
  assert.equal(shouldSkipCodexBootstrap({ REMODEX_SKIP_CODEX_BOOTSTRAP: "1" }), true);
  assert.equal(shouldSkipCodexBootstrap({ REMODEX_SKIP_CODEX_BOOTSTRAP: "true" }), true);
  assert.equal(shouldSkipCodexBootstrap({ REMODEX_SKIP_CODEX_BOOTSTRAP: "0" }), false);
});
