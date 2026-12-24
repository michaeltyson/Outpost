// Local setup helper shared by the packaged companion and command line.
// Planning is read-only. Only an explicit install creates files, never a second job.
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const net = require("node:net");
const { execFileSync } = require("node:child_process");
const { resolveMacCodexCommand } = require("../src/codex-desktop-app");
const { readLaunchAgentState, resolveLaunchAgentPlistPath, writeLaunchAgentPlist } = require("../src/macos-launch-agent");
const { ensureOutpostLogsDir, writeDaemonConfig } = require("../src/daemon-state");
const { lanAddressFor } = require("../../relay/local-listeners");
const { saveSettings } = require("../../relay/connection-settings");
const { version } = require("../package.json");

function hasProvider(env) {
  return Boolean(resolveMacCodexCommand(env));
}

function activeOwner(env) {
  if (readLaunchAgentState({env}).loaded) return true;
  const processes = execFileSync("/bin/ps", ["-U", String(process.getuid()), "-ww", "-o", "command="],
    {encoding: "utf8", maxBuffer: 8 * 1024 * 1024});
  return /(?:^|[ /])(run-local-outpost\.sh|(?:outpost|phodex)(?:\.js)?\s+(?:run|up|run-service))(?:\s|$)/m.test(processes);
}

function hasOutpostIdentity() {
  // Query metadata only. A locked or inaccessible keychain cannot prove a clean install.
  try {
    execFileSync("/usr/bin/security", ["find-generic-password", "-s", "org.outpost.local.bridge.device-state",
      "-a", "default"], {stdio: "ignore"});
    return true;
  } catch (error) {
    if (error.status === 44) return false;
    throw error;
  }
}

async function checkPort(address, port) {
  const listener = net.createServer();
  await new Promise((resolve, reject) => {
    listener.once("error", reject);
    listener.listen(port, address, () => listener.close(resolve));
  });
}

async function setup({install = false, lanInterface, port = 9000, env = process.env,
  interfaces = os.networkInterfaces(), owner = activeOwner, identity = hasOutpostIdentity,
  provider = hasProvider, probe = checkPort, nodePath = process.execPath} = {}) {
  const root = path.join(env.HOME, ".outpost");
  const plist = resolveLaunchAgentPlistPath({env});
  const cliPath = path.join(__dirname, "outpost.js");
  const paths = [path.dirname(nodePath), "/usr/bin", "/bin", "/usr/sbin", "/sbin", "/opt/homebrew/bin", "/usr/local/bin"];
  const runtime = {HOME: env.HOME, PATH: paths.join(":"), OUTPOST_DEVICE_STATE_DIR: root};
  const networks = Object.keys(interfaces).flatMap(name => {
    const ip = lanAddressFor(interfaces, name);
    return ip && /^en\d+$/.test(name) ? [{name, ip}] : [];
  });
  const result = {networks, version, provider: provider(runtime)};
  const blocked = message => ({...result, message});
  if (env.OUTPOST_DEVICE_STATE_DIR && env.OUTPOST_DEVICE_STATE_DIR !== root) {
    return blocked("A custom Outpost folder is selected. Use that installation to manage pairing.");
  }
  if (fs.existsSync(plist) || owner(runtime)) {
    return blocked("Another Outpost service is installed or running. Use that setup or stop it before continuing.");
  }
  if ((fs.existsSync(root) && fs.readdirSync(root).length) || identity()) {
    return blocked("Existing Outpost data found. Open the original installation to manage this Mac’s pairing.");
  }
  if (!install) return result;
  if (!result.provider) return blocked("Install ChatGPT with Codex or the Codex CLI, then try again.");
  const network = networks.find(entry => entry.name === lanInterface);
  if (!network) return blocked("Connect to Wi-Fi or Ethernet and choose a network.");
  if (!Number.isInteger(port) || port < 1024 || port > 65535) return blocked("Choose a port from 1024 to 65535.");
  try {
    await probe("127.0.0.1", port);
    await probe(network.ip, port);
  } catch {
    return blocked("The port is unavailable. Choose another port or check your network.");
  }
  fs.accessSync(nodePath, fs.constants.X_OK);
  fs.accessSync(cliPath, fs.constants.R_OK);
  fs.mkdirSync(root, {recursive: true, mode: 0o700});
  const stage = fs.mkdtempSync(path.join(root, ".install-"));
  const staged = {...runtime, OUTPOST_DEVICE_STATE_DIR: stage};
  const published = [];
  let createdLogs = false;
  try {
    saveSettings(path.join(stage, "connection.json"), {version: 1, mode: "home", lanInterface, port});
    writeDaemonConfig({relayMode: "managed", runtimeVersion: version}, {env: staged});
    // Publish exclusively. A concurrent install must never replace an existing profile or agent.
    if (owner(runtime)) return blocked("Another Outpost service started. Refresh to check its status.");
    for (const name of ["connection.json", "daemon-config.json"]) {
      const file = path.join(root, name);
      fs.linkSync(path.join(stage, name), file);
      published.push(file);
    }
    createdLogs = !fs.existsSync(path.join(root, "logs"));
    ensureOutpostLogsDir({env: runtime});
    writeLaunchAgentPlist({env: runtime, nodePath, cliPath, exclusive: true});
    return {...result, installed: true};
  } catch (error) {
    for (const file of published) fs.unlinkSync(file);
    if (createdLogs) {
      try { fs.rmdirSync(path.join(root, "logs")); } catch { /* Keep any new log files. */ }
    }
    throw error;
  } finally {
    fs.rmSync(stage, {recursive: true, force: true});
  }
}

if (require.main === module) {
  const [action, lanInterface, port] = process.argv.slice(2);
  if (process.platform !== "darwin" || !["inspect", "install"].includes(action)) process.exit(1);
  process.umask(0o077);
  setup({install: action === "install", lanInterface, port: Number(port)})
    .then(result => console.log(JSON.stringify(result)))
    .catch(() => {
      console.error("Couldn’t verify the Outpost installation. Check access to your home folder and Keychain, then retry.");
      process.exitCode = 1;
    });
}
module.exports = {setup};
