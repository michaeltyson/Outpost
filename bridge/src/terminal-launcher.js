// The launchd job lives in this login session. No login item, KeepAlive or
// forced restart. Bridge updates must leave an existing shell host running.
const {execFile} = require("node:child_process");
const {createHash} = require("node:crypto");
const {setTimeout:delay} = require("node:timers/promises");
const {connectTerminalHost} = require("./terminal-host-client");
const fs = require("node:fs");
const path = require("node:path");
const {promisify} = require("node:util");
const {terminalGrant} = require("./terminal-access");
const run = promisify(execFile);

function terminalLauncher(root, {
  helper = path.join(path.dirname(process.execPath), "OutpostTerminalHost"),
  label = "org.outpost.local.terminal." + createHash("sha256")
    .update(JSON.stringify([helper, root])).digest("hex").slice(0, 24),
} = {}) {
  const domain = "gui/" + process.getuid();
  const job = domain + "/" + label;
  const file = path.join(root, "terminal", label + ".plist");
  const launch = (...args) => run("/bin/launchctl", args, {timeout:3000});
  let starting;

  function available() {
    try {
      fs.accessSync(helper, fs.constants.X_OK);
      return fs.lstatSync(helper).isFile();
    } catch {
      return false;
    }
  }

  async function start(identity) {
    const {generation} = terminalGrant(root, identity);
    try {
      await launch("kickstart", job);
    } catch (error) {
      // launchctl reports missing jobs as ESRCH or service-not-found. Never replace a job
      // on a permission error, timeout or incompatible installation.
      if (![3, 113].includes(error.code) || !available()) throw error;
      const plist = JSON.stringify({Label:label, ProgramArguments:[helper, root]});
      const conversion = run("/usr/bin/plutil", ["-convert","xml1","-o","-","--","-"], {timeout:3000});
      conversion.child.stdin.on("error", () => {}); // plutil exit reports rejected input
      conversion.child.stdin.end(plist);
      const {stdout} = await conversion;
      if (terminalGrant(root, identity).generation !== generation) throw new Error("Access changed");
      fs.writeFileSync(file, stdout, {flag:fs.constants.O_CREAT | fs.constants.O_TRUNC |
        fs.constants.O_WRONLY | fs.constants.O_NOFOLLOW, mode:0o600});
      await launch("bootstrap", domain, file);
      await launch("kickstart", job);
    }
  }

  return {
    available,
    async connect(identity, signal) {
      const {generation} = terminalGrant(root, identity);
      function checkOwner() {
        if (signal.aborted || terminalGrant(root, identity).generation !== generation) {
          throw new Error("Terminal access changed");
        }
      }
      // Even after an app move, first reuse the current authenticated host.
      // New registrations are scoped to the executable and state paths so
      // a stopped registration can never launch code at an obsolete location.
      let deadline;
      while (true) {
        checkOwner();
        let client;
        try {
          client = await connectTerminalHost(root, identity, signal);
        } catch (error) {
          checkOwner();
          if (deadline && performance.now() >= deadline) throw error;
          if (!deadline) {
            starting ??= start(identity).finally(() => { starting = null; });
            await starting;
            // A stalled authenticated peer holds the socket until the host’s
            // ten-second heartbeat expires. Only retry attachment, never input.
            deadline = performance.now() + 11000;
          }
          await delay(50, undefined, {signal});
          continue;
        }
        try {
          checkOwner();
          return client;
        } catch (error) {
          client.close();
          throw error;
        }
      }
    },
  };
}

module.exports = {terminalLauncher};
