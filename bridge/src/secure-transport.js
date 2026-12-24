// Modified by Michael Tyson for Outpost.
// FILE: secure-transport.js
// Purpose: Owns the bridge-side E2EE handshake, envelope crypto, and reconnect catch-up buffer.
// Layer: CLI helper
// Exports: createBridgeSecureTransport, SECURE_PROTOCOL_VERSION, PAIRING_QR_VERSION
// Depends on: crypto, ./secure-device-state

const {
  createCipheriv,
  createDecipheriv,
  createHash,
  createPrivateKey,
  createPublicKey,
  diffieHellman,
  generateKeyPairSync,
  hkdfSync,
  randomBytes,
  sign,
  verify,
} = require("crypto");
const {
  getTrustedPhonePublicKey,
  writeBridgeDeviceState,
  rememberTrustedPhone,
} = require("./secure-device-state");
const {
  ROUTE_PROTOCOL_VERSION,
  createRouteProof,
  decodeExactBase64,
  isUUID,
} = require("./route-wire");

const PAIRING_QR_VERSION = 2;
const SECURE_PROTOCOL_VERSION = 2;
const HANDSHAKE_TAG = "remodex-e2ee-v1";
const HANDSHAKE_MODE_QR_BOOTSTRAP = "qr_bootstrap";
const HANDSHAKE_MODE_TRUSTED_RECONNECT = "trusted_reconnect";
const SECURE_SENDER_MAC = "mac";
const SECURE_SENDER_IPHONE = "iphone";
const MAX_PAIRING_AGE_MS = 5 * 60 * 1000;
const MAX_BRIDGE_OUTBOUND_MESSAGES = 500;
const MAX_BRIDGE_OUTBOUND_BYTES = 10 * 1024 * 1024;
const ROUTE_CANDIDATE_LIFETIME_MS = 10 * 1000;

