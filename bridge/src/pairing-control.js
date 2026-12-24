// One newline-delimited JSON command per connection, accessible only inside
// the service user's private directory. Never log commands or responses.
const fs = require("node:fs");
const net = require("node:net");
const path = require("node:path");
const { once } = require("node:events");

function pairingSocketPath(root, pid) {
  return path.join(root, "control", String(pid) + ".sock");
}

async function startPairingControl(root, handle) {
  const file = pairingSocketPath(root, process.pid);
  const dir = path.dirname(file);
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const info = fs.lstatSync(dir);
  if (!info.isDirectory() || info.uid !== process.getuid() || (info.mode & 0o077)) {
    throw new Error("Pairing control requires a private directory.");
  }
  if (Buffer.byteLength(file) > 103) throw new Error("Pairing socket path is too long.");
  // PID reuse after an unclean exit can leave an orphaned Unix socket.
  const previous = fs.lstatSync(file, { throwIfNoEntry: false });
  if (previous) {
    if (!previous.isSocket() || previous.uid !== process.getuid()) throw new Error("Unexpected control file.");
    const probe = net.createConnection(file);
    try {
      await once(probe, "connect");
      throw new Error("Pairing control is already running.");
    } catch (error) {
      if (error.code !== "ECONNREFUSED") throw error;
      const stale = fs.lstatSync(file);
      if (!stale.isSocket() || stale.ino !== previous.ino || stale.dev !== previous.dev) throw error;
      fs.unlinkSync(file);
    } finally {
      probe.destroy();
    }
  }
  const clients = new Set();
  const server = net.createServer(socket => {
    clients.add(socket);
    socket.once("close", () => clients.delete(socket));
    socket.on("error", () => socket.destroy());
    const timeout = setTimeout(() => socket.destroy(), 2000);
    socket.once("close", () => clearTimeout(timeout));
    let input = "";
    socket.setEncoding("utf8");
    socket.on("data", chunk => {
      input += chunk;
      if (Buffer.byteLength(input) > 1024) return socket.destroy();
      if (!input.includes("\n")) return;
      socket.removeAllListeners("data");
      let response;
      try {
        response = handle(JSON.parse(input));
      } catch {
        response = {ok: false, error: "invalid_request"};
      }
      socket.end(JSON.stringify(response) + "\n");
    });
  });
  server.maxConnections = 8;
  server.listen(file);
  await once(server, "listening");
  return () => {
    server.close();
    for (const client of clients) client.destroy();
  };
}

module.exports = { startPairingControl, pairingSocketPath };
