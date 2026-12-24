// Only the local companion control socket may request a grant.
const fs = require("node:fs");
const path = require("node:path");
const {randomBytes, randomUUID} = require("node:crypto");

function unavailable() {
  return new Error("Terminal access unavailable");
}

function privatePath(file, type, mask = 0o077) {
  const stat = fs.lstatSync(file);
  if (!stat[type]() || stat.uid !== process.getuid() || (stat.mode & mask)) throw unavailable();
  return stat;
}

function readPrivate(file) {
  if (privatePath(file, "isFile").size > 65536) throw unavailable();
  const fd = fs.openSync(file, fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
  try {
    return JSON.parse(fs.readFileSync(fd, "utf8"));
  } finally {
    fs.closeSync(fd);
  }
}

function pairedIdentity(state) {
  const phones = Object.entries(state.trustedPhones);
  if (phones.length !== 1) throw unavailable();
  const [[phoneDeviceId, phoneIdentityPublicKey]] = phones;
  const {macDeviceId, macIdentityPublicKey} = state;
  const identity = {macDeviceId, macIdentityPublicKey, phoneDeviceId, phoneIdentityPublicKey};
  if (Object.values(identity).some(value => typeof value !== "string" || !value)) throw unavailable();
  return identity;
}

function checkIdentity(actual, expected) {
  for (const key of ["macDeviceId", "macIdentityPublicKey", "phoneDeviceId", "phoneIdentityPublicKey"]) {
    if (!expected[key] || actual[key] !== expected[key]) throw unavailable();
  }
}

// Darwin's O_EXLOCK (sys/fcntl.h) isn't exported by Node. Use the same
// advisory lock as offline revocation. Never wait on the bridge event loop.
function withGrantLock(dir, operation) {
  if (process.platform !== "darwin") return operation();
  const O_EXLOCK = 0x20;
  const fd = fs.openSync(path.join(dir, "grant.lock"), fs.constants.O_CREAT |
    fs.constants.O_RDWR | fs.constants.O_NOFOLLOW | fs.constants.O_NONBLOCK | O_EXLOCK, 0o600);
  try {
    return operation();
  } finally {
    fs.closeSync(fd);
  }
}

function allowTerminal(root, state) {
  privatePath(root, "isDirectory", 0o022);
  const identity = pairedIdentity(state);
  const dir = path.join(root, "terminal");
  fs.mkdirSync(dir, {recursive:true, mode:0o700});
  privatePath(dir, "isDirectory");
  withGrantLock(dir, () => {
    checkIdentity(pairedIdentity(readPrivate(path.join(root, "device-state.json"))), identity);
    publishGrant(dir, identity);
  });
}

function publishGrant(dir, identity) {
  const grant = {...identity, version:1, generation:randomUUID(), credential:randomBytes(32).toString("hex")};
  const temp = path.join(dir, grant.generation);
  // Publish a complete file without replacing a concurrent or existing grant.
  const fd = fs.openSync(temp, "wx", 0o600);
  try {
    try {
      fs.writeFileSync(fd, JSON.stringify(grant));
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.linkSync(temp, path.join(dir, "grant.json"));
  } finally {
    fs.unlinkSync(temp);
  }
}

function revokeTerminal(root) {
  const dir = path.join(root, "terminal");
  if (!fs.lstatSync(dir, {throwIfNoEntry:false})) return;
  privatePath(root, "isDirectory", 0o022);
  privatePath(dir, "isDirectory");
  withGrantLock(dir, () => {
    try {
      fs.unlinkSync(path.join(dir, "grant.json"));
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
  });
}

function terminalGrant(root, identity) {
  privatePath(root, "isDirectory", 0o022);
  const dir = path.join(root, "terminal");
  privatePath(dir, "isDirectory");
  const grant = readPrivate(path.join(dir, "grant.json"));
  if (grant.version !== 1 || typeof grant.generation !== "string" || !grant.generation ||
      typeof grant.credential !== "string" || !/^[a-f0-9]{64}$/.test(grant.credential)) throw unavailable();
  checkIdentity(grant, identity);
  checkIdentity(pairedIdentity(readPrivate(path.join(root, "device-state.json"))), identity);
  return {credential:grant.credential, generation:grant.generation};
}

function permission(root, identity) {
  const auth = terminalGrant(root, identity);
  const socketPath = path.join(root, "terminal", "host.sock");
  privatePath(socketPath, "isSocket");
  return {socketPath, auth};
}

module.exports = {allowTerminal, revokeTerminal, permission, pairedIdentity, terminalGrant};