function createBridgeSecureTransport({
  sessionId,
  relayUrl,
  deviceState,
  displayName = "",
  onTrustedPhoneUpdate = null,
  onSecureSessionReady = null,
  persistTrustedPhone = true,
  pairingWindow = null,
  managedAccess = null,
  terminalWritable = null,
}) {
  let currentDeviceState = deviceState;
  const bridgeDisplayName = normalizeNonEmptyString(displayName);
  let pendingHandshake = null;
  let activeSession = null;
  const routeCandidates = new Map();
  let provisionalRoute = null;
  let liveSendWireMessage = null;
  let wireGeneration = 0;
  // Tracks the highest bridge seq the phone has definitely acked, so replay
  // decisions never depend on best-effort local socket writes.
  let lastRelayedBridgeOutboundSeq = 0;
  let currentPairingExpiresAt = relayUrl ? Date.now() + MAX_PAIRING_AGE_MS : 0;
  let nextKeyEpoch = 1;
  // Sequence numbers restart at 1 with each bridge process. Namespace them so
  // a phone never mistakes new-process seq 1 for old-process seq 1.
  let bridgeReplayEpoch = randomBytes(16).toString("hex");
  let nextBridgeOutboundSeq = 1;
  let outboundBufferBytes = 0;
  const outboundBuffer = [];

  function createPairingPayload() {
    if (!relayUrl) throw new Error("Legacy pairing requires an advertised relay endpoint.");
    currentPairingExpiresAt = Date.now() + MAX_PAIRING_AGE_MS;
    return {
      v: PAIRING_QR_VERSION,
      relay: relayUrl,
      sessionId,
      macDeviceId: currentDeviceState.macDeviceId,
      macIdentityPublicKey: currentDeviceState.macIdentityPublicKey,
      expiresAt: currentPairingExpiresAt,
      displayName: bridgeDisplayName,
    };
  }

  function handleIncomingWireMessage(rawMessage, { sendControlMessage, onApplicationMessage }) {
    const parsed = safeParseJSON(rawMessage);
    if (!parsed || typeof parsed !== "object") {
      return false;
    }

    const kind = normalizeNonEmptyString(parsed.kind);
    if (!kind) {
      if (parsed.method || parsed.id != null) {
        sendControlMessage(createSecureError({
          code: "update_required",
          message: "This bridge requires the latest Outpost iPhone app for secure pairing.",
        }));
        return true;
      }
      return false;
    }

    switch (kind) {
    case "clientHello":
      handleClientHello(parsed, sendControlMessage);
      return true;
    case "clientAuth":
      handleClientAuth(parsed, sendControlMessage);
      return true;
    case "resumeState":
      if (activeSession?.route) {
        return true;
      }
      handleResumeState(parsed);
      return true;
    case "encryptedEnvelope":
      return handleEncryptedEnvelope(parsed, sendControlMessage, onApplicationMessage);
    default:
      return false;
    }
  }

  function queueOutboundApplicationMessage(payloadText, sendWireMessage) {
    const normalizedPayload = normalizeNonEmptyString(payloadText);
    if (!normalizedPayload) {
      return;
    }

    const bufferEntry = retainOutbound(normalizedPayload);
    const liveSessionSender = activeSession?.sendWireMessage;
    const effectiveSendWireMessage = typeof liveSessionSender === "function"
      ? liveSessionSender
      : sendWireMessage;
    if (activeSession?.isResumed && typeof effectiveSendWireMessage === "function") {
      sendBufferedEntry(bufferEntry, effectiveSendWireMessage);
    }
  }

  // Capture the authenticated recipient before asynchronous negotiation. Never
  // deliver an old answer to a replacement phone or retain it for replay.
  function liveVoiceSender() {
    const generation = wireGeneration;
    const recipient = activeSession;
    const wire = recipient?.sendWireMessage;
    return message => {
      if (generation !== wireGeneration || !recipient?.isResumed || activeSession !== recipient ||
          typeof wire !== "function" || recipient.sendWireMessage !== wire) return false;
      const payloadText = JSON.stringify(message);
      // A missed live message must still occupy its sequence on resume.
      const { bridgeOutboundSeq } = retainOutbound('{"method":"outpost/voice/expired","params":{}}');
      return sendBufferedEntry({ bridgeOutboundSeq, payloadText }, wire);
    };
  }

  function retainOutbound(payloadText) {
    const entry = { bridgeOutboundSeq: nextBridgeOutboundSeq++, payloadText, sizeBytes: Buffer.byteLength(payloadText) };
    outboundBuffer.push(entry);
    outboundBufferBytes += entry.sizeBytes;
    trimOutboundBuffer();
    return entry;
  }

  function isSecureChannelReady() {
    return Boolean(activeSession?.isResumed);
  }

  function handleClientHello(message, sendControlMessage) {
    handleClientHelloForContext(message, sendControlMessage, {
      wireSessionId: sessionId,
      route: null,
    });
  }

  function handleClientHelloForContext(message, sendControlMessage, wireContext) {
    const protocolVersion = Number(message.protocolVersion);
    const incomingSessionId = normalizeNonEmptyString(message.sessionId);
    const handshakeMode = normalizeNonEmptyString(message.handshakeMode);
    const phoneDeviceId = normalizeNonEmptyString(message.phoneDeviceId);
    const phoneIdentityPublicKey = normalizeNonEmptyString(message.phoneIdentityPublicKey);
    const phoneEphemeralPublicKey = normalizeNonEmptyString(message.phoneEphemeralPublicKey);
    const clientNonceBase64 = normalizeNonEmptyString(message.clientNonce);

    if (protocolVersion !== SECURE_PROTOCOL_VERSION || incomingSessionId !== wireContext.wireSessionId) {
      sendControlMessage(createSecureError({
        code: "update_required",
        message: "The bridge and iPhone are not using the same secure transport version.",
      }));
      return;
    }

    if (!phoneDeviceId || !phoneIdentityPublicKey || !phoneEphemeralPublicKey || !clientNonceBase64) {
      sendControlMessage(createSecureError({
        code: "invalid_client_hello",
        message: "The iPhone handshake is missing required secure fields.",
      }));
      return;
    }

    if (handshakeMode !== HANDSHAKE_MODE_QR_BOOTSTRAP && handshakeMode !== HANDSHAKE_MODE_TRUSTED_RECONNECT) {
      sendControlMessage(createSecureError({
        code: "invalid_handshake_mode",
        message: "The iPhone requested an unknown secure pairing mode.",
      }));
      return;
    }

    const homeEnrollment = wireContext.route && !relayUrl && pairingWindow
      && handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP;
    const invitationExpiry = homeEnrollment ? pairingWindow.expiry(message.invitationId) : null;
    if (wireContext.route && handshakeMode !== HANDSHAKE_MODE_TRUSTED_RECONNECT && !homeEnrollment) {
      sendControlMessage(createSecureError({
        code: "invalid_handshake_mode",
        message: "Route candidates require a trusted reconnect.",
      }));
      return;
    }

    if (handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP
      && Date.now() >= (homeEnrollment ? invitationExpiry ?? 0 : currentPairingExpiresAt)) {
      sendControlMessage(createSecureError({
        code: "pairing_expired",
        message: "The pairing QR code has expired. Generate a new QR code from the bridge.",
      }));
      return;
    }

    const trustedPhonePublicKey = getTrustedPhonePublicKey(currentDeviceState, phoneDeviceId);
    if (handshakeMode === HANDSHAKE_MODE_TRUSTED_RECONNECT) {
      if (!trustedPhonePublicKey) {
        sendControlMessage(createSecureError({
          code: "phone_not_trusted",
          message: "This iPhone is not trusted by the current bridge session. Scan a fresh QR code to pair again.",
        }));
        return;
      }
      if (trustedPhonePublicKey !== phoneIdentityPublicKey) {
        sendControlMessage(createSecureError({
          code: "phone_identity_changed",
          message: "The trusted iPhone identity does not match this reconnect attempt.",
        }));
        return;
      }
    }

    const clientNonce = base64ToBuffer(clientNonceBase64);
    if (!clientNonce || clientNonce.length === 0) {
      sendControlMessage(createSecureError({
        code: "invalid_client_nonce",
        message: "The iPhone secure nonce could not be decoded.",
      }));
      return;
    }

    const ephemeral = generateKeyPairSync("x25519");
    const privateJwk = ephemeral.privateKey.export({ format: "jwk" });
    const publicJwk = ephemeral.publicKey.export({ format: "jwk" });
    const serverNonce = randomBytes(32);
    const keyEpoch = nextKeyEpoch;
    const expiresAtForTranscript = handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP
      ? invitationExpiry ?? currentPairingExpiresAt
      : 0;
    const transcriptBytes = buildTranscriptBytes({
      sessionId: wireContext.wireSessionId,
      protocolVersion,
      handshakeMode,
      keyEpoch,
      macDeviceId: currentDeviceState.macDeviceId,
      phoneDeviceId,
      macIdentityPublicKey: currentDeviceState.macIdentityPublicKey,
      phoneIdentityPublicKey,
      macEphemeralPublicKey: base64UrlToBase64(publicJwk.x),
      phoneEphemeralPublicKey,
      clientNonce,
      serverNonce,
      expiresAtForTranscript,
    });
    const macSignature = signTranscript(
      currentDeviceState.macIdentityPrivateKey,
      currentDeviceState.macIdentityPublicKey,
      transcriptBytes
    );
    debugSecureLog(
      `serverHello mode=${handshakeMode} session=${shortId(wireContext.wireSessionId)} keyEpoch=${keyEpoch} `
      + `mac=${shortId(currentDeviceState.macDeviceId)} phone=${shortId(phoneDeviceId)} `
      + `macKey=${shortFingerprint(currentDeviceState.macIdentityPublicKey)} `
      + `phoneKey=${shortFingerprint(phoneIdentityPublicKey)} `
      + `transcript=${transcriptDigest(transcriptBytes)}`
    );

    pendingHandshake = {
      sessionId: wireContext.wireSessionId,
      route: wireContext.route,
      invitationId: homeEnrollment ? message.invitationId : null,
      replayEpoch: handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP && !homeEnrollment
        ? randomBytes(16).toString("hex") : bridgeReplayEpoch,
      handshakeMode,
      keyEpoch,
      phoneDeviceId,
      phoneIdentityPublicKey,
      phoneEphemeralPublicKey,
      macEphemeralPrivateKey: base64UrlToBase64(privateJwk.d),
      macEphemeralPublicKey: base64UrlToBase64(publicJwk.x),
      transcriptBytes,
      expiresAtForTranscript,
    };

    sendControlMessage({
      kind: "serverHello",
      protocolVersion: SECURE_PROTOCOL_VERSION,
      sessionId: wireContext.wireSessionId,
      handshakeMode,
      macDeviceId: currentDeviceState.macDeviceId,
      macIdentityPublicKey: currentDeviceState.macIdentityPublicKey,
      macEphemeralPublicKey: pendingHandshake.macEphemeralPublicKey,
      serverNonce: serverNonce.toString("base64"),
      keyEpoch,
      bridgeReplayEpoch: pendingHandshake.replayEpoch,
      expiresAtForTranscript,
      macSignature,
      clientNonce: clientNonceBase64,
      displayName: bridgeDisplayName,
    });
  }

  function handleClientAuth(message, sendControlMessage) {
    if (!pendingHandshake) {
      sendControlMessage(createSecureError({
        code: "unexpected_client_auth",
        message: "The bridge did not have a pending secure handshake to finalize.",
      }));
      return;
    }

    const incomingSessionId = normalizeNonEmptyString(message.sessionId);
    const phoneDeviceId = normalizeNonEmptyString(message.phoneDeviceId);
    const keyEpoch = Number(message.keyEpoch);
    const phoneSignature = normalizeNonEmptyString(message.phoneSignature);
    if (
      incomingSessionId !== pendingHandshake.sessionId
      || phoneDeviceId !== pendingHandshake.phoneDeviceId
      || keyEpoch !== pendingHandshake.keyEpoch
      || !phoneSignature
    ) {
      pendingHandshake = null;
      sendControlMessage(createSecureError({
        code: "invalid_client_auth",
        message: "The secure client authentication payload was invalid.",
      }));
      return;
    }

    if (pendingHandshake.handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP
      && Date.now() >= pendingHandshake.expiresAtForTranscript) {
      pendingHandshake = null;
      sendControlMessage(createSecureError({
        code: "pairing_expired",
        message: "The pairing QR code has expired. Generate a new QR code from the bridge.",
      }));
      return;
    }

    const clientAuthTranscript = Buffer.concat([
      pendingHandshake.transcriptBytes,
      encodeLengthPrefixedUTF8("client-auth"),
    ]);
    const phoneVerified = verifyTranscript(
      pendingHandshake.phoneIdentityPublicKey,
      clientAuthTranscript,
      phoneSignature
    );
    if (!phoneVerified) {
      pendingHandshake = null;
      sendControlMessage(createSecureError({
        code: "invalid_phone_signature",
        message: "The iPhone secure signature could not be verified.",
      }));
      return;
    }

    let sharedSecret;
    try {
      sharedSecret = diffieHellman({
        privateKey: createPrivateKey({
          key: {
            crv: "X25519",
            d: base64ToBase64Url(pendingHandshake.macEphemeralPrivateKey),
            kty: "OKP",
            x: base64ToBase64Url(pendingHandshake.macEphemeralPublicKey),
          },
          format: "jwk",
        }),
        publicKey: createPublicKey({
          key: {
            crv: "X25519",
            kty: "OKP",
            x: base64ToBase64Url(pendingHandshake.phoneEphemeralPublicKey),
          },
          format: "jwk",
        }),
      });
    } catch {
      pendingHandshake = null;
      sendControlMessage(createSecureError({
        code: "invalid_phone_ephemeral_key",
        message: "The iPhone secure key could not be used. Try connecting again.",
      }));
      return;
    }
    const salt = createHash("sha256").update(pendingHandshake.transcriptBytes).digest();
    const infoPrefix = [
      HANDSHAKE_TAG,
      pendingHandshake.sessionId,
      currentDeviceState.macDeviceId,
      pendingHandshake.phoneDeviceId,
      String(pendingHandshake.keyEpoch),
    ].join("|");

    const completedSession = {
      sessionId: pendingHandshake.sessionId,
      keyEpoch: pendingHandshake.keyEpoch,
      phoneDeviceId: pendingHandshake.phoneDeviceId,
      phoneIdentityPublicKey: pendingHandshake.phoneIdentityPublicKey,
      phoneToMacKey: deriveAesKey(sharedSecret, salt, `${infoPrefix}|phoneToMac`),
      macToPhoneKey: deriveAesKey(sharedSecret, salt, `${infoPrefix}|macToPhone`),
      lastInboundCounter: -1,
      nextOutboundCounter: 0,
      isResumed: false,
      sendWireMessage: liveSendWireMessage,
      firstOutboundSeq: nextBridgeOutboundSeq,
      route: pendingHandshake.route,
    };

    if (pendingHandshake.invitationId) {
      const { invitationId, transcriptBytes } = pendingHandshake;
      if (!pairingWindow.authorize(invitationId, transcriptBytes, message.invitationProof)) {
        pendingHandshake = null;
        sendControlMessage(createSecureError({code: "invalid_invitation", message: "Scan the current pairing code."}));
        return;
      }
      const candidate = routeCandidates.get(completedSession.sessionId);
      pendingHandshake = null;
      if (!candidate) return;
      // Keep incumbent keys and replay state live until the new phone confirms
      // receipt with its candidate-specific session keys.
      const challenge = randomBytes(32).toString("base64");
      candidate.enrollment = { session: completedSession, invitationId, challenge };
      sendControlMessage(encryptEnvelopePayload({
        routeControl: { kind: "enrollmentChallenge", v: 1, alias: candidate.alias, challenge },
      }, completedSession.macToPhoneKey, SECURE_SENDER_MAC, completedSession.nextOutboundCounter++,
      candidate.alias, completedSession.keyEpoch));
      return;
    }
    nextKeyEpoch = pendingHandshake.keyEpoch + 1;
    if (!pendingHandshake.route && (
      pendingHandshake.handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP
      || getTrustedPhonePublicKey(currentDeviceState, pendingHandshake.phoneDeviceId)
    )) {
      // Lock the trusted phone identity so later reconnects can be verified cleanly.
      if (pendingHandshake.handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP) managedAccess?.revokeTerminal?.();
      const previousTrustedPhonePublicKey = getTrustedPhonePublicKey(
        currentDeviceState,
        pendingHandshake.phoneDeviceId
      );
      currentDeviceState = rememberTrustedPhone(
        currentDeviceState,
        pendingHandshake.phoneDeviceId,
        pendingHandshake.phoneIdentityPublicKey,
        { persist: persistTrustedPhone }
      );
      if (previousTrustedPhonePublicKey !== pendingHandshake.phoneIdentityPublicKey) {
        onTrustedPhoneUpdate?.(currentDeviceState, {
          phoneDeviceId: pendingHandshake.phoneDeviceId,
          phoneIdentityPublicKey: pendingHandshake.phoneIdentityPublicKey,
        });
      }
    }
    if (pendingHandshake.handshakeMode === HANDSHAKE_MODE_QR_BOOTSTRAP) {
      resetOutboundReplayState(pendingHandshake.replayEpoch);
      completedSession.firstOutboundSeq = nextBridgeOutboundSeq;
    }

    const completedHandshakeMode = pendingHandshake.handshakeMode;
    const completedRoute = pendingHandshake.route;
    pendingHandshake = null;
    if (completedRoute) {
      completedSession.handshakeMode = completedHandshakeMode;
      provisionalRoute = completedSession;
      sendControlMessage({
        kind: "routePromote",
        alias: completedRoute.alias,
        registration: completedRoute.registration,
        owner: completedRoute.owner,
      });
      return;
    }
    activeSession?.terminal?.close();
    activeSession = completedSession;
    onSecureSessionReady?.({
      phoneDeviceId: activeSession.phoneDeviceId,
      handshakeMode: completedHandshakeMode,
      keyEpoch: activeSession.keyEpoch,
    });
    sendControlMessage({
      kind: "secureReady",
      sessionId: activeSession.sessionId,
      keyEpoch: activeSession.keyEpoch,
      macDeviceId: currentDeviceState.macDeviceId,
    });
  }

  function handleResumeState(message) {
    if (!activeSession) {
      return;
    }

    const incomingSessionId = normalizeNonEmptyString(message.sessionId);
    const keyEpoch = Number(message.keyEpoch);
    if (incomingSessionId !== activeSession.sessionId || keyEpoch !== activeSession.keyEpoch) {
      return;
    }

    const lastAppliedBridgeOutboundSeq = Number(message.lastAppliedBridgeOutboundSeq) || 0;
    const phoneReplayEpoch = normalizeNonEmptyString(message.bridgeReplayEpoch);
    let effectiveReplayCursor = lastAppliedBridgeOutboundSeq;
    activeSession.isResumed = true;
    if (phoneReplayEpoch !== bridgeReplayEpoch || lastAppliedBridgeOutboundSeq >= nextBridgeOutboundSeq) {
      // Sequence numbers are process-local. A trusted phone can reconnect after
      // the bridge restarted with any cursor from the previous process; the
      // explicit epoch catches overlap that numeric comparison cannot detect.
      effectiveReplayCursor = Math.max(0, activeSession.firstOutboundSeq - 1);
      sendBufferedReplayResetMarker(
        activeSession.sendWireMessage,
        effectiveReplayCursor,
        bridgeReplayEpoch
      );
    }
    lastRelayedBridgeOutboundSeq = effectiveReplayCursor;
    let missingEntries = replayableOutboundEntries(effectiveReplayCursor, {
      includeCurrentSessionEntries: true,
    });
    const replayGap = bufferedReplayGapAfter(effectiveReplayCursor);
    if (replayGap) {
      // A partial historical tail is worse than no replay: item-scoped maps no
      // longer exist after relaunch, so applying it can bind deltas/artifacts to
      // unrelated rows. Tell the phone to advance past the discarded history;
      // canonical thread history will rebuild it deterministically.
      sendBufferedReplayGapMarker(activeSession.sendWireMessage, replayGap);
      sendBufferedReplayCompleteMarker(activeSession.sendWireMessage);
      missingEntries = missingEntries.filter((entry) => (
        entry.bridgeOutboundSeq > replayGap.lastDiscardedBridgeOutboundSeq
      ));
    }
    let replayedHistoricalBacklog = false;
    for (const entry of missingEntries) {
      const outboundEntry = replayTaggedEntryIfHistorical(entry);
      if (!sendBufferedEntry(outboundEntry, activeSession.sendWireMessage)) {
        return;
      }
      if (outboundEntry !== entry) {
        replayedHistoricalBacklog = true;
      }
    }
    if (replayedHistoricalBacklog) {
      sendBufferedReplayCompleteMarker(activeSession.sendWireMessage);
    }
  }

  function handleEncryptedEnvelope(message, sendControlMessage, onApplicationMessage) {
    if (!activeSession) {
      sendControlMessage(createSecureError({
        code: "secure_channel_unavailable",
        message: "The secure channel is not ready yet on the bridge.",
      }));
      return true;
    }

    const incomingSessionId = normalizeNonEmptyString(message.sessionId);
    const keyEpoch = Number(message.keyEpoch);
    const sender = normalizeNonEmptyString(message.sender);
    const counter = Number(message.counter);
    if (
      incomingSessionId !== activeSession.sessionId
      || keyEpoch !== activeSession.keyEpoch
      || sender !== SECURE_SENDER_IPHONE
      || !Number.isInteger(counter)
      || counter <= activeSession.lastInboundCounter
    ) {
      sendControlMessage(createSecureError({
        code: "invalid_envelope",
        message: "The bridge rejected an invalid or replayed secure envelope.",
      }));
      return true;
    }

    const plaintextBuffer = decryptEnvelopeBuffer(message, activeSession.phoneToMacKey, SECURE_SENDER_IPHONE, counter);
    if (!plaintextBuffer) {
      sendControlMessage(createSecureError({
        code: "decrypt_failed",
        message: "The bridge could not decrypt the iPhone secure payload.",
      }));
      return true;
    }

    activeSession.lastInboundCounter = counter;
    const payloadObject = safeParseJSON(plaintextBuffer.toString("utf8"));
    if (payloadObject && Object.hasOwn(payloadObject, "terminal")) {
      if (plaintextBuffer.length <= 32768 && Object.keys(payloadObject).length === 1) {
        activeSession.terminal?.receive(payloadObject.terminal);
      }
      return true;
    }
    if (payloadObject?.routeControl && payloadObject.payloadText == null) {
      return handleAuthenticatedControl(payloadObject.routeControl, sendControlMessage);
    }
    if (activeSession.route && (!activeSession.isResumed || payloadObject?.routeControl != null)) return true;
    const payloadText = normalizeNonEmptyString(payloadObject?.payloadText);
    if (!payloadText) {
      sendControlMessage(createSecureError({
        code: "invalid_payload",
        message: "The secure payload did not contain a usable application message.",
      }));
      return true;
    }

    onApplicationMessage(payloadText);
    return true;
  }

  function handleAuthenticatedControl(control, sendControlMessage) {
    const kind = normalizeNonEmptyString(control?.kind);
    if (kind === "connectionCheck" && control.v === 1 && activeSession?.isResumed && managedAccess) {
      managedAccess.acknowledge(activeSession.sessionId, control);
      return true;
    }
    if (kind === "echo") {
      const challenge = decodeExactBase64(control.challenge, 32);
      if (!challenge || Number(control.v) !== ROUTE_PROTOCOL_VERSION) {
        sendEncryptedControl(createSecureError({ code: "invalid_echo", message: "Invalid authenticated echo." }));
        return true;
      }
      sendEncryptedControl({
        kind: "echoReply",
        v: ROUTE_PROTOCOL_VERSION,
        challenge: control.challenge,
      });
      return true;
    }
    if (kind === "routeResume" && activeSession?.route) {
      handleRouteResume(control);
      return true;
    }
    sendEncryptedControl(createSecureError({
      code: "invalid_secure_control",
      message: "The bridge rejected an unexpected authenticated control.",
    }));
    return true;
  }

  function sendEncryptedControl(routeControl) {
    if (!activeSession || typeof activeSession.sendWireMessage !== "function") {
      return false;
    }
    const envelope = encryptEnvelopePayload(
      { routeControl },
      activeSession.macToPhoneKey,
      SECURE_SENDER_MAC,
      activeSession.nextOutboundCounter,
      activeSession.sessionId,
      activeSession.keyEpoch
    );
    activeSession.nextOutboundCounter += 1;
    return activeSession.sendWireMessage(JSON.stringify(envelope)) !== false;
  }

  function openTerminal(session) {
    if (!managedAccess?.terminalPermission || !terminalWritable || session !== activeSession) return;
    const socket = managedAccess.terminalSocket(session.route.alias);
    if (!socket) return;
    const {phoneDeviceId, phoneIdentityPublicKey} = session;
    const {macDeviceId, macIdentityPublicKey} = currentDeviceState;
    const channel = require("./terminal-channel").terminalChannel({
      identity:{macDeviceId, macIdentityPublicKey, phoneDeviceId, phoneIdentityPublicKey},
      access:managedAccess,
      ownsRoute:() => session === activeSession && socket.readyState === socket.OPEN &&
        managedAccess.terminalSocket(session.route.alias) === socket,
      writable:() => terminalWritable() && socket.readyState === socket.OPEN && socket.bufferedAmount < 65536,
      send(terminal) {
        if (activeSession !== session || session.terminal !== channel) return false;
        const ready = terminal.op === "ready" && !terminal.requestID;
        if (ready && session.terminalAnnounced) terminal = {...terminal, op:"reset"};
        const envelope = encryptEnvelopePayload({terminal}, session.macToPhoneKey, SECURE_SENDER_MAC,
          session.nextOutboundCounter++, session.sessionId, session.keyEpoch);
        const sent = session.sendWireMessage(JSON.stringify(envelope)) !== false;
        if (sent && ready) session.terminalAnnounced = true;
        return sent;
      },
      failed() {
        if (session !== activeSession || session.terminal !== channel) return;
        session.terminal = null;
        // Recover only the terminal channel. Never interrupt conversation traffic.
        const retry = setTimeout(() => {
          if (session === activeSession && !session.terminal) openTerminal(session);
        }, 1000);
        retry.unref();
      },
    });
    const disconnect = () => channel.close();
    socket.once("close", disconnect);
    channel.signal.addEventListener("abort", () => socket.off("close", disconnect), {once:true});
    session.terminal = channel;
    channel.start();
  }

  function handleRouteResume(control) {
    const route = activeSession.route;
    const cursor = Number(control.lastAppliedBridgeOutboundSeq);
    const tupleMatches = Number(control.v) === ROUTE_PROTOCOL_VERSION
      && control.alias === route.alias
      && control.registration === route.registration
      && control.verifiedOwner === route.verifiedOwner
      && control.owner === route.owner
      && control.challenge === route.challenge
      && Number(control.keyEpoch) === activeSession.keyEpoch
      && control.readyEpoch === bridgeReplayEpoch
      && Number.isSafeInteger(cursor)
      && cursor >= 0;
    if (!tupleMatches || route.resumeAccepted) {
      sendEncryptedControl(createSecureError({ code: "invalid_route_resume", message: "Invalid or repeated route resume." }));
      return;
    }
    route.resumeAccepted = true;
    const phoneEpoch = normalizeNonEmptyString(control.bridgeReplayEpoch);
    const reset = phoneEpoch !== bridgeReplayEpoch || cursor >= nextBridgeOutboundSeq;
    const effectiveReplayCursor = reset ? Math.max(0, activeSession.firstOutboundSeq - 1) : cursor;
    activeSession.isResumed = true;
    lastRelayedBridgeOutboundSeq = effectiveReplayCursor;
    const acknowledged = sendEncryptedControl({
      kind: "routeResumed",
      // Include the committed endpoint in the same authenticated acknowledgement
      // as trust, even if the connection drops before the next control frame.
      profile: control.connectionVersion === 1 ? managedAccess?.committedProfile() : undefined,
      v: ROUTE_PROTOCOL_VERSION,
      alias: route.alias,
      registration: route.registration,
      verifiedOwner: route.verifiedOwner,
      owner: route.owner,
      challenge: route.challenge,
      keyEpoch: activeSession.keyEpoch,
      bridgeReplayEpoch,
      effectiveReplayCursor,
      replayDisposition: reset ? "reset" : bufferedReplayGapAfter(cursor) ? "gap" : "continue",
    });
    if (control.connectionVersion === 1 && managedAccess) {
      const resumed = activeSession;
      managedAccess.resume(route.alias, message => activeSession === resumed && sendEncryptedControl(message));
    }
    const resetSent = !reset || sendBufferedReplayResetMarker(
      activeSession.sendWireMessage, effectiveReplayCursor, bridgeReplayEpoch);
    const replayed = replayBufferedOutboundMessages();
    if (acknowledged && resetSent && replayed && control.terminalVersion === 1) {
      openTerminal(activeSession);
    }
  }

  function handleRouteControl(message, send) {
    if (!message || typeof message !== "object" || typeof send !== "function") {
      return false;
    }
    if (message.kind === "routeRejected") {
      if (!isUUID(message.alias)) return false;
      routeCandidates.delete(message.alias);
      if (provisionalRoute?.route?.alias === message.alias) provisionalRoute = null;
      return true;
    }
    if (message.kind === "routePromoted") {
      return handleRoutePromoted(message);
    }
    if (message.kind !== "routeCandidate"
      || !isUUID(message.alias)
      || !isUUID(message.registration)
      || !isUUID(message.owner)
      || !message.frame
      || typeof message.frame !== "object") {
      return false;
    }
    const { alias, registration, owner, frame } = message;
    for (const [id, route] of routeCandidates) {
      if (id !== alias && Date.now() - route.createdAt >= ROUTE_CANDIDATE_LIFETIME_MS) routeCandidates.delete(id);
    }
    let candidate = routeCandidates.get(alias);
    if (candidate && Date.now() - candidate.createdAt >= ROUTE_CANDIDATE_LIFETIME_MS) {
      routeCandidates.delete(alias);
      if (provisionalRoute?.route?.alias === alias) provisionalRoute = null;
      candidate = null;
    }
    if (candidate && (candidate.registration !== registration || candidate.owner !== owner)) {
      return true;
    }
    if (provisionalRoute && Date.now() - provisionalRoute.route.createdAt >= ROUTE_CANDIDATE_LIFETIME_MS) {
      provisionalRoute = null;
    }
    if (provisionalRoute?.route.alias === alias) return true;
    if (managedAccess && message.path !== "lan" && message.path !== "vpn") return true;
    if (managedAccess && message.path === "vpn" && frame.kind !== "probe"
        && (managedAccess.isChanging() || !managedAccess.remote())) return true;
    if (candidate?.enrollment) {
      if (frame.kind === "encryptedEnvelope" && !provisionalRoute) {
        confirmEnrollment(candidate, frame, send);
      }
      return true;
    }
    if (frame.kind === "probe") {
      if (candidate?.handshake) return true;
      const proof = Number(frame.v) === ROUTE_PROTOCOL_VERSION
        ? createRouteProof({ ...frame, alias, registration, owner }, currentDeviceState)
        : null;
      if (!proof) return true;
      managedAccess?.probe(message.path, frame.challenge, frame.changeID);
      candidate = { alias, registration, owner, path: message.path, challenge: frame.challenge, createdAt: Date.now() };
      routeCandidates.set(alias, candidate);
      send({ kind: "routeReply", alias, frame: proof });
      return true;
    }
    if (!candidate) return true;
    if (frame.kind === "clientHello") {
      if (candidate.handshake || !decodeExactBase64(frame.clientNonce, 32)
        || !decodeExactBase64(frame.phoneIdentityPublicKey, 32)
        || !decodeExactBase64(frame.phoneEphemeralPublicKey, 32)) {
        return true;
      }
      const replies = [];
      const legacyPending = pendingHandshake;
      pendingHandshake = null;
      handleClientHelloForContext(frame, (reply) => replies.push(reply), {
        wireSessionId: alias,
        route: { ...candidate, verifiedOwner: candidate.owner },
      });
      candidate.handshake = pendingHandshake;
      pendingHandshake = legacyPending;
      for (const reply of replies) send({ kind: "routeReply", alias, frame: reply });
      return true;
    }
    if (frame.kind === "clientAuth" && candidate.handshake && !provisionalRoute) {
      const legacyPending = pendingHandshake;
      pendingHandshake = candidate.handshake;
      candidate.handshake = null;
      handleClientAuth(frame, (reply) => {
        if (reply.kind === "routePromote") send(reply);
        else send({ kind: "routeReply", alias, frame: reply });
      });
      candidate.handshake = pendingHandshake;
      pendingHandshake = legacyPending;
      return true;
    }
    return true;
  }

  function confirmEnrollment(candidate, frame, send) {
    const { alias, registration, owner } = candidate;
    const { session, invitationId, challenge } = candidate.enrollment;
    if (frame.sessionId !== alias || frame.keyEpoch !== session.keyEpoch ||
        frame.sender !== SECURE_SENDER_IPHONE || frame.counter !== 0 || !decodeExactBase64(frame.tag, 16)) return;
    const plaintext = decryptEnvelopeBuffer(frame, session.phoneToMacKey, SECURE_SENDER_IPHONE, 0);
    const ack = plaintext && safeParseJSON(plaintext.toString("utf8"))?.routeControl;
    if (ack?.kind !== "enrollmentReady" || ack.v !== 1 || ack.alias !== alias || ack.challenge !== challenge) return;
    routeCandidates.delete(alias);
    if (!pairingWindow.expiry(invitationId)) {
      send({kind: "routeReply", alias, frame: createSecureError({
        code: "invalid_invitation", message: "Scan the current pairing code.",
      })});
      return;
    }
    const { phoneDeviceId, phoneIdentityPublicKey } = session;
    try {
      const replacingVPN = managedAccess?.remote() && Object.keys(currentDeviceState.trustedPhones).length > 0;
      if (replacingVPN && candidate.path !== "lan") throw new Error("Replace on Wi-Fi");
      // Fence the old peer in the same atomic write as the new identity. Even
      // a crash before profile cleanup must not reopen that listener.
      managedAccess?.revokeTerminal?.();
      const state = replacingVPN
        ? {...currentDeviceState, revokedVPNRevision: managedAccess.revision()} : currentDeviceState;
      currentDeviceState = rememberTrustedPhone(state, phoneDeviceId, phoneIdentityPublicKey,
        {persist: persistTrustedPhone});
    } catch {
      send({kind: "routeReply", alias, frame: createSecureError({
        code: "pairing_save_failed", message: "Could not save pairing on the Mac.",
      })});
      return;
    }
    pairingWindow.consume(invitationId);
    if (managedAccess?.remote() && currentDeviceState.revokedVPNRevision >= managedAccess.revision()) {
      managedAccess.retirePeer();
    }
    activeSession?.terminal?.close();
    activeSession = null;
    pendingHandshake = null;
    routeCandidates.clear();
    resetOutboundReplayState();
    session.firstOutboundSeq = nextBridgeOutboundSeq;
    session.lastInboundCounter = 0;
    session.handshakeMode = HANDSHAKE_MODE_QR_BOOTSTRAP;
    nextKeyEpoch = session.keyEpoch + 1;
    provisionalRoute = session;
    onTrustedPhoneUpdate?.(currentDeviceState, {phoneDeviceId, phoneIdentityPublicKey});
    send({kind: "routePromote", alias, registration, owner});
  }

  function handleRoutePromoted(message) {
    if (!isUUID(message.alias) || !isUUID(message.registration) || !isUUID(message.owner)) return false;
    const route = provisionalRoute?.route;
    if (!route || message.alias !== route.alias || message.registration !== route.registration) return true;
    route.owner = message.owner;
    route.resumeAccepted = false;
    activeSession?.terminal?.close();
    activeSession = provisionalRoute;
    provisionalRoute = null;
    routeCandidates.clear();
    activeSession.sendWireMessage = liveSendWireMessage;
    onSecureSessionReady?.({
      phoneDeviceId: activeSession.phoneDeviceId,
      handshakeMode: activeSession.handshakeMode,
      keyEpoch: activeSession.keyEpoch,
      route: true,
    });
    sendEncryptedControl({
      kind: "routeReady",
      v: ROUTE_PROTOCOL_VERSION,
      alias: route.alias,
      registration: route.registration,
      verifiedOwner: route.verifiedOwner,
      owner: route.owner,
      challenge: route.challenge,
      keyEpoch: activeSession.keyEpoch,
      bridgeReplayEpoch,
    });
    return true;
  }

  function revokePhone() {
    if (!managedAccess) return false;
    managedAccess.revokeTerminal?.();
    const state = {...currentDeviceState, trustedPhones: {}, revokedVPNRevision: managedAccess.revision()};
    if (persistTrustedPhone) writeBridgeDeviceState(state);
    currentDeviceState = state;
    pairingWindow.invalidate();
    pendingHandshake = null;
    activeSession?.terminal?.close();
    activeSession = null;
    cancelRoutes();
    resetOutboundReplayState();
    managedAccess.retirePeer();
    onTrustedPhoneUpdate?.(state);
    return true;
  }

  function cancelRoutes() {
    routeCandidates.clear();
    provisionalRoute = null;
    activeSession?.terminal?.close();
    if (activeSession?.route) activeSession = null;
  }

  function isRouteSession() {
    return Boolean(activeSession?.route);
  }

  function bindLiveSendWireMessage(sendWireMessage) {
    wireGeneration += 1;
    liveSendWireMessage = sendWireMessage;
    if (activeSession) {
      activeSession.sendWireMessage = sendWireMessage;
      replayBufferedOutboundMessages();
    }
  }

  function trimOutboundBuffer() {
    let removeCount = 0;
    let removedBytes = 0;
    while (
      (outboundBuffer.length - removeCount) > MAX_BRIDGE_OUTBOUND_MESSAGES
      || (outboundBufferBytes - removedBytes) > MAX_BRIDGE_OUTBOUND_BYTES
    ) {
      const entry = outboundBuffer[removeCount];
      if (!entry) {
        break;
      }
      removedBytes += entry.sizeBytes;
      removeCount += 1;
    }
    if (removeCount > 0) {
      outboundBuffer.splice(0, removeCount);
      outboundBufferBytes = Math.max(0, outboundBufferBytes - removedBytes);
    }
  }

  // Starts each fresh QR bootstrap with a clean catch-up window for the single trusted phone.
  function resetOutboundReplayState(epoch = randomBytes(16).toString("hex")) {
    bridgeReplayEpoch = epoch;
    outboundBuffer.length = 0;
    outboundBufferBytes = 0;
    lastRelayedBridgeOutboundSeq = 0;
    nextBridgeOutboundSeq = 1;
  }

  function sendBufferedEntry(entry, sendWireMessage) {
    if (!activeSession?.isResumed || typeof sendWireMessage !== "function") {
      return false;
    }

    const envelope = encryptEnvelopePayload(
      {
        bridgeOutboundSeq: entry.bridgeOutboundSeq,
        payloadText: entry.payloadText,
      },
      activeSession.macToPhoneKey,
      SECURE_SENDER_MAC,
      activeSession.nextOutboundCounter,
      activeSession.sessionId,
      activeSession.keyEpoch
    );
    activeSession.nextOutboundCounter += 1;
    return sendWireMessage(JSON.stringify(envelope)) !== false;
  }

  function replayableOutboundEntries(
    lastAppliedBridgeOutboundSeq,
    { includeCurrentSessionEntries = false } = {}
  ) {
    return outboundBuffer.filter((entry) => {
      if (entry.bridgeOutboundSeq > lastAppliedBridgeOutboundSeq) {
        return true;
      }

      // Stale cursors from a previous Mac/session must not suppress responses
      // produced after this secure channel became active, including initialize.
      return includeCurrentSessionEntries
        && activeSession
        && entry.bridgeOutboundSeq >= activeSession.firstOutboundSeq;
    });
  }

  // Replays from the last phone ack instead of local socket writes, so a relay
  // flap cannot make the bridge skip output the phone never actually received.
  function replayBufferedOutboundMessages() {
    if (!activeSession?.isResumed || typeof activeSession.sendWireMessage !== "function") {
      return;
    }

    let sent = true;
    let replayEntries = replayableOutboundEntries(lastRelayedBridgeOutboundSeq);
    const replayGap = bufferedReplayGapAfter(lastRelayedBridgeOutboundSeq);
    if (replayGap) {
      sent = sendBufferedReplayGapMarker(activeSession.sendWireMessage, replayGap);
      sent = sendBufferedReplayCompleteMarker(activeSession.sendWireMessage) && sent;
      replayEntries = replayEntries.filter((entry) => (
        entry.bridgeOutboundSeq > replayGap.lastDiscardedBridgeOutboundSeq
      ));
    }

    let replayedHistoricalBacklog = false;
    for (const entry of replayEntries) {
      const outboundEntry = replayTaggedEntryIfHistorical(entry);
      if (!sendBufferedEntry(outboundEntry, activeSession.sendWireMessage)) {
        return;
      }
      if (outboundEntry !== entry) {
        replayedHistoricalBacklog = true;
      }
    }
    if (replayedHistoricalBacklog) {
      sent = sendBufferedReplayCompleteMarker(activeSession.sendWireMessage) && sent;
    }
    return sent;
  }

  function bufferedReplayGapAfter(lastAppliedBridgeOutboundSeq) {
    const firstUnappliedEntry = outboundBuffer.find((entry) => (
      entry.bridgeOutboundSeq > lastAppliedBridgeOutboundSeq
    ));
    if (!firstUnappliedEntry
      || firstUnappliedEntry.bridgeOutboundSeq <= lastAppliedBridgeOutboundSeq + 1) {
      return null;
    }

    const lastAvailableBridgeOutboundSeq = outboundBuffer[outboundBuffer.length - 1]?.bridgeOutboundSeq
      || firstUnappliedEntry.bridgeOutboundSeq;
    const historicalBoundary = (activeSession?.firstOutboundSeq || firstUnappliedEntry.bridgeOutboundSeq) - 1;
    const lastDiscardedBridgeOutboundSeq = firstUnappliedEntry.bridgeOutboundSeq <= historicalBoundary
      ? historicalBoundary
      : lastAvailableBridgeOutboundSeq;
    return {
      expectedBridgeOutboundSeq: lastAppliedBridgeOutboundSeq + 1,
      firstAvailableBridgeOutboundSeq: firstUnappliedEntry.bridgeOutboundSeq,
      lastDiscardedBridgeOutboundSeq: Math.max(lastAppliedBridgeOutboundSeq, lastDiscardedBridgeOutboundSeq),
    };
  }

  function sendBufferedReplayGapMarker(sendWireMessage, replayGap) {
    if (!activeSession?.isResumed || typeof sendWireMessage !== "function" || !replayGap) {
      return;
    }

    const envelope = encryptEnvelopePayload(
      {
        payloadText: JSON.stringify({
          method: "remodex/bufferedReplay/gap",
          params: {
            remodexBufferedReplayGap: true,
            ...replayGap,
          },
        }),
      },
      activeSession.macToPhoneKey,
      SECURE_SENDER_MAC,
      activeSession.nextOutboundCounter,
      activeSession.sessionId,
      activeSession.keyEpoch
    );
    activeSession.nextOutboundCounter += 1;
    return sendWireMessage(JSON.stringify(envelope)) !== false;
  }

  function sendBufferedReplayResetMarker(
    sendWireMessage,
    resetBridgeOutboundSeqTo,
    replayEpoch
  ) {
    if (!activeSession?.isResumed || typeof sendWireMessage !== "function") {
      return;
    }

    const envelope = encryptEnvelopePayload(
      {
        payloadText: JSON.stringify({
          method: "remodex/bufferedReplay/reset",
          params: {
            remodexBufferedReplayReset: true,
            resetBridgeOutboundSeqTo,
            bridgeReplayEpoch: replayEpoch,
          },
        }),
      },
      activeSession.macToPhoneKey,
      SECURE_SENDER_MAC,
      activeSession.nextOutboundCounter,
      activeSession.sessionId,
      activeSession.keyEpoch
    );
    activeSession.nextOutboundCounter += 1;
    return sendWireMessage(JSON.stringify(envelope)) !== false;
  }

  // Closes a replayed-backlog burst deterministically: the phone batches tagged
  // catch-up events and settles its timeline once on this marker instead of
  // waiting out a debounce. Sent transiently (no bridgeOutboundSeq, never
  // buffered) so it cannot occupy replay-buffer space or be replayed itself.
  function sendBufferedReplayCompleteMarker(sendWireMessage) {
    if (!activeSession?.isResumed || typeof sendWireMessage !== "function") {
      return;
    }

    const envelope = encryptEnvelopePayload(
      {
        payloadText: JSON.stringify({
          method: "remodex/bufferedReplay/completed",
          params: { remodexBufferedReplayComplete: true },
        }),
      },
      activeSession.macToPhoneKey,
      SECURE_SENDER_MAC,
      activeSession.nextOutboundCounter,
      activeSession.sessionId,
      activeSession.keyEpoch
    );
    activeSession.nextOutboundCounter += 1;
    return sendWireMessage(JSON.stringify(envelope)) !== false;
  }

  // Only prior secure-session backlog is catch-up history; same-session retries
  // may be the phone's first delivery of a still-live turn.
  function replayTaggedEntryIfHistorical(entry) {
    if (
      !activeSession
      || entry.bridgeOutboundSeq >= activeSession.firstOutboundSeq
    ) {
      return entry;
    }

    return replayTaggedEntry(entry);
  }

  // Marks replayed notifications so the phone applies them as catch-up content
  // instead of live activity; replay must never revive running/streaming UI.
  // RPC responses (id-bearing) and non-object params pass through untouched.
  function replayTaggedEntry(entry) {
    const parsed = safeParseJSON(entry.payloadText);
    if (
      !parsed
      || typeof parsed.method !== "string"
      || parsed.id !== undefined
      || !parsed.params
      || typeof parsed.params !== "object"
      || Array.isArray(parsed.params)
    ) {
      return entry;
    }

    parsed.params.remodexReplayedEvent = true;
    return {
      bridgeOutboundSeq: entry.bridgeOutboundSeq,
      payloadText: JSON.stringify(parsed),
      sizeBytes: entry.sizeBytes,
    };
  }

  return {
    PAIRING_QR_VERSION,
    SECURE_PROTOCOL_VERSION,
    bindLiveSendWireMessage,
    cancelRoutes,
    createPairingPayload,
    handleIncomingWireMessage,
    handleRouteControl,
    isRouteSession,
    revokePhone,
    isSecureChannelReady,
    liveVoiceSender,
    queueOutboundApplicationMessage,
  };
}

