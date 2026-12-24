// One channel per authenticated, replayed owner. No terminal payload is ever
// submitted to the conversation queue. The phone uses stop-and-wait requests.
const {setImmediate:yieldTurn, setTimeout:delay} = require("node:timers/promises");

const operations = new Set(["list", "reserveMutation", "create", "rename", "end", "discard", "attach", "detach",
  "status", "resize", "snapshot", "history", "page", "input", "pasteBegin", "pasteChunk", "pasteCommit", "pasteCancel"]);

function terminalChannel({access, identity, ownsRoute, writable, send, failed}) {
  const owner = new AbortController();
  const {signal} = owner;
  let client;
  let busy = false;
  let ready = false;
  let advertisedGeneration, advertisedRevocation;
  let clientGeneration;
  let rejecting = false;

  function fail() {
    if (signal.aborted) return;
    close();
    failed();
  }

  function close() {
    owner.abort();
    client?.close();
    client = null;
  }

  async function transmit(frame, generation) {
    // Yield to queued application/control work before assigning a counter.
    await yieldTurn();
    const deadline = performance.now() + 4000;
    while (!signal.aborted && !writable()) {
      if (!ownsRoute()) return close();
      if (performance.now() >= deadline) return fail();
      await delay(25, undefined, {signal});
    }
    if (signal.aborted) return;
    if (!ownsRoute()) return close();
    const permission = access.terminalPermission(identity);
    const current = permission?.generation;
    if (!frame.requestID) {
      advertisedGeneration = current;
      advertisedRevocation = permission?.revoked === true;
      frame.body = {allowed:Boolean(current)};
      if (current && permission.scope) frame.body.scope = permission.scope;
      if (advertisedRevocation) frame.body.revoked = true;
    } else if (!generation || current !== generation) {
      frame.body = {error:"denied"};
    }
    if (!send(frame)) return fail();
    return true;
  }

  async function start() {
    const permission = access.terminalPermission(identity);
    if (!permission) return;
    ready = await transmit({v:1, op:"ready", body:{}});
    if (ready) observePermission().catch(fail);
  }

  // Offline revocation can originate outside this process. Poll only for
  // display updates. Requests always check permission synchronously.
  async function observePermission() {
    while (!signal.aborted) {
      await delay(1000, undefined, {signal, ref:false});
      const permission = access.terminalPermission(identity);
      if (advertisedGeneration !== permission?.generation || advertisedRevocation !== (permission?.revoked === true)) {
        await transmit({v:1, op:"permission", body:{}});
      }
    }
  }

  async function dispatch(frame, generation) {
    if (!ownsRoute()) return close();
    const {v, op, body = {}, hostID, sessionID, lease} = frame;
    if (v !== 1) return {error:"incompatibleVersion"};
    if (!operations.has(op) || !body || typeof body !== "object" || Array.isArray(body)) return {error:"invalid"};
    if (!generation || access.terminalPermission(identity)?.generation !== generation) return {error:"denied"};
    try {
      if (clientGeneration !== generation) {
        client?.close();
        client = null;
        clientGeneration = generation;
      }
      client ??= await access.connectTerminal(identity, signal);
      if (!ownsRoute()) return close();
      if (signal.aborted || access.terminalPermission(identity)?.generation !== generation) {
        client.close();
        client = null;
        return {error:"denied"};
      }
      return await client.request({...body, op, host:hostID, session:sessionID, lease}, ownsRoute);
    } catch (error) {
      client?.close();
      client = null;
      return {error:error.code === "TERMINAL_DELIVERY_UNKNOWN" ? "unknownDelivery" : "unavailable"};
    }
  }

  async function receive(frame) {
    if (!ready || signal.aborted || !validID(frame?.requestID) || !validID(frame.op)) return;
    if ([frame.hostID, frame.sessionID, frame.lease].some(id => id !== undefined && !validID(id))) return;
    const generation = access.terminalPermission(identity)?.generation;
    if (busy) {
      // Permit one outstanding rejection without building a response queue.
      if (rejecting) return fail();
      rejecting = true;
      try {
        const {op, requestID, hostID, sessionID, lease} = frame;
        await transmit({v:1, op, requestID, hostID, sessionID, lease, body:{error:"busy"}}, generation);
      } finally {
        rejecting = false;
      }
      return;
    }
    busy = true;
    try {
      await yieldTurn();
      if (signal.aborted) return;
      const body = await dispatch(frame, generation);
      const {op, requestID, hostID, sessionID, lease} = frame;
      await transmit({v:1, op, requestID, hostID, sessionID, lease, body}, generation);
    } finally {
      busy = false;
    }
  }

  return {signal, start:() => start().catch(fail), receive:frame => receive(frame).catch(fail), close};
}

function validID(value) {
  return typeof value === "string" && /^[A-Za-z0-9_-]{1,128}$/.test(value);
}

module.exports = {terminalChannel};
