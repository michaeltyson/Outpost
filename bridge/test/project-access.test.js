const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { setImmediate: tick, setTimeout: delay } = require("node:timers/promises");
const { projectAccess } = require("../src/project-access");

function setup(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "outpost-folders-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  return root;
}

test("checks only selected folders, persists paths privately and rechecks on restart", async t => {
  const root = setup(t);
  const folder = path.join(root, "folder with spaces");
  fs.mkdirSync(folder);
  const service = projectAccess(root);
  assert.equal(service.summary(), "unconfigured");
  assert.equal(service.request({ action: "addProject", folder: "../remote" }).ok, false);
  service.request({ action: "addProject", folder });
  assert.equal(service.summary(), "checking");
  for (let i = 0; i < 100 && service.summary() === "checking"; i++) await delay(20);
  assert.equal(service.summary(), "ready");
  assert.deepEqual(fs.readdirSync(folder), []);
  assert.equal(fs.statSync(path.join(root, "project-access.json")).mode & 0o077, 0);
  service.stop();
  fs.rmdirSync(folder);
  const next = projectAccess(root);
  assert.equal(next.summary(), "checking");
  for (let i = 0; i < 100 && next.summary() === "checking"; i++) await delay(20);
  assert.equal(next.local().folders[0].status, "missing");
  assert.equal(next.summary(), "unavailable");
});

test("coalesces outstanding checks and ignores late results after removal", async t => {
  const root = setup(t);
  let finish;
  let count = 0;
  const service = projectAccess(root, () => new Promise(resolve => { count++; finish = resolve; }));
  const changes = [];
  service.onChange(status => changes.push(status));
  service.request({ action: "addProject", folder: root });
  service.request({ action: "checkProjects" });
  await tick();
  assert.equal(count, 1);
  service.request({ action: "removeProject", folderId: service.local().folders[0].id });
  finish("denied");
  await tick();
  assert.equal(service.summary(), "unconfigured");
  assert.equal(changes.at(-1), "unconfigured");
  assert.ok(!JSON.stringify(changes).includes(root));
});

test("malformed project preferences do not break other controls or trigger probes", t => {
  const root = setup(t);
  fs.writeFileSync(path.join(root, "project-access.json"), "{", { mode: 0o600 });
  const service = projectAccess(root, () => assert.fail());
  assert.equal(service.summary(), "unavailable");
  assert.equal(service.request({ action: "access" }), null);
  assert.equal(service.request({ action: "checkProjects" }).ok, false);
});
