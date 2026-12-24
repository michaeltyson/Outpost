const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { createFolderRelocation } = require("../src/folder-relocation");

function fixture(t, count = 1) {
  const homeDir = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "outpost-move-")));
  t.after(() => fs.rmSync(homeDir, { recursive: true, force: true }));
  const source = path.join(homeDir, "old");
  const destination = path.join(homeDir, "new");
  fs.mkdirSync(destination);
  const file = path.join(homeDir, "state", "routes.json");
  const threadIds = Array.from({ length: count }, (_, i) => "chat-" + i);
  const move = { source, destination, projectId: "p", threadIds };
  const project = { id: "p", roots: [{ path: source }], name: "old" };
  const rows = threadIds.map(id => ({ id, cwd: source, status: { type: "notLoaded" } }));
  const calls = [];
  const mock = {
    "project/list": () => ({ data: [project] }),
    "project/update": params => Object.assign(project, params),
    "project/read": () => ({ project }),
    "thread/list": ({ includedThreadIds }) => {
      assert.ok(includedThreadIds.length <= 100);
      return { data: rows.filter(row => includedThreadIds.includes(row.id)) };
    },
    "thread/resume": ({ threadId, cwd, runtimeWorkspaceRoots, excludeTurns }) => {
      assert.equal(excludeTurns, true);
      assert.equal(cwd, destination);
      assert.deepEqual(runtimeWorkspaceRoots, [destination]);
      const thread = rows.find(row => row.id === threadId);
      thread.cwd = cwd;
      return { thread, cwd, runtimeWorkspaceRoots, sandbox: { type: "workspaceWrite", writableRoots: [] } };
    },
    "thread/unsubscribe": () => ({}),
  };
  const create = () => createFolderRelocation({ homeDir, file, request: async (method, params) => {
    calls.push(method);
    return mock[method](params);
  } });
  return { create, move, rows, mock, project, calls, file, destination, source };
}

test("verifies all pages, preserves IDs and routes after a bridge restart", async t => {
  const { create, move, project, destination, file, source } = fixture(t, 101);
  const result = await create().relocate(move);
  assert.deepEqual(result, { destination, threadIds: move.threadIds, verified: true });
  assert.equal(project.name, "new");
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  const restarted = create();
  const params = { threadId: "chat-100", sandboxPolicy: { type: "workspaceWrite", writableRoots: [source] } };
  assert.ok(restarted.route({ method: "turn/start", params }));
  assert.equal(params.cwd, destination);
  assert.deepEqual(params.runtimeWorkspaceRoots, [destination]);
  assert.deepEqual(params.sandboxPolicy.writableRoots, [destination]);
  assert.equal(restarted.route({ method: "thread/resume", params: { threadId: "fresh" } }), false);
  assert.equal(restarted.route({ method: "thread/resume", params: { threadId: "chat-100", cwd: "/worktree" } }), false);
  restarted.observe({ id: "chat-100", cwd: "/worktree" });
  assert.equal(create().route({ method: "thread/resume", params: { threadId: "chat-100" } }), false);
});

test("preflights the entire selection before changing any chat", async t => {
  const { create, move, rows, calls } = fixture(t, 2);
  for (const status of ["active", "idle"]) {
    rows[1].status.type = status;
    await assert.rejects(create().relocate(move), /Close open chats/);
  }
  rows[1].status.type = "notLoaded";
  rows[1].cwd += "/subfolder";
  await assert.rejects(create().relocate(move), /another folder/);
  assert.ok(!calls.includes("thread/resume"));
  assert.ok(!calls.includes("project/update"));
});

test("rejects stale runtime and writable roots, missing index updates and registry failures", async t => {
  const { create, move, mock, calls, source, rows } = fixture(t);
  const resume = mock["thread/resume"];
  for (const override of [{ runtimeWorkspaceRoots: [source] },
    { sandbox: { type: "workspaceWrite", writableRoots: [source] } }]) {
    mock["thread/resume"] = p => ({ ...resume(p), ...override });
    await assert.rejects(create().relocate(move), /sandbox roots/);
  }
  mock["thread/resume"] = p => {
    const response = structuredClone(resume(p));
    rows[0].cwd = source;
    return response;
  };
  await assert.rejects(create().relocate(move), /working directories/);
  assert.ok(!calls.includes("project/update"));
  mock["thread/resume"] = resume;
  mock["project/read"] = () => ({ project: { id: "p", roots: [{ path: source }] } });
  await assert.rejects(create().relocate(move), /project folder/);
  assert.equal(create().route({ method: "turn/start", params: { threadId: "chat-0" } }), false);
});

test("retries an interrupted move even when the first chat left the source listing", async t => {
  const { create, move, mock } = fixture(t, 2);
  const resume = mock["thread/resume"];
  const service = create();
  mock["thread/resume"] = params => {
    if (params.threadId === "chat-1") throw new Error("private detail");
    assert.throws(() => service.route({ method: "turn/start", params }), /Wait/);
    return resume(params);
  };
  await assert.rejects(service.relocate(move), /1 chat confirmed/);
  mock["thread/resume"] = resume;
  const result = await create().relocate({ ...move, threadIds: ["chat-1"] });
  assert.deepEqual(result.threadIds.sort(), move.threadIds);
});

test("rejects symlink destinations and creates a verified registry entry for loose chats", async t => {
  const { create, move, mock, destination, source } = fixture(t);
  fs.symlinkSync(destination, source);
  await assert.rejects(create().relocate({ ...move, source: "/old", destination: source }), /symbolic link/);
  mock["project/list"] = () => ({ data: [] });
  mock["project/create"] = ({ roots }) => ({ project: { id: "new", roots } });
  mock["project/read"] = ({ projectId }) => ({ project: { id: projectId, roots: [{ path: destination }] } });
  assert.ok((await create().relocate({ ...move, projectId: null })).verified);
});

test("a corrupt Mac record or a Desktop-owned chat prevents mutations", async t => {
  const { create, move, file, calls } = fixture(t);
  const busy = createFolderRelocation({
    file, homeDir: path.dirname(move.destination), isDesktopBusy: () => true,
    request: async method => {
      if (method === "project/list") return { data: [{ id: "p", roots: [{ path: move.source }] }] };
      if (method === "thread/list") {
        return { data: [{ id: "chat-0", status: { type: "notLoaded" }, cwd: move.source }] };
      }
      assert.fail("Unexpected mutation");
    },
  });
  await assert.rejects(busy.relocate(move), /Close open chats/);
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, "{");
  await assert.rejects(create().relocate(move), /relocation records/);
  assert.equal(calls.length, 0);
  assert.equal(fs.readFileSync(file, "utf8"), "{");
});
