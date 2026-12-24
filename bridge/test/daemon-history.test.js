const test = require("node:test");
const assert = require("node:assert/strict");
const { needsPagedHistory, readDaemonHistory, readRecentDaemonTurns } = require("../src/daemon-history");

test("metadata reads and paginated resumes pass through", () => {
  assert.equal(needsPagedHistory("thread/read", { includeTurns: false }), false);
  assert.equal(needsPagedHistory("thread/read", { include_turns: true }), true);
  assert.equal(needsPagedHistory("thread/resume", { excludeTurns: true }), false);
  assert.equal(needsPagedHistory("thread/resume", { threadId: "t" }), true);
  assert.equal(needsPagedHistory("turn/start", {}), false);
});

test("a resume uses one writer request and assembles ordered turn and item pages", async () => {
  const calls = [];
  const results = [
    { thread: { id: "t", name: "chat", turns: [] }, model: "model" },
    { data: [{ id: "one", status: "completed" }], nextCursor: "turns" },
    { data: [{ id: "two", status: "inProgress" }] },
    { data: [{ turnId: "one", item: { id: "a" } }], nextCursor: "items" },
    { data: [{ turnId: "one", item: { id: "b" } }, { turnId: "two", item: { id: "c" } }] },
  ];
  const result = await readDaemonHistory(async (method, params, { timeoutMs }) => {
    assert.ok(timeoutMs > 0 && timeoutMs <= 20000);
    calls.push([method, params]);
    return results.shift();
  }, "thread/resume", { threadId: "t", cwd: "/project" });
  assert.deepEqual(calls[0], ["thread/resume", { threadId: "t", cwd: "/project", excludeTurns: true }]);
  assert.deepEqual(calls.slice(1).map(([method, params]) => [method, params.cursor]), [
    ["thread/turns/list", undefined], ["thread/turns/list", "turns"],
    ["thread/items/list", undefined], ["thread/items/list", "items"],
  ]);
  for (const [, params] of calls.slice(1)) {
    assert.equal(params.threadId, "t");
    assert.equal(params.sortDirection, "asc");
    assert.ok(params.limit > 0);
  }
  assert.equal(calls[1][1].itemsView, "notLoaded");
  assert.equal(result.model, "model");
  assert.equal(result.thread.name, "chat");
  assert.deepEqual(result.thread.turns.map(turn => [turn.id, turn.status, turn.items.map(item => item.id)]),
    [["one", "completed", ["a", "b"]], ["two", "inProgress", ["c"]]]);
});

test("invalid history never publishes a partial baseline or retries a mutation", async () => {
  for (const pages of [
    [{ data: [], nextCursor: "same" }, { data: [], nextCursor: "same" }],
    [{ data: [{ id: "a" }] }, { data: [{ turnId: "b", item: { id: "x" } }] }],
    [{ data: [{ id: "a" }] }, { data: null }],
  ]) {
    await assert.rejects(readDaemonHistory(async (method, params) => {
      if (method === "thread/read") {
        assert.deepEqual(params, { threadId: "t", includeTurns: false });
        return { thread: { id: "t" } };
      }
      return pages.shift();
    }, "thread/read", { threadId: "t", includeTurns: true }), /cursor|history/);
  }
});

test("completion checks request recent headers in one page and return oldest first", async () => {
  const result = await readRecentDaemonTurns(async (method, params) => {
    assert.equal(method, "thread/turns/list");
    assert.deepEqual(params, { threadId: "t", itemsView: "notLoaded", sortDirection: "desc", limit: 2 });
    return { data: [{ id: "new" }, { id: "old" }], nextCursor: "older" };
  }, "t", 2);
  assert.deepEqual(result.thread.turns.map(t => t.id), ["old", "new"]);
});

test("full mobile pages preserve turn cursors and hydrate each turn in item order", async () => {
  const method = "thread/turns/list";
  const params = { threadId: "t", sortDirection: "desc", cursor: "older", itemsView: "full", limit: 2 };
  assert.equal(needsPagedHistory(method, params), true);
  for (const itemsView of ["summary", "notLoaded"]) {
    assert.equal(needsPagedHistory(method, { ...params, itemsView }), false);
  }
  const result = await readDaemonHistory(async (name, args) => {
    if (name === method) {
      assert.deepEqual(args, { ...params, itemsView: "notLoaded" });
      return { data: [{ id: "b" }, { id: "a" }], nextCursor: "next", backwardsCursor: "back" };
    }
    assert.equal(name, "thread/items/list");
    assert.equal(args.sortDirection, "asc");
    assert.equal(args.threadId, "t");
    assert.equal(args.limit, 32);
    if (args.turnId === "a") return { data: [] };
    return {
      data: [{ turnId: "b", item: { id: args.cursor || "first" } }],
      nextCursor: args.cursor ? null : "second",
    };
  }, method, params);
  assert.equal(result.nextCursor, "next");
  assert.equal(result.backwardsCursor, "back");
  assert.deepEqual(result.data, [
    { id: "b", itemsView: "full", items: [{ id: "first" }, { id: "second" }] },
    { id: "a", itemsView: "full", items: [] },
  ]);
  await assert.rejects(readDaemonHistory(async name => name === method
    ? { data: [{ id: "a" }] }
    : { data: [{ turnId: "b", item: {} }] }, method, params), /turn item/);
});
