const test = require("node:test");
const assert = require("node:assert/strict");
const { randomUUID } = require("node:crypto");
const { createCodexVoice } = require("../src/codex-voice");

function fixture(start = () => {}) {
  const calls = [], messages = [];
  const voice = createCodexVoice({
    request: async (method, params) => { calls.push({ method, params }); if (method.endsWith("/start")) start(); },
    sender: () => message => Boolean(messages.push(message)),
    available: () => true,
    attached: id => id === "local",
  });
  const params = { threadId: "local", attempt: randomUUID(), sdp: "v=0" };
  const send = (name, extra) => voice.handle({
    id: 1, method: "outpost/voice/" + name, params: { ...params, ...extra },
  });
  const event = (name, extra) => voice.observe({
    method: "thread/realtime/" + name, params: { threadId: "local", ...extra },
  });
  const started = () => event("started", { version: "v3", realtimeSessionId: calls[0].params.realtimeSessionId });
  return { voice, calls, messages, send, event, started };
}

test("voice requires local ownership and refuses raw or duplicate starts", () => {
  const { voice, calls, send, messages } = fixture();
  assert.equal(voice.handle({ method: "thread/realtime/stop", id: 7 }), true);
  assert.equal(voice.handle({ method: "turn/start" }), false);
  send("start", { threadId: "mirror" });
  assert.equal(calls.length, 0);
  send("start");
  send("start");
  assert.equal(calls.length, 1);
  assert.ok(messages.at(-1).error);
});

test("voice waits for matching ownership and acceptance before sending one answer", async () => {
  const { calls, messages, send, event, started } = fixture();
  send("start");
  event("sdp", { sdp: "answer" });
  started();
  assert.equal(messages.length, 0);
  await Promise.resolve();
  event("sdp", { sdp: "duplicate" });
  assert.equal(messages.length, 2);
  assert.equal(messages[1].params.sdp, "answer");
  send("stop", { attempt: randomUUID() });
  assert.equal(calls.length, 1);
  send("stop");
  send("stop");
  assert.equal(calls[1].method, "thread/realtime/stop");
  assert.equal(calls.length, 2);
});

test("disconnect drains a late owned start without forwarding media", async () => {
  const { calls, messages, voice, send, event, started } = fixture();
  send("start");
  voice.disconnect();
  assert.equal(calls.length, 1);
  started();
  event("sdp", { sdp: "answer" });
  await Promise.resolve();
  assert.equal(calls[1].method, "thread/realtime/stop");
  assert.ok(!messages.some(m => m.params?.sdp));
});

test("a foreign start cannot receive our answer or be stopped", () => {
  const { calls, voice, send, event, messages } = fixture();
  send("start");
  event("started", { realtimeSessionId: randomUUID() });
  event("sdp", { sdp: "foreign" });
  voice.disconnect();
  send("start", { attempt: randomUUID() });
  assert.equal(calls.length, 1);
  assert.ok(!messages.some(m => m.params?.sdp));
});

test("early close settles the pending request exactly once", async () => {
  const { send, event, messages } = fixture();
  send("start");
  event("closed");
  await Promise.resolve();
  assert.equal(messages.filter(m => m.id === 1).length, 1);
  assert.ok(messages[0].error);
});

test("definitive rejection permits retry and never exposes daemon diagnostics", async () => {
  const { send, calls, messages } = fixture(() => { throw Object.assign(new Error("private"), { code: -32601 }); });
  send("start");
  await Promise.resolve();
  assert.ok(!JSON.stringify(messages).includes("private"));
  send("start", { attempt: randomUUID() });
  assert.equal(calls.length, 2);
});

test("a cancelled start that surfaces after the drain timeout is still stopped", t => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { send, calls, started, voice, event } = fixture();
  send("start");
  voice.disconnect();
  t.mock.timers.tick(6000);
  assert.equal(voice.busy("local"), true);
  started();
  assert.equal(calls.at(-1).method, "thread/realtime/stop");
  assert.equal(voice.busy("local"), true);
  event("closed");
  assert.equal(voice.busy("local"), false);
});
