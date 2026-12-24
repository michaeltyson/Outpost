// The committed profile is the recovery record. The private proposal is never
// authoritative, even if the process stops immediately after the rename.
const fs = require("node:fs");
const os = require("node:os");
const {randomUUID} = require("node:crypto");
const {validate, saveSettings, tunnelOwnsHost} = require("../../relay/connection-settings");

function tunnelAddresses(interfaces) {
  return Object.values(interfaces).flat().filter(entry => entry.family === "IPv4"
    && !entry.internal && tunnelOwnsHost(interfaces, entry.address)).map(entry => entry.address);
}

function describe(profile) {
  const description = {version: 1, revision: profile.revision ?? 0, direct: true,
    capabilities: {homePairing: true, checks: true, updates: true}};
  if (profile.mode === "vpn") {
    description.remote = {host: profile.host, port: profile.port, provider: profile.provider};
  }
  return description;
}

function createManagedAccess({file, profile, relay, pairing, interfaces = os.networkInterfaces,
  timeoutMs = 15000, save = saveSettings}) {
  const journal = file + ".pending";
  fs.rmSync(journal, {force: true});
  let pending;
  let channel;
  let failure;
  function pathFor(alias) {
    if (!alias) return null;
    for (const ws of relay.wss.clients) {
      if (ws._routeAlias === alias && ws.readyState === 1) return ws._outpostPath;
    }
    return null;
  }
  function direct() {
    return channel && pathFor(channel.alias) === "lan";
  }
  function announce() {
    try {
      if (channel && pathFor(channel.alias)) channel.send({kind: "connectionProfile", v: 1,
        profile: describe(profile)});
    } catch { /* A new authenticated resume repairs a missed notification. */ }
  }
  function clearProposal() {
    if (!pending) return;
    clearTimeout(pending.timer);
    pending = null;
    // Startup always uses connection.json. A leftover proposal cannot restore a grant.
    try { fs.rmSync(journal, {force: true}); } catch { /* retry cleanup on startup */ }
  }
  function rollback(reason) {
    if (!pending) return;
    clearProposal();
    failure = reason;
    relay.setVPN(profile.mode === "vpn" ? profile : null);
  }
  function commit(next) {
    save(file, next);
    profile = next;
    clearProposal();
    pairing.invalidate();
    failure = null;
    if (next.mode === "home") relay.setVPN(null);
    announce();
  }
  function disable() {
    if (profile.mode === "vpn") {
      commit({version: 2, mode: "home", revision: (profile.revision ?? 0) + 1,
        lanInterface: profile.lanInterface, port: profile.port});
    } else {
      clearProposal();
      failure = null;
      relay.setVPN(null);
    }
  }
  function propose(command, paired) {
    if (pending) return {ok: false, error: "busy"};
    if (paired && !direct()) return {ok: false, error: "need_wifi"};
    const {host, peer, provider} = command;
    const addresses = interfaces();
    if (!tunnelAddresses(addresses).includes(host)) return {ok: false, error: "tunnel_missing"};
    const next = validate({version: 2, mode: "vpn", revision: (profile.revision ?? 0) + 1,
      host, peer, provider, port: profile.port, lanInterface: profile.lanInterface});
    save(journal, next);
    pairing.invalidate();
    failure = null;
    const attempt = {id: randomUUID(), next, channel: paired ? channel : null};
    pending = attempt;
    attempt.timer = setTimeout(() => rollback("check_failed"), timeoutMs);
    attempt.timer.unref();
    relay.setVPN(next).then(() => {
      if (pending !== attempt) return;
      if (!relay.listenerStatus().vpn) return rollback("bind_failed");
      if (!paired) return commit(next);
      if (!direct() || channel !== attempt.channel) return rollback("need_wifi");
      attempt.sent = true;
      if (!channel.send({kind: "connectionProposal", v: 1, changeID: attempt.id, profile: describe(next)})) {
        rollback("check_failed");
      }
    }).catch(() => { if (attempt === pending) rollback("save_failed"); });
    return {ok: true};
  }
  function request(command, paired) {
    try {
      switch (command?.action) {
        case "access":
          if (pending?.channel && !direct()) rollback("need_wifi");
          return {ok: true, access: {profile: describe(profile), tunnels: tunnelAddresses(interfaces()),
            paired, activePath: pathFor(channel?.alias) ?? null, changing: Boolean(pending),
            failure, listening: relay.listenerStatus().vpn}};
        case "configureVPN": return propose(command, paired);
        case "cancelChange": rollback(null); return {ok: true};
        case "disableVPN": disable(); return {ok: true};
        default: return null;
      }
    } catch {
      return {ok: false, error: "invalid_settings"};
    }
  }
  function resume(alias, send) {
    if (pending) rollback("need_wifi");
    channel = {alias, send};
    announce();
  }
  function acknowledge(alias, control) {
    if (!pending?.sent || pending.id !== control.changeID || channel?.alias !== alias
        || channel !== pending.channel) return;
    if (!direct() || !relay.listenerStatus().vpn || !pending.challenge
        || control.challenge !== pending.challenge) return rollback("check_failed");
    try { commit(pending.next); } catch { rollback("save_failed"); }
  }
  return {
    request, resume, acknowledge, disable, pathFor,
    retirePeer() {
      channel = null;
      clearProposal();
      try { disable(); } catch {
        // Identity storage already fenced this revision. Fail closed in memory too.
        relay.setVPN(null);
        profile = {version: 2, mode: "home", revision: (profile.revision ?? 0) + 1,
          lanInterface: profile.lanInterface, port: profile.port};
        failure = "save_failed";
      }
    },
    isChanging: () => Boolean(pending),
    committedProfile: () => describe(profile),
    revision: () => profile.revision ?? 0,
    remote: () => describe(profile).remote,
    probe(path, challenge, changeID) {
      if (pending?.sent && pending.id === changeID && path === "vpn") {
        pending.challenge = challenge;
      }
    },
    stop() { clearProposal(); channel = null; },
  };
}

module.exports = {createManagedAccess, describe, tunnelAddresses};
