const test = require("node:test");
const assert = require("node:assert/strict");
const { createApprovalStateTracker } = require("../src/approval-state-tracker");

test("desktop resolution during a phone pause is authoritative", () => {
  const tracker = createApprovalStateTracker({ generation: "runtime-1" });
  const request = tracker.observeOutbound({ id: 7, method: "item/commandExecution/requestApproval", params: { threadId: "t" } });
  tracker.observeOutbound({ method: "serverRequest/resolved", params: { requestId: 7 } });
  const snapshot = tracker.snapshot([7]);
  assert.equal(snapshot.records.find((record) => record.id === 7).state, "resolved");
  assert.equal(tracker.forwardResponse({ id: 7, result: {}, ...request.params._outpostApproval }).accepted, false);
});

test("reused IDs reject responses from the previous request incarnation", () => {
  const tracker = createApprovalStateTracker({ generation: "runtime-1" });
  const first = tracker.observeOutbound({ id: "same", method: "item/fileChange/requestApproval", params: {} });
  tracker.observeOutbound({ method: "serverRequest/resolved", params: { requestId: "same" } });
  const second = tracker.observeOutbound({ id: "same", method: "item/fileChange/requestApproval", params: {} });
  assert.notEqual(first.params._outpostApproval.requestRevision, second.params._outpostApproval.requestRevision);
  assert.equal(tracker.forwardResponse({ id: "same", result: {}, ...first.params._outpostApproval }).accepted, false);
  assert.equal(tracker.forwardResponse({ id: "same", result: {}, ...second.params._outpostApproval }).accepted, true);
  assert.equal(tracker.forwardResponse({ id: "same", result: {}, ...second.params._outpostApproval }).accepted, false);
});

test("forwarded responses remain outstanding until authoritative resolution", () => {
  const tracker = createApprovalStateTracker({ generation: "runtime-1" });
  const request = tracker.observeOutbound({ id: 42, method: "item/tool/requestUserInput", params: {} });
  assert.equal(tracker.forwardResponse({ id: 42, result: { answers: {} }, ...request.params._outpostApproval }).accepted, true);
  assert.equal(tracker.snapshot([42]).records.find((record) => record.id === 42).state, "forwarded");
  assert.equal(tracker.snapshot(["42"]).records.find((record) => record.id === "42").state, "unknown");
});

test("overlapping provider request IDs cannot authorize either answer", () => {
  const tracker = createApprovalStateTracker();
  const request = { id: 5, method: "item/fileChange/requestApproval", params: { threadId: "one" } };
  const local = tracker.observeOutbound(request);
  const desktop = tracker.observeOutbound({ ...request, params: {
    threadId: "two", remodexActionSource: "desktop-ipc-action-follower",
  } });
  for (const prompt of [local, desktop]) {
    assert.equal(tracker.forwardResponse({ id: 5, result: {}, ...prompt.params._outpostApproval }).accepted, false);
  }
});

test("changed prompt contents invalidate an answer even on the same thread", () => {
  const tracker = createApprovalStateTracker();
  const prompt = command => tracker.observeOutbound({ id: 9, method: "item/commandExecution/requestApproval",
    params: { threadId: "t", command } });
  const first = prompt("one");
  tracker.noteDelivery(9, "forwarded");
  assert.equal(tracker.snapshot().records[0].state, "forwarded");
  prompt("two");
  assert.equal(tracker.forwardResponse({ id: 9, result: {}, ...first.params._outpostApproval }).accepted, false);
  assert.equal(tracker.snapshot().records[0].state, "unknown");
});

test("late resolution from another owner cannot dismiss a current request", () => {
  for (const stale of [{ threadId: "other" }, { remodexActionSource: "desktop-ipc-action-follower" },
    { _outpostApproval: { generation: "previous" } }, { _outpostApproval: { requestRevision: 55 } }]) {
    const tracker = createApprovalStateTracker();
    tracker.observeOutbound({ id: 5, method: "item/fileChange/requestApproval", params: { threadId: "t" } });
    assert.equal(tracker.observeOutbound({ method: "serverRequest/resolved", params: {
      requestId: 5, threadId: "t", ...stale,
    } }), null);
    assert.equal(tracker.snapshot().records[0].state, "pending");
    tracker.observeOutbound({ method: "serverRequest/resolved", params: { requestId: 5, threadId: "t" } });
    assert.equal(tracker.snapshot([5]).records[0].state, "resolved");
  }
});

