// Modified by Michael Tyson for Outpost.
// FILE: codex-transport.js
// Purpose: Abstracts the Codex-side transport so the bridge can talk to either a spawned app-server or an existing WebSocket endpoint.
// Layer: CLI helper
// Exports: createCodexTransport
// Depends on: child_process, fs, path, ws

const { execFileSync, spawn } = require("child_process");
const fs = require("fs");
const path = require("path");
const WebSocket = require("ws");
const { resolveMacCodexCommand } = require("./codex-desktop-app");

function createCodexTransport({
  endpoint = "",
  env = process.env,
  appPath = "",
  platform = process.platform,
  execFileSyncImpl = execFileSync,
  spawnImpl = spawn,
  WebSocketImpl = WebSocket,
} = {}) {
  if (endpoint) {
    return createWebSocketTransport({ endpoint, WebSocketImpl });
  }

  if (platform !== "darwin") return createSpawnTransport({ env, platform, spawnImpl });

  const discover = createDaemonDiscovery(env, appPath, execFileSyncImpl);
  return createWebSocketTransport({ discover, WebSocketImpl, mode: "daemon" });
}

// Both CLI locations control the same per-user daemon. Never spawn a private
// writer on macOS, even if the CLI is missing or the socket is unsafe.
function createDaemonDiscovery(env, appPath, run) {
  const command = resolveMacCodexCommand(env, appPath);
  let requestedStart = false;
  function cliUnavailable() {
    return Object.assign(new Error("Cannot launch Codex. Check the Codex CLI installation and executable permissions."), {
      code: "CODEX_CLI_UNAVAILABLE",
    });
  }
  function invoke(action) {
    const args = ["app-server", "daemon", action];
    const options = {
      env, timeout: action === "start" ? 10000 : 2500,
      encoding: "utf8", stdio: ["ignore", "pipe", "ignore"],
    };
    if (!command) throw cliUnavailable();
    try {
      return run(command, args, options);
    } catch (error) {
      if (["ENOENT", "EACCES", "ENOEXEC"].includes(error.code)) {
        throw cliUnavailable();
      }
      throw new Error(action === "start"
        ? "Could not start the shared Codex daemon. Check the Codex CLI installation."
        : "Could not query the shared Codex daemon. Install or update the Codex CLI.");
    }
  }

  return () => {
    let info;
    try {
      info = JSON.parse(invoke("version"));
    } catch (error) {
      if (requestedStart || error.code === "CODEX_CLI_UNAVAILABLE" || error instanceof SyntaxError) throw error;
    }
    if (info?.status !== "running" && !requestedStart) {
      requestedStart = true;
      invoke("start");
      info = JSON.parse(invoke("version"));
    }
    if (info?.status !== "running") throw new Error("The shared Codex daemon is not running.");
    if (typeof info.socketPath !== "string" || !path.isAbsolute(info.socketPath)) {
      throw new Error("Codex did not report a local daemon socket.");
    }
    const socketPath = fs.realpathSync(info.socketPath);
    const stat = fs.statSync(socketPath);
    // ws+unix splits the path at a colon and uses the URL pathname directly.
    if (!stat.isSocket() || stat.uid !== process.getuid() || (stat.mode & 0o077) || /[:%?#\s]/.test(socketPath)) {
      throw new Error("Codex did not report a private, user-owned daemon socket.");
    }
    return "ws+unix://" + socketPath + ":/";
  };
}

// Only non-Mac hosts own a child process. Windows Desktop needs idle
// writers to unload promptly after the phone unsubscribes.
function createSpawnTransport({ env, platform, spawnImpl }) {
  const listeners = createListenerBag();
  const windows = platform === "win32";
  const description = windows ? "`cmd.exe /d /c codex app-server`" : "`codex app-server`";
  const codex = windows
    ? spawnImpl(env.ComSpec || "cmd.exe", ["/d", "/c", "codex app-server -c thread_unload_delay_secs=1"], { env, windowsHide: true })
    : spawnImpl("codex", ["app-server"], { env });
  let stdoutParts = [];
  let stderrBuffer = "";
  let didRequestShutdown = false;
  let didReportError = false;

  codex.on("spawn", () => {
    listeners.emitStarted({
      mode: "spawn",
      launchDescription: description,
    });
  });
  codex.on("error", (error) => {
    didReportError = true;
    listeners.emitError(error);
  });
  codex.on("close", (code, signal) => {
    if (!didRequestShutdown && !didReportError && code !== 0) {
      didReportError = true;
      listeners.emitError(createCodexCloseError({
        code,
        signal,
        stderrBuffer,
        launchDescription: description,
      }));
      return;
    }

    listeners.emitClose(code, signal);
  });
  // Ignore broken-pipe shutdown noise once the child is already going away.
  codex.stdin.on("error", (error) => {
    if (isIgnorableStdinShutdownError(error)) {
      return;
    }

    didReportError = true;
    listeners.emitError(error);
  });
  // Keep stderr muted during normal operation, but preserve enough output to
  // explain launch failures when the child exits before the bridge can use it.
  codex.stderr.on("data", (chunk) => {
    stderrBuffer = appendOutputBuffer(stderrBuffer, chunk.toString("utf8"));
  });

  codex.stdout.on("data", (chunk) => {
    // Scan each byte once. Re-scanning a growing history reply blocks relay heartbeats.
    let start = 0;
    let end;
    while ((end = chunk.indexOf(0x0a, start)) !== -1) {
      const tail = chunk.subarray(start, end);
      const bytes = stdoutParts.length ? Buffer.concat([...stdoutParts, tail]) : tail;
      stdoutParts = [];
      start = end + 1;
      const line = bytes.toString("utf8").trim();
      if (line) {
        listeners.emitMessage(line);
      }
    }
    if (start < chunk.length) {
      stdoutParts.push(chunk.subarray(start));
    }
  });

  return {
    mode: "spawn",
    describe() {
      return description;
    },
    send(message) {
      if (!codex.stdin.writable || codex.stdin.destroyed || codex.stdin.writableEnded) {
        return;
      }

      codex.stdin.write(message.endsWith("\n") ? message : `${message}\n`);
    },
    onMessage(handler) {
      listeners.onMessage = handler;
    },
    onClose(handler) {
      listeners.onClose = handler;
    },
    onError(handler) {
      listeners.onError = handler;
    },
    onStarted(handler) {
      listeners.onStarted = handler;
    },
    shutdown() {
      didRequestShutdown = true;
      shutdownCodexProcess(codex);
    },
  };
}

// Stops the exact process tree we launched on Windows so the shell wrapper
// does not leave a child Codex process running in the background.
function shutdownCodexProcess(codex) {
  if (codex.killed || codex.exitCode !== null) {
    return;
  }

  if (process.platform === "win32" && codex.pid) {
    const killer = spawn("taskkill", ["/pid", String(codex.pid), "/t", "/f"], {
      stdio: "ignore",
      windowsHide: true,
    });
    killer.on("error", () => {
      codex.kill();
    });
    return;
  }

  codex.kill("SIGTERM");
}

function createCodexCloseError({ code, signal, stderrBuffer, launchDescription }) {
  const details = stderrBuffer.trim();
  const reason = details || `Process exited with code ${code}${signal ? ` (signal: ${signal})` : ""}.`;
  return new Error(formatCodexLaunchFailure({
    launchDescription,
    reason,
  }));
}

// Turns common Codex auth/config failures into recovery guidance without handling secrets in Outpost.
function formatCodexLaunchFailure({ launchDescription, reason }) {
  const message = `Codex launcher ${launchDescription} failed: ${reason}`;
  const missingEnvVar = extractMissingEnvironmentVariable(reason);
  if (!missingEnvVar) {
    return message;
  }

  const guidance = [
    `Codex is asking for ${missingEnvVar}, which usually means your Codex config forces API-key auth or a custom provider env var.`,
    "Outpost does not store or forward OpenAI API keys.",
    "Recommended fix: run `codex login` on this computer, then restart Outpost.",
    "If you intentionally use API-key auth, run `printenv OPENAI_API_KEY | codex login --with-api-key` or make that env var available to the Outpost daemon yourself.",
  ];
  return `${message}\n${guidance.join("\n")}`;
}

function extractMissingEnvironmentVariable(reason) {
  const match = String(reason || "").match(/Missing environment variable:\s*`?([A-Za-z_][A-Za-z0-9_]*)`?/i);
  return match ? match[1] : "";
}

function appendOutputBuffer(buffer, chunk) {
  const next = `${buffer}${chunk}`;
  return next.slice(-4_096);
}

function isIgnorableStdinShutdownError(error) {
  return error?.code === "EPIPE" || error?.code === "ERR_STREAM_DESTROYED";
}

function createWebSocketTransport({ endpoint, WebSocketImpl = WebSocket, mode = "websocket", discover }) {
  let socket = null;
  let retryTimer;
  const delays = discover ? [250, 750, 2000] : [];
  const listeners = createListenerBag();
  const openState = WebSocketImpl.OPEN ?? WebSocket.OPEN ?? 1;
  const connectingState = WebSocketImpl.CONNECTING ?? WebSocket.CONNECTING ?? 0;
  let started = false;
  let stopped = false;

  // Retry only before opening. After initialization, the service supervisor
  // restarts the bridge with fresh request, approval and subscription state.
  function retry(error) {
    if (stopped) return;
    // The first probe runs before callers register their listeners.
    if (error.code === "CODEX_CLI_UNAVAILABLE") {
      queueMicrotask(() => { if (!stopped) listeners.emitError(error); });
      return;
    }
    if (delays.length) {
      retryTimer = setTimeout(connect, delays.shift());
      return;
    }
    listeners.emitError(error);
  }

  function connect() {
    let attempt;
    try {
      if (discover) endpoint = discover();
      attempt = discover
        ? new WebSocketImpl(endpoint, { handshakeTimeout: 5000, maxPayload: 256 * 1024 * 1024 })
        : new WebSocketImpl(endpoint);
    } catch (error) {
      if (!discover) throw error;
      return retry(error);
    }
    socket = attempt;
    function handleFailure(error, report) {
      if (attempt !== socket || stopped) return;
      if (started || !discover) return report();
      socket = null;
      retry(error);
    }

    attempt.on("message", (chunk) => {
      if (attempt !== socket || stopped) return;
      const message = typeof chunk === "string" ? chunk : chunk.toString("utf8");
      if (message.trim()) {
        listeners.emitMessage(message);
      }
    });
    attempt.on("open", () => {
      if (attempt !== socket || stopped) return;
      started = true;
      listeners.emitStarted({
        mode,
        launchDescription: endpoint,
      });
    });

    attempt.on("close", (code, reason) => {
      const safeReason = reason ? reason.toString("utf8") : "no reason";
      handleFailure(new Error("The shared Codex daemon closed during startup."), () => listeners.emitClose(code, safeReason));
    });

    attempt.on("error", (error) => handleFailure(error, () => listeners.emitError(error)));
  }
  connect();

  return {
    mode,
    describe() {
      return endpoint;
    },
    send(message) {
      if (socket?.readyState === openState) {
        socket.send(message);
      }
    },
    onMessage(handler) {
      listeners.onMessage = handler;
    },
    onClose(handler) {
      listeners.onClose = handler;
    },
    onError(handler) {
      listeners.onError = handler;
    },
    onStarted(handler) {
      listeners.onStarted = handler;
    },
    shutdown() {
      stopped = true;
      clearTimeout(retryTimer);
      if (!socket) return;
      if (socket.readyState === openState || socket.readyState === connectingState) {
        socket.close();
      }
    },
  };
}

function createListenerBag() {
  return {
    onMessage: null,
    onClose: null,
    onError: null,
    onStarted: null,
    emitMessage(message) {
      this.onMessage?.(message);
    },
    emitClose(...args) {
      this.onClose?.(...args);
    },
    emitError(error) {
      this.onError?.(error);
    },
    emitStarted(info) {
      this.onStarted?.(info);
    },
  };
}

module.exports = {
  createCodexTransport,
  extractMissingEnvironmentVariable,
  formatCodexLaunchFailure,
};
