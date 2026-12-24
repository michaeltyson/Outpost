// Modified by Michael Tyson for Outpost.
// FILE: codex-transport.test.js
// Purpose: Verifies endpoint-backed Codex transport only sends after the websocket is open.
// Layer: Unit test
// Exports: node:test suite
// Depends on: node:test, node:assert/strict, ../src/codex-transport

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("fs");
const os = require("os");
const path = require("path");

const {
  createCodexTransport,
  extractMissingEnvironmentVariable,
  formatCodexLaunchFailure,
} = require("../src/codex-transport");

class FakeWebSocket {
  static CONNECTING = 0;
  static OPEN = 1;
  static CLOSED = 3;
  static latestInstance = null;

  constructor(endpoint, options) {
    this.options = options;
    this.endpoint = endpoint;
    this.readyState = FakeWebSocket.CONNECTING;
    this.handlers = {};
    this.sentMessages = [];
    FakeWebSocket.latestInstance = this;
  }

  on(eventName, handler) {
    this.handlers[eventName] = handler;
  }

  send(message) {
    this.sentMessages.push(message);
  }

  close() {
    this.readyState = FakeWebSocket.CLOSED;
  }

  emit(eventName, ...args) {
    this.handlers[eventName]?.(...args);
  }
}

test("endpoint transport only sends outbound messages after the websocket opens", () => {
  const transport = createCodexTransport({
    endpoint: "ws://127.0.0.1:4321/codex",
    WebSocketImpl: FakeWebSocket,
  });

  const socket = FakeWebSocket.latestInstance;
  assert.ok(socket);
  assert.equal(socket.options?.maxPayload, undefined);
  assert.equal(socket.endpoint, "ws://127.0.0.1:4321/codex");

  transport.send('{"id":"init-1","method":"initialize"}');
  transport.send('{"id":"list-1","method":"thread/list"}');
  assert.deepEqual(socket.sentMessages, []);

  socket.readyState = FakeWebSocket.OPEN;
  socket.emit("open");

  assert.deepEqual(socket.sentMessages, []);

  transport.send('{"id":"list-2","method":"thread/list"}');
  assert.deepEqual(socket.sentMessages, ['{"id":"list-2","method":"thread/list"}']);
});

function cliFixture(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-cli-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  fs.writeFileSync(path.join(dir, "codex"), "", { mode: 0o755 });
  return { PATH: dir };
}

test("setup and startup prefer an executable on PATH and ignore relative entries", t => {
  const { resolveMacCodexCommand } = require("../src/codex-desktop-app");
  const env = cliFixture(t);
  const appPath = path.join(env.PATH, "ChatGPT.app");
  const bundled = path.join(appPath, "Contents", "Resources", "codex-cli", "bin", "codex");
  fs.mkdirSync(path.dirname(bundled), { recursive: true });
  fs.writeFileSync(bundled, "", { mode: 0o755 });
  assert.equal(resolveMacCodexCommand(env, appPath), path.join(env.PATH, "codex"));
  assert.equal(resolveMacCodexCommand({ PATH: ".:" }, appPath), bundled);
  assert.equal(resolveMacCodexCommand({ PATH: "" }, path.join(env.PATH, "absent.app")), null);
});

test("non-Mac startup launches one child and confines the Desktop unload override to Windows", () => {
  for (const platform of ["linux", "win32"]) {
    const launches = [];
    const child = createFakeChild();
    const transport = createCodexTransport({
      platform, env: {},
      spawnImpl(command, args) {
        launches.push([command, args]);
        return child;
      },
    });
    const errors = [];
    transport.onError(error => errors.push(error.code));
    child.emit("error", Object.assign(new Error("missing"), { code: "ENOENT" }));
    assert.deepEqual(errors, ["ENOENT"]);
    assert.deepEqual(launches, platform === "win32"
      ? [["cmd.exe", ["/d", "/c", "codex app-server -c thread_unload_delay_secs=1"]]]
      : [["codex", ["app-server"]]]);
  }
});

test("spawn transport explains Codex API-key environment failures without asking Outpost to store secrets", () => {
  const children = [];
  const transport = createCodexTransport({
    env: { PATH: "/usr/bin:/bin" },
    platform: "linux",
    spawnImpl() {
      const child = createFakeChild();
      children.push(child);
      return child;
    },
  });

  let reportedError = null;
  transport.onError((error) => {
    reportedError = error;
  });

  children[0].emitStderr("data", Buffer.from("Error: Missing environment variable: `CODEX_API_KEY`.\n"));
  children[0].emit("close", 1, null);

  assert.ok(reportedError);
  assert.match(reportedError.message, /Codex launcher `codex app-server` failed/);
  assert.match(reportedError.message, /Codex is asking for CODEX_API_KEY/);
  assert.match(reportedError.message, /Outpost does not store or forward OpenAI API keys/);
  assert.match(reportedError.message, /codex login/);
});

