const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { randomUUID } = require("node:crypto");
const { spawnSync } = require("node:child_process");
const { searchSessions } = require("../src/session-search");

test("session search checks visible messages and catalog membership", {
  skip: spawnSync("rg", ["--version"]).status !== 0,
}, async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "session-search-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  function session(role, type = "message") {
    const id = randomUUID();
    const payload = { type, role, content: [{ text: "Try WireGuard [1]" }] };
    fs.writeFileSync(path.join(root, "rollout-" + id + ".jsonl"),
      JSON.stringify({ type: "response_item", payload }) + "\n");
    return id;
  }
  const user = session("user");
  const assistant = session("assistant");
  const hidden = session("user");
  session("developer");
  session("tool", "function_call_output");
  const hits = [];
  await searchSessions(root, { searchTerm: "wireguard [1]", sourceKinds: ["cli"] },
    async (method, params) => {
      assert.equal(method, "thread/list");
      assert.equal(params.archived, false);
      assert.deepEqual(params.sourceKinds, ["cli"]);
      return { data: params.includedThreadIds.filter(id => id !== hidden).map(id => ({ id })) };
    }, new AbortController().signal, thread => hits.push(thread.id));
  assert.deepEqual(hits.sort(), [user, assistant].sort());
});
