const { spawn } = require("node:child_process");
const { createInterface } = require("node:readline");
const { responseItemMessageText, visibleUserPromptText } = require("./desktop-ipc-shared");

// Keep the literal query off the process command line. A missing rg or unreadable
// rollout only disables this accelerator; the app-server owns the final page.
async function* grep(term, args, signal) {
  const child = spawn("rg", ["--no-config", "-i", "-F", "-f", "-", ...args], {
    // launchd may omit Homebrew from PATH.
    env: { ...process.env, PATH: [process.env.PATH, "/opt/homebrew/bin", "/usr/local/bin"].filter(Boolean).join(":") },
    signal, stdio: ["pipe", "pipe", "ignore"],
  });
  child.stdin.on("error", () => {});
  child.on("error", () => child.stdout.destroy());
  child.stdin.end(term + "\n");
  const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });
  try {
    yield* lines;
  } finally {
    lines.close();
    child.kill();
  }
}

async function hasMessage(file, term, signal) {
  const needle = term.toLowerCase();
  for await (const line of grep(term, ["--", file], signal)) {
    let record;
    try { record = JSON.parse(line); } catch { continue; }
    const item = record?.payload;
    if (record?.type !== "response_item" || item?.type !== "message") continue;
    if (item.role !== "assistant" && item.role !== "user") continue;
    const text = responseItemMessageText(item);
    const visible = item.role === "user" ? visibleUserPromptText(text) : text;
    if (visible.toLowerCase().includes(needle)) return true;
  }
  return false;
}

async function searchSessions(root, params, request, signal, emit) {
  const term = params.searchTerm?.trim();
  if (!term || term.length < 3 || /[\r\n]/.test(term) || params.cursor || params.archived) return;
  const files = new Map();
  for await (const file of grep(term, ["-l", "-g", "rollout-*.jsonl", "--", root], signal)) {
    const id = file.match(/-([a-f0-9-]{36})\.jsonl$/i)?.[1];
    if (id) files.set(id, file);
    // Common terms are better served by the native paginated search.
    if (files.size > 500) return;
  }
  const ids = [...files.keys()];
  let remaining = Math.min(25, params.limit ?? 25);
  while (ids.length && remaining > 0 && !signal.aborted) {
    const includedThreadIds = ids.splice(0, 50);
    const page = await request("thread/list", {
      includedThreadIds, sourceKinds: params.sourceKinds, archived: false,
      limit: includedThreadIds.length, useStateDbOnly: true, modelProviders: [],
    });
    for (const thread of page.data) {
      if (!includedThreadIds.includes(thread.id)) continue;
      if (signal.aborted || remaining <= 0) return;
      const file = files.get(thread.id);
      if (file && await hasMessage(file, term, signal) && !signal.aborted) {
        emit(thread);
        remaining--;
      }
    }
  }
}

module.exports = { searchSessions };
