// Private IPC only. The caller supplies authenticated identity and a live owner
// predicate from the secure transport, never from a phone request body.
const net = require("node:net");

function unavailable() {
  return new Error("Terminal host unavailable");
}

const {permission} = require("./terminal-access");

async function connectTerminalHost(root, identity, ownerSignal) {
  // One AbortController per authenticated owner. Abort before replacing keys
  // or releasing the old socket so idle IPC clients detach immediately.
  const isOwner = () => !ownerSignal.aborted;
  let socket, heartbeat, pending, ping;
  let closed = false;
  function close() {
    closed = true;
    ownerSignal.removeEventListener("abort", close);
    clearInterval(heartbeat);
    socket?.destroy();
    if (pending) {
      clearTimeout(pending.timer);
      const failure = new Error("Terminal request delivery is unknown");
      failure.code = "TERMINAL_DELIVERY_UNKNOWN";
      pending.reject(failure);
      pending = null;
    }
  }

  function exchange(message) {
    if (closed || !isOwner()) {
      close();
      return Promise.reject(unavailable());
    }
    if (pending) return Promise.reject(new Error("Terminal request in progress"));
    const line = JSON.stringify(message) + "\n";
    if (Buffer.byteLength(line) > 32768) return Promise.reject(new Error("Terminal request too large"));
    return new Promise((resolve, reject) => {
      pending = {resolve, reject, timer:setTimeout(close, 4000), bytes:Buffer.alloc(0)};
      socket.write(line);
    });
  }

  try {
    if (!isOwner()) throw unavailable();
    const {socketPath, auth} = permission(root, identity);
    ownerSignal.addEventListener("abort", close, {once:true});
    socket = net.connect(socketPath);
    socket.on("error", close);
    socket.on("close", close);
    socket.on("data", chunk => {
      if (!pending || !isOwner() || pending.bytes.length + chunk.length > 32768) return close();
      pending.bytes = Buffer.concat([pending.bytes, chunk]);
      const newline = pending.bytes.indexOf(10);
      if (newline < 0) return;
      if (newline !== pending.bytes.length - 1) return close();
      let value;
      try {
        value = JSON.parse(pending.bytes.toString("utf8"));
      } catch {
        return close();
      }
      clearTimeout(pending.timer);
      pending.resolve(value);
      pending = null;
    });
    const result = await exchange(auth);
    if (result.version !== 1 || !isOwner()) throw unavailable();
    heartbeat = setInterval(() => {
      if (!isOwner()) return close();
      if (!pending) ping = exchange({op:"ping"}).catch(close).finally(() => { ping = null; });
    }, 3000);
    heartbeat.unref();
    return {
      async request(message, ownsRoute = () => true) {
        if (ping) await ping;
        if (!ownsRoute()) { close(); throw unavailable(); }
        return exchange(message);
      },
      close,
    };
  } catch {
    close();
    throw unavailable();
  }
}

module.exports = {connectTerminalHost};
