# Native Codex voice mode in Outpost

Experimental implementation • iPhone and Mac companion

## Implementation status

Voice is available by default in connected Codex chats and new drafts. It uses the shared Mac daemon, a pinned WebRTC 159 iOS framework and inline controls. The bridge exposes version 1 through `outpost/voice/status`. It accepts `start`, `keepAlive` and `stop` under the same prefix. The phone receives an `answer` only after a successful daemon RPC, a matching native session ID and an SDP answer. The bridge renews a 25-second lease on heartbeats every eight seconds. Replayed frames contain a sequence marker instead of signalling. A thread-only daemon error can belong to a competing caller, so the bridge waits for definitive closure or timeout. No custom captions are rendered.

A direct smoke check of the bridge voice module against daemon 0.180.0 obtained an answer and ended a disposable session without microphone input. It bypassed pairing and used a test attachment check. Physical-device audio, competing Desktop sessions, native delegation, durable history and paired reconnection remain release checks. The sections below give the design and acceptance criteria.

Let the user speak with Codex in the thread they are reading, hear Codex respond, follow delegated work and return to text without losing their place. Codex owns conversation, recognition, speech, interruption, context, agent delegation and history. Keep existing dictation independent. No separate API key, transcription loop, synthesized readout or second agent.

## Evidence and boundaries

The local Codex app-server 0.180.0 experimental schema and a live test on one account establish the following.

- A V3 WebRTC offer through the shared daemon returned started and SDP notifications. A receive-only peer connected, opened the `oai-events` data channel, observed `session.started` and received RTP. Stop was acknowledged. WebSocket required API-key auth.
- The test used an ephemeral thread with startup context disabled. Text append produced `session.context.appended`. Neither audio packets nor that event proves spoken exchange, agent delegation, persistence or account voice selection.
- Sample envelopes survived selected bridge normalization and sanitization helpers. Actual paired routing, concurrent Desktop ownership and reconnect delivery remain unverified. This plan targets the native daemon contract. Parity with the Desktop client's private configuration is unknown.

Implement the shipping path directly. Resolve the following uncertainties in integration tests of that code. Start audio only after the user requests voice and grants microphone permission.

## 1. Define the session boundary

Add a main-actor `CodexVoiceSession` owned by `CodexService`, independent of SwiftUI view lifetime. Allow one call per app. Bind it to the current Mac, connection generation, durable Codex thread and unique attempt. Inject signalling, media and a clock for testing. Keep account, route and thread identity out of logs.

- Offer Voice in the composer alongside the existing dictation action in `TurnView` and `ComposerBottomBar`. Give each a distinct accessibility label. Preserve the draft, attachments and scroll position. For a new chat, create a normal durable thread through existing project and runtime selection before starting voice. Never submit the draft implicitly.
- In `NewChatDraftView`, split thread creation and terminal promotion from `sendDraft()`. Confirm permission first. In deferred worktree mode explicitly label that starting voice creates the worktree. Preserve the chosen base branch. Transfer the unsent draft once and begin negotiation only after navigation settles. If negotiation fails, retain the created thread and worktree for retry. Test cancellation before and after creation.
- Require a connected, experimental-capable Codex runtime and a loaded thread. Reuse existing resume and handoff rules. Block during relocation, unresolved handoff, dictation or another call. Exclude OpenCode. Allow ongoing work only when the shared daemon can attach without stealing ownership. Never interrupt a turn to obtain access.
- On first use explain that microphone audio goes directly to OpenAI and Codex can use thread and workspace context. Request microphone permission before creating a call. Update `NSMicrophoneUsageDescription` in `Outpost/BuildSupport/Outpost-Info.plist` to distinguish local dictation from sending voice audio to OpenAI. Show the disclosure even for users who already granted dictation access. Provide Settings recovery. No extra speech-recognition permission. Preserve existing approval and sandbox choices.
- Use the account's configured voice. Leave account settings untouched. Voice enumeration alone is insufficient evidence of access. Cache definitive unsupported-method or version failures only for this runtime connection. Distinguish network, permission, auth, busy and unsupported states. Keep text available.

## 2. Integrate the daemon contract

Require a versioned Outpost bridge capability before offering Voice. Use a bridge-local begin/end envelope with a fresh attempt token bound to the authenticated phone, connection and thread. Strip Outpost metadata before invoking the native RPCs below. Wrap returned signalling with that token for iOS. Keep it in memory only. Reject mismatched, retired and duplicate requests without invoking Codex twice. An older companion should show an update hint. No additional voice service runs on the Mac.

