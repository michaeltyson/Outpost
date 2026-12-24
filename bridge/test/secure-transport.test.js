// Modified by Michael Tyson for Outpost.
// FILE: secure-transport.test.js
// Purpose: Verifies the bridge-side E2EE handshake rejects plaintext and round-trips encrypted payloads.
// Layer: Unit test
// Exports: node:test suite
// Depends on: node:test, node:assert/strict, crypto, ../src/secure-transport

const test = require("node:test");
const assert = require("node:assert/strict");
const {
  createCipheriv,
  createDecipheriv,
  createHash,
  createPrivateKey,
  createPublicKey,
  diffieHellman,
  generateKeyPairSync,
  hkdfSync,
  sign,
} = require("crypto");
const {
  HANDSHAKE_MODE_QR_BOOTSTRAP,
  HANDSHAKE_MODE_TRUSTED_RECONNECT,
  SECURE_PROTOCOL_VERSION,
  createBridgeSecureTransport,
  nonceForDirection,
} = require("../src/secure-transport");
const { identityFingerprint } = require("../src/route-wire");

const ROUTE_ALIAS = "11111111-1111-4111-8111-111111111111";
const ROUTE_REGISTRATION = "22222222-2222-4222-8222-222222222222";
const ROUTE_OLD_OWNER = "33333333-3333-4333-8333-333333333333";
const ROUTE_NEW_OWNER = "44444444-4444-4444-8444-444444444444";

// Keeps unit handshakes from mutating the real Mac pairing trust store.
function createTestBridgeSecureTransport(options) {
  return createBridgeSecureTransport({
    ...options,
    persistTrustedPhone: false,
  });
}

test("secure transport rejects plaintext JSON-RPC before the secure handshake", () => {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const privateJwk = privateKey.export({ format: "jwk" });
  const publicJwk = publicKey.export({ format: "jwk" });
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-1",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-1",
      macIdentityPrivateKey: base64UrlToBase64(privateJwk.d),
      macIdentityPublicKey: base64UrlToBase64(publicJwk.x),
      trustedPhones: {},
    },
  });

  const controlMessages = [];
  const handled = secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      id: "1",
      method: "initialize",
      params: {},
    }),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage() {
        throw new Error("plaintext application payload should not be forwarded");
      },
    }
  );

  assert.equal(handled, true);
  assert.equal(controlMessages[0]?.kind, "secureError");
  assert.equal(controlMessages[0]?.code, "update_required");
});

test("secure transport round-trips encrypted payloads after a trusted reconnect handshake", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-2",
    relayUrl: "wss://relay.example/relay",
    displayName: "Desk Mac",
    deviceState: {
      macDeviceId: "mac-2",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {
        "phone-2": phoneIdentity.publicKey,
      },
    },
  });

  const controlMessages = [];
  const applicationMessages = [];
  const wireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    wireMessages.push(message);
  });

  const clientNonce = Buffer.alloc(32, 7);
  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "clientHello",
      protocolVersion: SECURE_PROTOCOL_VERSION,
      sessionId: "session-2",
      handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
      phoneDeviceId: "phone-2",
      phoneIdentityPublicKey: phoneIdentity.publicKey,
      phoneEphemeralPublicKey: phoneEphemeral.publicKey,
      clientNonce: clientNonce.toString("base64"),
    }),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage(message) {
        applicationMessages.push(message);
      },
    }
  );

  const serverHello = controlMessages.find((message) => message.kind === "serverHello");
  assert.ok(serverHello, "expected serverHello");
  assert.equal(serverHello.displayName, "Desk Mac");

  const transcriptBytes = buildTranscriptBytes({
    sessionId: "session-2",
    protocolVersion: SECURE_PROTOCOL_VERSION,
    handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
    keyEpoch: serverHello.keyEpoch,
    macDeviceId: "mac-2",
    phoneDeviceId: "phone-2",
    macIdentityPublicKey: macIdentity.publicKey,
    phoneIdentityPublicKey: phoneIdentity.publicKey,
    macEphemeralPublicKey: serverHello.macEphemeralPublicKey,
    phoneEphemeralPublicKey: phoneEphemeral.publicKey,
    clientNonce,
    serverNonce: Buffer.from(serverHello.serverNonce, "base64"),
    expiresAtForTranscript: 0,
  });
  const phoneAuthTranscript = Buffer.concat([
    transcriptBytes,
    encodeLengthPrefixedUTF8("client-auth"),
  ]);
  const phoneSignature = sign(
    null,
    phoneAuthTranscript,
    createPrivateKey({
      key: {
        crv: "Ed25519",
        d: base64ToBase64Url(phoneIdentity.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneIdentity.publicKey),
      },
      format: "jwk",
    })
  );

  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "clientAuth",
      sessionId: "session-2",
      phoneDeviceId: "phone-2",
      keyEpoch: serverHello.keyEpoch,
      phoneSignature: phoneSignature.toString("base64"),
    }),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage(message) {
        applicationMessages.push(message);
      },
    }
  );

  const secureReady = controlMessages.find((message) => message.kind === "secureReady");
  assert.ok(secureReady, "expected secureReady");

  const sharedSecret = diffieHellman({
    privateKey: createPrivateKey({
      key: {
        crv: "X25519",
        d: base64ToBase64Url(phoneEphemeral.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneEphemeral.publicKey),
      },
      format: "jwk",
    }),
    publicKey: createPublicKey({
      key: {
        crv: "X25519",
        kty: "OKP",
        x: base64ToBase64Url(serverHello.macEphemeralPublicKey),
      },
      format: "jwk",
    }),
  });
  const salt = createHash("sha256").update(transcriptBytes).digest();
  const infoPrefix = `remodex-e2ee-v1|session-2|mac-2|phone-2|${serverHello.keyEpoch}`;
  const phoneToMacKey = Buffer.from(
    hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${infoPrefix}|phoneToMac`, "utf8"), 32)
  );
  const macToPhoneKey = Buffer.from(
    hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${infoPrefix}|macToPhone`, "utf8"), 32)
  );

  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "resumeState",
      sessionId: "session-2",
      keyEpoch: serverHello.keyEpoch,
      lastAppliedBridgeOutboundSeq: 0,
      bridgeReplayEpoch: serverHello.bridgeReplayEpoch,
    }),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage(message) {
        applicationMessages.push(message);
      },
    }
  );

  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "response-1", result: { ok: true } }),
    (message) => {
      wireMessages.push(message);
    }
  );
  assert.equal(wireMessages.length, 1);

  const outboundEnvelope = JSON.parse(wireMessages[0]);
  const outboundPayload = decryptEnvelope(outboundEnvelope, macToPhoneKey);
  assert.equal(outboundPayload.bridgeOutboundSeq, 1);
  assert.equal(outboundPayload.payloadText, JSON.stringify({ id: "response-1", result: { ok: true } }));

  const inboundEnvelope = encryptEnvelope(
    {
      payloadText: JSON.stringify({ id: "request-1", method: "thread/list", params: {} }),
    },
    phoneToMacKey,
    "iphone",
    0,
    "session-2",
    serverHello.keyEpoch
  );
  secureTransport.handleIncomingWireMessage(
    JSON.stringify(inboundEnvelope),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage(message) {
        applicationMessages.push(message);
      },
    }
  );

  assert.deepEqual(applicationMessages, [
    JSON.stringify({ id: "request-1", method: "thread/list", params: {} }),
  ]);
});

