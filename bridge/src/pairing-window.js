// One in-memory invitation per managed bridge. No relay URL or session bearer.
const { randomBytes, randomUUID, createHmac, timingSafeEqual } = require("node:crypto");

const INVITATION_VERSION = 3;
const LIFETIME_MS = 5 * 60 * 1000;

function createPairingWindow({ now = Date.now, remote = () => null } = {}) {
  let current;
  let timer;
  let lastPairedId;

  function invalidate() {
    clearTimeout(timer);
    timer = undefined;
    current = undefined;
  }

  function active() {
    if (current && now() >= current.payload.expiresAt) invalidate();
    return current;
  }

  function issue(state, replacing) {
    invalidate();
    lastPairedId = undefined;
    const payload = Object.freeze({
      v: INVITATION_VERSION,
      ...(!replacing && remote() ? {remote: remote()} : {}),
      invitationId: randomUUID(),
      secret: randomBytes(32).toString("base64"),
      macDeviceId: state.macDeviceId,
      macIdentityPublicKey: state.macIdentityPublicKey,
      expiresAt: now() + LIFETIME_MS,
    });
    current = { payload, replacing };
    timer = setTimeout(invalidate, LIFETIME_MS);
    timer.unref();
    return { ok: true, payload };
  }

  function request(command, state) {
    if (!command || typeof command !== "object") return { ok: false, error: "invalid_request" };
    const invitation = active();
    const { action, invitationId } = command;
    if (action === "status") {
      return {
        ok: true,
        active: Boolean(invitation && invitation.payload.invitationId === invitationId),
        paired: Boolean(lastPairedId && lastPairedId === invitationId),
      };
    }
    if (action === "close") {
      if (invitation && invitation.payload.invitationId === invitationId) invalidate();
      return { ok: true };
    }
    if (action !== "open" && action !== "rotate") return { ok: false, error: "invalid_request" };
    if (!state) return { ok: false, error: "not_ready" };
    const replacing = Object.keys(state.trustedPhones || {}).length > 0;
    if (replacing && command.confirmReplacement !== true) {
      return { ok: false, error: "confirm_replacement" };
    }
    if (action === "rotate" && (!invitation || invitation.payload.invitationId !== invitationId)) {
      return { ok: false, error: "stale_invitation" };
    }
    if (action === "open" && invitation && invitation.replacing === replacing) {
      return { ok: true, payload: invitation.payload };
    }
    return issue(state, replacing);
  }

  // Enrollment must recheck the generation at commit, even after a successful proof.
  function consume(invitationId) {
    const invitation = active();
    if (!invitation || invitation.payload.invitationId !== invitationId) return false;
    lastPairedId = invitationId;
    invalidate();
    return true;
  }

  function expiry(id) {
    const payload = active()?.payload;
    return payload && payload.invitationId === id ? payload.expiresAt : null;
  }

  // The code itself never travels over the route. Authenticate the exact
  // signed exchange, including both identities, ephemeral keys and route alias.
  function authorize(id, transcript, proof) {
    const payload = active()?.payload;
    if (!payload || id !== payload.invitationId || typeof proof !== "string" || proof.length !== 44) return false;
    const expected = createHmac("sha256", Buffer.from(payload.secret, "base64"))
      .update("outpost-home-enrollment-v3\0").update(id).update(transcript).digest();
    const supplied = Buffer.from(proof, "base64");
    return supplied.length === expected.length && supplied.toString("base64") === proof
      && timingSafeEqual(expected, supplied);
  }

  return { request, consume, invalidate, expiry, authorize };
}

module.exports = { createPairingWindow };