Add `CodexService+Realtime.swift` around `sendRequest` in `CodexService+Transport.swift`. Route typed notifications in `CodexService+Incoming.swift` after replay classification and before ordinary timeline projection. Install listeners before dispatch. Tolerate unknown fields and events. Regenerate and compare the installed daemon's experimental schema when implementing.

| Direction | Contract | Client action |
| --- | --- | --- |
| Request | `thread/realtime/start` | Send the loaded thread ID, version v3, audio output and WebRTC offer below. Keep native context, handoff, instructions, model and voice defaults. |
| Notification | `thread/realtime/started` | Check version. Keep any reported session identity in memory. An empty RPC result only acknowledges dispatch. |
| Notification | `thread/realtime/sdp` | Apply one remote answer to the waiting peer. Handle answer, started and RPC result arriving in any order. |
| Notification | `thread/realtime/error`, `thread/realtime/closed` | Terminate locally and surface a safe reason, including asynchronous failures after RPC success. |
| Request | `thread/realtime/stop` | Send only the thread ID for a session we own. Await bounded settlement independently of immediate media shutdown. |

```json
{
  "threadId": "<current thread>",
  "version": "v3",
  "outputModality": "audio",
  "transport": { "type": "webrtc", "sdp": "<local offer>" }
}
```

Use normal turn and item events for coding activity, approvals and durable messages. Do not submit transcripts as turns or manually forward agent results. Treat realtime captions as transient, with one verified source and item-based delta assembly. Drop them on close. Reconcile through normal thread history after completion and on reconnect. The daemon's `thread/realtime/list` queries thread events and cannot establish active call ownership.

## 3. Ship a duplex WebRTC client

Link a pinned, reviewed WebRTC XCFramework via Swift Package Manager to the iOS app target only. Verify provenance, checksum, licensing, privacy manifest, device and simulator slices, minimum OS, signing and archive size before merging. Isolate the dependency behind `VoicePeer`. Keep media and delegate work off the main actor and serialize peer mutations.

- Configure a single audio transceiver for send and receive and an ordered reliable `oai-events` channel before making the offer. No video. Use the SDK's Opus negotiation and voice processing. Gather ICE candidates into the local description before dispatch because the tested contract has no trickle RPC. Avoid third-party ICE services.
- Coordinate the SDK audio session with `VoiceInputCoordinator`. Use play-and-record voice chat, Bluetooth headset support and speaker default without overriding a selected headset. Release recording, playout, audio focus, callbacks, channel and peer on every exit. Test route loss and prevent unexpected private audio on speaker.
- Keep capture disabled during negotiation. Activate it only after permission, ownership, successful start, remote answer, peer connection, open channel and native session readiness. Accept readiness events arriving early. Mute must stop outbound microphone content while preserving playback. Verify actual capture and system microphone indicator behaviour on device.
- Decode only verified native event types. Observe session closure and errors on both paths. Leave turn detection, barge-in and response handoff to Codex. Do not infer agent execution from audio or issue a turn interrupt on speech.

## 4. Make lifecycle and ownership safe

Use idle → preparing → negotiating → live → ending → idle, with a recoverable error presentation. Mute is independent. Initially bound negotiation to 30 seconds and stop to 5 seconds. Measure on cellular and VPN. Cancel timers on transition. Make teardown idempotent.

Separate view cancellation from RPC settlement. In `CodexService+Transport.swift`, cancellation removes pending continuations and realtime calls currently bypass mutation tracking. Retain a bounded service task after dispatch, use `onDispatch` to distinguish unsent requests from uncertain writes, and check route owner, generation and attempt at actual send time. Prevent route promotion across an outstanding voice mutation. Keep voice requests out of interrupted-reply recovery across connections. Fail queued writes explicitly on invalidation.

The daemon's SDP, closed and stop messages are thread-scoped. A local attempt ID fences local callbacks only. Before enabling the first call, verify daemon ordering, exclusivity, duplicate-start semantics, notification fan-out and disconnect cleanup with two clients. Never start over another client's call. Never stop an ambiguous owner. Require a reliable ownership boundary or disable the affected scenario.

- Ignore replayed signalling, stale callbacks, wrong threads and duplicate answers. Serialize starts and stops per thread. After cancellation during start, drain the pending result and stop only a confirmed owned session. After ambiguous timeout or loss, keep retries blocked until ownership and stale delivery are resolved. Never replay a start or send a delayed stop on a replacement connection.
- End immediately on user hangup, background or lock, interruption, connection loss, Mac change, thread switch, peer failure or revoked permission. Close local media even without a working bridge. Do not auto-resume microphone capture. A temporary inactive permission prompt must not trigger a second start.
- Keep the call alive when the user collapses the panel within the same thread. Show a persistent live or muted indicator and End button. Present ordinary approvals above the panel with existing controls. Hangup leaves delegated work running. Keep Stop Task separate.

