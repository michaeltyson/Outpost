const test = require("node:test");
const assert = require("node:assert/strict");
const { createPairingWindow } = require("../src/pairing-window");

const mac = { macDeviceId: "mac", macIdentityPublicKey: "identity", sessionId: "private" };

test("open is idempotent, rotation fences delayed actions and consumption has one winner", () => {
  const window = createPairingWindow();
  const open = () => window.request({action: "open"}, mac).payload;
  const first = open();
  assert.deepEqual(first, open());
  const status = {action: "status", invitationId: first.invitationId};
  assert.deepEqual(window.request(status), {ok: true, active: true, paired: false});
  assert.equal(first.v, 3);
  assert.equal(Buffer.from(first.secret, "base64").length, 32);
  assert.equal(first.sessionId, undefined);
  assert.equal(first.relay, undefined);
  const rotate = {action: "rotate", invitationId: first.invitationId};
  const second = window.request(rotate, mac).payload;
  assert.notEqual(second.secret, first.secret);
  assert.deepEqual(window.request(status), {ok: true, active: false, paired: false});
  assert.equal(window.request(rotate, mac).error, "stale_invitation");
  window.request({...rotate, action: "close"});
  assert.equal(window.consume(first.invitationId), false);
  assert.equal(window.consume(second.invitationId), true);
  window.invalidate();
  assert.equal(window.request({...status, invitationId: second.invitationId}).paired, true);
  assert.equal(window.request(status).paired, false);
  assert.equal(window.consume(second.invitationId), false);
});

test("replacement requires confirmation, and dismissal, expiry and restart invalidate invitations", () => {
  let time = 1000;
  const window = createPairingWindow({now: () => time});
  const state = {...mac, trustedPhones: {phone: "key"}};
  const open = () => window.request({action: "open", confirmReplacement: true}, state).payload;
  assert.equal(window.request({action: "open"}, state).error, "confirm_replacement");
  const first = open();
  time = first.expiresAt;
  assert.equal(window.consume(first.invitationId), false);
  const second = open();
  window.request({action: "close", invitationId: second.invitationId});
  assert.equal(window.consume(second.invitationId), false);
  const third = open();
  assert.equal(createPairingWindow().consume(third.invitationId), false);
  window.invalidate();
  assert.equal(window.consume(third.invitationId), false);
  assert.deepEqual(state.trustedPhones, {phone: "key"});
});

test("a configured first scan carries only the Mac endpoint and replacement stays on LAN", () => {
  const remote = {host: "192.0.2.1", port: 9000, provider: "wireguard"};
  const window = createPairingWindow({remote: () => remote});
  assert.deepEqual(window.request({action: "open"}, mac).payload.remote, remote);
  assert.equal(window.request({action: "open", confirmReplacement: true},
    {...mac, trustedPhones: {old: "key"}}).payload.remote, undefined);
  window.invalidate();
});
