// Modified by Michael Tyson for Outpost.
// FILE: workspace-file.test.js
// Purpose: Verifies bridge-side read-only text file previews stay scoped and size-safe.
// Layer: Unit test
// Exports: node:test suite
// Depends on: node:test, node:assert/strict, fs, os, path, ../src/workspace-handler

const test = require("node:test");
const assert = require("node:assert/strict");
const { execFileSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { handleWorkspaceMethod } = require("../src/workspace-handler");

function makeGitWorkspace() {
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-file-"));
  execFileSync("git", ["init"], { cwd: tempDir, stdio: "ignore" });
  return tempDir;
}

test("workspace/readFile returns UTF-8 text for a file inside cwd", async () => {
  const tempDir = makeGitWorkspace();
  const filePath = path.join(tempDir, "src", "App.swift");
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, "let value = 1\nprint(value)\n", "utf8");

  const result = await handleWorkspaceMethod("workspace/readFile", {
    cwd: tempDir,
    path: "src/App.swift",
  });

  assert.equal(result.path, fs.realpathSync(filePath));
  assert.equal(result.fileName, "App.swift");
  assert.equal(result.content, "let value = 1\nprint(value)\n");
  assert.equal(result.lineCount, 2);
  assert.equal(result.encoding, "utf-8");
  assert.equal(typeof result.mtimeMs, "number");
});

test("workspace/readFile can return metadata without file content", async () => {
  const tempDir = makeGitWorkspace();
  const filePath = path.join(tempDir, "README.md");
  fs.writeFileSync(filePath, "# Demo\n", "utf8");

  const result = await handleWorkspaceMethod("workspace/readFile", {
    cwd: tempDir,
    path: filePath,
    includeContent: false,
  });

  assert.equal(result.path, fs.realpathSync(filePath));
  assert.equal(result.content, undefined);
});

test("workspace/readFile resolves a unique bare filename inside the workspace", async () => {
  const tempDir = makeGitWorkspace();
  const filePath = path.join(tempDir, "bridge", "test", "bridge-desktop-ipc-integration.test.js");
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, "test('demo', () => {})\n", "utf8");

  const result = await handleWorkspaceMethod("workspace/readFile", {
    cwd: tempDir,
    path: "bridge-desktop-ipc-integration.test.js",
  });

  assert.equal(result.path, fs.realpathSync(filePath));
  assert.equal(result.content, "test('demo', () => {})\n");
});

test("workspace/readFile rejects ambiguous bare filename matches", async () => {
  const tempDir = makeGitWorkspace();
  const firstPath = path.join(tempDir, "Sources", "App.swift");
  const secondPath = path.join(tempDir, "Tests", "App.swift");
  fs.mkdirSync(path.dirname(firstPath), { recursive: true });
  fs.mkdirSync(path.dirname(secondPath), { recursive: true });
  fs.writeFileSync(firstPath, "let first = true\n", "utf8");
  fs.writeFileSync(secondPath, "let second = true\n", "utf8");

  await assert.rejects(
    () => handleWorkspaceMethod("workspace/readFile", {
      cwd: tempDir,
      path: "App.swift",
    }),
    /Multiple files named "App.swift"/
  );
});

test("workspace/readFile skips content when cached metadata still matches", async () => {
  const tempDir = makeGitWorkspace();
  const filePath = path.join(tempDir, "README.md");
  fs.writeFileSync(filePath, "# Demo\n", "utf8");

  const first = await handleWorkspaceMethod("workspace/readFile", {
    cwd: tempDir,
    path: filePath,
  });
  const second = await handleWorkspaceMethod("workspace/readFile", {
    cwd: tempDir,
    path: filePath,
    ifByteLength: first.byteLength,
    ifMtimeMs: first.mtimeMs,
  });

  assert.equal(second.notModified, true);
  assert.equal(second.content, undefined);
});

test("workspace/readFile rejects files outside the selected workspace", async () => {
  const tempDir = makeGitWorkspace();
  const outsideDir = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-file-outside-"));
  const outsidePath = path.join(outsideDir, "secret.txt");
  fs.writeFileSync(outsidePath, "nope", "utf8");

  await assert.rejects(
    () => handleWorkspaceMethod("workspace/readFile", {
      cwd: tempDir,
      path: outsidePath,
    }),
    /Only files in the current workspace/
  );
});

test("workspace/readFile rejects binary files", async () => {
  const tempDir = makeGitWorkspace();
  const filePath = path.join(tempDir, "data.bin");
  fs.writeFileSync(filePath, Buffer.from([0x00, 0x01, 0x02, 0x03]));

  await assert.rejects(
    () => handleWorkspaceMethod("workspace/readFile", {
      cwd: tempDir,
      path: filePath,
    }),
    /looks binary/
  );
});

