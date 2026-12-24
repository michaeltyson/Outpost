// Only the Mac control socket selects folders. Probe in a child of the real
// bridge so a macOS consent dialog cannot block pairing or route heartbeats.
const fs = require("node:fs");
const path = require("node:path");
const { randomUUID } = require("node:crypto");
const { execFile } = require("node:child_process");

const limit = 8;
const validFolder = folder => typeof folder === "string" && path.isAbsolute(folder)
  && folder !== "/" && !folder.includes("\0") && Buffer.byteLength(folder) <= 768;

function probe(folder, signal) {
  return new Promise(resolve => {
    execFile(process.execPath, [__filename, folder], { signal, timeout: 90000, killSignal: "SIGKILL" },
      (error, stdout) => resolve(!error && ["ready", "denied", "missing"].includes(stdout)
        ? stdout : "unavailable"));
  });
}

if (require.main === module) {
  try {
    const folder = process.argv[2];
    const dir = fs.opendirSync(folder, { bufferSize: 1 });
    try {
      dir.readSync();
      fs.accessSync(folder, fs.constants.R_OK | fs.constants.X_OK);
    } finally {
      dir.closeSync();
    }
    process.stdout.write("ready");
  } catch (error) {
    process.stdout.write(["EPERM", "EACCES"].includes(error.code) ? "denied"
      : ["ENOENT", "ENOTDIR"].includes(error.code) ? "missing" : "unavailable");
  }
}

function projectAccess(root, check = probe) {
  const file = path.join(root, "project-access.json");
  let folders = [];
  let invalid = false;
  try {
    const info = fs.lstatSync(file);
    if (!info.isFile() || info.size > 65536 || info.uid !== process.getuid() || (info.mode & 0o077)) {
      throw new Error("Invalid project settings");
    }
    const saved = JSON.parse(fs.readFileSync(file, "utf8"));
    if (!Array.isArray(saved) || saved.length > limit || !saved.every(validFolder)) {
      throw new Error("Invalid project list");
    }
    folders = saved.map(folder => ({ id: randomUUID(), folder }));
  } catch (error) {
    invalid = error.code !== "ENOENT";
  }

  let changed = () => {};
  function summary() {
    if (invalid) return "unavailable";
    if (!folders.length) return "unconfigured";
    if (folders.some(item => item.status === "waiting")) return "waiting";
    if (folders.some(item => item.status === "denied")) return "denied";
    if (folders.some(item => item.status === "checking")) return "checking";
    return folders.every(item => item.status === "ready") ? "ready" : "unavailable";
  }

  function start(item) {
    if (item.controller) return;
    const controller = new AbortController();
    item.controller = controller;
    item.status = "checking";
    const timer = setTimeout(() => {
      if (controller.signal.aborted) return;
      item.status = "waiting";
      changed(summary());
    }, 2500);
    timer.unref();
    Promise.resolve().then(() => check(item.folder, controller.signal))
      .catch(() => "unavailable").then(status => {
        clearTimeout(timer);
        if (controller.signal.aborted) return;
        delete item.controller;
        item.status = status;
        changed(summary());
      });
  }

  function save(next) {
    const tmp = file + "." + randomUUID();
    fs.writeFileSync(tmp, JSON.stringify(next.map(item => item.folder)), { flag: "wx", mode: 0o600 });
    fs.renameSync(tmp, file);
    folders = next;
  }

  function request({ action, folder, folderId }) {
    if (!["addProject", "removeProject", "checkProjects"].includes(action)) return null;
    if (invalid) return { ok: false, error: "invalid_folders" };
    if (action === "checkProjects") {
      folders.forEach(start);
    } else if (action === "addProject") {
      if (!validFolder(folder)) return { ok: false, error: "invalid_folder" };
      const existing = folders.find(item => item.folder === folder);
      if (!existing && folders.length >= limit) return { ok: false, error: "folder_limit" };
      const item = existing || { id: randomUUID(), folder };
      if (!existing) save([...folders, item]);
      start(item);
    } else if (action === "removeProject") {
      const item = folders.find(entry => entry.id === folderId);
      if (!item) return { ok: false, error: "stale_access" };
      save(folders.filter(entry => entry !== item));
      item.controller?.abort();
    }
    changed(summary());
    return { ok: true };
  }

  folders.forEach(start);
  return {
    summary, request,
    local: () => ({ status: summary(), folders: folders.map(({ id, folder, status }) => ({ id, folder, status })) }),
    onChange(handler) { changed = handler; },
    stop() { folders.forEach(item => item.controller?.abort()); },
  };
}

module.exports = { projectAccess };
