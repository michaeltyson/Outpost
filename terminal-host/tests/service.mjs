import access from "../../bridge/src/terminal-access.js";
import {strict as assert} from "node:assert";
import {fork, spawn} from "node:child_process";
import {randomBytes, randomUUID} from "node:crypto";
import {once} from "node:events";
import fs from "node:fs";
import net from "node:net";
import {createInterface} from "node:readline";
import {setTimeout as delay} from "node:timers/promises";
import test from "node:test";

const binary = process.argv[2];
const secret = () => randomBytes(32).toString("base64");
const write = (file, value) => fs.writeFileSync(file, JSON.stringify(value), {mode: 0o600});
async function waitFor(check) {
  for (let i = 0; i < 200; i++) {
    if (await check()) return;
    await delay(10);
  }
  throw new Error("Timed out waiting for host");
}

test("private host survives bridge loss, fences input and shuts down on revocation", {timeout: 45000}, async t => {
  const root = fs.mkdtempSync("/tmp/outpost-host-");
  const dir = root + "/terminal";
  fs.mkdirSync(dir, {mode: 0o700});
  const socket = dir + "/host.sock";
  const grant = {version: 1, generation: randomUUID(), credential: randomBytes(32).toString("hex"),
    macDeviceId: randomUUID(), macIdentityPublicKey: secret(),
    phoneDeviceId: randomUUID(), phoneIdentityPublicKey: secret()};
  write(root + "/device-state.json", {macDeviceId: grant.macDeviceId,
    macIdentityPublicKey: grant.macIdentityPublicKey,
    trustedPhones: {[grant.phoneDeviceId]:grant.phoneIdentityPublicKey}});
  const denied = spawn(binary, [root]);
  assert.equal((await once(denied, "exit"))[0], 1);
  const state = JSON.parse(fs.readFileSync(root + "/device-state.json"));
  assert.throws(() => access.allowTerminal(root, {...state, macDeviceId:randomUUID()}));
  access.allowTerminal(root, state);
  assert.throws(() => access.allowTerminal(root, state), {code:"EEXIST"});
  Object.assign(grant, access.terminalGrant(root, grant));
  write(root + "/device-state.json", {...state, trustedPhones:{}});
  assert.throws(() => access.terminalGrant(root, grant));
  write(root + "/device-state.json", state);
  const host = spawn(binary, [root], {stdio: "inherit"});
  t.after(() => {
    if (host.exitCode == null) host.kill();
    fs.rmSync(root, {recursive:true, force:true});
  });
  const exited = once(host, "exit");
  await waitFor(() => {
    if (host.exitCode !== null) throw new Error("Host exited during startup");
    return fs.existsSync(socket);
  });
  assert.equal(fs.statSync(socket).mode & 0o777, 0o600);
  async function connect(credential) {
    const stream = net.connect(socket);
    t.after(() => stream.destroy());
    await once(stream, "connect");
    const lines = createInterface({input:stream})[Symbol.asyncIterator]();
    const call = async message => {
      stream.write(JSON.stringify(message) + "\n");
      const line = await lines.next();
      return line.done ? null : JSON.parse(line.value);
    };
    const response = await call({credential, generation:grant.generation});
    return {call, stream, response};
  }
  assert.equal((await connect("wrong")).response, null);
  async function bridge() {
    const child = fork(new URL("./bridge.mjs", import.meta.url), [], {silent:true});
    t.after(() => { if (child.exitCode === null && !child.signalCode) child.kill(); });
    const call = async message => {
      const next = once(child, "message");
      child.send(message);
      return (await next)[0];
    };
    const {credential, generation, ...identity} = grant;
    assert.ok((await call({connect:true, root, identity:{...identity, phoneDeviceId:randomUUID()}})).unavailable);
    assert.ok((await call({connect:true, root, identity})).connected);
    return {child, call};
  }
  const first = await bridge();
  const id = (await first.call({op:"list"})).host;
  const {ticket} = await first.call({op:"reserveMutation", mutation:"create", host:id});
  const create = {op:"create", host:id, rows:8, columns:32, cwd:root, ticket};
  const {session} = await first.call(create);
  assert.ok(session);
  const ref = {session, host:id};
  const old = await first.call({...ref, op:"attach"});
  const text = async (viewer, lease) => {
    const {page} = await viewer.call({...ref, lease, op:"snapshot"});
    return page.cells.map(cell => cell[1]).join("");
  };
  await waitFor(async () => (await text(first, old.lease)).startsWith("ready"));
  const current = {...ref, lease:old.lease, op:"snapshot"};
  const screen = await first.call(current);
  assert.equal(old.exited, false);
  assert.equal(screen.page.alternate, false);
  assert.equal(screen.history.clipped, false);
  assert.ok((await first.call({...current, ack:screen.snapshot})).unchanged);
  const resize = await first.call({...current, op:"resize", rows:9, columns:32});
  assert.ok(BigInt(resize.revision) > BigInt(screen.revision));
  assert.equal((await first.call({...current, op:"page", snapshot:screen.snapshot, offset:0})).error, "expired");
  const updated = await first.call({...current, ack:screen.snapshot});
  assert.equal(updated.revision, resize.revision);
  assert.deepEqual(updated.page.geometry, [32,9]);
  await first.call({...ref, lease:old.lease, op:"input", text:"continued\n", sequence:"1"});
  await waitFor(async () => (await first.call({...ref, lease:old.lease, op:"status"})).state === "written");
  const gone = once(first.child, "exit");
  first.child.kill("SIGKILL");
  await gone;
  await delay(350);
  let second = await bridge();
  assert.equal((await second.call(create)).session, session);
  const {lease,receipt} = await second.call({...ref, op:"attach"});
  assert.equal(receipt.sequence, "1");
  assert.equal((await second.call({...ref, lease:old.lease, op:"snapshot"})).error, "staleLease");
  const retained = await text(second, lease);
  assert.match(retained, /^continued:[0-9]+/);
  // Forty fresh bridge processes exercise the local half of twenty
  // round trips. The shell checks the exact input stream on final Return.
  let active = lease;
  const recoveryMS = [];
  for (let i = 0; i < 40; i++) {
    const sequence = String(i + 2);
    await second.call({...ref, lease:active, op:"input", text:String(i % 10), sequence});
    await waitFor(async () => (await second.call({...ref, lease:active, op:"status"})).state === "written");
    const stopped = once(second.child, "exit");
    second.child.kill("SIGKILL");
    await stopped;
    const started = performance.now();
    second = await bridge();
    const resumed = await second.call({...ref, op:"attach"});
    assert.equal(resumed.receipt.sequence, sequence);
    assert.equal(resumed.cwd, root);
    assert.notEqual(resumed.lease, active);
    assert.equal((await second.call({...ref, lease:active, op:"status"})).error, "staleLease");
    active = resumed.lease;
    assert.equal(await text(second, active), retained);
    recoveryMS.push(performance.now() - started);
  }
  recoveryMS.sort((a,b) => a-b);
  t.diagnostic("Local process restart to grid (40 samples), p95 " + Math.ceil(recoveryMS[37]) + " ms");
  await second.call({...ref, lease:active, op:"input", text:"finish\n", sequence:"42"});
  await waitFor(async () => (await second.call({op:"list"})).sessions[0].status === 42);
  const again = await second.call({op:"reserveMutation", mutation:"create", host:id});
  const live = await second.call({...create, ticket:again.ticket});
  const viewer = await second.call({op:"attach", host:id, session:live.session});
  const interrupted = await second.call({abortAfterWrite:{op:"input", host:id, session:live.session,
    lease:viewer.lease, sequence:"1", text:"x"}});
  assert.equal(interrupted.code, "TERMINAL_DELIVERY_UNKNOWN");
  assert.ok((await second.call({op:"list", dropOwner:true})).unavailable);
  const third = await bridge();
  assert.equal((await third.call({op:"list"})).host, id);
  const recovery = await third.call({op:"attach", host:id, session:live.session});
  assert.ok(["0","1"].includes(recovery.receipt.sequence));
  assert.equal((await third.call({op:"status", host:id, session:live.session,
    lease:viewer.lease})).error, "staleLease");
  assert.equal(recovery.cwd, root);
  async function reserve(mutation) {
    const {ticket} = await third.call({op:"reserveMutation", mutation, host:id});
    return {op:mutation, ticket, host:id, session:live.session};
  }
  const rename = {...await reserve("rename"), name:"Local tools"};
  assert.equal((await third.call({...rename, op:"end"})).error, "conflict");
  assert.equal((await third.call(rename)).session, live.session);
  assert.equal((await third.call({...rename, name:"Other"})).error, "conflict");
  const item = async () => (await third.call({op:"list"})).sessions.find(s => s.session === live.session);
  assert.equal((await item()).name, rename.name);
  const premature = await reserve("discard");
  assert.equal((await third.call(premature)).error, "running");
  const end = await reserve("end");
  assert.equal((await third.call(end)).session, live.session);
  await waitFor(async () => (await item()).status != null);
  assert.equal((await third.call(premature)).error, "running");
  const discard = await reserve("discard");
  assert.equal((await third.call(discard)).session, live.session);
  assert.equal(await item(), undefined);
  for (const command of [rename, end, discard]) {
    assert.equal((await third.call(command)).session, live.session);
  }
  const replacement = await third.call({...create, ticket:(await reserve("create")).ticket});
  assert.ok(replacement.session);
  access.revokeTerminal(root);
  assert.equal((await exited)[0], 0);
  assert.ok(!fs.existsSync(socket));
});