test("workspace/readFileChunk reconstructs binary archives beyond the text preview limit", async (t) => {
  const cwd = makeGitWorkspace();
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  const archive = Buffer.alloc(2 * 1024 * 1024 + 17, 0xff);
  archive.writeUInt32LE(0x04034b50);
  archive[archive.length - 1] = 0;
  const file = path.join(cwd, "Manual.ZIP");
  fs.writeFileSync(file, archive);
  const read = (offset, version) => handleWorkspaceMethod("workspace/readFileChunk", {
    cwd, path: "Manual.ZIP", offset, version,
  });
  let version;
  for (let offset = 0; offset < archive.length;) {
    const result = await read(offset, version);
    version ??= result.version;
    assert.equal(result.byteLength, archive.length);
    const bytes = Buffer.from(result.content, "base64");
    assert.ok(bytes.length > 0 && bytes.length <= 512 * 1024);
    assert.deepEqual(bytes, archive.subarray(offset, offset + bytes.length));
    offset += bytes.length;
  }
  await assert.rejects(read(-1), { errorCode: "invalid_offset" });
  fs.appendFileSync(file, "changed");
  await assert.rejects(read(1, version), { errorCode: "file_changed" });
});

test("workspace/readFileChunk supports arbitrary files and enforces workspace boundaries", async (t) => {
  const cwd = makeGitWorkspace();
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  const read = (file) => handleWorkspaceMethod("workspace/readFileChunk", { cwd, path: file, offset: 0 });
  fs.writeFileSync(path.join(cwd, "file.txt"), "text");
  assert.equal((await read("file.txt")).content, Buffer.from("text").toString("base64"));
  for (const name of ["noextension", "a & b.pdf", "test.unknown"]) {
    const bytes = Buffer.from([0, 255, 128, 1]);
    fs.writeFileSync(path.join(cwd, name), bytes);
    assert.deepEqual(Buffer.from((await read(name)).content, "base64"), bytes);
  }
  fs.writeFileSync(path.join(cwd, "empty"), "");
  assert.equal((await read("empty")).content, "");
  fs.symlinkSync(__filename, path.join(cwd, "outside.zip"));
  await assert.rejects(read("outside.zip"), { errorCode: "file_path_not_allowed" });
});

test("attachments preserve binary data and isolate duplicate names", async (t) => {
  const params = { name: "my file.bin", base64: "AP8=" };
  const paths = new Set();
  for (let i = 0; i < 2; i++) {
    const result = await handleWorkspaceMethod("workspace/stageAttachment", params);
    t.after(() => fs.rmSync(path.dirname(result.path), { recursive: true }));
    paths.add(result.path);
    assert.deepEqual(fs.readFileSync(result.path), Buffer.from([0, 255]));
    assert.equal(path.basename(result.path), params.name);
  }
  assert.equal(paths.size, 2);
});

test("attachments reject paths, malformed data and excessive sizes", async () => {
  for (const [name, base64] of [["../escape", ""], ["/absolute", ""], ["x", "!"], ["x", "A".repeat(12 * 1024 * 1024)]]) {
    await assert.rejects(handleWorkspaceMethod("workspace/stageAttachment", { name, base64 }));
  }
});

test("chunked attachments accept exactly 100 MB and reject overflow and out-of-order writes", async (t) => {
  const method = "workspace/stageAttachmentChunk";
  const size = 4 * 1024 * 1024;
  const total = 100 * 1024 * 1024;
  const params = { name: "large.bin", total, base64: Buffer.alloc(size, 1).toString("base64") };
  await assert.rejects(handleWorkspaceMethod(method, { ...params, total: total + 1 }), /100 MB/);
  let result = await handleWorkspaceMethod(method, params);
  const uploadId = result.uploadId;
  assert.ok(uploadId);
  await assert.rejects(handleWorkspaceMethod(method, { ...params, uploadId, offset: 2 * size }), /expired/);
  for (let offset = size; offset < total; offset += size) {
    result = await handleWorkspaceMethod(method, { ...params, uploadId, offset });
  }
  t.after(() => fs.rmSync(path.dirname(result.path), { recursive: true }));
  assert.equal(fs.statSync(result.path).size, total);
  await assert.rejects(handleWorkspaceMethod(method, { ...params, uploadId, offset: size }), /expired/);
});

test("explicit opens allow cross-workspace text and downloads while automatic reads stay scoped", async (t) => {
  const cwd = makeGitWorkspace();
  const outside = fs.mkdtempSync(path.join(os.tmpdir(), "remodex-outside-"));
  t.after(() => {
    for (const dir of [cwd, outside]) fs.rmSync(dir, { recursive: true, force: true });
  });
  const file = path.join(outside, "notes.txt");
  fs.writeFileSync(file, "hello");
  for (const method of ["workspace/readFile", "workspace/readFileChunk"]) {
    const params = { cwd, path: file, offset: 0 };
    await assert.rejects(handleWorkspaceMethod(method, params), /Only files in the current workspace/);
    const result = await handleWorkspaceMethod(method, { ...params, userInitiated: true });
    assert.equal(result.content, method === "workspace/readFile" ? "hello" : Buffer.from("hello").toString("base64"));
  }
});

