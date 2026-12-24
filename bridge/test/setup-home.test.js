const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { setup } = require("../bin/setup-home");
const { readSettings } = require("../../relay/connection-settings");

function fixture(t) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "outpost setup-"));
  t.after(() => fs.rmSync(home, {recursive: true, force: true}));
  const root = path.join(home, ".outpost");
  const plist = path.join(home, "Library/LaunchAgents/org.outpost.local.bridge.plist");
  const options = {
    env: {HOME: home}, lanInterface: "en7", port: 9876,
    interfaces: {en7: [{family: "IPv4", address: "192.0.2.1"}], utun0: [{family: "IPv4", address: "192.0.2.2"}]},
    identity: () => false, provider: () => true, owner: () => false, probe: async () => {},
  };
  return {home, root, plist, options};
}

test("inspection writes nothing and installation creates one private home profile and agent", async t => {
  const {home, root, plist, options} = fixture(t);
  assert.deepEqual((await setup(options)).networks, [{name: "en7", ip: "192.0.2.1"}]);
  assert.deepEqual(fs.readdirSync(home), []);
  const probes = [];
  const result = await setup({...options, install: true, probe: async (...args) => probes.push(args)});
  assert.equal(result.installed, true);
  assert.deepEqual(probes, [["127.0.0.1", 9876], ["192.0.2.1", 9876]]);
  assert.deepEqual(readSettings(path.join(root, "connection.json")),
    {version: 1, mode: "home", lanInterface: "en7", port: 9876});
  const config = JSON.parse(fs.readFileSync(path.join(root, "daemon-config.json")));
  assert.deepEqual(config, {relayMode: "managed", runtimeVersion: result.version});
  const xml = fs.readFileSync(plist, "utf8");
  assert.ok(xml.includes("<key>OUTPOST_DEVICE_STATE_DIR</key>"));
  assert.ok(xml.includes("<string>org.outpost.local.bridge</string>"));
  assert.ok(xml.includes(process.execPath) && xml.includes(root) && xml.includes("outpost.js"));
  assert.equal(fs.statSync(plist).mode & 0o077, 0);
  assert.ok((await setup({...options, install: true})).message);
  assert.equal(fs.readFileSync(plist, "utf8"), xml);
});

test("reject missing prerequisites, existing owners and occupied addresses before publishing", async t => {
  const {options, home} = fixture(t);
  for (const override of [{owner: () => true}, {identity: () => true}, {provider: () => false},
    {port: 0}, {lanInterface: "utun0"}, {probe: async () => { throw Error(); }}]) {
    assert.ok((await setup({...options, install: true, ...override})).message);
    assert.deepEqual(fs.readdirSync(home), []);
  }
  await assert.rejects(setup({...options, install: true, nodePath: path.join(home, "missing")}), {code: "ENOENT"});
  assert.deepEqual(fs.readdirSync(home), []);
});

test("preserve a competing launch agent and roll back unpublished setup", async t => {
  const {options, root, plist} = fixture(t);
  let checks = 0;
  await assert.rejects(setup({...options, install: true, owner() {
    if (++checks === 2) {
      fs.mkdirSync(path.dirname(plist), {recursive: true});
      fs.writeFileSync(plist, "other");
    }
    return false;
  }}), {code: "EEXIST"});
  assert.equal(fs.readFileSync(plist, "utf8"), "other");
  assert.deepEqual(fs.readdirSync(root), []);
});

test("exclude shared LAN addresses and select the same usable alias as the relay", async t => {
  const {options, home} = fixture(t);
  options.interfaces.utun0.push(options.interfaces.en7[0]);
  assert.deepEqual((await setup(options)).networks, []);
  assert.ok((await setup({...options, install: true})).message);
  assert.deepEqual(fs.readdirSync(home), []);
  options.interfaces.en7.push({family: "IPv4", address: "192.0.2.3"});
  assert.deepEqual((await setup(options)).networks, [{name: "en7", ip: "192.0.2.3"}]);
});

test("fresh setup leaves the previous profile and LaunchAgent untouched", async t => {
  const {home, root, plist, options} = fixture(t);
  const previous = path.join(home, ".remodex");
  const oldAgent = path.join(home, "Library/LaunchAgents/com.remodex.bridge.plist");
  fs.mkdirSync(previous);
  fs.mkdirSync(path.dirname(oldAgent), {recursive: true});
  fs.writeFileSync(oldAgent, "previous job");
  fs.writeFileSync(path.join(previous, "device-state.json"), "previous identity");
  assert.equal((await setup({...options, install: true})).installed, true);
  assert.ok(fs.existsSync(plist));
  assert.equal(fs.existsSync(path.join(root, "device-state.json")), false);
  assert.equal(fs.readFileSync(oldAgent, "utf8"), "previous job");
  assert.equal(fs.readFileSync(path.join(previous, "device-state.json"), "utf8"), "previous identity");
});