test("host stops if its private directory is replaced", {timeout:5000}, async t => {
  const root = fs.mkdtempSync("/tmp/outpost-host-");
  const dir = root + "/terminal";
  fs.mkdirSync(dir, {mode:0o700});
  const grant = {version:1, generation:randomUUID(), credential:randomBytes(32).toString("hex"),
    macDeviceId:randomUUID(), macIdentityPublicKey:secret(),
    phoneDeviceId:randomUUID(), phoneIdentityPublicKey:secret()};
  write(root + "/device-state.json", {macDeviceId:grant.macDeviceId,
    macIdentityPublicKey:grant.macIdentityPublicKey,
    trustedPhones:{[grant.phoneDeviceId]:grant.phoneIdentityPublicKey}});
  write(dir + "/grant.json", grant);
  const host = spawn(binary, [root]);
  const exited = once(host, "exit");
  t.after(() => {
    if (host.exitCode == null) host.kill();
    fs.rmSync(root, {recursive:true, force:true});
  });
  await waitFor(() => fs.existsSync(dir + "/host.sock"));
  fs.renameSync(dir, dir + "-old");
  fs.mkdirSync(dir, {mode:0o700});
  write(dir + "/grant.json", grant);
  assert.equal((await exited)[0], 0);
  assert.ok(!fs.existsSync(dir + "-old/host.sock"));
});