for (const scenario of ["trusted", "home", "wrong secret", "cancelled", "rotated", "expired", "disconnected", "late cancel"]) {
  test("direct route authentication and promotion: " + scenario, () => exerciseRoute(scenario));
}

test("trusted routes negotiate terminal access without adopting a managed profile", () => exerciseRoute("trusted", true));

test("encrypted terminal traffic is exclusive, transient and fenced on revocation", () => exerciseRoute("home", true));

for (const replay of ["normal", "gap", "interrupted"]) {
  test("terminal readiness follows encrypted route replay: " + replay,
    () => exerciseRoute("home", true, replay));
}

async function exerciseRoute(scenario, terminal = false, replay = "empty") {
  let terminalOwner;
  let terminalRequests = 0;
  const mobile = Object.assign(new (require("node:events").EventEmitter)(), {readyState:1, OPEN:1, bufferedAmount:0});
  const tick = () => new Promise(resolve => setImmediate(resolve));
  const home = scenario !== "trusted";
  let now = Date.now();
  const window = require("../src/pairing-window").createPairingWindow({now: () => now});
  const mode = home ? HANDSHAKE_MODE_QR_BOOTSTRAP : HANDSHAKE_MODE_TRUSTED_RECONNECT;
  const updates = [];
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const deviceState = {
      macDeviceId: "mac-route",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: home ? {incumbent: "previous"} : { "phone-route": phoneIdentity.publicKey },
  };
  let terminalRevocations = 0;
  const invite = home ? window.request({action: "open", confirmReplacement: true}, deviceState).payload : null;
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "legacy-secret-never-on-route",
    relayUrl: home ? null : "wss://relay.example/relay",
    deviceState,
    pairingWindow: home ? window : null,
    terminalWritable:() => true,
    managedAccess: home || terminal ? {
      remote: () => ({host: "192.0.2.1"}), revision: () => 4,
      committedProfile: () => ({version: 1, revision: 5, direct: true}),
      probe() {}, isChanging: () => false, retirePeer() {},
      revokeTerminal() { terminalRevocations++; },
      terminalPermission:() => ({generation:"local"}),
      terminalSocket:alias => alias === ROUTE_ALIAS ? mobile : null,
      async connectTerminal(identity, signal) {
        assert.equal(identity.phoneDeviceId, "phone-route");
        terminalOwner = signal;
        return {request:async () => { terminalRequests++; return {host:"test"}; }, close() {}};
      },
      resume(alias, send) {
        assert.equal(alias, ROUTE_ALIAS);
        send({kind: "connectionProfile", v: 1, profile: {version: 1, revision: 5}});
      },
    } : null,
    onTrustedPhoneUpdate: state => updates.push(state),
  });
  const relayControls = [];
  const wireMessages = [];
  const send = (message) => relayControls.push(message);
  let rejectedReplay = false;
  secureTransport.bindLiveSendWireMessage((text) => {
    const message = JSON.parse(text);
    if (replay === "interrupted" && !rejectedReplay &&
        decryptEnvelope(message, keys.macToPhoneKey).bridgeOutboundSeq === 1) {
      rejectedReplay = true;
      return false;
    }
    wireMessages.push(message);
    return true;
  });

  const challenge = Buffer.alloc(32, 9).toString("base64");
  assert.equal(secureTransport.handleRouteControl({
    kind: "routeCandidate", path: "lan",
    alias: ROUTE_ALIAS,
    registration: ROUTE_REGISTRATION,
    owner: ROUTE_OLD_OWNER,
    frame: {
      kind: "probe",
      v: 1,
      fingerprint: identityFingerprint(macIdentity.publicKey),
      challenge,
    },
  }, send), true);
  const proof = relayControls.at(-1).frame;
  assert.equal(proof.kind, "proof");
  assert.equal(proof.alias, ROUTE_ALIAS);

  const clientNonce = Buffer.alloc(32, 7);
  secureTransport.handleRouteControl({
    kind: "routeCandidate", path: "lan",
    alias: ROUTE_ALIAS,
    registration: ROUTE_REGISTRATION,
    owner: ROUTE_OLD_OWNER,
    frame: {
      kind: "clientHello",
      protocolVersion: SECURE_PROTOCOL_VERSION,
      sessionId: ROUTE_ALIAS,
      handshakeMode: mode,
      invitationId: invite?.invitationId,
      phoneDeviceId: "phone-route",
      phoneIdentityPublicKey: phoneIdentity.publicKey,
      phoneEphemeralPublicKey: phoneEphemeral.publicKey,
      clientNonce: clientNonce.toString("base64"),
    },
  }, send);
  const serverHello = relayControls.at(-1).frame;
  assert.equal(serverHello.kind, "serverHello");
  assert.equal(serverHello.sessionId, ROUTE_ALIAS);
  // A new challenge cannot rewrite the proof bound to an in-flight handshake.
  const probe = { kind: "routeCandidate", path: "lan", alias: ROUTE_ALIAS, registration: ROUTE_REGISTRATION,
    owner: ROUTE_OLD_OWNER, frame: { kind: "probe", v: 1, fingerprint: proof.fingerprint,
      challenge: Buffer.alloc(32, 4).toString("base64") } };
  secureTransport.handleRouteControl(probe, send);
  assert.equal(relayControls.at(-1).frame, serverHello);
  const other = { ...probe, alias: require("crypto").randomUUID() };
  secureTransport.handleRouteControl(other, send);
  secureTransport.handleRouteControl({ ...other, frame: {
    kind: "clientHello", sessionId: other.alias, protocolVersion: 2, phoneDeviceId: "unknown",
    clientNonce: challenge, phoneIdentityPublicKey: phoneIdentity.publicKey,
    phoneEphemeralPublicKey: phoneEphemeral.publicKey, handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
  } }, send);
  assert.equal(JSON.stringify(serverHello).includes("legacy-secret"), false);

  const transcriptBytes = buildTranscriptBytes({
    sessionId: ROUTE_ALIAS,
    protocolVersion: SECURE_PROTOCOL_VERSION,
    handshakeMode: mode,
    keyEpoch: serverHello.keyEpoch,
    macDeviceId: "mac-route",
    phoneDeviceId: "phone-route",
    macIdentityPublicKey: macIdentity.publicKey,
    phoneIdentityPublicKey: phoneIdentity.publicKey,
    macEphemeralPublicKey: serverHello.macEphemeralPublicKey,
    phoneEphemeralPublicKey: phoneEphemeral.publicKey,
    clientNonce,
    serverNonce: Buffer.from(serverHello.serverNonce, "base64"),
    expiresAtForTranscript: invite?.expiresAt ?? 0,
  });
  const phoneSignature = sign(null, Buffer.concat([
    transcriptBytes,
    encodeLengthPrefixedUTF8("client-auth"),
  ]), createPrivateKey({
    key: {
      crv: "Ed25519",
      d: base64ToBase64Url(phoneIdentity.privateKey),
      kty: "OKP",
      x: base64ToBase64Url(phoneIdentity.publicKey),
    },
    format: "jwk",
  })).toString("base64");
  let invitationProof;
  if (home) {
    assert.equal(serverHello.expiresAtForTranscript, invite.expiresAt);
    const key = scenario === "wrong secret" ? Buffer.alloc(32) : Buffer.from(invite.secret, "base64");
    invitationProof = require("node:crypto").createHmac("sha256", key)
      .update("outpost-home-enrollment-v3\0").update(invite.invitationId).update(transcriptBytes).digest("base64");
    if (scenario === "expired") now = invite.expiresAt;
    if (scenario === "cancelled") window.request({action: "close", invitationId: invite.invitationId});
    if (scenario === "rotated") window.request({
      action: "rotate", invitationId: invite.invitationId, confirmReplacement: true,
    }, deviceState);
  }
  secureTransport.handleRouteControl({
    kind: "routeCandidate", path: "lan",
    alias: ROUTE_ALIAS,
    registration: ROUTE_REGISTRATION,
    owner: ROUTE_OLD_OWNER,
    frame: {
      kind: "clientAuth",
      sessionId: ROUTE_ALIAS,
      phoneDeviceId: "phone-route",
      keyEpoch: serverHello.keyEpoch,
      phoneSignature, invitationProof,
    },
  }, send);
  if (["wrong secret", "expired", "rotated", "cancelled"].includes(scenario)) {
    assert.equal(relayControls.at(-1).frame.code, "invalid_invitation");
    assert.equal(updates.length, 0);
    assert.equal(relayControls.some(control => control.kind === "routePromote"), false);
    if (scenario === "wrong secret") assert.equal(window.expiry(invite.invitationId), invite.expiresAt);
    window.invalidate();
    return;
  }
  const keys = deriveRouteKeys({
    phoneEphemeral,
    serverHello,
    transcriptBytes,
    macDeviceId: "mac-route",
    phoneDeviceId: "phone-route",
  });
  if (home) {
    assert.equal(updates.length, 0);
    const challenge = decryptEnvelope(relayControls.at(-1).frame, keys.macToPhoneKey).routeControl;
    assert.equal(challenge.kind, "enrollmentChallenge");
    if (scenario === "disconnected") secureTransport.handleRouteControl({kind: "routeRejected", alias: ROUTE_ALIAS}, send);
    if (scenario === "late cancel") window.invalidate();
    const confirm = {kind: "routeCandidate", path: "lan", alias: ROUTE_ALIAS, registration: ROUTE_REGISTRATION,
      owner: ROUTE_OLD_OWNER, frame: encryptEnvelope({routeControl: {...challenge, kind: "enrollmentReady"}},
        keys.phoneToMacKey, "iphone", 0, ROUTE_ALIAS, serverHello.keyEpoch)};
    secureTransport.handleRouteControl(confirm, send);
    if (scenario !== "home") {
      assert.equal(updates.length, 0);
      assert.equal(relayControls.some(control => control.kind === "routePromote"), false);
      window.invalidate();
      return;
    }
    assert.equal(updates.length, 1);
    assert.deepEqual(updates[0].trustedPhones, {"phone-route": phoneIdentity.publicKey});
    assert.equal(window.expiry(invite.invitationId), null);
    assert.equal(JSON.stringify(relayControls).includes(invite.secret), false);
  }
  assert.deepEqual(relayControls.at(-1), {
    kind: "routePromote",
    alias: ROUTE_ALIAS,
    registration: ROUTE_REGISTRATION,
    owner: ROUTE_OLD_OWNER,
  });
  assert.equal(secureTransport.isRouteSession(), false);

  secureTransport.handleRouteControl({
    kind: "routePromoted",
    alias: ROUTE_ALIAS,
    registration: ROUTE_REGISTRATION,
    owner: ROUTE_NEW_OWNER,
  }, send);
  assert.equal(secureTransport.isRouteSession(), true);
  const ready = decryptEnvelope(wireMessages[0], keys.macToPhoneKey).routeControl;
  assert.equal(wireMessages[0].sessionId, ROUTE_ALIAS);
  assert.equal(ready.kind, "routeReady");
  if (home) assert.notEqual(ready.bridgeReplayEpoch, serverHello.bridgeReplayEpoch);
  assert.equal(ready.verifiedOwner, ROUTE_OLD_OWNER);
  assert.equal(ready.owner, ROUTE_NEW_OWNER);

  const backlog = replay === "empty" ? 0 : replay === "gap" ? 501 : 2;
  for (let i = 0; i < backlog; ++i) {
    secureTransport.queueOutboundApplicationMessage(JSON.stringify({method:"approval", id:i}));
  }
  const routeResume = { ...ready, terminalVersion:terminal ? 1 : undefined, connectionVersion: home ? 1 : undefined, readyEpoch: ready.bridgeReplayEpoch, kind: "routeResume", lastAppliedBridgeOutboundSeq: 0 };
  secureTransport.handleIncomingWireMessage(JSON.stringify(encryptEnvelope(
    { routeControl: routeResume }, keys.phoneToMacKey, "iphone", home ? 1 : 0, ROUTE_ALIAS, serverHello.keyEpoch
  )), { sendControlMessage() {}, onApplicationMessage() {} });
  const resumed = decryptEnvelope(wireMessages[1], keys.macToPhoneKey).routeControl;
  assert.equal(resumed.kind, "routeResumed");
  assert.deepEqual(resumed.profile, home ? {version: 1, revision: 5, direct: true} : undefined);
  assert.equal(resumed.replayDisposition, replay === "gap" ? "gap" : "continue");

  if (home) {
    assert.equal(updates[0].revokedVPNRevision, 4);
    const profile = decryptEnvelope(wireMessages[2], keys.macToPhoneKey).routeControl;
    assert.equal(profile.kind, "connectionProfile");
    assert.equal(profile.profile.revision, 5);
  }

  if (backlog) {
    await tick();
    await tick();
    const frames = wireMessages.slice(3).map(message => decryptEnvelope(message, keys.macToPhoneKey));
    if (replay === "interrupted") {
      assert.equal(rejectedReplay, true);
      assert.deepEqual(frames, []);
    } else {
      assert.deepEqual(frames.pop(), {terminal:{v:1, op:"ready", body:{allowed:true}}});
      const payloads = frames.map(frame => JSON.parse(frame.payloadText));
      if (replay === "gap") {
        assert.deepEqual(payloads.map(item => item.method),
          ["remodex/bufferedReplay/gap", "remodex/bufferedReplay/completed"]);
      } else {
        assert.deepEqual(payloads.map(item => item.id), [0, 1]);
      }
    }
    secureTransport.cancelRoutes();
    return;
  }

  const echoChallenge = Buffer.alloc(32, 5).toString("base64");
  secureTransport.handleIncomingWireMessage(JSON.stringify(encryptEnvelope(
    { routeControl: { kind: "echo", v: 1, challenge: echoChallenge } },
    keys.phoneToMacKey, "iphone", home ? 2 : 1, ROUTE_ALIAS, serverHello.keyEpoch
  )), { sendControlMessage() {}, onApplicationMessage() {} });
  const echo = decryptEnvelope(wireMessages.at(-1), keys.macToPhoneKey).routeControl;
  assert.deepEqual(echo, { kind: "echoReply", v: 1, challenge: echoChallenge });
  assert.equal(wireMessages.every((message) => message.sessionId === ROUTE_ALIAS), true);

  await tick();
  if (terminal) {
    assert.deepEqual(decryptEnvelope(wireMessages.at(-1), keys.macToPhoneKey),
      {terminal:{v:1, op:"ready", body:{allowed:true}}});
    const request = {v:1, op:"list", requestID:"one"};
    const incoming = (counter, body) => secureTransport.handleIncomingWireMessage(JSON.stringify(
      encryptEnvelope(body, keys.phoneToMacKey, "iphone", counter, ROUTE_ALIAS, serverHello.keyEpoch)
    ), {sendControlMessage:assert.fail, onApplicationMessage:assert.fail});
    incoming(3, {terminal:request, payloadText:"forbidden"});
    incoming(4, {terminal:request, routeControl:{kind:"echo"}});
    await tick();
    assert.equal(terminalOwner, undefined);
    incoming(5, {terminal:request});
    await tick();
    await tick();
    assert.deepEqual(decryptEnvelope(wireMessages.at(-1), keys.macToPhoneKey),
      {terminal:{...request, body:{host:"test"}}});
    secureTransport.queueOutboundApplicationMessage("chat");
    assert.equal(decryptEnvelope(wireMessages.at(-1), keys.macToPhoneKey).bridgeOutboundSeq, 1);
    assert.equal(terminalOwner.aborted, false);
    mobile.bufferedAmount = 65536;
    incoming(6, {terminal:request});
    await tick();
    await tick();
    assert.equal(decryptEnvelope(wireMessages.at(-1), keys.macToPhoneKey).payloadText, "chat");
    assert.equal(terminalRequests, 2);
    mobile.readyState = 2;
    await new Promise(resolve => setTimeout(resolve, 50));
    assert.ok(terminalOwner.aborted);
    incoming(7, {terminal:request});
    await tick();
    assert.equal(terminalRequests, 2);
    mobile.emit("close");
    assert.ok(terminalOwner.aborted);
  } else {
    assert.equal(decryptEnvelope(wireMessages.at(-1), keys.macToPhoneKey).terminal, undefined);
  }
  if (home) {
    assert.equal(terminalRevocations, 1);
    assert.equal(secureTransport.revokePhone(), true);
    assert.equal(terminalRevocations, 2);
    if (terminal) assert.ok(terminalOwner.aborted);
    assert.deepEqual(updates.at(-1).trustedPhones, {});
    assert.equal(secureTransport.isRouteSession(), false);
  }
  secureTransport.cancelRoutes();
  assert.equal(secureTransport.isRouteSession(), false);
}

