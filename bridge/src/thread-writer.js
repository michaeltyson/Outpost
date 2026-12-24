// Best-effort display hint only. An open file never authorizes a write.
const { execFile } = require("node:child_process");
const { promisify } = require("node:util");
const path = require("node:path");
const run = promisify(execFile);

async function identifyThreadWriter(thread, execute = run) {
  const file = thread?.path || thread?.rolloutPath;
  if (typeof file !== "string" || !path.isAbsolute(file)
      || !path.basename(file).endsWith(`-${thread.id}.jsonl`)) return null;
  const options = { timeout: 750, maxBuffer: 16384 };
  try {
    const { stdout } = await execute("/usr/sbin/lsof", ["-w", "-Fpcfa", "--", file], options);
    const writers = stdout.split(/^p/m).filter(row => /^ccodex$/m.test(row) && /^a[uw]$/m.test(row));
    if (writers.length !== 1) return null;
    const pid = writers[0].split("\n")[0];
    if (!/^\d+$/.test(pid)) return null;
    const result = await execute("/bin/ps", ["-p", pid, "-o", "comm="], options);
    const executable = result.stdout.trim();
    if (executable.includes("/ChatGPT.app/Contents/")) return "ChatGPT";
    if (executable.includes("/Codex.app/Contents/")) return "Codex Desktop";
    if (executable.includes("/app-server-daemon/")) return "the shared Codex daemon";
  } catch {
    // The process may have exited, or macOS may restrict process inspection.
  }
  return null;
}

module.exports = { identifyThreadWriter };
