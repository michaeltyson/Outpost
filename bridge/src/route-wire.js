// FILE: route-wire.js
// Purpose: Defines and validates the public route-candidate wire boundary.
// Layer: CLI helper
// Exports: route identifier, fingerprint, challenge, and proof helpers
// Depends on: crypto

const { createHash, createPrivateKey, sign } = require("crypto");

const ROUTE_PROTOCOL_VERSION = 1;
const ROUTE_PROOF_DOMAIN = "outpost-route-proof-v1";
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const FINGERPRINT_PATTERN = /^[0-9a-f]{64}$/;

function isUUID(value) {
  return typeof value === "string" && UUID_PATTERN.test(value);
}

function decodeExactBase64(value, byteLength) {
  if (typeof value !== "string" || value.length === 0) {
    return null;
  }
  try {
    const bytes = Buffer.from(value, "base64");
    if (bytes.length !== byteLength || bytes.toString("base64") !== value) {
      return null;
    }
    return bytes;
  } catch {
    return null;
  }
}

function identityFingerprint(publicKeyBase64) {
  const publicKey = decodeExactBase64(publicKeyBase64, 32);
  return publicKey ? createHash("sha256").update(publicKey).digest("hex") : "";
}

function encodeLengthPrefixed(value) {
  const bytes = Buffer.isBuffer(value) ? value : Buffer.from(String(value), "utf8");
  const length = Buffer.allocUnsafe(4);
  length.writeUInt32BE(bytes.length, 0);
  return Buffer.concat([length, bytes]);
}

function buildRouteProofTranscript({ challenge, alias, registration, owner }) {
  const challengeBytes = decodeExactBase64(challenge, 32);
  if (!challengeBytes || !isUUID(alias) || !isUUID(registration) || !isUUID(owner)) {
    return null;
  }
  return Buffer.concat([
    encodeLengthPrefixed(ROUTE_PROOF_DOMAIN),
    encodeLengthPrefixed(String(ROUTE_PROTOCOL_VERSION)),
    encodeLengthPrefixed(challengeBytes),
    encodeLengthPrefixed(alias),
    encodeLengthPrefixed(registration),
    encodeLengthPrefixed(owner),
  ]);
}

function createRouteProof({ challenge, alias, registration, owner, fingerprint }, deviceState) {
  const transcript = buildRouteProofTranscript({ challenge, alias, registration, owner });
  const expectedFingerprint = identityFingerprint(deviceState?.macIdentityPublicKey);
  if (!transcript || !FINGERPRINT_PATTERN.test(fingerprint) || fingerprint !== expectedFingerprint) {
    return null;
  }
  try {
    const signature = sign(null, transcript, createPrivateKey({
      key: {
        crv: "Ed25519",
        d: base64ToBase64Url(deviceState.macIdentityPrivateKey),
        kty: "OKP",
        x: base64ToBase64Url(deviceState.macIdentityPublicKey),
      },
      format: "jwk",
    }));
    return {
      kind: "proof",
      v: ROUTE_PROTOCOL_VERSION,
      fingerprint,
      challenge,
      alias,
      registration,
      owner,
      signature: signature.toString("base64"),
    };
  } catch {
    return null;
  }
}

function base64ToBase64Url(value) {
  return value.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

module.exports = {
  ROUTE_PROTOCOL_VERSION,
  buildRouteProofTranscript,
  createRouteProof,
  decodeExactBase64,
  identityFingerprint,
  isUUID,
};