test("qr bootstrap allows a fresh QR scan to replace the trusted iPhone", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const firstPhoneIdentity = createOkpKeyPair("ed25519");
  const firstPhoneEphemeral = createOkpKeyPair("x25519");
  const secondPhoneIdentity = createOkpKeyPair("ed25519");
  const secondPhoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-3",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-3",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });

  finishHandshake({
    secureTransport,
    sessionId: "session-3",
    macDeviceId: "mac-3",
    phoneDeviceId: "phone-3a",
    macIdentity,
    phoneIdentity: firstPhoneIdentity,
    phoneEphemeral: firstPhoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });

  finishHandshake({
    secureTransport,
    sessionId: "session-3",
    macDeviceId: "mac-3",
    phoneDeviceId: "phone-3b",
    macIdentity,
    phoneIdentity: secondPhoneIdentity,
    phoneEphemeral: secondPhoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });
});

test("expired and malformed pairing attempts leave the trusted session usable", (t) => {
  let now = Date.now();
  t.mock.method(Date, "now", () => now);
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const sessionId = "pairing-replacement";
  const macDeviceId = "mac";
  const phoneDeviceId = "trusted-phone";
  const secureTransport = createTestBridgeSecureTransport({
    sessionId,
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId,
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: { [phoneDeviceId]: phoneIdentity.publicKey },
    },
  });
  const originalPairing = secureTransport.createPairingPayload();
  const handshake = {
    secureTransport,
    sessionId,
    macDeviceId,
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    lastAppliedBridgeOutboundSeq: 0,
  };
  finishHandshake({
    ...handshake,
    phoneDeviceId,
    handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
  });

  now = originalPairing.expiresAt - 1;
  finishHandshake({
    ...handshake,
    phoneDeviceId: "replacement-phone",
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    beforeAuth() {
      secureTransport.createPairingPayload();
      now = originalPairing.expiresAt;
    },
    expectedAuthError: "pairing_expired",
  });
  assert.equal(secureTransport.isSecureChannelReady(), true);

  finishHandshake({
    ...handshake,
    phoneDeviceId: "replacement-phone",
    phoneEphemeral: { publicKey: Buffer.alloc(32).toString("base64") },
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    expectedAuthError: "invalid_phone_ephemeral_key",
  });
  assert.equal(secureTransport.isSecureChannelReady(), true);

  finishHandshake({
    ...handshake,
    phoneDeviceId,
    handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
  });
});