## 5. Protect ownership and signalling in the bridge

Intercept the local voice envelopes before generic RPC forwarding in `bridge/src/bridge.js`. Apply existing handoff and relocation guards. In `desktop-ipc-action-follower.js`, a projected Desktop resume can succeed without local daemon attachment. Require positive evidence of a loaded thread on the target daemon and safe exclusive control. Reject mirror-only, pending and unknown owners immediately. Do not queue mutations for a future owner. Guard raw realtime mutations against bypassing this check.

Maintain a per-thread reservation from before dispatch through definitive close. Forward only attributable events to the initiating phone. Filter unrelated realtime broadcasts before ordinary delivery. Test whether a dedicated daemon connection per call is needed to isolate events and scope disconnect cleanup. A bridge token alone cannot distinguish two untagged daemon broadcasts. If the daemon cannot guarantee attribution, refuse that configuration. On phone loss, release only confirmed owned calls through the original daemon connection. Preserve ordinary Desktop turns and approvals.

Trace both directions through `bridge/src/bridge.js`, the shared daemon transport, encrypted delivery, replay buffers and iOS receive path. Exercise direct and routed connections. Add fixtures with synthetic SDP and IDs. Verify request association, event order, payload limits and handling while Desktop follows the same thread. No relay protocol changes expected.

In `bridge/src/secure-transport.js`, outbound application messages enter the replay buffer. Historical notifications can carry `remodexReplayedEvent`, while RPC replies are untagged. Consume replay sequence numbers normally, discard replayed voice notifications before applying session state and reject old RPC completions by request ID and generation. Same-session route replay can be untagged. Deliver signalling only to the live owner. Retain a harmless sequence-preserving marker in place of the sensitive payload for replay, or use an equivalent non-replayable authenticated path. Verify lost ACK, route promotion and gap recovery without retaining raw SDP. Test a delayed live answer arriving after cancellation separately from replay.

Redact before assigning `lastRawMessage` in the secure transport, transport and incoming handlers. Classify replies and errors by request ID before removing pending state. Notification filtering alone is too late. Audit request tracing, raw error reporting, persisted diagnostics and replay caches on both devices. Exclude SDP, ICE credentials, session identifiers, raw events, audio and captions from diagnostics. Use only coarse timing, state transitions and classified errors. Prevent stale signalling from entering a later call. Keep audio entirely on WebRTC.

## 6. Verification and release

| Check | Required outcome |
| --- | --- |
| Deterministic Swift tests with fake peer, clock and RPC | All startup permutations including early close, late failure, timeout, cancellation, duplicate SDP, replay and same-thread restart. No capture before readiness or after teardown. No duplicate turns or stale stops. |
| Bridge integration | Real paired signalling works in both connection modes. Exercise dropped responses, replay gaps, daemon replacement and two clients on one thread. Inspect redacted diagnostics. |
| Physical iPhone with a disposable durable thread | Speak a question referring to prior text, hear a correct response, interrupt and follow up. Verify account voice, mute, headphones, speaker and route loss. Verify no separate credentials. |
| Native delegation | Verbally request a harmless workspace inspection with an observable answer. Confirm actual Codex turn activity, native spoken result, approval and denial paths, steering during work and hangup during work. Confirm the expected history on phone and Desktop after reopening, with no duplicate inputs. |
| Failure and regression | Denied permission, unsupported runtime, offline Mac, blocked media, cellular/VPN switch, lock, call interruption, repeated starts and background during negotiation. Check text, dictation, drafts, approvals and microphone release after each. |

Land in reviewable changesets covering the contract and ownership tests, bridge routing and replay protection, media adapter and dependency, session integration, composer and controls, then paired-device verification and documentation. Run `npm test` in each changed bridge or relay package. Run Xcode tests only when explicitly requested. Record tested daemon, iOS and dependency versions, sanitized results and UI screenshots. Keep signing and build numbers unchanged.

Verify two-way speech, delegation, thread continuity, safe cleanup and privacy on supported devices. Document supported runtimes, foreground-only behaviour, media connectivity and recovery in README. If native delegation or persistence differs from expectations, document the observed contract and revisit scope before release. Do not substitute a custom voice pipeline.
