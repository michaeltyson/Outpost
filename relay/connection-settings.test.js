const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const os = require("node:os");
const { validate, readSettings, saveSettings } = require("./connection-settings");

const settings = {host: "192.0.2.1", peer: "192.0.2.2", lanInterface: "en7", port: 9444};

test("connection settings survive replacement and reject malformed input without falling back", t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-settings-"));
  t.after(() => fs.rmSync(root, {recursive: true, force: true}));
  const file = path.join(root, "connection.json");
  assert.equal(readSettings(file), null);
  fs.writeFileSync(file, JSON.stringify(settings), {mode: 0o600});
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  for (const invalid of [{host:"0.0.0.0"}, {peer:settings.host}, {port:0}, {peer:"*"},
    {lanInterface:"en0\n"}, {lanInterface:["en0"]}, {port:65536}, {port:"80"}, {unknown:true}]) {
    assert.throws(() => saveSettings(file, {...settings, ...invalid}));
  }
  assert.deepEqual(readSettings(file), {...settings, version: 1, mode: "vpn"});
  saveSettings(file, {...settings, port:12345});
  assert.equal(readSettings(file).port, 12345);
  assert.deepEqual(JSON.parse(fs.readFileSync(file)), {...settings, port: 12345});
  fs.writeFileSync(file, "{");
  assert.throws(() => readSettings(file), /Invalid JSON/);
  assert.throws(() => validate(null));
});

test("home mode is explicit and never accepts VPN fields or unknown versions", () => {
  const home = {version: 1, mode: "home", lanInterface: "en4", port: 9000};
  assert.deepEqual(validate(home), home);
  for (const change of [{version: 2}, {mode: "vpn"}, {mode: undefined}, {host: settings.host},
    {peer: settings.peer}, {port: 0}, {lanInterface: "utun4"}]) {
    assert.throws(() => validate({...home, ...change}));
  }
  assert.deepEqual(validate(validate(settings)), validate(settings));
});

test("managed revisions preserve provider intent and reject mixed profiles without changing disk", t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-revisions-"));
  t.after(() => fs.rmSync(dir, {recursive: true, force: true}));
  const file = path.join(dir, "connection.json");
  const vpn = {...settings, version: 2, revision: 3, mode: "vpn", provider: "wireguard"};
  saveSettings(file, vpn);
  assert.deepEqual(readSettings(file), vpn);
  const home = {version: 2, revision: 4, mode: "home", port: settings.port, lanInterface: "en7"};
  for (const invalid of [{...vpn, provider: "auto"}, {...vpn, revision: 0},
    {...vpn, revision: 1.5}, {...vpn, revision: Number.MAX_SAFE_INTEGER + 1},
    {...home, provider: "vpn"}, {...home, host: vpn.host}, {...vpn, peer: "127.0.0.1"}]) {
    assert.throws(() => saveSettings(file, invalid));
    assert.deepEqual(readSettings(file), vpn);
  }
  saveSettings(file, home);
  assert.deepEqual(readSettings(file), home);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  assert.deepEqual(fs.readdirSync(dir), ["connection.json"]);
});