test("qr bootstrap starts a fresh replay window instead of leaking buffered messages", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const firstEphemeral = createOkpKeyPair("x25519");
  const secondEphemeral = createOkpKeyPair("x25519");
  const wireMessages = [];
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-4",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-4",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });
  secureTransport.bindLiveSendWireMessage((message) => {
    wireMessages.push(message);
  });

  finishHandshake({
    secureTransport,
    sessionId: "session-4",
    macDeviceId: "mac-4",
    phoneDeviceId: "phone-4",
    macIdentity,
    phoneIdentity,
    phoneEphemeral: firstEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });

  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "stale-response", result: { ok: true } }),
    (message) => {
      wireMessages.push(message);
    }
  );
  assert.equal(wireMessages.length, 1);

  finishHandshake({
    secureTransport,
    sessionId: "session-4",
    macDeviceId: "mac-4",
    phoneDeviceId: "phone-4",
    macIdentity,
    phoneIdentity,
    phoneEphemeral: secondEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });

  assert.equal(wireMessages.length, 1);
});

test("rebinding the relay socket replays bridge output from the last phone ack", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-5",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-5",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });

  const { serverHello, transcriptBytes } = finishHandshake({
    secureTransport,
    sessionId: "session-5",
    macDeviceId: "mac-5",
    phoneDeviceId: "phone-5",
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });

  const sharedSecret = diffieHellman({
    privateKey: createPrivateKey({
      key: {
        crv: "X25519",
        d: base64ToBase64Url(phoneEphemeral.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneEphemeral.publicKey),
      },
      format: "jwk",
    }),
    publicKey: createPublicKey({
      key: {
        crv: "X25519",
        kty: "OKP",
        x: base64ToBase64Url(serverHello.macEphemeralPublicKey),
      },
      format: "jwk",
    }),
  });
  const salt = createHash("sha256").update(transcriptBytes).digest();
  const infoPrefix = `remodex-e2ee-v1|session-5|mac-5|phone-5|${serverHello.keyEpoch}`;
  const macToPhoneKey = Buffer.from(
    hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${infoPrefix}|macToPhone`, "utf8"), 32)
  );

  secureTransport.bindLiveSendWireMessage(() => false);
  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "response-5", result: { ok: true } }),
    () => false
  );

  const firstRecoveryWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    firstRecoveryWireMessages.push(message);
    return true;
  });

  assert.equal(firstRecoveryWireMessages.length, 1);
  const outboundEnvelope = JSON.parse(firstRecoveryWireMessages[0]);
  const outboundPayload = decryptEnvelope(outboundEnvelope, macToPhoneKey);
  assert.equal(outboundPayload.bridgeOutboundSeq, 1);
  assert.equal(outboundPayload.payloadText, JSON.stringify({ id: "response-5", result: { ok: true } }));

  const liveWireMessages = [];
  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "response-6", result: { ok: true } }),
    () => {
      throw new Error("expected active relay sender to handle resumed output");
    }
  );

  secureTransport.bindLiveSendWireMessage((message) => {
    liveWireMessages.push(message);
    return true;
  });

  assert.equal(liveWireMessages.length, 2);
  const replayedPayloads = liveWireMessages.map((message) => {
    const envelope = JSON.parse(message);
    return decryptEnvelope(envelope, macToPhoneKey);
  });
  assert.deepEqual(
    replayedPayloads.map((payload) => payload.bridgeOutboundSeq),
    [1, 2]
  );
});

test("same-session relay replays keep live notifications untagged", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-replay-tag",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-replay-tag",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });

  const { serverHello, transcriptBytes } = finishHandshake({
    secureTransport,
    sessionId: "session-replay-tag",
    macDeviceId: "mac-replay-tag",
    phoneDeviceId: "phone-replay-tag",
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });

  const macToPhoneKey = deriveMacToPhoneKey({
    sessionId: "session-replay-tag",
    macDeviceId: "mac-replay-tag",
    phoneDeviceId: "phone-replay-tag",
    phoneEphemeral,
    serverHello,
    transcriptBytes,
  });

  const liveWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    liveWireMessages.push(message);
    return true;
  });

  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ method: "turn/started", params: { threadId: "thread-live" } }),
    () => false
  );
  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "response-live", result: { ok: true } }),
    () => false
  );

  assert.equal(liveWireMessages.length, 2);
  const livePayload = decryptEnvelope(JSON.parse(liveWireMessages[0]), macToPhoneKey);
  assert.equal(
    JSON.parse(livePayload.payloadText).params.remodexReplayedEvent,
    undefined
  );

  const sendVoice = secureTransport.liveVoiceSender();
  const answer = { method: "outpost/voice/event", params: { sdp: "synthetic-offer" } };
  assert.equal(sendVoice(answer), true);
  const live = decryptEnvelope(JSON.parse(liveWireMessages[2]), macToPhoneKey);
  assert.deepEqual(JSON.parse(live.payloadText), answer);

  const replayWireMessages = [];
  const rebound = message => {
    replayWireMessages.push(message);
    return true;
  };
  secureTransport.bindLiveSendWireMessage(rebound);
  const previousSender = secureTransport.liveVoiceSender();
  replayWireMessages.length = 0;
  secureTransport.bindLiveSendWireMessage(rebound);
  assert.equal(previousSender(answer), false);
  assert.equal(sendVoice(answer), false);
  assert.equal(replayWireMessages.length, 3);
  const marker = decryptEnvelope(JSON.parse(replayWireMessages[2]), macToPhoneKey);
  assert.equal(marker.bridgeOutboundSeq, live.bridgeOutboundSeq);
  assert.deepEqual(JSON.parse(marker.payloadText), { method: "outpost/voice/expired", params: {} });

  const replayedNotification = decryptEnvelope(JSON.parse(replayWireMessages[0]), macToPhoneKey);
  const replayedNotificationPayload = JSON.parse(replayedNotification.payloadText);
  assert.equal(replayedNotificationPayload.method, "turn/started");
  assert.equal(replayedNotificationPayload.params.threadId, "thread-live");
  assert.equal(replayedNotificationPayload.params.remodexReplayedEvent, undefined);

  const replayedResponse = decryptEnvelope(JSON.parse(replayWireMessages[1]), macToPhoneKey);
  assert.equal(
    replayedResponse.payloadText,
    JSON.stringify({ id: "response-live", result: { ok: true } })
  );
});

test("previous-session replayed notifications are tagged as catch-up history", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-previous-replay-tag",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-previous-replay-tag",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });

  finishHandshake({
    secureTransport,
    sessionId: "session-previous-replay-tag",
    macDeviceId: "mac-previous-replay-tag",
    phoneDeviceId: "phone-previous-replay-tag",
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });

  let captureReplay = false;
  const replayWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    if (captureReplay) {
      replayWireMessages.push(message);
    }
    return true;
  });

  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ method: "turn/started", params: { threadId: "thread-previous-session" } }),
    () => false
  );

  const reconnectEphemeral = createOkpKeyPair("x25519");
  captureReplay = true;
  const { serverHello, transcriptBytes } = finishHandshake({
    secureTransport,
    sessionId: "session-previous-replay-tag",
    macDeviceId: "mac-previous-replay-tag",
    phoneDeviceId: "phone-previous-replay-tag",
    macIdentity,
    phoneIdentity,
    phoneEphemeral: reconnectEphemeral,
    handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
    lastAppliedBridgeOutboundSeq: 0,
  });

  const macToPhoneKey = deriveMacToPhoneKey({
    sessionId: "session-previous-replay-tag",
    macDeviceId: "mac-previous-replay-tag",
    phoneDeviceId: "phone-previous-replay-tag",
    phoneEphemeral: reconnectEphemeral,
    serverHello,
    transcriptBytes,
  });
  // Historical backlog replay closes with a transient completion marker so the
  // phone can settle its catch-up burst deterministically.
  assert.equal(replayWireMessages.length, 2);
  const replayedNotification = decryptEnvelope(JSON.parse(replayWireMessages[0]), macToPhoneKey);
  const replayedNotificationPayload = JSON.parse(replayedNotification.payloadText);
  assert.equal(replayedNotificationPayload.method, "turn/started");
  assert.equal(replayedNotificationPayload.params.threadId, "thread-previous-session");
  assert.equal(replayedNotificationPayload.params.remodexReplayedEvent, true);

  const completionMarker = decryptEnvelope(JSON.parse(replayWireMessages[1]), macToPhoneKey);
  // Transient marker: no bridgeOutboundSeq, so it never advances the phone ack
  // cursor and is never re-replayed from the buffer.
  assert.equal(completionMarker.bridgeOutboundSeq, undefined);
  const completionMarkerPayload = JSON.parse(completionMarker.payloadText);
  assert.equal(completionMarkerPayload.method, "remodex/bufferedReplay/completed");
  assert.equal(completionMarkerPayload.params.remodexBufferedReplayComplete, true);
});

test("truncated resume replay discards the partial tail and declares a canonical-history gap", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-truncated-replay",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-truncated-replay",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });

  finishHandshake({
    secureTransport,
    sessionId: "session-truncated-replay",
    macDeviceId: "mac-truncated-replay",
    phoneDeviceId: "phone-truncated-replay",
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
  });
  let captureReplay = false;
  const replayWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    if (captureReplay) {
      replayWireMessages.push(message);
    }
    return true;
  });
  for (let index = 1; index <= 501; index += 1) {
    secureTransport.queueOutboundApplicationMessage(
      JSON.stringify({
        method: "item/completed",
        params: { threadId: "thread-truncated-replay", itemId: `item-${index}` },
      }),
      () => false
    );
  }

  const reconnectEphemeral = createOkpKeyPair("x25519");
  captureReplay = true;
  const { serverHello, transcriptBytes } = finishHandshake({
    secureTransport,
    sessionId: "session-truncated-replay",
    macDeviceId: "mac-truncated-replay",
    phoneDeviceId: "phone-truncated-replay",
    macIdentity,
    phoneIdentity,
    phoneEphemeral: reconnectEphemeral,
    handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
    lastAppliedBridgeOutboundSeq: 0,
  });
  const macToPhoneKey = deriveMacToPhoneKey({
    sessionId: "session-truncated-replay",
    macDeviceId: "mac-truncated-replay",
    phoneDeviceId: "phone-truncated-replay",
    phoneEphemeral: reconnectEphemeral,
    serverHello,
    transcriptBytes,
  });

  assert.equal(replayWireMessages.length, 2);
  const gapPayload = decryptEnvelope(JSON.parse(replayWireMessages[0]), macToPhoneKey);
  const gapMessage = JSON.parse(gapPayload.payloadText);
  assert.equal(gapPayload.bridgeOutboundSeq, undefined);
  assert.equal(gapMessage.method, "remodex/bufferedReplay/gap");
  assert.deepEqual(gapMessage.params, {
    remodexBufferedReplayGap: true,
    expectedBridgeOutboundSeq: 1,
    firstAvailableBridgeOutboundSeq: 2,
    lastDiscardedBridgeOutboundSeq: 501,
  });
  const completionPayload = decryptEnvelope(JSON.parse(replayWireMessages[1]), macToPhoneKey);
  assert.equal(
    JSON.parse(completionPayload.payloadText).params.remodexBufferedReplayComplete,
    true
  );
});

test("resume replay does not advance the replay watermark before a phone ack", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-6",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-6",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {},
    },
  });

  const initialReplayWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    initialReplayWireMessages.push(message);
    return true;
  });

  const { serverHello, transcriptBytes } = finishHandshake({
    secureTransport,
    sessionId: "session-6",
    macDeviceId: "mac-6",
    phoneDeviceId: "phone-6",
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP,
    lastAppliedBridgeOutboundSeq: 0,
    skipResumeState: true,
  });

  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "response-6", result: { ok: true } }),
    () => {
      throw new Error("expected bound sender to stay attached after secureReady");
    }
  );

  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "resumeState",
      sessionId: "session-6",
      keyEpoch: serverHello.keyEpoch,
      lastAppliedBridgeOutboundSeq: 0,
      bridgeReplayEpoch: serverHello.bridgeReplayEpoch,
    }),
    {
      sendControlMessage() {},
      onApplicationMessage() {},
    }
  );

  const sharedSecret = diffieHellman({
    privateKey: createPrivateKey({
      key: {
        crv: "X25519",
        d: base64ToBase64Url(phoneEphemeral.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneEphemeral.publicKey),
      },
      format: "jwk",
    }),
    publicKey: createPublicKey({
      key: {
        crv: "X25519",
        kty: "OKP",
        x: base64ToBase64Url(serverHello.macEphemeralPublicKey),
      },
      format: "jwk",
    }),
  });
  const salt = createHash("sha256").update(transcriptBytes).digest();
  const infoPrefix = `remodex-e2ee-v1|session-6|mac-6|phone-6|${serverHello.keyEpoch}`;
  const macToPhoneKey = Buffer.from(
    hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${infoPrefix}|macToPhone`, "utf8"), 32)
  );

  assert.equal(initialReplayWireMessages.length, 1);

  const reboundWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    reboundWireMessages.push(message);
    return true;
  });

  assert.equal(reboundWireMessages.length, 1);
  const reboundEnvelope = JSON.parse(reboundWireMessages[0]);
  const reboundPayload = decryptEnvelope(reboundEnvelope, macToPhoneKey);
  assert.equal(reboundPayload.bridgeOutboundSeq, 1);
  assert.equal(reboundPayload.payloadText, JSON.stringify({ id: "response-6", result: { ok: true } }));
});

