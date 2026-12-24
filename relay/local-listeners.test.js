const test = require("node:test");
const assert = require("node:assert/strict");
const { once } = require("node:events");
const { setTimeout: delay } = require("node:timers/promises");
const { WebSocket } = require("ws");
const { createPrivateRelay } = require("./local-listeners");

const options = { port: 0, host: "192.0.2.1", peer: "127.0.0.1", lanInterface: "en4" };
const ipv4 = address => ({ address, family: "IPv4", internal: false });
const url = listener => "127.0.0.1:" + listener.address().port;
const health = listener => fetch("http://" + url(listener) + "/health");

async function fixture(t, peer = options.peer, profile = { ...options, peer }) {
  const addresses = { en1: [ipv4("192.0.2.2")] };
  const listeners = new Map();
  const publications = [];
  const relay = await createPrivateRelay(profile, {
    interfaces: () => addresses,
    refreshMs: 10,
    listen(listener, port, address) {
      // Exercise actual TCP and HTTP without exposing a test relay to the network.
      listeners.set(address, listener);
      listener.listen(0, "127.0.0.1");
    },
    advertise(listener) {
      const endpoint = url(listener);
      return active => publications.push([endpoint, active]);
    },
  });
  t.after(relay.close);
  return { ...relay, addresses, listeners, publications };
}

async function waitFor(predicate) {
  for (let i = 0; i < 200; i++) {
    if (predicate()) return;
    await delay(10);
  }
  assert.fail("Timed out waiting for listener update");
}

test("private listeners refuse wildcard addresses and unrelated interfaces", async () => {
  for (const invalid of [{ host: "0.0.0.0" }, { peer: "*" }, { lanInterface: "utun0" }]) {
    await assert.rejects(createPrivateRelay({ ...options, ...invalid }), /Expected/);
  }
});

test("VPN listener enforces the TCP peer before parsing HTTP", async t => {
  const { addresses, listeners } = await fixture(t, "192.0.2.99");
  addresses.utun1 = [ipv4(options.host)];
  await waitFor(() => listeners.get(options.host)?.listening);
  await assert.rejects(health(listeners.get(options.host)), /fetch failed/);
});

test("private relay tracks VPN and LAN independently and advertises compatible routes", { timeout: 5000 }, async t => {
  const { server, addresses, listeners, publications, close } = await fixture(t);
  assert.equal(server.address().address, "127.0.0.1");
  assert.equal((await health(server)).status, 200);
  assert.equal(listeners.size, 0);
  addresses.utun1 = [ipv4(options.host)];
  addresses.en4 = [ipv4("192.0.2.3")];
  await waitFor(() => publications.length);
  const vpn = listeners.get(options.host);
  const lan = listeners.get("192.0.2.3");
  assert.equal((await health(vpn)).status, 200);
  assert.equal((await health(lan)).status, 404);
  assert.deepEqual(publications, [[url(lan), false]]);
  for (const path of ["/relay/example?role=mac", "/v1/route?role=mac"]) {
    const socket = new WebSocket("ws://" + url(lan) + path);
    await assert.rejects(once(socket, "open"));
  }
  const mac = new WebSocket("ws://" + url(server) + "/relay/listener-test", { headers: {
    "x-role": "mac", "x-outpost-route": "1",
    "x-mac-identity-public-key": Buffer.alloc(32, 7).toString("base64"),
  } });
  await once(mac, "open");
  assert.deepEqual(publications.at(-1), [url(lan), true]);
  const candidate = new WebSocket("ws://" + url(lan) + "/v1/route");
  await once(candidate, "open");
  const disconnected = once(candidate, "close");
  const oldEndpoint = url(lan);
  addresses.en4 = [ipv4("192.0.2.4")];
  await disconnected;
  await waitFor(() => listeners.get("192.0.2.4")?.listening);
  const replacement = listeners.get("192.0.2.4");
  assert.deepEqual(publications.slice(-2), [[oldEndpoint, false], [url(replacement), true]]);
  assert.equal(vpn.listening, true);
  addresses.en9 = [ipv4(options.host)];
  await waitFor(() => !vpn.listening);
  delete addresses.utun1;
  delete addresses.en9;
  await waitFor(() => !vpn.listening);
  assert.equal(replacement.listening, true);
  addresses.utun1 = [ipv4(options.host)];
  await waitFor(() => listeners.get(options.host)?.listening);
  mac.close();
  await waitFor(() => publications.at(-1)[1] === false);
  close();
  assert.equal(server.listening, false);
  assert.equal(replacement.listening, false);
  assert.equal(listeners.get(options.host).listening, false);
});

test("a disappearing address during bind is retried without interrupting loopback", async t => {
  let attempts = 0;
  let vpn;
  const relay = await createPrivateRelay(options, {
    interfaces: () => ({ utun1: [ipv4(options.host)] }),
    refreshMs: 10,
    listen(listener) {
      if (++attempts === 1) {
        process.nextTick(() => listener.emit("error", { code: "EADDRNOTAVAIL" }));
        return;
      }
      vpn = listener.listen(0, "127.0.0.1");
    },
  });
  t.after(relay.close);
  assert.equal((await health(relay.server)).status, 200);
  await waitFor(() => vpn?.listening);
  assert.equal((await health(vpn)).status, 200);
  assert.equal(attempts, 2);
});

