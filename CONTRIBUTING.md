<!-- Modified by Michael Tyson for Outpost. -->

# Contributing to Outpost

Keep each change focused. Explain what changed, why it matters and how you verified it. Include a screenshot or video for interface changes.

## How the Mac app works

The [Mac companion](Outpost/OutpostMenuBar/) starts one per-user background service at login. Quitting the menu bar app leaves the service running. The [service entry point](bridge/src/macos-launch-agent.js) runs two components in the same process, connected through a WebSocket on the Mac's loopback interface.

- The [relay](relay/) accepts connections over the configured local network and optional VPN. It forwards encrypted messages between the phone and bridge.
- The [bridge](bridge/) authenticates the phone, handles encrypted sessions and talks to Codex, Git and the optional terminal host. On macOS, check `codex app-server daemon version` if the shared Codex runtime won't start.

If you're adapting Outpost for your own installation, you can experiment with the relay separately using the [bridge setup](#run-from-source) below. Keeping these parts separate lets you change how devices connect without rewriting the Codex integration. The menu bar setup assumes both parts run on the Mac. Running the relay on another machine is outside that setup.

Keep pairing data private. The installed app uses `~/.outpost`. `Start Outpost.command` uses `~/.outpost-local`. Avoid running a second bridge against the same pairing.

## Run from source

Start with the [build requirements](README.md#what-youll-need) and [iPhone signing instructions](README.md#install-manually). For the command-line launcher, install Node.js 18 or later and npm. Follow the [local setup guide](Docs/self-hosting.md) to start both processes and check the relay.

If you already have a local relay running, start just the foreground bridge from the checkout root with

```sh
npm ci --prefix relay --ignore-scripts
cd bridge
npm ci --ignore-scripts
OUTPOST_RELAY="ws://localhost:9000/relay" node ./bin/outpost.js run
```

Use a relay address reachable by the phone for pairing. The loopback address above is for Mac-only checks. The bridge still accepts `REMODEX_RELAY` for existing setups. If both variables are set, `OUTPOST_RELAY` takes precedence.

## Verify a change

Install both packages before testing the bridge. Its managed service loads the relay directly. Run `npm test` in the affected package. The [bridge](bridge/src/) and [relay](relay/) each have their own test suite. For iOS performance work, see the [performance scripts](Outpost/Docs/Performance-Scripts.md).

For an end-to-end check, pair the phone, open a thread in a test project and send a message. Reopen the app and confirm it reconnects without another scan. If you changed bridge code, check which copy is running. The installed Mac app uses its bundled bridge.

## Before opening a pull request

Keep pairing codes, session identifiers, host addresses, signing overrides and push credentials out of commits, screenshots and logs.

## Code style

- **Bridge**: CommonJS, no transpilation, no TypeScript. Keep it simple.
- **iOS**: SwiftUI, async/await, MainActor isolation. Follow existing patterns.
- No linter or formatter is enforced — just match what's already there.

## Trust model

- The first QR pairing is possession-based: it contains the relay URL and a live session ID.
- After that first handshake, the iPhone stores a trusted Mac record and can ask the relay for the Mac's current live session again.
- Set `OUTPOST_RELAY` to a relay you control when you are not using the local launcher, or pass the relay URL to the launcher with `--relay-url`. Use `wss://` when you want TLS in transit.
- Outpost uses an authenticated end-to-end encrypted transport after pairing completes.
- The built-in daemon / background service path is currently macOS-only. Linux and Windows can still run the bridge, but contributors should treat the daemon logic as platform-specific.