test("resume replay resets overlapping sequence numbers from a previous bridge epoch", () => {
  const macIdentity = createOkpKeyPair("ed25519");
  const phoneIdentity = createOkpKeyPair("ed25519");
  const phoneEphemeral = createOkpKeyPair("x25519");
  const secureTransport = createTestBridgeSecureTransport({
    sessionId: "session-7",
    relayUrl: "wss://relay.example/relay",
    deviceState: {
      macDeviceId: "mac-7",
      macIdentityPrivateKey: macIdentity.privateKey,
      macIdentityPublicKey: macIdentity.publicKey,
      trustedPhones: {
        "phone-7": phoneIdentity.publicKey,
      },
    },
  });

  const replayWireMessages = [];
  secureTransport.bindLiveSendWireMessage((message) => {
    replayWireMessages.push(message);
    return true;
  });

  const { serverHello, transcriptBytes } = finishHandshake({
    secureTransport,
    sessionId: "session-7",
    macDeviceId: "mac-7",
    phoneDeviceId: "phone-7",
    macIdentity,
    phoneIdentity,
    phoneEphemeral,
    handshakeMode: HANDSHAKE_MODE_TRUSTED_RECONNECT,
    lastAppliedBridgeOutboundSeq: 0,
    skipResumeState: true,
  });

  secureTransport.queueOutboundApplicationMessage(
    JSON.stringify({ id: "initialize", result: { ok: true } }),
    () => {
      throw new Error("expected buffered initialize response to wait for resumeState");
    }
  );

  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "resumeState",
      sessionId: "session-7",
      keyEpoch: serverHello.keyEpoch,
      lastAppliedBridgeOutboundSeq: 1,
      bridgeReplayEpoch: "previous-bridge-process",
    }),
    {
      sendControlMessage() {},
      onApplicationMessage() {},
    }
  );

  const macToPhoneKey = deriveMacToPhoneKey({
    sessionId: "session-7",
    macDeviceId: "mac-7",
    phoneDeviceId: "phone-7",
    phoneEphemeral,
    serverHello,
    transcriptBytes,
  });
  assert.equal(replayWireMessages.length, 2);
  const resetEnvelope = JSON.parse(replayWireMessages[0]);
  const resetPayload = decryptEnvelope(resetEnvelope, macToPhoneKey);
  const resetMessage = JSON.parse(resetPayload.payloadText);
  assert.equal(resetPayload.bridgeOutboundSeq, undefined);
  assert.equal(resetMessage.method, "remodex/bufferedReplay/reset");
  assert.deepEqual(resetMessage.params, {
    remodexBufferedReplayReset: true,
    resetBridgeOutboundSeqTo: 0,
    bridgeReplayEpoch: serverHello.bridgeReplayEpoch,
  });

  const outboundEnvelope = JSON.parse(replayWireMessages[1]);
  const outboundPayload = decryptEnvelope(outboundEnvelope, macToPhoneKey);
  assert.equal(resetEnvelope.counter < outboundEnvelope.counter, true);
  assert.equal(outboundPayload.bridgeOutboundSeq, 1);
  assert.equal(outboundPayload.payloadText, JSON.stringify({ id: "initialize", result: { ok: true } }));
});

