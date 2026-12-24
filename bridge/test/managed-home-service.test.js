// Run the real service and relay without touching a registered agent or the user's pairing.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const net = require("node:net");
const { once } = require("node:events");
const { spawn } = require("node:child_process");
const { setTimeout: delay } = require("node:timers/promises");
const { WebSocketServer } = require("ws");
const { readBridgeStatus, readPairingSession, writeDaemonConfig } = require("../src/daemon-state");

async function startFixture(t, failure) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-home-"));
  const env = {
    PATH: root, HOME: root, OUTPOST_DEVICE_STATE_DIR: root,
    OUTPOST_DEVICE_STATE_KEYCHAIN_MOCK_FILE: path.join(root, "test-mirror.json"),
  };
  const endpoint = new WebSocketServer({ host: "127.0.0.1", port: 0 });
  let child;
  t.after(async () => {
    if (child?.exitCode === null && !child.signalCode) {
      const exited = once(child, "exit");
      child.kill("SIGKILL");
      await exited;
    }
    for (const socket of endpoint.clients) socket.terminate();
    endpoint.close();
    fs.rmSync(root, {recursive: true, force: true});
  });
  await once(endpoint, "listening");
  const probe = net.createServer().listen(0, "127.0.0.1");
  await once(probe, "listening");
  const port = probe.address().port;
  await new Promise(resolve => probe.close(resolve));
  fs.writeFileSync(path.join(root, "connection.json"), JSON.stringify({
    version: 1, mode: "home", lanInterface: "en9999", port,
  }));
  const config = {relayMode: "managed"};
  if (failure === "executable") {
    config.codexAppPath = path.join(root, "unavailable.app");
    fs.writeFileSync(path.join(root, "codex"), "", {mode: 0o600});
  } else {
    config.codexEndpoint = "ws://127.0.0.1:" + endpoint.address().port;
  }
  if (failure === "identity") fs.writeFileSync(path.join(root, "device-state.json"), "{");
  writeDaemonConfig(config, {env});
  child = spawn(process.execPath, ["-e",
    `require("./src/macos-launch-agent").runMacOSBridgeService({platform: "darwin"}).then(relay => {
      if (!relay) return;
      // This fixture never advertises on a real interface. Simulate only LAN availability.
      const status = relay.listenerStatus;
      relay.listenerStatus = () => ({ ...status(), lan: true,
        discovery: require("node:fs").existsSync(process.env.HOME + "/published") });
    })`,
  ], {cwd: path.resolve(__dirname, ".."), env, stdio: "ignore"});
  return {child, env, port, probe};
}

test("managed home bridge registers with its own relay and releases the port on shutdown", {
  timeout: 15000,
}, async t => {
  const {child, env, port, probe} = await startFixture(t);
  let status;
  for (let i = 0; i < 100 && child.exitCode === null; i++) {
    await delay(50);
    status = readBridgeStatus({env});
    if (status?.connectionStatus === "connected" && status.listeners?.registered) break;
  }
  assert.equal(status?.connectionStatus, "connected");
  assert.equal(status.listeners.registered, true);
  assert.equal(status.listeners.vpn, false);
  assert.equal(readPairingSession({env}), null);
  const file = require("../src/pairing-control").pairingSocketPath(env.HOME, child.pid);
  async function request(action, invitationId, expected = {}) {
    const control = net.createConnection(file);
    control.write(JSON.stringify({action, invitationId, ...expected}) + "\n");
    let text = "";
    for await (const chunk of control) text += chunk;
    return JSON.parse(text);
  }
  assert.equal((await request("open")).error, "not_ready");
  const published = path.join(env.HOME, "published");
  fs.writeFileSync(published, "");
  const first = (await request("open")).payload;
  const next = (await request("rotate", first.invitationId)).payload;
  assert.notEqual(first.invitationId, next.invitationId);
  fs.unlinkSync(published);
  assert.equal((await request("close", next.invitationId)).ok, true);
  fs.writeFileSync(published, "");
  assert.notEqual((await request("open")).payload.invitationId, next.invitationId);
  assert.equal(readBridgeStatus({env}).pid, child.pid);
  assert.equal(readBridgeStatus({env}).connectionStatus, "connected");
  assert.equal(readPairingSession({env}), null);
  const before = (await request("access")).access;
  const expected = {generation: before.generation, revision: before.profile.revision};
  assert.equal(before.projects.status, "unconfigured");
  assert.equal((await request("addProject", null, { folder: env.HOME })).error, "stale_access");
  assert.equal((await request("addProject", null, { ...expected, folder: env.HOME })).ok, true);
  let folders;
  for (let i = 0; i < 60; i++) {
    folders = (await request("access")).access.projects;
    if (folders.status !== "checking") break;
    await delay(25);
  }
  assert.equal(folders.status, "ready");
  assert.equal(folders.folders[0].folder, env.HOME);
  assert.equal((await request("removeProject", null, { ...expected, folderId: folders.folders[0].id })).ok, true);
  assert.equal((await request("revoke")).error, "stale_access");
  assert.equal((await request("revoke", null, expected)).ok, true);
  assert.equal((await request("revoke", null, expected)).error, "stale_access");
  assert.notEqual((await request("access")).access.generation, before.generation);
  const exited = once(child, "exit");
  child.kill("SIGTERM");
  assert.equal((await exited)[0], 0);
  assert.equal(fs.existsSync(file), false);
  probe.listen(port, "127.0.0.1");
  await once(probe, "listening");
  probe.close();
});

for (const [failure, message] of [["identity", /pairing state/], ["executable", /Cannot launch Codex/]]) {
  test("managed startup stops launchd retries for invalid " + failure, {timeout: 5000}, async t => {
    const { child, env } = await startFixture(t, failure);
    assert.equal((await once(child, "exit"))[0], 0);
    const status = readBridgeStatus({env});
    assert.equal(status?.state, "error");
    assert.match(status.lastError, message);
  });
}