test("missing environment variable diagnostics are extracted from Codex stderr", () => {
  assert.equal(
    extractMissingEnvironmentVariable("Error: Missing environment variable: `CODEX_API_KEY`."),
    "CODEX_API_KEY"
  );
  assert.equal(extractMissingEnvironmentVariable("Process exited with code 1."), "");

  const message = formatCodexLaunchFailure({
    launchDescription: "`codex app-server`",
    reason: "Missing environment variable: `CUSTOM_PROVIDER_KEY`.",
  });
  assert.match(message, /CUSTOM_PROVIDER_KEY/);
  assert.match(message, /custom provider env var/);
});

function createFakeChild() {
  const handlers = new Map();
  const stdinHandlers = new Map();

  return {
    killed: false,
    exitCode: null,
    pid: 123,
    stdin: {
      writable: true,
      destroyed: false,
      writableEnded: false,
      on(eventName, handler) {
        stdinHandlers.set(eventName, handler);
      },
      write() {},
    },
    stdout: {
      on(eventName, handler) {
        handlers.set(`stdout:${eventName}`, handler);
      },
    },
    stderr: {
      on(eventName, handler) {
        handlers.set(`stderr:${eventName}`, handler);
      },
    },
    on(eventName, handler) {
      handlers.set(eventName, handler);
    },
    kill() {
      this.killed = true;
    },
    emit(eventName, ...args) {
      handlers.get(eventName)?.(...args);
    },
    emitStdout(eventName, ...args) {
      handlers.get(`stdout:${eventName}`)?.(...args);
    },
    emitStderr(eventName, ...args) {
      handlers.get(`stderr:${eventName}`)?.(...args);
    },
    emitStdin(eventName, ...args) {
      stdinHandlers.get(eventName)?.(...args);
    },
  };
}

test("spawn transport assembles fragmented history and split UTF-8 before emitting lines", () => {
  const child = createFakeChild();
  const transport = createCodexTransport({ platform: "linux", spawnImpl: () => child });
  const messages = [];
  transport.onMessage(line => messages.push(line));
  const block = Buffer.alloc(8192, 97);
  for (let i = 0; i < 1024; i++) {
    child.emitStdout("data", block);
  }
  const suffix = Buffer.from("🎵\r\n\nsecond\nthi");
  child.emitStdout("data", suffix.subarray(0, 2));
  assert.equal(messages.length, 0);
  child.emitStdout("data", suffix.subarray(2));
  child.emitStdout("data", Buffer.from("rd\n"));
  assert.equal(messages[0].length, 8192 * 1024 + 2);
  assert.ok(messages[0].endsWith("🎵"));
  assert.deepEqual(messages.slice(1), ["second", "third"]);
});

async function privateDaemon(t) {
  const { once } = require("node:events");
  const server = require("node:http").createServer();
  const sockets = new (require("ws").WebSocketServer)({ server });
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-writer-"));
  const socketPath = path.join(root, "control.sock");
  t.after(() => {
    for (const client of sockets.clients) client.terminate();
    sockets.close();
    server.close();
    fs.rmSync(root, { recursive: true, force: true });
  });
  server.listen(socketPath);
  await once(server, "listening");
  fs.chmodSync(socketPath, 0o600);
  return { server, sockets, socketPath };
}

test("the local bridge joins a running private Codex daemon without owning its lifetime", {
  skip: process.platform === "win32",
}, async (t) => {
  const { once } = require("node:events");
  const { server, sockets, socketPath } = await privateDaemon(t);
  const transport = createCodexTransport({
    platform: "darwin", env: cliFixture(t),
    execFileSyncImpl(command, args) {
      assert.equal(path.basename(command), "codex");
      assert.deepEqual(args, ["app-server", "daemon", "version"]);
      return JSON.stringify({status: "running", socketPath});
    },
    spawnImpl() { throw new Error("Unexpected second writer"); },
  });
  assert.equal(transport.mode, "daemon");
  const incoming = once(sockets, "connection");
  await new Promise((resolve, reject) => {
    transport.onStarted(resolve);
    transport.onError(reject);
  });
  const [peer] = await incoming;
  const received = once(peer, "message");
  transport.send("hello");
  assert.equal(String((await received)[0]), "hello");
  const closed = once(peer, "close");
  transport.shutdown();
  await closed;
  assert.equal(server.listening, true);
});

