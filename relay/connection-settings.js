// Settings live with the pairing, outside the replaceable runtime.
const fs = require("node:fs");
const net = require("node:net");
const os = require("node:os");
const path = require("node:path");
const readline = require("node:readline/promises");
const { randomUUID } = require("node:crypto");

function validate(settings) {
  // Revision zero belongs to existing home installations. Never invent a
  // provider for an old tunnel or accept a partially written managed profile.
  if (settings?.version === 2) {
    const {revision, provider, ...base} = settings;
    if (!Number.isSafeInteger(revision) || revision < 1) throw new Error("Invalid connection revision.");
    const checked = validate({...base, version: 1});
    if (checked.mode === "vpn") {
      if (!["wireguard", "vpn", "unknown"].includes(provider)) throw new Error("Choose a VPN provider.");
      checked.provider = provider;
    } else if (Object.hasOwn(settings, "provider")) {
      throw new Error("Home settings cannot include a VPN provider.");
    }
    return {...checked, version: 2, revision};
  }
  const keys = Object.keys(settings || {}).sort().join();
  const legacy = keys === "host,lanInterface,peer,port";
  const home = settings?.version === 1 && settings.mode === "home"
    && keys === "lanInterface,mode,port,version";
  const vpn = settings?.version === 1 && settings.mode === "vpn"
    && keys === "host,lanInterface,mode,peer,port,version";
  if (!legacy && !home && !vpn) throw new Error("Unsupported or incomplete connection settings.");
  const {host, peer, lanInterface, port} = settings;
  if (typeof lanInterface !== "string" || !/^en\d+$/.test(lanInterface)) {
    throw new Error("Select a Mac Wi-Fi or Ethernet interface.");
  }
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error("Choose a port from 1 to 65535.");
  if (home) return {version: 1, mode: "home", lanInterface, port};
  for (const ip of [host, peer]) {
    if (!net.isIPv4(ip) || /^(0|127)\./.test(ip) || Number(ip.split(".")[0]) >= 224) {
      throw new Error("Enter a unicast IPv4 address for each end of the tunnel.");
    }
  }
  if (host === peer) throw new Error("The Mac and phone must have different tunnel addresses.");
  return {version: 1, mode: "vpn", host, peer, lanInterface, port};
}

function readSettings(file) {
  try {
    return validate(JSON.parse(fs.readFileSync(file, "utf8")));
  } catch (error) {
    if (error.code === "ENOENT") return null;
    if (error instanceof SyntaxError) throw new Error("Invalid JSON in connection settings.");
    throw error;
  }
}

function saveSettings(file, settings) {
  const checked = validate(settings);
  // Keep profiles created by the standalone VPN wizard readable by older launchers.
  const {host, peer, lanInterface, port} = checked;
  const stored = settings.version === undefined ? {host, peer, lanInterface, port} : checked;
  const json = JSON.stringify(stored, null, 2);
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const temp = file + "." + randomUUID();
  const fd = fs.openSync(temp, "wx", 0o600);
  try {
    try {
      fs.writeFileSync(fd, json + "\n");
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.renameSync(temp, file);
  } catch (error) {
    fs.rmSync(temp, {force: true});
    throw error;
  }
}

// A tunnel address can also appear on an unrelated LAN. Fail closed on overlap.
function tunnelOwnsHost(addresses, host) {
  const owners = Object.keys(addresses).filter(name => addresses[name].some(entry => entry.address === host));
  return owners.length === 1 && /^utun\d+$/.test(owners[0]);
}

function localInterfaces(addresses = os.networkInterfaces()) {
  return Object.entries(addresses).flatMap(([name, entries]) =>
    entries.filter(e => !e.internal && e.family === "IPv4").map(e => ({name, ip: e.address})));
}

async function configure(file) {
  const rl = readline.createInterface({input: process.stdin, output: process.stdout});
  async function ask(label, fallback) {
    const answer = await rl.question(label + (fallback ? " [" + fallback + "]" : "") + ": ");
    return answer.trim() || fallback;
  }
  try {
    let previous;
    try { previous = readSettings(file); } catch (error) { console.error(error.message); }
    if (previous?.version === 2 || previous?.mode === "home") {
      throw new Error("Manage this profile in the Outpost Mac app.");
    }
    console.log("Outpost • Direct Wi-Fi with VPN fallback\nUse the addresses inside your tunnel. No VPN keys are needed.");
    let values = previous || {};
    while (true) {
      const entries = localInterfaces();
      for (const {name, ip} of entries) console.log("  " + name + "  " + ip);
      const lans = [...new Set(entries.filter(e => /^en\d+$/.test(e.name)).map(e => e.name))];
      const tunnels = entries.filter(e => /^utun\d+$/.test(e.name));
      const host = await ask("Mac VPN address", values.host || (tunnels.length === 1 && tunnels[0].ip));
      const peer = await ask("iPhone VPN address", values.peer);
      const lanInterface = await ask("Home network interface (en…)", values.lanInterface || (lans.length === 1 && lans[0]));
      const port = Number(await ask("Relay port", values.port || 9000));
      values = {host, peer, lanInterface, port};
      try { validate(values); } catch (error) { console.error(error.message); continue; }
      const current = os.networkInterfaces();
      if (!tunnelOwnsHost(current, host) || !localInterfaces(current).some(e => e.name === lanInterface)) {
        console.error("Choose an address used only by the VPN and an active home network interface.");
        await rl.question("Connect both networks, then press Return to refresh. ");
        continue;
      }
      console.log("Direct Wi-Fi via " + lanInterface + " • VPN " + host + ":" + port + " • only " + peer + " allowed");
      if (previous && (host !== previous.host || port !== previous.port)) {
        console.log("Changing the saved endpoint may require scanning a new QR code.");
      }
      if (!/^y(es)?$/i.test(await ask("Save these settings?", "no"))) return;
      saveSettings(file, values);
      console.log("Saved. Restart Outpost on this Mac to apply the settings.");
      return;
    }
  } finally { rl.close(); }
}

async function main() {
  const root = path.join(os.homedir(), ".outpost-local");
  const file = path.join(root, "connection.json");
  if (process.argv[2] === "configure") return configure(file);
  const settings = readSettings(file);
  if (settings?.version === 2 || settings?.mode === "home") {
    throw new Error("Managed profiles require the managed Outpost service.");
  }
  if (settings) {
    const {host, peer, lanInterface, port} = settings;
    console.log([host, peer, lanInterface, port].join(" "));
  } else {
    const lan = localInterfaces().find(e => /^en\d+$/.test(e.name));
    if (!lan) throw new Error("Connect to Wi-Fi or Ethernet to start Outpost.");
    console.log(lan.ip);
  }
}

if (require.main === module) main().catch(error => {
  console.error("[local] " + error.message);
  process.exitCode = 1;
});
module.exports = { tunnelOwnsHost, validate, readSettings, saveSettings };
