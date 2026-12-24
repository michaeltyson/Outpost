const assert = require("node:assert/strict");
const test = require("node:test");
const {setImmediate:yieldTurn} = require("node:timers/promises");
const {terminalChannel} = require("../src/terminal-channel");

function fixture() {
  const frames = [], requests = [];
  const state = {permission:"allowed", writable:true};
  const channel = terminalChannel({
    identity:{phoneDeviceId:"paired"},
    access:{
      terminalPermission:() => ({generation:state.permission === "off" ? null : state.permission}),
      async connectTerminal(identity, signal) {
        assert.equal(identity.phoneDeviceId, "paired");
        state.signal = signal;
        if (state.closeDuringConnect) state.closing = true;
        return {
          close() {},
          async request(message) {
            requests.push(message);
            return state.reply || {host:"one"};
          },
        };
      },
    },
    failed() { state.failed = true; },
    ownsRoute:() => !state.closing,
    writable:() => state.writable,
    send(frame) { frames.push(frame); return true; },
  });
  return {channel, state, frames, requests};
}

const frame = {v:1, op:"list", requestID:"abc", body:{op:"input", lease:"forged"}};

test("terminal IPC waits for readiness, checks grants and takes routing only from the outer frame", async () => {
  const {channel, state, frames, requests} = fixture();
  await channel.receive(frame);
  assert.equal(requests.length, 0);
  await channel.start();
  assert.deepEqual(frames[0], {op:"ready", v:1, body:{allowed:true}});
  await channel.receive(frame);
  assert.equal(requests[0].op, "list");
  assert.equal(requests[0].lease, undefined);
  state.permission = "off";
  await channel.receive(frame);
  assert.equal(requests.length, 1);
  assert.equal(frames.at(-1).body.error, "denied");
  channel.close();
  assert.ok(state.signal.aborted);
});

test("changing owners drops deferred requests and unwritten replies", async () => {
  const {channel, state, frames, requests} = fixture();
  await channel.start();
  state.writable = false;
  const response = channel.receive(frame);
  await yieldTurn();
  assert.equal(requests.length, 1);
  channel.close();
  await response;
  assert.equal(frames.length, 1);
  const next = fixture();
  await next.channel.start();
  const queued = next.channel.receive(frame);
  next.channel.close();
  await queued;
  assert.equal(next.requests.length, 0);
});

test("revoking and regranting fences both deferred requests and completed screen reads", async () => {
  const {channel, state, frames, requests} = fixture();
  await channel.start();
  const queued = channel.receive(frame);
  state.permission = "replacement";
  await queued;
  assert.equal(requests.length, 0);
  assert.deepEqual(frames.at(-1).body, {error:"denied"});
  const pending = channel.receive(frame);
  await yieldTurn();
  assert.equal(requests.length, 1);
  state.permission = "third";
  await pending;
  assert.deepEqual(frames.at(-1).body, {error:"denied"});
  channel.close();
});

test("overlapping requests receive busy and sustained overload signals failure", async () => {
  const {channel, state, frames} = fixture();
  await channel.start();
  await Promise.all([channel.receive(frame), channel.receive({...frame, requestID:"other", hostID:"one"})]);
  assert.ok(frames.some(f => f.hostID === "one" && f.requestID === "other" && f.body.error === "busy"));
  await Promise.all([channel.receive(frame), channel.receive(frame), channel.receive(frame)]);
  assert.ok(state.failed);
});

test("connected phones receive permission changes without receiving local credentials", async t => {
  const {channel, state, frames} = fixture();
  t.after(channel.close);
  state.permission = "off";
  await channel.start();
  assert.equal(frames[0].body.allowed, false);
  state.permission = "new-local-generation";
  await t.waitFor(() => assert.equal(frames.length, 2), {timeout:3000});
  assert.deepEqual(frames[1], {v:1, op:"permission", body:{allowed:true}});
});

test("a closing phone cannot dispatch work queued before or during connection", async () => {
  for (const duringConnect of [false, true]) {
    const {channel, state, requests} = fixture();
    await channel.start();
    state.closeDuringConnect = duringConnect;
    const pending = channel.receive(frame);
    if (!duringConnect) state.closing = true;
    await pending;
    assert.ok(channel.signal.aborted);
    assert.equal(requests.length, 0);
  }
});