test("shared startup retries discovery and a failed handshake before accepting traffic", {
  skip: process.platform === "win32",
}, async (t) => {
  const { socketPath } = await privateDaemon(t);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let probes = 0;
  const transport = createCodexTransport({
    platform: "darwin", env: cliFixture(t),
    WebSocketImpl: FakeWebSocket,
    execFileSyncImpl: () => JSON.stringify({ status: "running", socketPath: ++probes === 1 ? socketPath + ".missing" : socketPath }),
    spawnImpl: () => assert.fail("unexpected standalone launch"),
  });
  const events = [];
  transport.onStarted(({ mode }) => events.push(mode));
  transport.onClose(() => events.push("closed"));
  t.mock.timers.tick(250);
  const first = FakeWebSocket.latestInstance;
  assert.equal(first.options.maxPayload, 256 * 1024 * 1024);
  first.emit("error", new Error("starting"));
  first.emit("close", 1006);
  t.mock.timers.tick(750);
  assert.equal(probes, 3);
  const second = FakeWebSocket.latestInstance;
  second.emit("open");
  second.emit("close", 1006);
  t.mock.timers.tick(5000);
  assert.deepEqual(events, ["daemon", "closed"]);
  assert.equal(probes, 3);
});

test("shared discovery stops on shutdown and never falls back to another writer", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  for (const cancel of [true, false]) {
    const actions = [];
    const errors = [];
    const transport = createCodexTransport({
      platform: "darwin", env: cliFixture(t),
      execFileSyncImpl(command, args) {
        actions.push(args.at(-1));
        return JSON.stringify({ status: "stopped" });
      },
      spawnImpl: () => assert.fail("unexpected standalone launch"),
    });
    transport.onError(error => errors.push(error.message));
    if (cancel) transport.shutdown();
    for (const delay of [250, 750, 2000]) t.mock.timers.tick(delay);
    assert.deepEqual(actions.slice(0, 3), ["version", "start", "version"]);
    assert.equal(actions.length, cancel ? 3 : 6);
    assert.deepEqual(errors, cancel ? [] : ["The shared Codex daemon is not running."]);
    transport.shutdown();
  }
});

test("a stopped daemon starts once using the bundled CLI when PATH lacks codex", {
  skip: process.platform === "win32",
}, async (t) => {
  const { socketPath } = await privateDaemon(t);
  const appPath = path.join(path.dirname(socketPath), "ChatGPT.app");
  const bundled = path.join(appPath, "Contents", "Resources", "codex");
  fs.mkdirSync(path.dirname(bundled), { recursive: true });
  fs.writeFileSync(bundled, "", { mode: 0o755 });
  const calls = [];
  const transport = createCodexTransport({
    platform: "darwin", env: { PATH: "" }, appPath, WebSocketImpl: FakeWebSocket,
    execFileSyncImpl(command, args) {
      calls.push([command, ...args]);
      return JSON.stringify({ status: calls.length === 1 ? "stopped" : "running", socketPath });
    },
    spawnImpl: () => assert.fail("unexpected standalone launch"),
  });
  assert.deepEqual(calls, ["version", "start", "version"].map(action => [bundled, "app-server", "daemon", action]));
  assert.equal(transport.mode, "daemon");
  FakeWebSocket.latestInstance.emit("open");
  transport.shutdown();
  assert.equal(FakeWebSocket.latestInstance.readyState, FakeWebSocket.CLOSED);
});

test("an unsafe daemon socket is never opened or replaced by a private server", {
  skip: process.platform === "win32",
}, async (t) => {
  const { socketPath } = await privateDaemon(t);
  fs.chmodSync(socketPath, 0o660);
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const transport = createCodexTransport({
    platform: "darwin", env: cliFixture(t),
    execFileSyncImpl: () => JSON.stringify({ status: "running", socketPath }),
    WebSocketImpl: class { constructor() { assert.fail("unsafe connection"); } },
    spawnImpl: () => assert.fail("unexpected standalone launch"),
  });
  const errors = [];
  transport.onError(error => errors.push(error.message));
  for (const delay of [250, 750, 2000]) t.mock.timers.tick(delay);
  assert.equal(errors.length, 1);
  assert.match(errors[0], /private, user-owned/);
  transport.shutdown();
});
