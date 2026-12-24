// Modified by Michael Tyson for Outpost.
// FILE: relay-watchdog.js
// Purpose: Probes silent relay sockets without duplicating healthy relay traffic.
// Layer: Bridge transport helper
// Exports: createRelayWatchdog
// Depends on: ws, ./bridge-status

const { monitorEventLoopDelay } = require("node:perf_hooks");
const WebSocket = require("ws");
const { hasRelayConnectionGoneStale } = require("./bridge-status");

const SAMPLE_MS = 250;
const WATCHDOG_INTERVAL_MS = 10_000;
// The relay already pings every 30s. Incoming messages, pings, and pongs prove
// liveness; only a quiet connection needs an additional client-side probe.
const PROBE_AFTER_IDLE_MS = 30_000;

function createRelayWatchdog({
  socket,
  getLastActivityAt,
  shouldRun = () => true,
  onStale = () => {},
  now = () => Date.now(),
  monotonicNow = () => performance.now(),
  onDelay = () => {},
  loopDelay = monitorEventLoopDelay({ resolution: SAMPLE_MS }),
  setIntervalFn = setInterval,
  clearIntervalFn = clearInterval,
}) {
  let stopped = false;
  loopDelay.enable();
  let previousTick = monotonicNow();
  const timer = setIntervalFn(() => {
    if (stopped || !shouldRun()) {
      stop();
      return;
    }

    if (socket.readyState !== WebSocket.OPEN) {
      return;
    }

    // Report scheduling delay separately from socket silence. Sleep and CPU
    // contention can delay this timer just like synchronous bridge work.
    const tick = monotonicNow();
    const delayMs = Math.round(tick - previousTick - WATCHDOG_INTERVAL_MS);
    previousTick = tick;
    // A stall can start and finish between watchdog ticks. The histogram
    // includes the sampling interval itself, in nanoseconds.
    const peakMs = Math.round(loopDelay.max / 1e6) - SAMPLE_MS;
    loopDelay.reset();
    const worstMs = Math.max(delayMs, peakMs);
    if (worstMs >= 1_000) {
      onDelay(worstMs);
    }
    const currentTime = now();
    const lastActivityAt = getLastActivityAt();
    // Preserve the existing 45s stale threshold, including after sleep/wake.
    if (hasRelayConnectionGoneStale(lastActivityAt, { now: currentTime })) {
      stop();
      onStale();
      socket.terminate();
      return;
    }

    if (currentTime - lastActivityAt < PROBE_AFTER_IDLE_MS) {
      return;
    }

    try {
      socket.ping();
    } catch {
      stop();
      socket.terminate();
    }
  }, WATCHDOG_INTERVAL_MS);
  timer.unref?.();

  function stop() {
    if (stopped) {
      return;
    }
    stopped = true;
    loopDelay.disable();
    clearIntervalFn(timer);
  }

  return { stop };
}

module.exports = { createRelayWatchdog };
