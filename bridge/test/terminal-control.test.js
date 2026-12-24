const assert = require("node:assert/strict");
const fs = require("node:fs");
const test = require("node:test");
const {terminalControl} = require("../src/terminal-control");

test("local permission requires a packaged helper and the current paired phone", t => {
  const root = fs.mkdtempSync("/tmp/outpost-grant-");
  t.after(() => fs.rmSync(root, {recursive:true, force:true}));
  const state = {macDeviceId:"mac", macIdentityPublicKey:"key", trustedPhones:{phone:"public"}};
  fs.writeFileSync(root + "/device-state.json", JSON.stringify(state), {mode:0o600});
  let installed = false;
  const local = terminalControl(root, {available:() => installed});
  assert.equal(local.status(state), undefined);
  assert.equal(local.request("allowTerminal", state).ok, false);
  installed = true;
  assert.equal(local.status(state), "off");
  assert.equal(local.request("allowTerminal", {...state, trustedPhones:{phone:"different"}}).ok, false);
  assert.equal(local.request("allowTerminal", state).ok, true);
  assert.equal(local.status(state), "allowed");
  const identity = {...state, phoneDeviceId:"phone", phoneIdentityPublicKey:"public"};
  const first = local.permission(identity);
  assert.match(first.scope, /^[a-f0-9]{64}$/);
  assert.notEqual(first.scope, first.generation);
  assert.equal(local.permission(identity).scope, first.scope);
  assert.ok(local.request("disableTerminal", state).ok);
  installed = false;
  assert.equal(local.permission(identity).revoked, true);
  installed = true;
  assert.ok(local.request("allowTerminal", state).ok);
  assert.notEqual(local.permission(identity).scope, first.scope);
  if (process.platform === "darwin") {
    const lock = fs.openSync(root + "/terminal/grant.lock", fs.constants.O_RDWR | 0x20);
    try {
      assert.equal(local.request("disableTerminal", state).ok, false);
      assert.equal(local.status(state), "allowed");
    } finally {
      fs.closeSync(lock);
    }
  }
  fs.writeFileSync(root + "/terminal/grant.json", "broken");
  assert.equal(local.status(state), "invalid");
  assert.deepEqual(local.permission({}), {generation:null});
  assert.equal(local.request("allowTerminal", state).ok, false);
  assert.equal(local.request("disableTerminal", state).ok, true);
  assert.deepEqual(local.permission({}), {generation:null, revoked:true});
  assert.equal(local.status(state), "off");
});
