// A candidate has no room membership until the registered Mac authorizes promotion.
const { createHash, randomUUID } = require("node:crypto");
const { WebSocket } = require("ws");

function createRouteCandidates({ onAvailability = () => {} } = {}) {
  const registrations = new Map();
  const pending = new Map();

  function unregister(session) {
    if (!registrations.delete(session)) return;
    for (const socket of session.clients) {
      if (!socket._routeAlias) continue;
      session.clients.delete(socket);
      socket.close(4002, "Route unavailable");
    }
    for (const candidate of pending.values()) {
      if (candidate.session === session) candidate.reject();
    }
    if (!registrations.size) onAvailability(false);
  }

  function register(session) {
    const key = Buffer.from(session.macRegistration?.macIdentityPublicKey || "", "base64");
    if (key.length !== 32) return;
    registrations.set(session, {
      fingerprint: createHash("sha256").update(key).digest("hex"),
      id: randomUUID(),
    });
    if (registrations.size === 1) onAvailability(true);
  }

  function accept(ws, onClose) {
    ws.on("error", () => ws.terminate());
    if (pending.size >= 32) return ws.close(1013);
    ws._relayAlive = true;
    ws.on("pong", () => { ws._relayAlive = true; });
    const alias = randomUUID();
    const candidate = { alias, reject };
    pending.set(alias, candidate);
    let promoted = false;
    let remaining = 6;
    const expiry = setTimeout(reject, 10_000);
    expiry.unref();
    function reject() {
      if (!pending.delete(alias)) return;
      clearTimeout(expiry);
      ws.close(1008);
    }
    ws.on("close", () => {
      clearTimeout(expiry);
      pending.delete(alias);
      if (promoted && candidate.session.clients.delete(ws)) onClose(candidate.session);
    });
    ws.on("message", (data, binary) => {
      if (binary || ws.readyState !== WebSocket.OPEN) return ws.close(1008);
      if (!promoted && (data.length > 16384 || --remaining < 0)) return reject();
      let frame;
      try { frame = JSON.parse(data.toString()); } catch { return ws.close(1008); }
      if (promoted) {
        const { session } = candidate;
        if (!session.clients.has(ws) || session.mac !== candidate.mac
            || session.mac.readyState !== WebSocket.OPEN || frame?.kind !== "encryptedEnvelope"
            || frame.sessionId !== alias) return ws.close(1008);
        session.mac.send(data.toString());
        return;
      }
      if (!pending.has(alias)) return;
      if (!candidate.session) {
        if (frame?.kind !== "probe" || frame.v !== 1) return reject();
        const matches = [...registrations].filter(([s, r]) =>
          r.fingerprint === frame.fingerprint && s.mac?.readyState === WebSocket.OPEN);
        if (matches.length !== 1) return reject();
        const [[session, registration]] = matches;
        Object.assign(candidate, { session, mac: session.mac, ws, registration: registration.id,
          owner: session.owner, promote() {
            clearTimeout(expiry);
            pending.delete(alias);
            ws._routeAlias = alias;
            promoted = true;
          } });
      }
      const { session, mac, registration, owner } = candidate;
      if (session.owner !== owner || session.mac !== mac || mac.readyState !== WebSocket.OPEN
          || !["probe", "clientHello", "clientAuth", "encryptedEnvelope"].includes(frame?.kind)) return reject();
      mac.send(JSON.stringify({ kind: "routeCandidate", path: ws._outpostPath, alias, registration, owner, frame }));
    });
  }

  function handleMac(session, message) {
    if (!["routeReply", "routePromote"].includes(message?.kind)) return false;
    const { alias } = message;
    const c = pending.get(alias);
    if (!c || c.session !== session || c.mac !== session.mac || c.owner !== session.owner
        || c.ws.readyState !== WebSocket.OPEN) {
      if (message.kind === "routePromote") session.mac.send(JSON.stringify({ kind: "routeRejected", alias }));
      return true;
    }
    if (message.kind === "routeReply") {
      if (message.frame?.kind) c.ws.send(JSON.stringify(message.frame));
      return true;
    }
    if (message.registration !== c.registration || message.owner !== c.owner) {
      c.reject();
      session.mac.send(JSON.stringify({ kind: "routeRejected", alias }));
      return true;
    }
    c.promote();
    session.owner = randomUUID();
    for (const previous of session.clients) previous.close(4003, "Replaced by newer mobile connection");
    session.clients.clear();
    session.clients.add(c.ws);
    session.mac.send(JSON.stringify({ kind: "routePromoted", alias,
      registration: c.registration, owner: session.owner }));
    return true;
  }

  return { accept, register, unregister, handleMac };
}

module.exports = { createRouteCandidates };