test("reused IDs require instance confirmation before clearing a newer prompt", () => {
  const tracker = createApprovalStateTracker();
  const request = { id: 1, method: "item/fileChange/requestApproval", params: { threadId: "t" } };
  const resolution = { method: "serverRequest/resolved", params: { requestId: 1, threadId: "t" } };
  tracker.observeOutbound(request);
  tracker.observeOutbound(resolution);
  const next = tracker.observeOutbound(request);
  assert.equal(tracker.observeOutbound(resolution), null);
  assert.equal(tracker.snapshot().records[0].state, "unknown");
  assert.equal(tracker.forwardResponse({ id: 1, result: {}, ...next.params._outpostApproval }).accepted, false);
  tracker.observeOutbound({ ...resolution, params: { ...resolution.params, _outpostApproval: next.params._outpostApproval } });
  assert.equal(tracker.snapshot([1]).records[0].state, "resolved");
});

test("fallback cannot dispatch an ambiguous or already delivered answer", () => {
  const tracker = createApprovalStateTracker();
  const request = { id: 7, method: "item/fileChange/requestApproval", params: {} };
  tracker.observeOutbound(request);
  assert.equal(tracker.acceptLegacyResponse(7), true);
  assert.equal(tracker.acceptLegacyResponse(7), false);
  tracker.resolve(7);
  assert.equal(tracker.acceptLegacyResponse(7), false);
  tracker.observeOutbound(request);
  assert.equal(tracker.acceptLegacyResponse(7), false);
  assert.equal(tracker.acceptLegacyResponse("unrelated"), true);
});

test("unsent Desktop replies restore one new pending revision and reject delayed answers", () => {
  const tracker = createApprovalStateTracker();
  const request = { id: 42, method: "mcpServer/elicitation/request", params: {
    threadId: "t", remodexActionSource: "desktop-ipc-action-follower",
  } };
  const first = tracker.observeOutbound(request);
  const answer = (prompt) => tracker.forwardResponse({ id: 42, result: {}, ...prompt.params._outpostApproval });
  assert.equal(answer(first).accepted, true);
  const fail = tracker.desktopFailureHandler(42);
  const retry = tracker.observeOutbound(fail(true));
  assert.equal(tracker.snapshot().records[0].state, "pending");
  assert.deepEqual(tracker.observeOutbound(request), retry);
  assert.equal(retry.params.remodexRetryRevision, retry.params._outpostApproval.requestRevision);
  assert.equal(answer(first).accepted, false);
  assert.equal(answer(retry).accepted, true);
  assert.equal(fail(true), null);
  const secondFailure = tracker.desktopFailureHandler(42);
  assert.equal(secondFailure(false).method, "remodex/approvalDeliveryUnknown");
  assert.equal(tracker.snapshot().records[0].state, "unknown");
  assert.equal(answer(retry).accepted, false);
  assert.equal(secondFailure(true), null);
});

test("legacy Desktop retries cannot resurrect a resolved or reused request", () => {
  const tracker = createApprovalStateTracker();
  const request = { id: "req", method: "item/fileChange/requestApproval", params: {
    threadId: "t", remodexActionSource: "desktop-ipc-action-follower",
  } };
  tracker.observeOutbound(request);
  assert.equal(tracker.acceptLegacyResponse("req"), true);
  tracker.observeOutbound(tracker.desktopFailureHandler("req")(true));
  assert.equal(tracker.acceptLegacyResponse("req"), true);
  const late = tracker.desktopFailureHandler("req");
  tracker.resolve("req");
  tracker.observeOutbound(request);
  assert.equal(late(true), null);
  assert.equal(tracker.acceptLegacyResponse("req"), false);
});

test("shared approvals reject automatic answers without consuming the manual decision", () => {
  const tracker = createApprovalStateTracker();
  const request = tracker.observeOutbound({
    id: 8, method: "item/fileChange/requestApproval", params: {outpostManualConfirmation: "current"},
  });
  const answer = {id: 8, result: {decision: "accept"}, ...request.params._outpostApproval};
  assert.equal(tracker.acceptLegacyResponse(8, answer.result, true), false);
  assert.equal(tracker.acceptLegacyResponse(9, answer.result, true), false);
  assert.equal(tracker.forwardResponse(answer).reason, "manual_confirmation_required");
  answer.result.outpostManualConfirmation = "previous";
  assert.equal(tracker.forwardResponse(answer).accepted, false);
  answer.result.outpostManualConfirmation = "current";
  assert.equal(tracker.forwardResponse(answer).accepted, true);
});