test("browser opens at cwd, pages hidden entries and confines all reads to exact worktree paths", async (t) => {
  const dir = makeGitWorkspace();
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const root = fs.realpathSync(dir);
  const cwd = path.join(root, "src");
  fs.mkdirSync(cwd);
  fs.writeFileSync(path.join(cwd, "example "), "hello");
  fs.writeFileSync(path.join(cwd, ".env"), "hidden");
  fs.symlinkSync(__filename, path.join(cwd, "outside"));
  const page = await handleWorkspaceMethod("workspace/listDirectory", { cwd });
  assert.equal(page.root, root);
  assert.equal(page.path, cwd);
  assert.deepEqual(page.entries.map(e => e.kind), ["file", "unavailable"]);
  for (const op of ["readFile", "readImage", "readFileChunk", "stat"]) {
    await assert.rejects(handleWorkspaceMethod("workspace/browser/" + op,
      { cwd: root, path: "src/outside", userInitiated: true }), { errorCode: "path_unavailable" });
  }
  const params = { cwd: root, path: "src/example " };
  assert.equal((await handleWorkspaceMethod("workspace/browser/readFile", params)).content, "hello");
  const { version } = await handleWorkspaceMethod("workspace/browser/stat", params);
  fs.appendFileSync(page.entries[0].path, "!");
  await assert.rejects(handleWorkspaceMethod("workspace/browser/readFileChunk",
    { ...params, offset: 0, version }), { errorCode: "file_changed" });
  for (let i = 0; i < 200; i++) fs.writeFileSync(path.join(cwd, String(i)), "");
  const last = await handleWorkspaceMethod("workspace/listDirectory",
    { cwd: root, path: cwd, offset: 200, includeHidden: true });
  assert.equal(last.entries.length, 3);
  assert.equal(last.hasMore, false);
});

test("browser uses a non-Git directory as root and never guesses a missing filename", async (t) => {
  const cwd = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "browser-")));
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  assert.equal((await handleWorkspaceMethod("workspace/listDirectory", { cwd })).root, cwd);
  await assert.rejects(handleWorkspaceMethod("workspace/listDirectory", { cwd, path: ".." }));
  await assert.rejects(handleWorkspaceMethod("workspace/browser/readFile", { cwd, path: "gone" }));
});

test("browser preserves significant whitespace and double-dot filename prefixes", async (t) => {
  const parent = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "browser-")));
  t.after(() => fs.rmSync(parent, { recursive: true, force: true }));
  const cwd = path.join(parent, "project ");
  fs.mkdirSync(cwd);
  fs.mkdirSync(cwd.trim());
  execFileSync("git", ["init"], { cwd, stdio: "ignore" });
  fs.writeFileSync(path.join(cwd, "..notes"), "exact");
  assert.equal((await handleWorkspaceMethod("workspace/listDirectory", { cwd })).root, cwd);
  assert.equal((await handleWorkspaceMethod("workspace/browser/readFile", { cwd, path: "..notes" })).content, "exact");
});

test("browser distinguishes file, directory and broken symlinks from regular entries", async (t) => {
  const cwd = fs.realpathSync(makeGitWorkspace());
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  fs.mkdirSync(path.join(cwd, "docs"));
  fs.writeFileSync(path.join(cwd, "README.md"), "shared");
  fs.symlinkSync("../README.md", path.join(cwd, "docs", "README.md"));
  fs.symlinkSync("docs", path.join(cwd, "alias"));
  fs.symlinkSync("missing", path.join(cwd, "broken"));
  const { entries } = await handleWorkspaceMethod("workspace/listDirectory", { cwd });
  const byName = Object.fromEntries(entries.map(item => [item.name, item]));
  assert.equal(byName.docs.isSymlink, false);
  assert.equal(byName["README.md"].isSymlink, false);
  assert.equal(byName.alias.isSymlink, true);
  assert.equal(byName.alias.path, byName.docs.path);
  assert.equal(byName.broken.isSymlink, true);
  assert.equal(byName.broken.kind, "unavailable");
  const docs = await handleWorkspaceMethod("workspace/listDirectory", { cwd, path: byName.alias.path });
  const paths = [docs.entries[0].path, byName.broken.path, byName["README.md"].path, __filename];
  assert.deepEqual(await handleWorkspaceMethod("workspace/browser/searchLinks", { cwd, paths }), [
    { path: paths[0], available: true }, { path: paths[1], available: false },
  ]);
  assert.equal(docs.entries[0].isSymlink, true);
  assert.equal(docs.entries[0].path, path.join(cwd, "docs", "README.md"));
});
