// Advertise only the listener port on local Ethernet/Wi-Fi interfaces.
// Never publish Mac identity, a relay session or the saved VPN address.
const { spawn } = require("node:child_process");
const { networkInterfaces } = require("node:os");

function routeAdvertisement(server, {
  platform = process.platform, launch = spawn, interfaces = networkInterfaces,
} = {}) {
  const publishers = new Map();
  const registered = new Set();
  let refresh;
  function withdraw() {
    clearInterval(refresh);
    refresh = undefined;
    for (const child of publishers.values()) child.kill();
    publishers.clear();
    registered.clear();
    process.off("exit", withdraw);
  }

  function update() {
    const address = server.address();
    if (!address) return withdraw();
    const ipv4 = !address.address.includes(":");
    const names = new Set(Object.entries(interfaces())
      .filter(([name, entries]) => /^en\d+$/.test(name) && entries.some(entry =>
        !entry.internal && (!ipv4 || entry.family === "IPv4") && (address.address === "::" || address.address === "0.0.0.0"
          || entry.address === address.address)))
      .map(([name]) => name));
    for (const [name, child] of publishers) {
      if (names.has(name)) continue;
      publishers.delete(name);
      registered.delete(child);
      child.kill();
    }
    for (const name of names) {
      if (publishers.has(name)) continue;
      const publisher = launch("/usr/bin/dns-sd", [
        "-i", name, "-R", "Outpost", "_outpost._tcp", "local.", String(address.port), "v=1",
        ...(address.address === "::" ? [] : [ipv4 ? "af=4" : "af=6"]),
      ], { stdio: ["ignore", "pipe", "ignore"], env: { ...process.env, NSUnbufferedIO: "YES" } });
      publishers.set(name, publisher);
      publisher.unref();
      // dns-sd can start successfully but fail to register. Wait for its reply.
      let output = "";
      publisher.stdout?.unref?.();
      publisher.stdout?.on("data", chunk => {
        if (publishers.get(name) !== publisher) return;
        output = (output + chunk.toString()).slice(-1024);
        if (output.includes("Name now registered and active")) registered.add(publisher);
      });
      const stopped = () => {
        registered.delete(publisher);
        if (publishers.get(name) === publisher) publishers.delete(name);
      };
      publisher.once("error", stopped);
      publisher.once("exit", stopped);
    }
  }

  server.once("close", withdraw);
  const publish = (available) => {
    if (!available) return withdraw();
    if (refresh || platform !== "darwin") return;
    process.once("exit", withdraw);
    refresh = setInterval(update, 30_000);
    refresh.unref();
    update();
  };
  publish.isReady = () => registered.size > 0;
  return publish;
}

module.exports = { routeAdvertisement };