function finishHandshake({
  secureTransport,
  sessionId,
  macDeviceId,
  phoneDeviceId,
  macIdentity,
  phoneIdentity,
  phoneEphemeral,
  handshakeMode,
  lastAppliedBridgeOutboundSeq,
  skipResumeState = false,
  beforeAuth,
  expectedAuthError,
}) {
  const controlMessages = [];
  const applicationMessages = [];
  const clientNonce = Buffer.alloc(32, 7);

  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "clientHello",
      protocolVersion: SECURE_PROTOCOL_VERSION,
      sessionId,
      handshakeMode,
      phoneDeviceId,
      phoneIdentityPublicKey: phoneIdentity.publicKey,
      phoneEphemeralPublicKey: phoneEphemeral.publicKey,
      clientNonce: clientNonce.toString("base64"),
    }),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage(message) {
        applicationMessages.push(message);
      },
    }
  );

  const serverHello = controlMessages.find((message) => message.kind === "serverHello");
  assert.ok(serverHello, "expected serverHello");

  const transcriptBytes = buildTranscriptBytes({
    sessionId,
    protocolVersion: SECURE_PROTOCOL_VERSION,
    handshakeMode,
    keyEpoch: serverHello.keyEpoch,
    macDeviceId,
    phoneDeviceId,
    macIdentityPublicKey: macIdentity.publicKey,
    phoneIdentityPublicKey: phoneIdentity.publicKey,
    macEphemeralPublicKey: serverHello.macEphemeralPublicKey,
    phoneEphemeralPublicKey: phoneEphemeral.publicKey,
    clientNonce,
    serverNonce: Buffer.from(serverHello.serverNonce, "base64"),
    expiresAtForTranscript: serverHello.expiresAtForTranscript,
  });
  const phoneAuthTranscript = Buffer.concat([
    transcriptBytes,
    encodeLengthPrefixedUTF8("client-auth"),
  ]);
  const phoneSignature = sign(
    null,
    phoneAuthTranscript,
    createPrivateKey({
      key: {
        crv: "Ed25519",
        d: base64ToBase64Url(phoneIdentity.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneIdentity.publicKey),
      },
      format: "jwk",
    })
  );

  beforeAuth?.();
  secureTransport.handleIncomingWireMessage(
    JSON.stringify({
      kind: "clientAuth",
      sessionId,
      phoneDeviceId,
      keyEpoch: serverHello.keyEpoch,
      phoneSignature: phoneSignature.toString("base64"),
    }),
    {
      sendControlMessage(message) {
        controlMessages.push(message);
      },
      onApplicationMessage(message) {
        applicationMessages.push(message);
      },
    }
  );

  if (expectedAuthError) {
    assert.equal(controlMessages.at(-1)?.kind, "secureError");
    assert.equal(controlMessages.at(-1)?.code, expectedAuthError);
    return;
  }

  const secureReady = controlMessages.find((message) => message.kind === "secureReady");
  assert.ok(secureReady, "expected secureReady");

  if (!skipResumeState) {
    secureTransport.handleIncomingWireMessage(
      JSON.stringify({
        kind: "resumeState",
        sessionId,
        keyEpoch: serverHello.keyEpoch,
        lastAppliedBridgeOutboundSeq,
        bridgeReplayEpoch: serverHello.bridgeReplayEpoch,
      }),
      {
        sendControlMessage(message) {
          controlMessages.push(message);
        },
        onApplicationMessage(message) {
          applicationMessages.push(message);
        },
      }
    );
  }

  return { applicationMessages, controlMessages, serverHello, transcriptBytes };
}

