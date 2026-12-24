const {createHash} = require("node:crypto");
const fs = require("node:fs");
const path = require("node:path");
// Local-only commands. The pairing socket checks the displayed phone generation
// and profile revision before dispatch. Never include credentials in status.
const {allowTerminal, revokeTerminal, pairedIdentity, terminalGrant} = require("./terminal-access");
const {terminalLauncher} = require("./terminal-launcher");

function terminalControl(root, launcher = terminalLauncher(root)) {
  function status(state) {
    if (!state || !Object.keys(state.trustedPhones || {}).length) return undefined;
    try {
      const identity = pairedIdentity(state);
      try {
        terminalGrant(root, identity);
        return "allowed";
      } catch {
        const file = path.join(root, "terminal", "grant.json");
        if (fs.lstatSync(file, {throwIfNoEntry:false})) return "invalid";
        return launcher.available() ? "off" : undefined;
      }
    } catch {
      return "invalid";
    }
  }

  function permission(identity) {
    try {
      const {generation} = terminalGrant(root, identity);
      const scope = createHash("sha256").update("outpost-terminal-scope:" + generation).digest("hex");
      return {generation, scope};
    } catch {
      try {
        if (!fs.lstatSync(path.join(root, "terminal", "grant.json"), {throwIfNoEntry:false})) {
          const prior = fs.lstatSync(path.join(root, "terminal"), {throwIfNoEntry:false});
          return launcher.available() || prior?.isDirectory() ? {generation:null, revoked:true} : null;
        }
      } catch {
        // An unreadable grant cannot authorize access or confirm revocation.
      }
      return {generation:null};
    }
  }

  function request(action, state) {
    if (action !== "allowTerminal" && action !== "disableTerminal") return null;
    try {
      if (action === "disableTerminal") {
        revokeTerminal(root);
      } else {
        if (status(state) !== "off") return {ok:false, error:"not_ready"};
        allowTerminal(root, state);
      }
      return {ok:true};
    } catch {
      return {ok:false, error:"terminal_unavailable"};
    }
  }

  return {status, permission, request, revoke:() => revokeTerminal(root), connect:launcher.connect};
}

module.exports = {terminalControl};