function debugSecureLog(message) {
  console.log(`[outpost][secure] ${message}`);
}

function shortId(value) {
  const normalized = normalizeNonEmptyString(value);
  return normalized ? createHash("sha256").update(normalized).digest("hex").slice(0, 8) : "none";
}

function shortFingerprint(publicKeyBase64) {
  const bytes = base64ToBuffer(publicKeyBase64);
  if (!bytes || bytes.length === 0) {
    return "invalid";
  }
  return createHash("sha256").update(bytes).digest("hex").slice(0, 12);
}

function transcriptDigest(transcriptBytes) {
  return createHash("sha256").update(transcriptBytes).digest("hex").slice(0, 16);
}

function encryptEnvelopePayload(payloadObject, key, sender, counter, sessionId, keyEpoch) {
  const nonce = nonceForDirection(sender, counter);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  const ciphertext = Buffer.concat([
    cipher.update(Buffer.from(JSON.stringify(payloadObject), "utf8")),
    cipher.final(),
  ]);
  const tag = cipher.getAuthTag();

  return {
    kind: "encryptedEnvelope",
    v: SECURE_PROTOCOL_VERSION,
    sessionId,
    keyEpoch,
    sender,
    counter,
    ciphertext: ciphertext.toString("base64"),
    tag: tag.toString("base64"),
  };
}