test("home relay survives LAN loss without attaching a tunnel or exposing general HTTP", async t => {
  const home = {mode: "home", lanInterface: "en4", port: 0};
  const { addresses, listeners, listenerStatus, close } = await fixture(t, undefined, home);
  assert.deepEqual(listenerStatus(), {local: true, lan: false, vpn: false, registered: false, discovery: false});
  addresses.utun1 = [ipv4(options.host)];
  addresses.en4 = [ipv4("192.0.2.3")];
  await waitFor(() => listenerStatus().lan);
  assert.equal(listeners.size, 1);
  assert.equal((await health(listeners.get("192.0.2.3"))).status, 404);
  delete addresses.en4;
  await waitFor(() => !listenerStatus().lan);
  assert.equal(listenerStatus().local, true);
  addresses.en4 = [ipv4("192.0.2.4")];
  await waitFor(() => listenerStatus().lan);
  addresses.utun2 = [ipv4("192.0.2.4")];
  await waitFor(() => !listenerStatus().lan);
  delete addresses.utun2;
  await waitFor(() => listenerStatus().lan);
  assert.equal(listeners.has(options.host), false);
  close();
  assert.equal(listenerStatus().local, false);
});

test("managed VPN changes close upgraded sockets immediately and preserve the isolated LAN listener", async t => {
  const addresses = {en4: [ipv4("192.0.2.3")], utun3: [ipv4(options.host)]};
  const listeners = new Map();
  const relay = await createPrivateRelay({mode: "home", lanInterface: "en4", port: 0}, {
    managed: true, interfaces: () => addresses, advertise: () => () => {},
    listen(listener, port, address) {
      listeners.set(address, listener);
      listener.listen(0, "127.0.0.1");
    },
  });
  t.after(relay.close);
  const lan = listeners.get("192.0.2.3");
  await relay.setVPN(options);
  const vpn = listeners.get(options.host);
  assert.equal((await health(vpn)).status, 404);
  const candidate = new WebSocket("ws://" + url(vpn) + "/v1/route");
  await once(candidate, "open");
  const ended = once(candidate, "close");
  const disabled = relay.setVPN(null);
  assert.equal(relay.listenerStatus().vpn, false);
  await Promise.all([ended, disabled]);
  assert.equal(lan.listening, true);
  assert.equal(listeners.get("192.0.2.3"), lan);
  assert.equal((await health(relay.server)).status, 200);
  await relay.setVPN({...options, peer: "192.0.2.99"});
  await assert.rejects(health(listeners.get(options.host)), /fetch failed/);
  await Promise.all([relay.setVPN(options), relay.setVPN(null)]);
  assert.equal(relay.listenerStatus().vpn, false);
});

test("a managed VPN address cannot become a LAN listener after tunnel loss", async t => {
  const addresses = {en4: [ipv4(options.host)]};
  let attempted = false;
  const relay = await createPrivateRelay(options, {
    managed: true, interfaces: () => addresses,
    listen() { attempted = true; throw new Error("VPN address was reused on LAN"); },
  });
  t.after(relay.close);
  assert.equal(relay.listenerStatus().lan, false);
  assert.equal(relay.listenerStatus().vpn, false);
  assert.equal(attempted, false);
});

test("managed relay attributes LAN → VPN → LAN to listeners and preserves one owner", {timeout: 5000}, async t => {
  const addresses = {en4: [ipv4("192.0.2.3")], utun3: [ipv4(options.host)]};
  const listeners = new Map();
  const relay = await createPrivateRelay(options, {
    managed: true, interfaces: () => addresses, advertise: () => () => {},
    listen(listener, port, address) {
      listeners.set(address, listener);
      listener.listen(0, "127.0.0.1");
    },
  });
  t.after(relay.close);
  const key = Buffer.alloc(32, 9);
  const fingerprint = require("node:crypto").createHash("sha256").update(key).digest("hex");
  const mac = new WebSocket("ws://" + url(relay.server) + "/relay/managed-test", {headers: {
    "x-role": "mac", "x-outpost-route": "1", "x-mac-identity-public-key": key.toString("base64"),
  }});
  await once(mac, "open");
  let incumbent;
  let previousAlias;
  for (const expected of ["lan", "vpn", "lan"]) {
    const target = listeners.get(expected === "vpn" ? options.host : "192.0.2.3");
    const impostor = expected === "vpn" ? "lan" : "vpn";
    const socket = new WebSocket("ws://" + url(target) + "/v1/route", {headers: {"x-outpost-path": impostor}});
    await once(socket, "open");
    socket.send(JSON.stringify({kind: "probe", v: 1, fingerprint, path: impostor}));
    const {alias, registration, owner, path} = JSON.parse((await once(mac, "message"))[0]);
    assert.equal(path, expected);
    const closed = incumbent && once(incumbent, "close");
    if (incumbent) {
      incumbent.send(JSON.stringify({kind: "encryptedEnvelope", sessionId: previousAlias}));
      assert.equal(JSON.parse((await once(mac, "message"))[0]).sessionId, previousAlias);
    }
    mac.send(JSON.stringify({kind: "routePromote", alias, registration, owner}));
    assert.equal(JSON.parse((await once(mac, "message"))[0]).kind, "routePromoted");
    if (closed) await closed;
    assert.deepEqual([...relay.wss.clients].filter(ws => ws._routeAlias && ws.readyState === WebSocket.OPEN)
      .map(ws => ws._routeAlias), [alias]);
    incumbent = socket;
    previousAlias = alias;
  }
  await relay.setVPN(null);
  assert.equal(incumbent.readyState, WebSocket.OPEN);
  incumbent.terminate();
  mac.terminate();
});
