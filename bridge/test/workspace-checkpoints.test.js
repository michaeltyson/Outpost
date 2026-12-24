const test = require("node:test");
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { handleWorkspaceMethod } = require("../src/workspace-handler");

function project(t) {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-checkpoint-"));
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  execFileSync("git", ["init", "-q"], { cwd });
  return { cwd, threadId: "chat", messageId: "message", checkpointKind: "messageStart" };
}

test("message checkpoint captures edits before a turn without touching the real index", async (t) => {
  const params = project(t);
  const { cwd } = params;
  fs.writeFileSync(path.join(cwd, "draft"), "before");
  const result = await handleWorkspaceMethod("workspace/checkpointCapture", params);
  assert.equal(execFileSync("git", ["show", result.checkpointRef + ":draft"], { cwd, encoding: "utf8" }), "before");
  assert.equal(execFileSync("git", ["ls-files"], { cwd, encoding: "utf8" }), "");
});

test("slow Git access skips the pre-send checkpoint before any mutation", { skip: process.platform === "win32" }, async (t) => {
  const params = project(t);
  const oldPath = process.env.PATH;
  t.after(() => { process.env.PATH = oldPath; });
  fs.writeFileSync(path.join(params.cwd, "git"), "#!/bin/sh\nexec sleep 10\n", { mode: 0o755 });
  process.env.PATH = params.cwd + path.delimiter + oldPath;
  await assert.rejects(handleWorkspaceMethod("workspace/checkpointCapture", params),
    { errorCode: "checkpoint_probe_timeout" });
});
