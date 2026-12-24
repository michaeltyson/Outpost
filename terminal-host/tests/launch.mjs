import net from "node:net";
import {once} from "node:events";
// Explicit integration check. Only register a unique, temporary fixture job.
import {strict as assert} from "node:assert";
import {execFileSync} from "node:child_process";
import {randomUUID} from "node:crypto";
import fs from "node:fs";
import {setTimeout as delay} from "node:timers/promises";
import {terminalLauncher} from "../../bridge/src/terminal-launcher.js";
import access from "../../bridge/src/terminal-access.js";

const helper = fs.realpathSync(process.argv[2]);
assert.ok(helper.endsWith("/fixture-host"));
const label = "org.outpost.test." + randomUUID();
const root = fs.mkdtempSync("/tmp/test host & ");
const state = {macDeviceId:randomUUID(), macIdentityPublicKey:randomUUID(),
  trustedPhones:{[randomUUID()]:randomUUID()}};
const identity = access.pairedIdentity(state);
const launcher = terminalLauncher(root, {helper,label});
const socket = root + "/terminal/host.sock";
async function waitForSocket(present) {
  for (let i = 0; i < 250 && fs.existsSync(socket) !== present; i++) await delay(20);
  assert.equal(fs.existsSync(socket), present);
}
async function hostID() {
  const client = await launcher.connect(identity, new AbortController().signal);
  try {
    return (await client.request({op:"list"})).host;
  } finally {
    client.close();
  }
}
try {
  fs.writeFileSync(root + "/device-state.json", JSON.stringify(state), {mode:0o600});
  await assert.rejects(launcher.connect(identity, new AbortController().signal));
  access.allowTerminal(root, state);
  const id = await hostID();
  assert.ok(id);
  assert.equal(await hostID(), id);
  const stalled = net.connect(socket);
  stalled.write(JSON.stringify(access.terminalGrant(root, identity)) + "\n");
  assert.equal(JSON.parse((await once(stalled, "data"))[0]).version, 1);
  try {
    assert.equal(await hostID(), id);
  } finally {
    stalled.destroy();
  }
  access.revokeTerminal(root);
  await waitForSocket(false);
  console.log("Temporary launchd job reused host and stopped on revoke");
} finally {
  access.revokeTerminal(root);
  try {
    execFileSync("/bin/launchctl", ["bootout", "gui/" + process.getuid() + "/" + label]);
  } catch (error) {
    if (error.status !== 3) throw error;
  } finally {
    fs.rmSync(root, {recursive:true, force:true});
  }
}