function createOkpKeyPair(type) {
  const { privateKey, publicKey } = generateKeyPairSync(type);
  const privateJwk = privateKey.export({ format: "jwk" });
  const publicJwk = publicKey.export({ format: "jwk" });
  return {
    privateKey: base64UrlToBase64(privateJwk.d),
    publicKey: base64UrlToBase64(publicJwk.x),
  };
}

function buildTranscriptBytes({
  sessionId,
  protocolVersion,
  handshakeMode,
  keyEpoch,
  macDeviceId,
  phoneDeviceId,
  macIdentityPublicKey,
  phoneIdentityPublicKey,
  macEphemeralPublicKey,
  phoneEphemeralPublicKey,
  clientNonce,
  serverNonce,
  expiresAtForTranscript,
}) {
  return Buffer.concat([
    encodeLengthPrefixedUTF8("remodex-e2ee-v1"),
    encodeLengthPrefixedUTF8(sessionId),
    encodeLengthPrefixedUTF8(String(protocolVersion)),
    encodeLengthPrefixedUTF8(handshakeMode),
    encodeLengthPrefixedUTF8(String(keyEpoch)),
    encodeLengthPrefixedUTF8(macDeviceId),
    encodeLengthPrefixedUTF8(phoneDeviceId),
    encodeLengthPrefixedBuffer(Buffer.from(macIdentityPublicKey, "base64")),
    encodeLengthPrefixedBuffer(Buffer.from(phoneIdentityPublicKey, "base64")),
    encodeLengthPrefixedBuffer(Buffer.from(macEphemeralPublicKey, "base64")),
    encodeLengthPrefixedBuffer(Buffer.from(phoneEphemeralPublicKey, "base64")),
    encodeLengthPrefixedBuffer(clientNonce),
    encodeLengthPrefixedBuffer(serverNonce),
    encodeLengthPrefixedUTF8(String(expiresAtForTranscript)),
  ]);
}

