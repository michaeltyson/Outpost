const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const net = require("node:net");
const os = require("node:os");
const { startPairingControl, pairingSocketPath } = require("../src/pairing-control");
const { createPairingWindow } = require("../src/pairing-window");

function fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "pair-"));
  t.after(() => fs.rmSync(root, {recursive: true, force: true}));
  return root;
}

function send(file, value) {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection(file);
    let response = "";
    socket.on("error", reject);
    socket.on("connect", () => socket.write(value + "\n"));
    socket.on("data", data => { response += data; });
    socket.on("end", () => resolve(response ? JSON.parse(response) : null));
  });
}

test("private local commands rotate and dismiss a code without writing it to disk", async t => {
  const root = fixture(t);
  const window = createPairingWindow();
  const file = pairingSocketPath(root, process.pid);
  const close = await startPairingControl(root, command => window.request(command, {
    macDeviceId: "mac", macIdentityPublicKey: "identity",
  }));
  try {
    assert.equal(fs.statSync(path.dirname(file)).mode & 0o077, 0);
    assert.equal((await send(file, "{")).error, "invalid_request");
    assert.equal(await send(file, "x".repeat(1025)), null);
    const open = () => send(file, '{"action":"open"}');
    const first = (await open()).payload;
    const second = (await send(file, JSON.stringify({
      action: "rotate", invitationId: first.invitationId,
    }))).payload;
    assert.notEqual(second.invitationId, first.invitationId);
    await send(file, JSON.stringify({action: "close", invitationId: first.invitationId}));
    assert.equal((await open()).payload.invitationId, second.invitationId);
    await send(file, JSON.stringify({action: "close", invitationId: second.invitationId}));
    assert.equal(window.consume(second.invitationId), false);
    assert.deepEqual(fs.readdirSync(root), ["control"]);
    assert.deepEqual(fs.readdirSync(path.dirname(file)), [path.basename(file)]);
  } finally {
    close();
    window.invalidate();
  }
  assert.equal(fs.existsSync(file), false);
});

test("control refuses a shared directory", async t => {
  const dir = fixture(t);
  const control = path.join(dir, "control");
  fs.mkdirSync(control);
  fs.chmodSync(control, 0o755);
  await assert.rejects(startPairingControl(dir, () => {}), /private directory/);
});

test("a stale socket can be recovered without replacing a live owner or regular file", async t => {
  const root = fixture(t);
  const file = pairingSocketPath(root, process.pid);
  fs.mkdirSync(path.dirname(file), {mode: 0o700});
  fs.writeFileSync(file, "preserve");
  await assert.rejects(startPairingControl(root, () => {}), /Unexpected control file/);
  assert.equal(fs.readFileSync(file, "utf8"), "preserve");
  fs.unlinkSync(file);
  const orphan = require("node:child_process").spawnSync(process.execPath, [
    "-e", 'require("node:net").createServer().listen(process.argv[1], () => process.exit(0))', file,
  ]);
  assert.equal(orphan.status, 0);
  assert.ok(fs.lstatSync(file).isSocket());
  const close = await startPairingControl(root, () => ({ok: true}));
  try {
    await assert.rejects(startPairingControl(root, () => {}), /already running/);
    assert.deepEqual(await send(file, "{}"), {ok: true});
  } finally { close(); }
});
