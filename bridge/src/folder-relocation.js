// Modified by Michael Tyson for Outpost.
// Relocate existing Codex threads through the app-server. Never edit its database or rollouts.
const fs = require("node:fs");
const path = require("node:path");
const { randomUUID } = require("node:crypto");
const { resolveOutpostStateDir } = require("./daemon-state");
const { validateDirectory } = require("./project-handler");

function check(condition, message) {
  if (!condition) throw Object.assign(new Error(message), { userMessage: message });
}

function createFolderRelocation({
  request, isDesktopBusy = () => false, homeDir,
  file = path.join(resolveOutpostStateDir(), "folder-relocations.json"),
}) {
  let state = { routes: [], pending: [] };
  let unreadable = false;
  try {
    state = JSON.parse(fs.readFileSync(file, "utf8"));
    if (!Array.isArray(state?.pending) || !Array.isArray(state?.routes) || !state.routes.every(entry => Array.isArray(entry)
      && entry.length === 2 && typeof entry[0] === "string" && typeof entry[1] === "string"
      && path.isAbsolute(entry[1]) && entry[1] !== "/")) throw new Error();
  } catch (error) {
    unreadable = error.code !== "ENOENT";
    state = { routes: [], pending: [] };
  }
  let routes = new Map(state.routes);
  let running = false;
  const locked = new Set();

  function save(pending, entries = routes) {
    const next = { routes: [...entries], pending };
    const temp = file + "." + randomUUID();
    fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    try {
      fs.writeFileSync(temp, JSON.stringify(next), { mode: 0o600, flag: "wx", flush: true });
      fs.renameSync(temp, file);
      state = next;
    } finally {
      fs.rmSync(temp, { force: true });
    }
  }

  async function catalog(ids) {
    const rows = new Map();
    for (let i = 0; i < ids.length; i += 100) {
      const includedThreadIds = ids.slice(i, i + 100);
      const seen = new Set();
      let cursor = null;
      do {
        const page = await request("thread/list", {
          includedThreadIds, cursor, limit: 100, useStateDbOnly: true, modelProviders: [],
          sourceKinds: ["cli", "vscode", "appServer", "unknown"],
        });
        check(Array.isArray(page?.data) && !seen.has(page.nextCursor), "Invalid Codex chat list.");
        for (const row of page.data) {
          check(includedThreadIds.includes(row.id), "Update Codex to support chat relocation.");
          rows.set(row.id, row);
        }
        cursor = page.nextCursor;
        if (cursor) seen.add(cursor);
      } while (cursor);
    }
    check(rows.size === ids.length, "Some chats are missing. Refresh the folder and try again.");
    return rows;
  }

  async function projects() {
    const result = [];
    const seen = new Set();
    let cursor = null;
    do {
      const page = await request("project/list", { cursor });
      check(Array.isArray(page?.data) && !seen.has(page.nextCursor), "Could not verify the project list.");
      result.push(...page.data);
      cursor = page.nextCursor;
      if (cursor) seen.add(cursor);
    } while (cursor);
    return result;
  }

  async function relocate({ source, destination, projectId = null, threadIds } = {}) {
    check(!running, "Another folder relocation is in progress.");
    check(!unreadable, "Could not read the Mac’s relocation records.");
    check((projectId === null || (typeof projectId === "string" && projectId.length > 0))
      && [source, destination].every(p => typeof p === "string" && path.isAbsolute(p)
      && p !== "/" && path.resolve(p) === p && !p.includes("/.codex/worktrees/"))
      && source !== destination && Array.isArray(threadIds)
      && threadIds.every(id => typeof id === "string" && id.length > 0)
      && (projectId || threadIds.length), "Invalid folder relocation.");
    running = true;
    let verified = 0;
    try {
      const target = await validateDirectory(destination, { homeDir });
      check(target.isAllowed && target.isDirectory && target.path === destination,
        "Choose an existing folder on this Mac, not a symbolic link.");
      // A prior attempt may have moved some chats out of the phone's source listing.
      const retry = state.pending.find(job => job.source === source && job.destination === destination
        && job.projectId === projectId);
      const remaining = state.pending.filter(job => job !== retry);
      const ids = [...new Set([...threadIds, ...(retry?.ids ?? [])])];
      for (const id of ids) locked.add(id);
      const registry = await projects();
      const project = projectId && registry.find(p => p.id === projectId);
      const existing = registry.find(p => p.roots.some(root => root.path === destination));
      if (projectId) {
        check(project?.roots.length === 1 && (project.roots[0].path === source
          || (retry && project.roots[0].path === destination))
          && !registry.some(p => p.id !== projectId && p.roots.some(r => r.path === destination)),
        "The project changed or that folder is already registered.");
      }
      const rows = await catalog(ids);
      for (const row of rows.values()) {
        check((row.cwd === source || (retry && retry.ids.includes(row.id) && row.cwd === destination))
          && (!row.projectId || row.projectId === projectId),
        "A chat moved to another folder. Refresh and try again.");
        check(!isDesktopBusy(row.id) && (row.status?.type === "notLoaded"
          || (row.cwd === destination && row.status?.type === "idle")),
        "Close open chats in this folder and wait for Codex to release them, then try again.");
      }
      const job = { source, destination, projectId, ids, key: retry?.key ?? randomUUID() };
      save([...remaining, job]);
      // Do not force a sandbox mode or start a turn. Already-loaded sessions can
      // acknowledge a resume while silently ignoring its workspace overrides.
      for (const threadId of ids) {
        check(!isDesktopBusy(threadId), "A chat opened on the Mac. Close it and retry.");
        const result = await request("thread/resume", {
          threadId, cwd: destination, runtimeWorkspaceRoots: [destination], excludeTurns: true,
        });
        try {
          const roots = result?.runtimeWorkspaceRoots;
          const writable = result?.sandbox?.writableRoots ?? [];
          check(result?.thread?.id === threadId && result.thread.cwd === destination
            && result.cwd === destination && Array.isArray(roots) && roots.length === 1
            && roots[0] === destination && result.sandbox?.type && Array.isArray(writable)
            && !writable.some(root => root !== destination
              && (root === source || root.startsWith(source + "/"))),
          "Codex did not confirm the destination and sandbox roots. Close the chat and retry.");
          verified++;
        } finally {
          if (rows.get(threadId).status.type === "notLoaded") {
            await request("thread/unsubscribe", { threadId });
          }
        }
      }
      const saved = await catalog(ids);
      check([...saved.values()].every(row => row.cwd === destination),
        "Codex has not saved all the new working directories. Refresh and retry.");
      const roots = [{ path: destination }];
      let expectedId = projectId || existing?.id;
      if (project && project.roots[0].path !== destination) {
        const rename = project.name === path.basename(source) ? { name: path.basename(destination) } : {};
        await request("project/update", { projectId, roots, ...rename });
      } else if (!expectedId) {
        const created = await request("project/create", {
          name: path.basename(destination), roots, idempotencyKey: job.key,
        });
        expectedId = created?.project?.id;
      }
      const confirmed = await request("project/read", { projectId: expectedId });
      check(expectedId && confirmed?.project?.id === expectedId
        && confirmed.project.roots.some(root => root.path === destination),
      "Codex did not confirm the project folder. Refresh and retry.");
      const committed = new Map(routes);
      for (const id of ids) committed.set(id, destination);
      save(remaining, committed);
      routes = committed;
      return { destination, threadIds: ids, verified: true };
    } catch (error) {
      const reason = error.userMessage || "Check that Codex and the Mac companion are up to date, then retry.";
      const progress = verified === 1 ? "1 chat confirmed" : `${verified} chats confirmed`;
      throw new Error(verified ? `${progress} before relocation stopped. ${reason}` : reason);
    } finally {
      locked.clear();
      running = false;
    }
  }

  function route(message) {
    const params = message?.params;
    const id = params?.threadId;
    if (!id || !["thread/resume", "turn/start"].includes(message.method)) return false;
    check(!locked.has(id), "Wait for folder relocation to finish.");
    const destination = routes.get(id);
    if (!destination || (params.cwd && params.cwd !== destination)
      || state.pending.some(job => job.ids.includes(id))) return false;
    params.cwd = destination;
    params.runtimeWorkspaceRoots = [destination];
    if (params.sandboxPolicy?.type === "workspaceWrite") params.sandboxPolicy.writableRoots = [destination];
    return true;
  }

  // A later explicit worktree move supersedes the folder mapping.
  function observe(thread) {
    const destination = routes.get(thread.id);
    if (!destination || !thread.cwd || locked.has(thread.id)) return;
    if (thread.cwd === destination) {
      thread.metadata = { ...thread.metadata, outpostRelocatedTo: destination };
    } else {
      routes.delete(thread.id);
      try { save(state.pending); } catch { unreadable = true; }
    }
  }

  return { relocate, route, observe, isLocked: id => locked.has(id) };
}

module.exports = { createFolderRelocation };
