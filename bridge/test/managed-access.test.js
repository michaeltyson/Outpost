const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const {setImmediate: tick, setTimeout: delay} = require("node:timers/promises");
const {readSettings, saveSettings} = require("../../relay/connection-settings");
const {createManagedAccess} = require("../src/managed-access");

const home = {mode: "home", port: 9000, lanInterface: "en0", version: 1};
const vpn = {mode: "vpn", version: 2, revision: 2, port: 9000, lanInterface: "en0",
  host: "192.0.2.1", peer: "192.0.2.2", provider: "wireguard"};
const command = {action: "configureVPN", host: vpn.host, peer: "192.0.2.5", provider: "vpn"};

function fixture(t, profile = home, options = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-access-"));
  const file = path.join(root, "connection.json");
  saveSettings(file, profile);
  const client = {_routeAlias: "session", _outpostPath: "lan", readyState: 1};
  const bindings = [];
  const messages = [];
  const relay = {wss: {clients: [client]}, listenerStatus: () => ({vpn: !!bindings.at(-1)}),
    async setVPN(policy) { bindings.push(policy); }};
  const config = {file, profile, relay, pairing: {invalidate() {}},
    interfaces: () => ({utun9: [{family: "IPv4", address: vpn.host}]}), ...options};
  const access = createManagedAccess(config);
  t.after(() => { access.stop(); fs.rmSync(root, {recursive: true, force: true}); });
  const resume = () => access.resume("session", message => Boolean(messages.push(message)));
  return {access, bindings, messages, file, resume, client, config};
}

test("add remote only after the same LAN owner verifies a matching VPN proof", async t => {
  const {access, file, messages, resume} = fixture(t);
  assert.equal(access.request(command, true).error, "need_wifi");
  resume();
  assert.equal(messages[0].profile.remote, undefined);
  assert.ok(access.request(command, true).ok);
  await tick();
  assert.deepEqual(readSettings(file), home);
  const {changeID} = messages.at(-1);
  assert.ok(changeID);
  access.probe("vpn", "challenge", changeID);
  access.acknowledge("other", {changeID, challenge: "challenge"});
  assert.deepEqual(readSettings(file), home);
  access.acknowledge("session", {changeID, challenge: "challenge"});
  assert.equal(readSettings(file).revision, 1);
  assert.equal(messages.at(-1).profile.remote.provider, "vpn");
  assert.equal(messages.at(-1).profile.remote.peer, undefined);
  assert.equal(fs.existsSync(file + ".pending"), false);
  resume();
  assert.equal(messages.at(-1).profile.revision, 1);
});

test("listener rollback on mismatched challenge, LAN loss, failed commit and timeout", async t => {
  for (const cause of ["wrong_path", "offline", "disk", "timeout"]) {
    const {access, bindings, messages, file, resume, client} = fixture(t, vpn, {
      timeoutMs: cause === "timeout" ? 10 : 15000,
      save(target, value) {
        if (cause === "disk" && !target.endsWith(".pending")) throw Error("disk");
        saveSettings(target, value);
      },
    });
    resume();
    access.request(command, true);
    await tick();
    const {changeID} = messages.at(-1);
    if (cause === "offline") client.readyState = 3;
    access.probe(cause === "wrong_path" ? "lan" : "vpn", "proof", changeID);
    if (cause === "timeout") await delay(30);
    else access.acknowledge("session", {changeID, challenge: "proof"});
    assert.deepEqual(bindings.at(-1), vpn);
    assert.deepEqual(readSettings(file), vpn);
    assert.equal(access.isChanging(), false);
  }
});

test("disable wins against a pending change, offline restart and late replies", async t => {
  const {access, bindings, file, resume, config, client} = fixture(t, vpn);
  resume();
  access.request(command, true);
  client.readyState = 3;
  assert.ok(access.request({action: "disableVPN"}, true).ok);
  await tick();
  assert.equal(bindings.at(-1), null);
  assert.deepEqual(readSettings(file), {...home, version: 2, revision: 3});
  saveSettings(file + ".pending", vpn);
  const restarted = createManagedAccess({...config, profile: readSettings(file)});
  assert.equal(restarted.remote(), undefined);
  assert.equal(fs.existsSync(file + ".pending"), false);
});

test("before first pairing the Mac can configure a reachable listener without a phone", async t => {
  const {access, file} = fixture(t);
  assert.equal(access.request({...command, host: "192.0.2.3"}, false).error, "tunnel_missing");
  assert.ok(access.request(command, false).ok);
  await tick();
  assert.equal(access.remote().host, vpn.host);
  assert.equal(readSettings(file).peer, command.peer);
});

test("a throwing phone notification cannot leave a disabled peer connected", t => {
  const {access, bindings, file} = fixture(t, vpn);
  access.resume("session", () => { throw Error("closed"); });
  assert.ok(access.request({action: "disableVPN"}, true).ok);
  assert.equal(bindings.at(-1), null);
  assert.equal(readSettings(file).mode, "home");
});
