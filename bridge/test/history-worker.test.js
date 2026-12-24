const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { createHistoryWorker } = require("../src/history-worker");

test("history worker isolates read failures and returns the matching page", async (t) => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), "history-worker-"));
  const worker = createHistoryWorker();
  t.after(async () => {
    await worker.close();
    fs.rmSync(directory, { recursive: true, force: true });
  });
  const file = path.join(directory, "session.jsonl");
  fs.writeFileSync(file, [
    { type: "event_msg", payload: { type: "task_started", turn_id: "turn" } },
    { type: "event_msg", payload: { type: "user_message", message: "Hello" } },
  ].map((row) => JSON.stringify(row)).join("\n"));
  const missing = assert.rejects(worker.run({ path: file + ".missing" }), /History read failed/);
  const page = await worker.run({ path: file, options: { threadId: "thread" } });
  await missing;
  assert.equal(page.data[0].id, "turn");
  await worker.close();
  await assert.rejects(worker.run({ path: file }), /unavailable/);
});
