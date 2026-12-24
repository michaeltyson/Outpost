const test = require("node:test");
const assert = require("node:assert/strict");
const { identifyThreadWriter } = require("../src/thread-writer");

const thread = { id: "example", path: "/tmp/rollout-example.jsonl" };
test("writer labels use only a single writable Codex handle and never expose a path", async () => {
  const handles = "p1\nccodex\nf10\nar\np2\nccodex\nf12\nau\n";
  for (const [path, label] of [
    ["/Applications/ChatGPT.app/Contents/Resources/codex", "ChatGPT"],
    ["/Applications/Codex.app/Contents/Resources/codex", "Codex Desktop"],
    ["/home/.codex/packages/app-server-daemon/releases/bin/codex", "the shared Codex daemon"],
    ["/unknown/path/codex", null],
  ]) {
    assert.equal(await identifyThreadWriter(thread, async (cmd, args) => {
      if (cmd.endsWith("lsof")) return { stdout: handles };
      assert.equal(args[1], "2");
      return { stdout: path };
    }), label);
  }
  assert.equal(await identifyThreadWriter(thread, async () => ({ stdout: handles + handles })), null);
  assert.equal(await identifyThreadWriter(thread, async () => { throw Error("restricted"); }), null);
});