function decryptEnvelopeBuffer(envelope, key, sender, counter) {
  try {
    const nonce = nonceForDirection(sender, counter);
    const decipher = createDecipheriv("aes-256-gcm", key, nonce);
    decipher.setAuthTag(base64ToBuffer(envelope.tag));
    return Buffer.concat([
      decipher.update(base64ToBuffer(envelope.ciphertext)),
      decipher.final(),
    ]);
  } catch {
    return null;
  }
}

function deriveAesKey(sharedSecret, salt, infoLabel) {
  return Buffer.from(hkdfSync("sha256", sharedSecret, salt, Buffer.from(infoLabel, "utf8"), 32));
}

function signTranscript(privateKeyBase64, publicKeyBase64, transcriptBytes) {
  const signature = sign(
    null,
    transcriptBytes,
    createPrivateKey({
      key: {
        crv: "Ed25519",
        d: base64ToBase64Url(privateKeyBase64),
        kty: "OKP",
        x: base64ToBase64Url(publicKeyBase64),
      },
      format: "jwk",
    })
  );
  return signature.toString("base64");
}

function verifyTranscript(publicKeyBase64, transcriptBytes, signatureBase64) {
  try {
    return verify(
      null,
      transcriptBytes,
      createPublicKey({
        key: {
          crv: "Ed25519",
          kty: "OKP",
          x: base64ToBase64Url(publicKeyBase64),
        },
        format: "jwk",
      }),
      base64ToBuffer(signatureBase64)
    );
  } catch {
    return false;
  }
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
    encodeLengthPrefixedUTF8(HANDSHAKE_TAG),
    encodeLengthPrefixedUTF8(sessionId),
    encodeLengthPrefixedUTF8(String(protocolVersion)),
    encodeLengthPrefixedUTF8(handshakeMode),
    encodeLengthPrefixedUTF8(String(keyEpoch)),
    encodeLengthPrefixedUTF8(macDeviceId),
    encodeLengthPrefixedUTF8(phoneDeviceId),
    encodeLengthPrefixedBuffer(base64ToBuffer(macIdentityPublicKey)),
    encodeLengthPrefixedBuffer(base64ToBuffer(phoneIdentityPublicKey)),
    encodeLengthPrefixedBuffer(base64ToBuffer(macEphemeralPublicKey)),
    encodeLengthPrefixedBuffer(base64ToBuffer(phoneEphemeralPublicKey)),
    encodeLengthPrefixedBuffer(clientNonce),
    encodeLengthPrefixedBuffer(serverNonce),
    encodeLengthPrefixedUTF8(String(expiresAtForTranscript)),
  ]);
}

