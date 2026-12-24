// One lazy worker per bridge keeps synchronous rollout parsing off the socket loop.
const { Worker, parentPort, workerData } = require("node:worker_threads");

function createHistoryWorker() {
  let worker;
  let closed = false;
  let sequence = 0;
  const pending = new Map();

  function start() {
    const current = new Worker(__filename, { workerData: "history" });
    function fail(error) {
      if (worker !== current) return;
      worker = null;
      for (const job of pending.values()) job.reject(error);
      pending.clear();
    }
    current.on("error", fail);
    current.on("exit", () => fail(new Error("History worker exited")));
    current.on("message", ({ id, result, failed }) => {
      const job = pending.get(id);
      if (!job) return;
      pending.delete(id);
      if (!pending.size) current.unref();
      if (failed) job.reject(new Error("History read failed"));
      else job.resolve(result);
    });
    return current;
  }

  function run(task, { timeoutMs } = {}) {
    const work = new Promise((resolve, reject) => {
      if (closed || pending.size >= 16) throw new Error("History worker unavailable");
      worker ||= start();
      const id = ++sequence;
      const deadline = timeoutMs ? Date.now() + timeoutMs : null;
      worker.postMessage({ id, task, deadline });
      worker.ref();
      pending.set(id, { resolve, reject });
    });
    if (!timeoutMs) return work;
    // An optional read must not hold a canonical page behind another parse.
    let timer;
    const expired = new Promise((resolve) => {
      timer = setTimeout(() => resolve(null), timeoutMs);
    });
    return Promise.race([work, expired]).finally(() => clearTimeout(timer));
  }

  function close() {
    closed = true;
    return worker?.terminate();
  }

  return { run, close };
}

if (workerData === "history" && parentPort) {
  const { readThreadTurnsListPageFromSessionJsonl } = require("./session-jsonl-history");
  parentPort.on("message", ({ id, task, deadline }) => {
    try {
      let result = null;
      if (!deadline || Date.now() < deadline) {
        if (task.kind === "sanitize") {
          const { sanitizeThreadHistoryImagesForRelay, cachedHistoryRolloutPath } = require("./bridge");
          const payload = sanitizeThreadHistoryImagesForRelay(task.raw, task.method, {
            ...task.context, artifactDeadline: deadline ?? Infinity,
          });
          result = { payload, rolloutPath: cachedHistoryRolloutPath(task.context.threadId) };
        } else {
          result = readThreadTurnsListPageFromSessionJsonl(task.path, task.options);
        }
      }
      parentPort.postMessage({ id, result });
    } catch {
      parentPort.postMessage({ id, failed: true });
    }
  });
}

module.exports = { createHistoryWorker };
