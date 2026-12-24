const { tunnelOwnsHost } = require("./connection-settings");
// Keep the bridge local. Only the configured peer gets full relay access over VPN.
const http = require("node:http");
const net = require("node:net");
const { networkInterfaces } = require("node:os");
const { once } = require("node:events");
const { createRelayServer } = require("./server");
const { routeAdvertisement } = require("./route-advertisement");

function trackConnections(listener) {
  const sockets = new Set();
  listener.on("connection", socket => {
    sockets.add(socket);
    socket.once("close", () => sockets.delete(socket));
  });
  return () => {
    listener.close();
    // HTTP closeAllConnections excludes upgraded WebSockets.
    for (const socket of sockets) socket.destroy();
  };
}

function routeListener(server, allowed, path = "lan") {
  const listener = http.createServer((req, res) => {
    res.writeHead(404, { Connection: "close" }).end();
  });
  listener.on("upgrade", (req, socket, head) => {
    if (req.url !== "/v1/route" || !allowed(socket)) return socket.destroy();
    req.outpostPath = path;
    server.emit("upgrade", req, socket, head);
  });
  return listener;
}

async function createPrivateRelay({ mode = "vpn", port, host, peer, lanInterface }, {
  managed = false,
  interfaces = networkInterfaces,
  advertise = routeAdvertisement,
  listen = (listener, port, address) => listener.listen(port, address),
  refreshMs = 5000,
} = {}) {
  const validRoute = mode === "home"
    ? host === undefined && peer === undefined
    : mode === "vpn" && [host, peer].every(ip => net.isIPv4(ip) && ip !== "0.0.0.0") && host !== "127.0.0.1";
  if (!validRoute
      || !/^en\d+$/.test(lanInterface) || !Number.isInteger(port) || port < 0 || port > 65535) {
    throw new Error("Expected a relay port, specific IPv4 host and peer, and an enN LAN interface");
  }

  let available = false;
  let lan;
  let vpn;
  let policy = mode === "vpn" ? {host, peer} : null;
  let refreshing = Promise.resolve();
  let timer;
  let closed = false;
  const { server, wss } = createRelayServer({
    relayOptions: {
      onRouteAvailability(value) {
        available = value;
        lan?.publish?.(value);
      },
    },
  });
  const stopLocal = trackConnections(server);

  function close() {
    if (closed) return;
    closed = true;
    clearTimeout(timer);
    lan?.stop();
    vpn?.stop();
    stopLocal();
    wss.close();
  }

  function currentInterfaces() {
    try {
      return interfaces();
    } catch (error) {
      console.warn("[relay] cannot read network interfaces:", error.code);
      return {};
    }
  }

  async function bind(listener, address, isLan) {
    const stop = trackConnections(listener);
    try {
      listen(listener, server.address().port, address);
      await once(listener, "listening");
    } catch (error) {
      stop();
      // The interface may disappear between enumeration and bind. Retry on refresh.
      if (error.code !== "EADDRNOTAVAIL") {
        console.warn("[relay] private listener unavailable:", error.code);
      }
      return;
    }
    if (closed) return stop();
    if (!isLan) return { address, stop };
    const publish = advertise(listener, {
      interfaces: () => ({ [lanInterface]: currentInterfaces()[lanInterface] || [] }),
    });
    publish(available);
    return { address, publish, stop() { publish(false); stop(); } };
  }

  // Serialise bind attempts. Revocation fences upgrades and destroys sockets
  // synchronously, even when a previous listen callback has yet to run.
  function setVPN(next) {
    if (!managed || closed) throw new Error("Managed relay unavailable.");
    if (next && (!net.isIPv4(next.host) || !net.isIPv4(next.peer) || next.host === next.peer
        || /^(0|127)\./.test(next.host))) throw new Error("Invalid VPN addresses.");
    policy = next && {host: next.host, peer: next.peer};
    vpn?.stop();
    vpn = undefined;
    return refresh();
  }

  function refresh() {
    clearTimeout(timer);
    refreshing = refreshing.then(update);
    return refreshing;
  }

  async function update() {
    if (closed) return;
    clearTimeout(timer);
    const current = policy;
    const addresses = currentInterfaces();
    const lanAddress = lanAddressFor(addresses, lanInterface, policy?.host);
    const vpnUp = current && tunnelOwnsHost(addresses, current.host);
    if (vpn && !vpnUp) {
      vpn.stop();
      vpn = undefined;
    }
    if (lan && lan.address !== lanAddress) {
      lan.stop();
      lan = undefined;
    }
    if (vpnUp && !vpn) {
      const allowed = socket => !closed && policy === current && socket.remoteAddress === current.peer
        && tunnelOwnsHost(currentInterfaces(), current.host);
      const listener = managed ? routeListener(server, allowed, "vpn") : net.createServer(socket => {
        if (!allowed(socket)) return socket.destroy();
        server.emit("connection", socket);
      });
      if (managed) listener.prependListener("connection", socket => {
        if (!allowed(socket)) socket.destroy();
      });
      const bound = await bind(listener, current.host, false);
      if (policy !== current) bound?.stop();
      else vpn = bound;
    }
    if (!closed && lanAddress && !lan) {
      const listener = routeListener(server, () => lanAddressFor(currentInterfaces(), lanInterface, policy?.host) === lanAddress);
      lan = await bind(listener, lanAddress, true);
    }
    if (!closed) timer = setTimeout(refresh, refreshMs).unref();
  }

  try {
    server.listen(port, "127.0.0.1");
    await once(server, "listening");
    await refresh();
    return {
      server, wss, close, setVPN,
      listenerStatus: () => ({
        local: server.listening,
        lan: Boolean(!closed && lan),
        vpn: Boolean(!closed && vpn),
        registered: !closed && available,
        discovery: Boolean(!closed && available && lan?.publish.isReady?.()),
      }),
    };
  } catch (error) {
    close();
    throw error;
  }
}

function lanAddressFor(addresses, lanInterface, host) {
  return addresses[lanInterface]?.find(entry =>
    !entry.internal && entry.family === "IPv4" && entry.address !== host
    && net.isIPv4(entry.address) && entry.address !== "0.0.0.0"
    && !Object.entries(addresses).some(([name, entries]) =>
      name !== lanInterface && entries.some(other => other.address === entry.address)))?.address;
}

module.exports = { createPrivateRelay, lanAddressFor };