function encodeLengthPrefixedUTF8(value) {
  return encodeLengthPrefixedBuffer(Buffer.from(String(value), "utf8"));
}

function encodeLengthPrefixedBuffer(buffer) {
  const lengthBuffer = Buffer.allocUnsafe(4);
  lengthBuffer.writeUInt32BE(buffer.length, 0);
  return Buffer.concat([lengthBuffer, buffer]);
}

function nonceForDirection(sender, counter) {
  const nonce = Buffer.alloc(12, 0);
  nonce.writeUInt8(sender === SECURE_SENDER_MAC ? 1 : 2, 0);
  let value = BigInt(counter);
  for (let index = 11; index >= 1; index -= 1) {
    nonce[index] = Number(value & 0xffn);
    value >>= 8n;
  }
  return nonce;
}

function createSecureError({ code, message }) {
  return {
    kind: "secureError",
    code,
    message,
  };
}

function normalizeNonEmptyString(value) {
  if (typeof value !== "string") {
    return "";
  }
  return value.trim();
}

function safeParseJSON(value) {
  if (typeof value !== "string") {
    return null;
  }

  try {
    return JSON.parse(value);
  } catch {
    return null;
  }
}

function base64ToBuffer(value) {
  try {
    return Buffer.from(value, "base64");
  } catch {
    return null;
  }
}

function base64UrlToBase64(value) {
  const padded = `${value}${"=".repeat((4 - (value.length % 4 || 4)) % 4)}`;
  return padded.replace(/-/g, "+").replace(/_/g, "/");
}

function base64ToBase64Url(value) {
  return value.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

module.exports = {
  HANDSHAKE_MODE_QR_BOOTSTRAP,
  HANDSHAKE_MODE_TRUSTED_RECONNECT,
  PAIRING_QR_VERSION,
  SECURE_PROTOCOL_VERSION,
  createBridgeSecureTransport,
  nonceForDirection,
};
