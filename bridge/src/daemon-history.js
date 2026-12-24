// The daemon shares one socket across conversations. Keep full Desktop
// snapshots off individual WebSocket frames, even for a single long turn.
function needsPagedHistory(method, params) {
  return (method === "thread/turns/list" && params?.itemsView === "full")
    || (method === "thread/read" && (params?.includeTurns === true || params?.include_turns === true))
    || (method === "thread/resume" && params?.excludeTurns !== true && params?.exclude_turns !== true);
}

async function readDaemonHistory(request, method, params, timeoutMs = 20000) {
  const deadline = Date.now() + timeoutMs;
  function send(name, args) {
    const remaining = deadline - Date.now();
    if (remaining <= 0) throw new Error("Timed out loading Codex history.");
    return request(name, args, { timeoutMs: remaining });
  }

  async function* pages(threadId, name, options) {
    const seen = new Set();
    let cursor;
    do {
      const page = await send(name, {
        threadId, sortDirection: "asc", ...options, ...(cursor ? { cursor } : {}),
      });
      if (!Array.isArray(page?.data)) throw new Error("Invalid Codex history page.");
      yield page.data;
      cursor = page.nextCursor;
      if (cursor != null && (typeof cursor !== "string" || !cursor || seen.has(cursor))) {
        throw new Error("Codex history cursor did not advance.");
      }
      seen.add(cursor);
    } while (cursor);
  }

  if (method === "thread/turns/list") {
    // Preserve turn pagination exactly. A single turn can exceed the socket
    // budget, so even a one-turn page needs independently paged items.
    const page = await send(method, { ...params, itemsView: "notLoaded" });
    if (!Array.isArray(page?.data)) throw new Error("Invalid Codex turn page.");
    const data = [];
    for (const turn of page.data) {
      if (!turn?.id) throw new Error("Invalid Codex turn header.");
      const items = [];
      for await (const entries of pages(params.threadId, "thread/items/list", { turnId: turn.id, limit: 32 })) {
        for (const entry of entries) {
          if (entry?.turnId !== turn.id || !entry.item) throw new Error("Invalid Codex turn item.");
          items.push(entry.item);
        }
      }
      data.push({ ...turn, items, itemsView: "full" });
    }
    return { ...page, data };
  }

  // Perform a resume exactly once and preserve its model and settings.
  const metadata = method === "thread/resume"
    ? { ...params, excludeTurns: true }
    : { threadId: params.threadId ?? params.thread_id, includeTurns: false };
  const result = await send(method, metadata);
  const threadId = result?.thread?.id;
  if (!threadId || (metadata.threadId && threadId !== metadata.threadId)) {
    throw new Error("Codex returned unexpected thread metadata.");
  }

  const turns = new Map();
  for await (const headers of pages(threadId, "thread/turns/list", { limit: 100, itemsView: "notLoaded" })) {
    for (const turn of headers) {
      if (!turn?.id || turns.has(turn.id)) throw new Error("Invalid Codex turn history.");
      turns.set(turn.id, { ...turn, items: [], itemsView: "full" });
    }
  }
  if (turns.size) {
    for await (const entries of pages(threadId, "thread/items/list", { limit: 32 })) {
      for (const entry of entries) {
        const turn = turns.get(entry?.turnId);
        // Never publish an inconsistent baseline if a new turn appeared
        // between the two scans. The live owner can retry its hydration.
        if (!turn || !entry.item) throw new Error("Codex history changed while loading.");
        turn.items.push(entry.item);
      }
    }
  }
  return { ...result, thread: { ...result.thread, turns: [...turns.values()] } };
}

// Anonymous completion checks need only recent turn IDs and statuses.
async function readRecentDaemonTurns(request, threadId, limit) {
  const page = await request("thread/turns/list", {
    threadId, sortDirection: "desc", limit, itemsView: "notLoaded",
  });
  if (!Array.isArray(page?.data)) throw new Error("Invalid Codex turn headers.");
  return { thread: { id: threadId, turns: [...page.data].reverse() } };
}

module.exports = { needsPagedHistory, readDaemonHistory, readRecentDaemonTurns };
