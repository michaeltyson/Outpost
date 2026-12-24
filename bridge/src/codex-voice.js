// Native Codex owns audio and delegation. Only authenticated signalling crosses
// this bridge. The daemon broadcasts some notifications to other subscribers.
const { randomUUID } = require("node:crypto");

function createCodexVoice({ request, sender, available, attached, leaseMs = 25000 }) {
  let current = null;
  const used = new Set();
  const foreign = new Set();
  // Keep only the native correlation ID when a cancelled start is unresolved.
  const draining = new Map();

  function renew(call) {
    clearTimeout(call.timer);
    call.timer = setTimeout(() => end(call), leaseMs);
    call.timer.unref();
  }

  function finish(call) {
    if (call !== current) return;
    clearTimeout(call.timer);
    current = null;
    if (!call.accepted) call.reject("Codex could not start voice.");
    call.send({ method: "outpost/voice/ended", params: { attempt: call.attempt } });
  }

  function end(call = current) {
    if (!call || current !== call) return;
    call.ending = true;
    // A successful start RPC does not establish ownership. Wait for the
    // matching started event even when the phone has already gone away.
    if (call.stopping) return;
    if (!call.owned) {
      clearTimeout(call.timer);
      call.timer = setTimeout(() => {
        if (current !== call) return;
        draining.set(call.threadId, call.session);
        finish(call);
      }, 5000);
      call.timer.unref();
      return;
    }
    call.stopping = true;
    clearTimeout(call.timer);
    request("thread/realtime/stop", { threadId: call.threadId }, { timeoutMs: 5000 })
      .catch(() => {}).finally(() => {
        if (current === call) {
          foreign.add(call.threadId); // uncertain until definitive closed
          finish(call);
        }
      });
  }

  function deliver(call) {
    if (!call.owned || !call.accepted || !call.answer || call.sent || call.ending) return;
    call.sent = true;
    const sdp = call.answer;
    call.answer = null;
    if (!call.send({ method: "outpost/voice/answer", params: { attempt: call.attempt, sdp } })) end(call);
  }

  function observe(message) {
    const { method, params } = message ?? {};
    if (typeof method !== "string" || !method.startsWith("thread/realtime/")) return false;
    const threadId = params?.threadId;
    const call = current;
    if (method === "thread/realtime/closed") {
      foreign.delete(threadId);
      draining.delete(threadId);
    }
    if (method === "thread/realtime/started" && draining.has(threadId)) {
      const late = draining.get(threadId);
      draining.delete(threadId);
      foreign.add(threadId);
      if (late === params.realtimeSessionId) {
        request("thread/realtime/stop", { threadId }, { timeoutMs: 5000 }).catch(() => {});
      }
      return true;
    }
    if (method === "thread/realtime/started" && (!call || call.threadId !== threadId ||
        params.realtimeSessionId !== call.session)) {
      foreign.add(threadId);
      if (call?.threadId === threadId) finish(call);
      return true;
    }
    if (!call || call.threadId !== threadId) return true;
    switch (method) {
      case "thread/realtime/started":
        call.owned = true;
        if (call.ending || params.version !== "v3") end(call);
        else deliver(call);
        break;
      case "thread/realtime/sdp":
        if (!call.sent && typeof params.sdp === "string") {
          call.answer ??= params.sdp;
          deliver(call);
        }
        break;
      case "thread/realtime/closed":
        finish(call);
        break;
      case "thread/realtime/error":
        // A competing client's failed start also broadcasts an error.
        // Wait for closed or the phone's timeout rather than stopping its call.
        break;
    }
    return true;
  }

  function handle(message) {
    const { method, id, params } = message ?? {};
    if (typeof method !== "string" || !(method.startsWith("outpost/voice/") ||
        method.startsWith("thread/realtime/"))) return false;
    if (id == null) return true;
    const send = sender();
    const reply = result => send({ id, result });
    const reject = reason => send({ id, error: { code: -32000, message: reason } });
    const { threadId, attempt, sdp } = params ?? {};
    if (method === "outpost/voice/status") {
      reply({ version: available() ? 1 : 0 });
    } else if (method === "outpost/voice/stop" || method === "outpost/voice/keepAlive") {
      if (!current || current.detached || current.attempt !== attempt || current.threadId !== threadId) {
        reject("Voice session ended.");
      } else {
        if (method.endsWith("/stop")) end();
        else if (!current.ending) renew(current);
        reply({ ending: current?.ending === true });
      }
    } else if (method !== "outpost/voice/start" || !available()) {
      reject("Native voice requires the shared Codex daemon.");
    } else if (typeof attempt !== "string" || !/^[a-f0-9-]{36}$/i.test(attempt) ||
        typeof threadId !== "string" || !threadId || typeof sdp !== "string" ||
        !sdp.startsWith("v=0") || sdp.length > 65536) {
      reject("Invalid voice offer.");
    } else if (current || draining.has(threadId) || foreign.has(threadId) || used.has(attempt) || !attached(threadId)) {
      reject("Voice is busy or this chat is not attached to the Mac. Reopen the chat and try again.");
    } else {
      used.add(attempt);
      if (used.size > 1024) used.delete(used.values().next().value);
      const call = { attempt, threadId, send, reject, session: randomUUID() };
      current = call;
      renew(call);
      request("thread/realtime/start", {
        threadId, realtimeSessionId: call.session, version: "v3",
        outputModality: "audio", transport: { type: "webrtc", sdp },
      }).then(() => {
        if (current !== call) return;
        call.accepted = true;
        if (!reply({ accepted: true })) end(call);
        deliver(call);
      }, error => {
        const rejected = Number.isInteger(error?.code);
        if (rejected && draining.get(threadId) === call.session) draining.delete(threadId);
        if (current !== call) return;
        if (rejected && !call.owned) finish(call);
        else end(call);
      });
    }
    return true;
  }

  return {
    handle, observe,
    disconnect() {
      if (current) current.detached = true;
      end();
    },
    busy: id => current?.threadId === id || draining.has(id) || foreign.has(id),
  };
}

module.exports = { createCodexVoice };