function encodeLengthPrefixedUTF8(value) {
  return encodeLengthPrefixedBuffer(Buffer.from(value, "utf8"));
}

function encodeLengthPrefixedBuffer(buffer) {
  const length = Buffer.allocUnsafe(4);
  length.writeUInt32BE(buffer.length, 0);
  return Buffer.concat([length, buffer]);
}

function encryptEnvelope(payloadObject, key, sender, counter, sessionId, keyEpoch) {
  const nonce = nonceForDirection(sender, counter);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  const ciphertext = Buffer.concat([
    cipher.update(Buffer.from(JSON.stringify(payloadObject), "utf8")),
    cipher.final(),
  ]);
  return {
    kind: "encryptedEnvelope",
    v: 1,
    sessionId,
    keyEpoch,
    sender,
    counter,
    ciphertext: ciphertext.toString("base64"),
    tag: cipher.getAuthTag().toString("base64"),
  };
}

function decryptEnvelope(envelope, key) {
  const nonce = nonceForDirection(envelope.sender, envelope.counter);
  const decipher = createDecipheriv("aes-256-gcm", key, nonce);
  decipher.setAuthTag(Buffer.from(envelope.tag, "base64"));
  const plaintext = Buffer.concat([
    decipher.update(Buffer.from(envelope.ciphertext, "base64")),
    decipher.final(),
  ]);
  return JSON.parse(plaintext.toString("utf8"));
}

function deriveMacToPhoneKey({
  sessionId,
  macDeviceId,
  phoneDeviceId,
  phoneEphemeral,
  serverHello,
  transcriptBytes,
}) {
  const sharedSecret = diffieHellman({
    privateKey: createPrivateKey({
      key: {
        crv: "X25519",
        d: base64ToBase64Url(phoneEphemeral.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneEphemeral.publicKey),
      },
      format: "jwk",
    }),
    publicKey: createPublicKey({
      key: {
        crv: "X25519",
        kty: "OKP",
        x: base64ToBase64Url(serverHello.macEphemeralPublicKey),
      },
      format: "jwk",
    }),
  });
  const salt = createHash("sha256").update(transcriptBytes).digest();
  const infoPrefix = `remodex-e2ee-v1|${sessionId}|${macDeviceId}|${phoneDeviceId}|${serverHello.keyEpoch}`;
  return Buffer.from(
    hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${infoPrefix}|macToPhone`, "utf8"), 32)
  );
}

function deriveRouteKeys({ phoneEphemeral, serverHello, transcriptBytes, macDeviceId, phoneDeviceId }) {
  const sharedSecret = diffieHellman({
    privateKey: createPrivateKey({
      key: {
        crv: "X25519",
        d: base64ToBase64Url(phoneEphemeral.privateKey),
        kty: "OKP",
        x: base64ToBase64Url(phoneEphemeral.publicKey),
      },
      format: "jwk",
    }),
    publicKey: createPublicKey({
      key: { crv: "X25519", kty: "OKP", x: base64ToBase64Url(serverHello.macEphemeralPublicKey) },
      format: "jwk",
    }),
  });
  const salt = createHash("sha256").update(transcriptBytes).digest();
  const prefix = `remodex-e2ee-v1|${ROUTE_ALIAS}|${macDeviceId}|${phoneDeviceId}|${serverHello.keyEpoch}`;
  return {
    phoneToMacKey: Buffer.from(hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${prefix}|phoneToMac`), 32)),
    macToPhoneKey: Buffer.from(hkdfSync("sha256", sharedSecret, salt, Buffer.from(`${prefix}|macToPhone`), 32)),
  };
}

function base64UrlToBase64(value) {
  const padded = `${value}${"=".repeat((4 - (value.length % 4 || 4)) % 4)}`;
  return padded.replace(/-/g, "+").replace(/_/g, "/");
}

function base64ToBase64Url(value) {
  return value.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

test("a local-only transport cannot mint or accept legacy QR pairing", () => {
  const transport = createTestBridgeSecureTransport({
    sessionId: "home-test", relayUrl: null, deviceState: {trustedPhones: {}},
  });
  assert.throws(() => transport.createPairingPayload(), /advertised relay/);
  const replies = [];
  transport.handleIncomingWireMessage(JSON.stringify({
    kind: "clientHello", protocolVersion: SECURE_PROTOCOL_VERSION, sessionId: "home-test",
    handshakeMode: HANDSHAKE_MODE_QR_BOOTSTRAP, phoneDeviceId: "phone",
    phoneIdentityPublicKey: "test", phoneEphemeralPublicKey: "test", clientNonce: "test",
  }), {sendControlMessage: reply => replies.push(reply)});
  assert.equal(replies[0].code, "pairing_expired");
});
