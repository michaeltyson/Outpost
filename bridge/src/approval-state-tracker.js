const { isDeepStrictEqual } = require("node:util");
const { randomBytes } = require("crypto");

const DEFAULT_RESOLUTION_HISTORY_LIMIT = 256;

function typedIdKey(id) {
  if (id === null || id === undefined) return null;
  return `${typeof id}:${JSON.stringify(id)}`;
}

function createApprovalStateTracker({
  generation = randomBytes(12).toString("hex"),
  resolutionHistoryLimit = DEFAULT_RESOLUTION_HISTORY_LIMIT,
} = {}) {
  let revision = 0;
  const records = new Map();
  const resolvedHistory = new Map();

  function observeOutbound(message) {
    if (!message || typeof message !== "object") return message;

    if (message.method === "serverRequest/resolved") {
      const id = message.params?.requestId ?? message.params?.request_id ?? message.params?.id;
      const current = records.get(typedIdKey(id));
      const thread = readThreadId(message.params);
      const source = message.params?.remodexActionSource;
      if (current && ((thread && thread !== current.threadId)
          || source !== current.params?.remodexActionSource
          || (message.params?._outpostApproval?.generation
            && message.params._outpostApproval.generation !== generation)
          || (message.params?._outpostApproval?.requestRevision != null
            && message.params._outpostApproval.requestRevision !== current.requestRevision))) {
        // A different owner's event says nothing about this pending request.
        return null;
      }
      if (current?.reused && message.params?._outpostApproval?.requestRevision == null) {
        // A reused ID alone proves neither that the new request is resolved
        // nor that it remains actionable. Block forwarding until confirmed.
        noteDelivery(id, "unknown");
        return null;
      }
      resolve(id);
      return message;
    }

    if (message.id == null || typeof message.method !== "string") return message;
    const key = typedIdKey(message.id);
    const existing = records.get(key);
    if (existing && existing.state !== "resolved") {
      // A repeated Desktop snapshot omits the bridge's retry marker.
      if (existing.params?.remodexRetryRevision != null && message.params?.remodexRetryRevision == null) {
        message = { ...message, params: { ...message.params, remodexRetryRevision: existing.params.remodexRetryRevision } };
      }
      if (existing.threadId !== readThreadId(message.params) || existing.method !== message.method
          || !isDeepStrictEqual(existing.params, message.params ?? null)) {
        existing.state = "unknown";
        existing.requestRevision = ++revision;
      }
      return annotate(message, existing);
    }

    const record = {
      id: message.id,
      method: message.method,
      params: message.params ?? null,
      threadId: readThreadId(message.params),
      reused: resolvedHistory.has(key),
      generation,
      requestRevision: ++revision,
      state: "pending",
    };
    records.set(key, record);
    resolvedHistory.delete(key);
    return annotate(message, record);
  }

  function annotate(message, record) {
    return {
      ...message,
      params: {
        ...(message.params && typeof message.params === "object" && !Array.isArray(message.params)
          ? message.params : {}),
        _outpostApproval: {
          generation: record.generation,
          requestRevision: record.requestRevision,
        },
      },
    };
  }

  function forwardResponse({ id, result, error, generation: responseGeneration, requestRevision }) {
    const key = typedIdKey(id);
    const record = key && records.get(key);
    if (!record
      || !["pending", "forwarded"].includes(record.state)
      || responseGeneration !== generation
      || requestRevision !== record.requestRevision) {
      return { accepted: false, reason: "stale_or_unknown_approval" };
    }
    if (record.state === "forwarded") {
      return { accepted: false, reason: "duplicate_approval_response" };
    }
    if (!hasRequiredConfirmation(record, result)) {
      return { accepted: false, reason: "manual_confirmation_required" };
    }
    record.state = "forwarded";
    record.responseRevision = ++revision;
    return {
      accepted: true,
      desktop: record.params?.remodexActionSource === "desktop-ipc-action-follower",
      message: {
        id,
        ...(error != null ? { error } : { result }),
      },
    };
  }

  function hasRequiredConfirmation(record, result) {
    const required = record.params?.outpostManualConfirmation;
    return required == null || result?.outpostManualConfirmation === required;
  }

  function acceptLegacyResponse(id, result, requireTracked = false) {
    const key = typedIdKey(id);
    const current = records.get(key);
    if (!current) return !requireTracked && !resolvedHistory.has(key);
    if (!hasRequiredConfirmation(current, result)) return false;
    // Legacy answers cannot identify an incarnation after ID reuse.
    if (current.state !== "pending" || current.reused) return false;
    noteDelivery(id, "forwarded");
    return true;
  }

  function noteDelivery(id, state) {
    const record = records.get(typedIdKey(id));
    if (!record || record.state === "unknown") return;
    record.state = state;
    record.responseRevision = ++revision;
  }

  // Only an unsent response may get a fresh revision. Late callbacks must
  // never reopen a resolved, replaced, or ambiguous prompt.
  function desktopFailureHandler(id) {
    const key = typedIdKey(id);
    const record = records.get(key);
    const attempt = record?.responseRevision;
    return (unsent) => {
      if (!record || records.get(key) !== record || record.state !== "forwarded"
        || record.responseRevision !== attempt
        || record.params?.remodexActionSource !== "desktop-ipc-action-follower") return null;
      if (!unsent) {
        noteDelivery(id, "unknown");
        return {
          method: "remodex/approvalDeliveryUnknown",
          params: { requestId: id, threadId: record.threadId, generation, requestRevision: record.requestRevision },
        };
      }
      record.state = "pending";
      record.requestRevision = ++revision;
      record.params = { ...record.params, remodexRetryRevision: record.requestRevision };
      return { id, method: record.method, params: record.params };
    };
  }

  function resolve(id) {
    const key = typedIdKey(id);
    const record = key && records.get(key);
    if (!record) return false;
    record.state = "resolved";
    record.resolvedRevision = ++revision;
    records.delete(key);
    resolvedHistory.delete(key);
    resolvedHistory.set(key, { ...record });
    while (resolvedHistory.size > resolutionHistoryLimit) {
      resolvedHistory.delete(resolvedHistory.keys().next().value);
    }
    return true;
  }

  function snapshot(responseIds = []) {
    if (!Array.isArray(responseIds)) responseIds = [];
    const requested = new Set(responseIds.map(typedIdKey).filter(Boolean));
    const snapshotRecords = [...records.values()].map(copyRecord);
    for (const key of requested) {
      const resolved = resolvedHistory.get(key);
      if (resolved) snapshotRecords.push(copyRecord(resolved));
      else if (!records.has(key)) {
        const separator = key.indexOf(":");
        let id = key.slice(separator + 1);
        try { id = JSON.parse(id); } catch {}
        snapshotRecords.push({ id, generation, state: "unknown" });
      }
    }
    return {
      generation,
      revision,
      completeness: "complete",
      records: snapshotRecords,
    };
  }

  return { generation, observeOutbound, forwardResponse, acceptLegacyResponse, desktopFailureHandler, noteDelivery, resolve, snapshot };
}

function copyRecord(record) {
  return { ...record };
}

function readThreadId(params) {
  if (!params || typeof params !== "object") return null;
  return params.threadId ?? params.thread_id ?? params.conversationId ?? params.conversation_id ?? null;
}

module.exports = { createApprovalStateTracker, typedIdKey };
